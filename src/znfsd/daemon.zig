//! `serve`: the daemon. It builds the export table from the config file
//! and its ephemeral exports, runs libnfsd's service, and answers commands
//! on the control socket, applying changes at once; a request or command
//! needing the rules rereads the config file if it changed, checking at
//! most once a second.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const libnfsd = @import("libnfsd");
const exports = libnfsd.exports;
const cli = @import("cli.zig");
const ephemeral = @import("ephemeral.zig");
const State = @import("state.zig").State;
const config_file = @import("config.zig");
const durable = @import("durable.zig");
const commands = @import("commands.zig");
const control = @import("control.zig");
const activity_ = @import("activity.zig");

pub fn serve(
    io: Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    invocation: cli.Invocation,
    state: *State,
    config_path: []const u8,
    /// Null for `--socket none`.
    socket_path: ?[]const u8,
    stderr: *Io.Writer,
) !u8 {
    const options = cli.parseServe(arena, invocation.command.args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownOption, error.MissingValue, error.BadPort => {
            try stderr.print("znfsd: serve: {s}\nusage: {s}", .{ switch (err) {
                error.UnknownOption => "unknown option",
                error.MissingValue => "option needs a value",
                else => "port not a number from 0 to 65535",
            }, serveSynopsis() });
            return 2;
        },
    };

    const binds = try parseBinds(arena, invocation.globals, stderr) orelse return 2;
    var ports: libnfsd.service.Ports = .{};
    if (options.nfs_port) |p| ports.nfs = p;
    if (options.mount_port) |p| ports.mount = p;
    if (options.stat_port) |p| ports.stat = p;
    if (options.lock_port) |p| ports.lock = p;
    var config: libnfsd.service.Config = .{
        .binds = binds,
        .ports = ports,
        .portmap = if (options.no_portmap) .off else .auto,
    };

    // --run-as: resolved now, applied once every port is bound.
    var drop: ?Drop = null;
    if (invocation.globals.run_as) |user| {
        if (!libnfsd.sys.isRoot()) {
            try stderr.writeAll("znfsd: --run-as needs root\n");
            return 2;
        }
        drop = Drop.init(io, arena, user, state.file.path, config_path, socket_path) catch {
            try stderr.print("znfsd: --run-as {s}: no such user\n", .{user});
            return 2;
        };
    }

    // Ephemeral groups, maps, and exports, checked once.
    // Each line numbered by its argument's place in `arguments`.
    var ephemera: config_file.Config = .{};
    var arguments: std.ArrayList([]const u8) = .empty;
    for (options.maps) |text| {
        try ephemera.append(arena, .{ .map = ephemeral.parseMap(arena, text) catch |err| {
            try stderr.print("znfsd: --map {s}: {t}\n", .{ text, err });
            return 2;
        } });
        try arguments.append(arena, try std.fmt.allocPrint(arena, "--map {s}", .{text}));
        ephemera.lines.items[ephemera.lines.items.len - 1].number = arguments.items.len;
    }
    for (options.groups) |text| {
        try ephemera.append(arena, .{ .group = ephemeral.parseGroup(arena, text) catch |err| {
            try stderr.print("znfsd: --group {s}: {t}\n", .{ text, err });
            return 2;
        } });
        try arguments.append(arena, try std.fmt.allocPrint(arena, "--group {s}", .{text}));
        ephemera.lines.items[ephemera.lines.items.len - 1].number = arguments.items.len;
    }
    for (options.exports) |text| {
        const parsed = ephemeral.parseExport(arena, text) catch |err| {
            try stderr.print("znfsd: {s}: {t}\n", .{ text, err });
            return 2;
        };
        const path_buf = try arena.create([libnfsd.sys.max_path]u8);
        var path: []const u8 = undefined;
        const e = libnfsd.sys.canonical(parsed.path, path_buf, &path);
        if (e != .SUCCESS) {
            try stderr.print("znfsd: {s}: {t}\n", .{ parsed.path, e });
            return 2;
        }
        try arguments.append(arena, text);
        for (parsed.clients) |client| {
            try ephemera.append(arena, .{ .@"export" = .{ .path = path, .client = client, .options = parsed.options } });
            ephemera.lines.items[ephemera.lines.items.len - 1].number = arguments.items.len;
        }
    }
    // Given twice, one would hide the other, as the config file's lines
    // can't.
    const problems = try config_file.checkArguments(arena, &ephemera, arguments.items);
    for (problems) |p| try stderr.print("znfsd: {s}: {s}\n", .{ arguments.items[p.line - 1], p.message });
    if (problems.len > 0) return 2;
    // None may take a stored entry's key, so none hides one, and commands
    // can tell which they may change.
    {
        const stored = try config_file.read(io, arena, config_path, stderr) orelse return 1;
        for (ephemera.lines.items) |l| if (stored.find(l.entry.?)) |s| {
            try stderr.print("znfsd: ephemeral {f}: {s}:{d} has it stored; an ephemeral entry can't take a stored one's place, so leave out one of them\n", .{ l.entry.?, config_path, s.number });
            return 1;
        };
    }

    var d: Daemon = .{
        .io = io,
        .gpa = gpa,
        .config_path = config_path,
        .tables = .init(gpa),
        .ephemera = ephemera,
        .maps_enabled = drop == null,
        .mount = undefined,
        .nfs = undefined,
        .files = undefined,
        .nlm = undefined,
        .nsm = undefined,
        .table = undefined,
        .activity = .init(gpa, io),
        .log = stderr,
        .checked = .init(now(io)),
    };
    defer d.activity.deinit();
    defer d.tables.deinit();
    d.seen = config_file.identify(io, config_path);
    // Ephemeral rules naming no group or map stop it here too.
    const table = d.build(stderr) catch return 1;
    d.table = table;
    if (drop != null) for (table.rules) |r| if (r.options.map) |m| {
        try stderr.print("znfsd: {s}: map={s} is ignored: --run-as disables maps\n", .{ r.path, m });
    };

    // Before anything stored changes, so a second `serve` leaves the
    // running daemon's state alone.
    var socket: ?control.Listener = if (socket_path) |path| listen(io, path, stderr) catch return 1 else null;
    defer if (socket) |*s| s.close(io);

    var files: libnfsd.files.Files = .init(gpa);
    defer files.deinit();
    var mount: libnfsd.mount.Mount = .init(gpa, table, &files);
    defer mount.deinit();
    // Mount records live in memory only: no client depends on DUMP's
    // list, which RFC 1813 lets go stale (section 5.2.2).
    var verifier: [8]u8 = undefined;
    std.mem.writeInt(i64, &verifier, @truncate(Io.Clock.real.now(io).nanoseconds), .big);
    var nfs: libnfsd.nfs.Nfs = .init(gpa, table, &files, verifier);

    // Locking: a new NSM state number at each start; hosts that held locks
    // before are told, once our services are registered, and get a grace
    // period to reclaim them.
    var why: durable.Diagnostic = .{};
    const number = state.advance(&why) catch |err| switch (err) {
        error.Failed => {
            try stderr.print("znfsd: {s}\n", .{why.message()});
            return 1;
        },
        else => return err,
    };
    const previous = try state.monitors(arena);
    var locks: libnfsd.locks.Locks = .init(gpa);
    defer locks.deinit();
    var status: libnfsd.nsm.Nsm = .init(gpa, number);
    defer status.deinit();
    status.store = state.store();
    // Hosts dropped since the last write reach the file at exit.
    defer state.flush();
    var nlm: libnfsd.nlm.Nlm = .init(gpa, &nfs, &locks, &status);
    defer nlm.deinit(io);
    status.rebooted = nlm.rebooted();
    const locking = !options.no_portmap;
    if (!locking) state.clear(&why) catch |err| switch (err) {
        error.Failed => {
            try stderr.print("znfsd: {s}\n", .{why.message()});
            return 1;
        },
        else => return err,
    };
    var started: Started = .{ .io = io, .recovering = if (locking and previous.len > 0) &nlm else null };

    d.mount = &mount;
    d.nfs = &nfs;
    d.files = &files;
    d.nlm = &nlm;
    d.nsm = &status;
    // The programs using the rules check the config file first.
    var watched_mount: Watched = .{ .d = &d, .inner = mount.program() };
    var watched_nfs: Watched = .{ .d = &d, .inner = nfs.program() };
    var watched_nlm: Watched = .{ .d = &d, .inner = nlm.program() };
    var registrations: std.ArrayList(libnfsd.service.Registration) = .empty;
    try registrations.appendSlice(arena, &.{
        .{ .program = watched_mount.program(), .service = .mount },
        .{ .program = watched_nfs.program(), .service = .nfs },
    });
    if (locking) try registrations.appendSlice(arena, &.{
        .{ .program = watched_nlm.program(), .service = .lock },
        .{ .program = status.program(), .service = .stat },
    });

    // Signals are taken by `sigwait` below, so block them before any thread
    // starts; threads inherit the mask.
    var signals = posix.sigemptyset();
    posix.sigaddset(&signals, .INT);
    posix.sigaddset(&signals, .TERM);
    posix.sigaddset(&signals, .HUP);
    posix.sigprocmask(posix.SIG.BLOCK, &signals, null);

    if (drop) |*dr| {
        dr.nfs = &nfs;
        started.drop = dr;
    }
    config.after_bind = started.hook();
    config.observer = d.activity.observer();

    var diag: libnfsd.service.Diagnostic = .{};
    var result: Outcome = .running;
    var service = try io.concurrent(runService, .{ io, gpa, config, registrations.items, &diag, &result });
    var controller: ?Io.Future(Io.Cancelable!void) = if (socket) |*s| try io.concurrent(runControl, .{ io, gpa, &s.server, d.handler() }) else null;
    var caller: libnfsd.callback.Caller = .{};
    var notifier = try io.concurrent(notifyRestart, .{ io, gpa, &caller, &status, state, started.recovering, if (locking) previous else &.{}, number, &started.registered });
    // SIGHUP does nothing, as changes to the config file apply without
    // it, but isn't left to end the daemon, as by default; the others
    // stop.
    var signal: c_int = 0;
    while (true) {
        _ = std.c.sigwait(&signals, &signal);
        if (signal != @backingInt(posix.SIG.HUP)) break;
    }
    notifier.cancel(io);
    if (controller) |*f| f.cancel(io) catch {};
    _ = service.cancel(io);

    switch (result) {
        .running, .canceled => return 0,
        .failed => |err| {
            if (err == error.NoPortmapper) {
                try stderr.print("znfsd: {s}; start the system's rpcbind, or `znfsd portmap` as root, or use --no-portmap to run without\n", .{diag.message()});
            } else if (diag.len > 0) {
                try stderr.print("znfsd: {s}\n", .{diag.message()});
            } else {
                try stderr.print("znfsd: {t}\n", .{err});
            }
            return 1;
        },
    }
}

/// Claims the control socket at `path`, making its directory (by default
/// the config file's) if there's none; failures are reported to `stderr`.
fn listen(io: Io, path: []const u8, stderr: *Io.Writer) !control.Listener {
    if (std.fs.path.dirname(path)) |dir| Io.Dir.cwd().createDirPath(io, dir) catch |err| {
        try stderr.print("znfsd: control socket {s}: its directory can't be made: {t}\n", .{ path, err });
        return error.Reported;
    };
    return control.listen(io, path) catch |err| {
        switch (err) {
            error.InUse => try stderr.print("znfsd: another znfsd is running, with control socket {s}\n", .{path}),
            error.NotSocket => try stderr.print("znfsd: {s} isn't a socket; remove it or use --socket PATH\n", .{path}),
            error.PathTooLong => try stderr.print("znfsd: control socket {s}: longer than {d} bytes; use a shorter --socket PATH, or --socket none\n", .{ path, control.max_path }),
            else => try stderr.print("znfsd: control socket {s}: {t}\n", .{ path, err }),
        }
        return error.Reported;
    };
}

const Daemon = struct {
    io: Io,
    gpa: std.mem.Allocator,
    config_path: []const u8,
    /// Held by commands and rereads, so they apply one at a time.
    mutex: Io.Mutex = .init,
    /// Where rereads report a bad config file; written under `mutex`.
    log: *Io.Writer,
    /// The config file's identity when last read, under `mutex`.
    seen: config_file.Identity = .missing,
    /// When the config file was last checked for changes, in nanoseconds
    /// of `clock`.
    checked: std.atomic.Value(i64),
    /// The awake clock, in nanoseconds; tests set their own.
    clock: *const fn (io: Io) i64 = now,
    /// Every table built, kept until exit: requests may still be reading
    /// a replaced one.
    tables: std.heap.ArenaAllocator,
    /// `serve`'s ephemeral entries, none sharing a key with an entry
    /// stored when it started.
    ephemera: config_file.Config,
    /// False under --run-as, which can't act as other users.
    maps_enabled: bool,
    mount: *libnfsd.mount.Mount,
    nfs: *libnfsd.nfs.Nfs,
    files: *libnfsd.files.Files,
    nlm: *libnfsd.nlm.Nlm,
    nsm: *libnfsd.nsm.Nsm,
    /// The table in force, for `activity`.
    table: *const exports.Table,
    activity: activity_.Activity,

    /// Builds the table: the config file's rules, groups, and maps, and the
    /// ephemeral ones. A stored entry given an ephemeral one's key since
    /// `serve` started is left out, with a warning to `err`, until it
    /// restarts. Reports a bad config file to `err`. The file is read and
    /// parsed in an arena of its own, freed after; only the table is kept.
    fn build(d: *Daemon, err: *Io.Writer) !*const exports.Table {
        var scratch: std.heap.ArenaAllocator = .init(d.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const cfg = try config_file.read(d.io, arena, d.config_path, err) orelse return error.BadConfig;
        var kept: config_file.Config = .{};
        for (cfg.lines.items) |l| if (l.entry) |e| {
            if (d.ephemera.find(e) != null) {
                try err.print("znfsd: {s}:{d}: left out until serve restarts: {f} is ephemeral, given to serve on its command line\n", .{ d.config_path, l.number, e });
                continue;
            }
            try kept.lines.append(arena, l);
        };
        const table = try arena.create(exports.Table);
        table.* = .{};
        var rules: std.ArrayList(exports.Rule) = .empty;
        for ([_]config_file.Loaded{ try d.ephemera.load(arena), try kept.load(arena) }) |loaded| {
            try rules.appendSlice(arena, loaded.rules.items);
            var it = loaded.groups.iterator();
            while (it.next()) |g| try table.groups.put(arena, g.key_ptr.*, g.value_ptr.items);
            if (!d.maps_enabled) continue;
            var maps = loaded.maps.iterator();
            while (maps.next()) |m| try table.maps.put(arena, m.key_ptr.*, .{ .entries = m.value_ptr.items });
        }
        table.rules = rules.items;
        // The file may name only its own maps, but ephemeral rules may name
        // stored maps and groups, which a hand edit, or a command without
        // the daemon, can take away; unmapped, IDs would pass through.
        var bad = false;
        for (d.ephemera.lines.items) |l| if (l.entry) |e| if (e == .@"export") {
            const r = e.@"export";
            if (r.client.client == .group and !table.groups.contains(r.client.client.group)) {
                try err.print("znfsd: ephemeral {f}: {s} names no group, as {s} has none\n", .{ e, r.client.key, d.config_path });
                bad = true;
            }
            if (d.maps_enabled) if (r.options.map) |m| if (!table.maps.contains(m)) {
                try err.print("znfsd: ephemeral {f}: map={s} names no map, as {s} has none\n", .{ e, m, d.config_path });
                bad = true;
            };
        };
        if (bad) return error.BadConfig;
        return copyTable(d.tables.allocator(), table);
    }

    /// `activity`'s snapshot: activity, exports, mounts, and locks.
    fn writeSnapshot(d: *Daemon, arena: std.mem.Allocator, w: *Io.Writer) !void {
        const ExportRow = struct { path: []const u8, client: []const u8, options: []const u8, ephemeral: bool };
        const LockRow = struct { host: []const u8, path: []const u8, range: []const u8, kind: []const u8 };
        const table = @atomicLoad(*const exports.Table, &d.table, .acquire);
        var export_rows: std.ArrayList(ExportRow) = .empty;
        for (table.rules) |r| {
            var cw: Io.Writer.Allocating = .init(arena);
            try r.client.format(&cw.writer);
            var ow: Io.Writer.Allocating = .init(arena);
            try config_file.formatOptions(r.options, &ow.writer);
            // Marked as lists mark them; keys are the client's format.
            const is_ephemeral = d.ephemera.ruleAt(r.path, cw.written()) != null;
            try export_rows.append(arena, .{ .path = r.path, .client = cw.written(), .options = ow.written(), .ephemeral = is_ephemeral });
        }
        var lock_rows: std.ArrayList(LockRow) = .empty;
        for (try d.nlm.locks.snapshot(d.io, arena)) |l| {
            try lock_rows.append(arena, .{
                .host = l.owner.host,
                .path = try d.files.pathOf(d.io, arena, l.file.fsid, l.file.inode) orelse try std.fmt.allocPrint(arena, "inode {d}", .{l.file.inode}),
                .range = if (l.range.end == libnfsd.locks.Range.eof)
                    try std.fmt.allocPrint(arena, "{d}-", .{l.range.start})
                else
                    try std.fmt.allocPrint(arena, "{d}-{d}", .{ l.range.start, l.range.end - 1 }),
                .kind = if (l.exclusive) "exclusive" else "shared",
            });
        }
        try std.json.Stringify.value(.{
            .activity = try d.activity.snapshot(d.io, arena),
            .exports = export_rows.items,
            .mounts = try d.mount.snapshot(d.io, arena),
            .locks = lock_rows.items,
        }, .{}, w);
    }

    fn handler(d: *Daemon) control.Handler {
        return .{ .ptr = d, .handle = handle };
    }

    /// Puts the table into force.
    fn apply(d: *Daemon, table: *const exports.Table) void {
        d.mount.setTable(table);
        d.nfs.setTable(table);
        @atomicStore(*const exports.Table, &d.table, table, .release);
    }

    /// Rereads the config file if it changed since it was last read, at
    /// most once a second: called as a request or command needs the rules,
    /// so an idle daemon checks nothing.
    fn refresh(d: *Daemon) void {
        d.refreshAt(d.clock(d.io));
    }

    fn refreshAt(d: *Daemon, at: i64) void {
        const last = d.checked.load(.monotonic);
        if (at - last < std.time.ns_per_s) return;
        // One caller checks; the rest go on under the rules in force.
        if (d.checked.cmpxchgStrong(last, at, .monotonic, .monotonic) != null) return;
        // A command holding it rereads the file itself.
        if (!d.mutex.tryLock()) return;
        defer d.mutex.unlock(d.io);
        d.rereadIfChanged();
    }

    /// Rereads the config file if its identity changed, reporting a bad
    /// one to the log, once.
    fn rereadIfChanged(d: *Daemon) void {
        if (config_file.identify(d.io, d.config_path).eql(d.seen)) return;
        _ = d.reread(d.log) catch |e| {
            d.log.print("znfsd: {s}: {t}; the rules in force stay\n", .{ d.config_path, e }) catch {};
        };
        d.log.flush() catch {};
    }

    /// Rereads the config file and puts it into force; a bad one is
    /// reported to `err` and changes nothing.
    fn reread(d: *Daemon, err: *Io.Writer) !u8 {
        // Before reading, so a change made meanwhile is seen next time.
        d.seen = config_file.identify(d.io, d.config_path);
        const table = d.build(err) catch |e| switch (e) {
            error.BadConfig => {
                try err.print("znfsd: {s}: not put in force; the rules in force stay until it's fixed\n", .{d.config_path});
                return 1;
            },
            else => return e,
        };
        d.apply(table);
        return 0;
    }

    fn handle(ptr: *anyopaque, arena: std.mem.Allocator, words: []const []const u8, out: *Io.Writer, err: *Io.Writer) control.Answer {
        const d: *Daemon = @ptrCast(@alignCast(ptr));
        d.mutex.lock(d.io) catch return .{ .status = 1 };
        defer d.mutex.unlock(d.io);
        return d.command(arena, words, out, err) catch |e| {
            err.print("znfsd: {t}\n", .{e}) catch {};
            return .{ .status = 1 };
        };
    }

    fn command(d: *Daemon, arena: std.mem.Allocator, words: []const []const u8, out: *Io.Writer, err: *Io.Writer) !control.Answer {
        var noun: ?cli.Noun = null;
        const invocation = cli.parseNoting(arena, words, &noun) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => {
                try cli.writeUsageError(err, e, noun);
                return .{ .status = 2 };
            },
        };
        const c = invocation.command;
        switch (c.noun) {
            // The control server returns once the reply is written, and
            // `runControl` then wakes `serve`.
            .stop => return .{ .status = 0, .then = .stop },
            .activity => {
                d.rereadIfChanged();
                try writeSnapshot(d, arena, out);
                try out.writeByte('\n');
                return .{ .status = 0 };
            },
            .lock => return .{ .status = try d.lockCommand(arena, c.verb.?, c.args, out, err) },
            .mount => return .{ .status = try d.mountCommand(arena, c.verb.?, c.args, out, err) },
            .@"export", .group, .map => {
                const ctx: commands.Context = .{
                    .io = d.io,
                    .config = d.config_path,
                    .arena = arena,
                    .out = out,
                    .err = err,
                    .ephemera = d.ephemera,
                };
                const status = try commands.run(ctx, c.noun, c.verb.?, c.args);
                if (status != 0 or c.verb.? == .list) return .{ .status = status };
                // The file as written, hand edits since it was last read
                // included.
                return .{ .status = try d.reread(err) };
            },
            .serve, .portmap, .help, .version => {
                try err.print("znfsd: {t}: not a command for the daemon\n", .{c.noun});
                return .{ .status = 2 };
            },
        }
    }

    /// `mount list [PATH]` and `mount del HOST [PATH]`, on the records
    /// this run's MNTs made.
    fn mountCommand(d: *Daemon, arena: std.mem.Allocator, verb: cli.Verb, args: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
        const records = try d.mount.snapshot(d.io, arena);
        std.mem.sort(libnfsd.mount.Record, records, {}, struct {
            fn lessThan(_: void, a: libnfsd.mount.Record, b: libnfsd.mount.Record) bool {
                const order = std.mem.order(u8, a.path, b.path);
                return order == .lt or (order == .eq and std.mem.lessThan(u8, a.host, b.host));
            }
        }.lessThan);
        switch (verb) {
            .list => {
                if (args.len > 1) return usage(err, "mount list [PATH]");
                var rows: std.ArrayList([2][]const u8) = .empty;
                for (records) |r| {
                    if (args.len == 1 and !std.mem.eql(u8, r.path, args[0])) continue;
                    try rows.append(arena, .{ r.host, r.path });
                }
                try commands.table(out, 2, rows.items);
                return 0;
            },
            .del => {
                if (args.len < 1 or args.len > 2) return usage(err, "mount del HOST [PATH]");
                const found = for (records) |r| {
                    if (std.mem.eql(u8, r.host, args[0]) and (args.len == 1 or std.mem.eql(u8, r.path, args[1]))) break true;
                } else false;
                if (!found) {
                    try err.writeAll("znfsd: no such mount record\n");
                    return 1;
                }
                if (args.len == 2) try d.mount.unmount(d.io, args[0], args[1]) else try d.mount.unmountAll(d.io, args[0]);
                // Its statd monitor goes too, once it's done with us.
                if (args.len == 1 or try d.idle(arena, args[0])) try d.nsm.forget(d.io, args[0]);
                return 0;
            },
            .add, .set => unreachable,
        }
    }

    /// Whether `host` has no mount records left and holds no locks, so its
    /// statd monitor can go with its last mount record.
    fn idle(d: *Daemon, arena: std.mem.Allocator, host: []const u8) !bool {
        for (try d.mount.snapshot(d.io, arena)) |r| if (std.mem.eql(u8, r.host, host)) return false;
        return !(try d.nlm.locks.hostHolds(d.io, host) or try d.nlm.locks.addressHolds(d.io, host));
    }

    /// `lock list [PATH]` and `lock del HOST [PATH]`, on the live locks.
    fn lockCommand(d: *Daemon, arena: std.mem.Allocator, verb: cli.Verb, args: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
        switch (verb) {
            .list => {
                if (args.len > 1) return usage(err, "lock list [PATH]");
                const only: ?libnfsd.locks.File = if (args.len == 1) try fileOf(d.io, d.files, args[0]) orelse return 0 else null;
                var rows: std.ArrayList([4][]const u8) = .empty;
                for (try d.nlm.locks.snapshot(d.io, arena)) |l| {
                    if (only) |f| if (!std.meta.eql(f, l.file)) continue;
                    const path = try d.files.pathOf(d.io, arena, l.file.fsid, l.file.inode) orelse
                        try std.fmt.allocPrint(arena, "inode {d}", .{l.file.inode});
                    const range = if (l.range.end == libnfsd.locks.Range.eof)
                        try std.fmt.allocPrint(arena, "{d}-", .{l.range.start})
                    else
                        try std.fmt.allocPrint(arena, "{d}-{d}", .{ l.range.start, l.range.end - 1 });
                    try rows.append(arena, .{ l.owner.host, path, range, if (l.exclusive) "exclusive" else "shared" });
                }
                try commands.table(out, 4, rows.items);
                return 0;
            },
            .del => {
                if (args.len < 1 or args.len > 2) return usage(err, "lock del HOST [PATH]");
                // HOST is a name, or an address written as locks record it.
                var key_buf: [64]u8 = undefined;
                const key = if (Io.net.IpAddress.parse(args[0], 0)) |a| libnfsd.nsm.addressText(a, &key_buf) else |_| args[0];
                const released = if (args.len == 2) released: {
                    const file = try fileOf(d.io, d.files, args[1]) orelse {
                        try err.print("znfsd: {s}: no such file\n", .{args[1]});
                        return 1;
                    };
                    break :released try d.nlm.releaseHostFile(d.io, key, file);
                } else try d.nlm.releaseHost(d.io, key);
                if (released == 0) {
                    try err.writeAll("znfsd: no such locks\n");
                    return 1;
                }
                if (args.len == 1) try d.nsm.forget(d.io, key);
                return 0;
            },
            .add, .set => unreachable,
        }
    }
};

/// A copy of `t` in `arena`, sharing nothing with it.
fn copyTable(arena: std.mem.Allocator, t: *const exports.Table) !*const exports.Table {
    const copy = try arena.create(exports.Table);
    copy.* = .{};
    const rules = try arena.alloc(exports.Rule, t.rules.len);
    for (rules, t.rules) |*to, from| {
        to.* = .{ .path = try arena.dupe(u8, from.path), .client = try copyClient(arena, from.client), .options = from.options };
        if (from.options.map) |m| to.options.map = try arena.dupe(u8, m);
    }
    copy.rules = rules;
    try copy.groups.ensureTotalCapacity(arena, t.groups.count());
    var groups = t.groups.iterator();
    while (groups.next()) |g| {
        const members = try arena.alloc(exports.Client, g.value_ptr.len);
        for (members, g.value_ptr.*) |*to, from| to.* = try copyClient(arena, from);
        copy.groups.putAssumeCapacity(try arena.dupe(u8, g.key_ptr.*), members);
    }
    try copy.maps.ensureTotalCapacity(arena, t.maps.count());
    var maps = t.maps.iterator();
    while (maps.next()) |m| copy.maps.putAssumeCapacity(try arena.dupe(u8, m.key_ptr.*), .{ .entries = try arena.dupe(exports.MapEntry, m.value_ptr.entries) });
    return copy;
}

fn copyClient(arena: std.mem.Allocator, c: exports.Client) !exports.Client {
    return switch (c) {
        .host => |h| .{ .host = try arena.dupe(u8, h) },
        .domain => |n| .{ .domain = try arena.dupe(u8, n) },
        .group => |g| .{ .group = try arena.dupe(u8, g) },
        .cidr, .any => c,
    };
}

/// A program whose calls first have the daemon check the config file for
/// changes, as they may need the rules.
const Watched = struct {
    d: *Daemon,
    inner: libnfsd.server.Program,

    fn program(w: *Watched) libnfsd.server.Program {
        var p = w.inner;
        p.ptr = w;
        p.handle = handle;
        if (w.inner.reply_bound != null) p.reply_bound = replyBound;
        return p;
    }

    fn handle(ptr: *anyopaque, ctx: libnfsd.server.Context, call: libnfsd.rpc.Call, results: *Io.Writer) libnfsd.rpc.Reply {
        const w: *Watched = @ptrCast(@alignCast(ptr));
        w.d.refresh();
        return w.inner.handle(w.inner.ptr, ctx, call, results);
    }

    fn replyBound(ptr: *anyopaque, call: libnfsd.rpc.Call) usize {
        const w: *Watched = @ptrCast(@alignCast(ptr));
        return w.inner.reply_bound.?(w.inner.ptr, call);
    }
};

/// The awake clock, in nanoseconds, for `Daemon.checked`.
fn now(io: Io) i64 {
    return @intCast(Io.Clock.awake.now(io).nanoseconds);
}

/// Once every port is bound and registered, and before any request is
/// served: drops root for --run-as, then starts restart recovery, so hosts
/// told of the restart find our services.
const Started = struct {
    io: Io,
    drop: ?*Drop = null,
    /// The lock manager, when hosts held locks before the restart.
    recovering: ?*libnfsd.nlm.Nlm,
    /// Set once registered, for `notifyRestart`.
    registered: Io.Event = .unset,

    fn hook(s: *Started) libnfsd.service.AfterBind {
        return .{ .ptr = s, .call = call };
    }

    fn call(ptr: *anyopaque, diag: *libnfsd.service.Diagnostic) bool {
        const s: *Started = @ptrCast(@alignCast(ptr));
        if (s.drop) |d| if (!d.apply(diag)) return false;
        if (s.recovering) |n| n.startGrace(s.io);
        s.registered.set(s.io);
        return true;
    }
};

/// Dropping root for --run-as: the user, and what must become theirs first.
const Drop = struct {
    io: Io,
    name: [:0]const u8,
    uid: u32,
    gid: u32,
    state_path: []const u8,
    config_path: []const u8,
    socket_path: ?[]const u8,
    nfs: ?*libnfsd.nfs.Nfs = null,

    fn init(io: Io, arena: std.mem.Allocator, user: []const u8, state_path: []const u8, config_path: []const u8, socket_path: ?[]const u8) !Drop {
        const name = try arena.dupeSentinel(u8, user, 0);
        const pw = std.c.getpwnam(name) orelse return error.NoSuchUser;
        return .{ .io = io, .name = name, .uid = pw.uid, .gid = pw.gid, .state_path = state_path, .config_path = config_path, .socket_path = socket_path };
    }

    fn apply(d: *Drop, diag: *libnfsd.service.Diagnostic) bool {
        // The state file, which the daemon rewrites, the config file, which
        // commands edit, their directories, and the control socket.
        if (!d.giveFile(d.state_path, "--state", diag)) return false;
        if (!d.giveFile(d.config_path, "--config", diag)) return false;
        var buf: [libnfsd.sys.max_path + 1]u8 = undefined;
        if (d.socket_path) |socket| if (std.fmt.bufPrintSentinel(&buf, "{s}", .{socket}, 0)) |z| {
            _ = std.c.fchownat(std.c.AT.FDCWD, z, d.uid, d.gid, std.c.AT.SYMLINK_NOFOLLOW);
        } else |_| {};
        if (!become(d.name, d.uid, d.gid, diag)) return false;
        // Files are now reached as the user, who can't give them to others.
        if (d.nfs) |n| n.root = false;
        return true;
    }

    /// Gives the user the file at `path`, and its directory, made if
    /// there's none, unless it holds anything else; refuses links.
    fn giveFile(d: *const Drop, path: []const u8, option: []const u8, diag: *libnfsd.service.Diagnostic) bool {
        var buf: [2 * libnfsd.sys.max_path + 64]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        var why: durable.Diagnostic = .{};
        var file = durable.File.open(d.io, fba.allocator(), path, .create, &why) catch {
            diag.set("--run-as {s}: {s}", .{ d.name, why.message() });
            return false;
        };
        defer file.close();
        var attr: libnfsd.sys.Attr = undefined;
        if (libnfsd.sys.fstat(file.dir, &attr) != .SUCCESS) return d.refuse(diag, path, "can't be read");
        if (attr.uid != d.uid) {
            if (!d.onlyOurs(file.dir)) {
                diag.set("--run-as {s}: {s}'s directory holds more than znfsd's files; give {s} a directory of its own", .{ d.name, path, option });
                return false;
            }
            if (libnfsd.sys.chownFd(file.dir, d.uid, d.gid) != .SUCCESS) return d.refuse(diag, path, "'s directory can't be given to the user");
        }
        file.give(d.uid, d.gid, &why) catch {
            diag.set("--run-as {s}: {s}", .{ d.name, why.message() });
            return false;
        };
        return true;
    }

    /// Whether the directory at `dir` holds only znfsd's files: the state
    /// and config files, with their lock and temporary files, and the control
    /// socket, by default beside the config file.
    fn onlyOurs(d: *const Drop, dir: libnfsd.sys.Fd) bool {
        const sys = libnfsd.sys;
        const copy = std.c.dup(dir);
        if (copy < 0) return false;
        var reader: sys.DirReader = undefined;
        if (sys.DirReader.fromFd(copy, &reader) != .SUCCESS) return false;
        defer reader.close();
        while (reader.next()) |entry| {
            const name = entry.name;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            // The socket, and the lock claiming it.
            if (d.socket_path) |socket| if (durable.owns(std.fs.path.basename(socket), name)) continue;
            const ours = for ([_][]const u8{ d.state_path, d.config_path }) |path| {
                if (durable.owns(std.fs.path.basename(path), name)) break true;
            } else false;
            if (!ours) return false;
        }
        return true;
    }

    fn refuse(d: *const Drop, diag: *libnfsd.service.Diagnostic, path: []const u8, why: []const u8) bool {
        diag.set("--run-as {s}: {s} {s}", .{ d.name, path, why });
        return false;
    }
};

/// The `--bind` addresses, else `0.0.0.0` and `::`; null, reported to
/// `stderr`, if one isn't an IP address.
pub fn parseBinds(arena: std.mem.Allocator, globals: cli.Globals, stderr: *Io.Writer) !?[]const net.IpAddress {
    var binds: std.ArrayList(net.IpAddress) = .empty;
    for (globals.binds) |text| {
        try binds.append(arena, net.IpAddress.parse(text, 0) catch {
            try stderr.print("znfsd: --bind {s}: not an IP address\n", .{text});
            return null;
        });
    }
    if (binds.items.len == 0) {
        try binds.appendSlice(arena, &.{ .{ .ip4 = .unspecified(0) }, .{ .ip6 = .unspecified(0) } });
    }
    return binds.items;
}

/// Drops root for the user `name`, for good: its groups, then its GID and
/// UID; checks that root can't be taken back.
pub fn become(name: [:0]const u8, uid: u32, gid: u32, diag: *libnfsd.service.Diagnostic) bool {
    if (initgroups(name, @bitCast(gid)) != 0 or std.c.setgid(gid) != 0 or std.c.setuid(uid) != 0) {
        diag.set("--run-as {s}: can't drop root", .{name});
        return false;
    }
    if (std.c.setuid(0) == 0) {
        diag.set("--run-as {s}: root wasn't dropped", .{name});
        return false;
    }
    return true;
}

extern "c" fn initgroups(user: [*:0]const u8, group: c_int) c_int;

/// `serve`'s synopsis: the usage text's global options and `serve`,
/// without its `--version` line.
fn serveSynopsis() []const u8 {
    const text = cli.usage;
    const start = std.mem.indexOf(u8, text, "znfsd [").?;
    return text[start..std.mem.indexOf(u8, text, "    portmap").?];
}

fn usage(err: *Io.Writer, text: []const u8) !u8 {
    try err.print("znfsd: usage: znfsd {s}\n", .{text});
    return 2;
}

/// The lock table's key for the file at `path`.
fn fileOf(io: Io, files: *libnfsd.files.Files, path: []const u8) !?libnfsd.locks.File {
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    var canonical: []const u8 = undefined;
    if (libnfsd.sys.canonical(path, &buf, &canonical) != .SUCCESS) return null;
    var z: [libnfsd.sys.max_path + 1]u8 = undefined;
    @memcpy(z[0..canonical.len], canonical);
    z[canonical.len] = 0;
    var attr: libnfsd.sys.Attr = undefined;
    var h: libnfsd.fh.Handle = undefined;
    if (try files.handleOf(io, 0, z[0..canonical.len :0], &attr, &h) != .SUCCESS) return null;
    return .{ .fsid = h.fsid, .inode = h.inode, .generation = h.generation };
}

/// After a restart, tells the hosts that held locks, once our services are
/// `registered`, retrying those that don't answer; the grace period runs
/// on from the end of the first round.
/// Hosts stay in the state file until the grace period ends, told or not,
/// so if the daemon stops before they reclaim, the next start tells them
/// again and opens another; one that locked again meanwhile stays.
fn notifyRestart(io: Io, gpa: std.mem.Allocator, caller: *libnfsd.callback.Caller, status: *libnfsd.nsm.Nsm, saved: *State, recovering: ?*libnfsd.nlm.Nlm, hosts: []const libnfsd.nsm.Host, number: u32, registered: *Io.Event) void {
    // Lest the allocator swallow a cancelation (see libnfsd's
    // `uncancelable`), and the waits below go on.
    var unblocked: libnfsd.uncancelable.Allocator = .{ .io = io, .child = gpa };
    const told = unblocked.allocator().alloc(bool, hosts.len) catch return;
    defer unblocked.allocator().free(told);
    @memset(told, false);
    registered.wait(io) catch return;
    var answered: usize = 0;
    for (0..5) |attempt| {
        if (attempt > 0) io.sleep(.fromSeconds(2), .awake) catch return;
        answered += libnfsd.nsm.notify(io, caller, hosts, number, told) catch return;
        if (attempt == 0) if (recovering) |n| n.noticesSent(io);
        if (answered == hosts.len) break;
    }
    if (recovering) |n| n.awaitGraceEnd(io) catch return;
    for (hosts) |h| status.dropRecorded(io, h) catch {};
    saved.flush();
}

const Outcome = union(enum) {
    running,
    canceled,
    failed: anyerror,
};

/// Runs the service; if it stops on its own, wakes `serve`'s `sigwait`.
fn runService(
    io: Io,
    gpa: std.mem.Allocator,
    config: libnfsd.service.Config,
    registrations: []const libnfsd.service.Registration,
    diag: *libnfsd.service.Diagnostic,
    result: *Outcome,
) void {
    libnfsd.service.run(io, gpa, config, registrations, diag) catch |err| {
        result.* = if (err == error.Canceled) .canceled else .{ .failed = err };
        if (err != error.Canceled) _ = std.c.kill(std.c.getpid(), .TERM);
        return;
    };
    result.* = .canceled;
    _ = std.c.kill(std.c.getpid(), .TERM);
}

/// Answers commands until canceled; once `stop` has its reply, wakes
/// `serve`'s `sigwait`, so the daemon exits only after answering it.
fn runControl(io: Io, gpa: std.mem.Allocator, server: *Io.net.Server, handler: control.Handler) Io.Cancelable!void {
    try control.serve(io, gpa, server, handler, control.default_deadline);
    _ = std.c.kill(std.c.getpid(), .TERM);
}

const testing = std.testing;

test "a second serve leaves the running daemon's state alone" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const state_path = try std.fmt.allocPrint(arena, "{s}/state", .{dir});
    const socket_path = try std.fmt.allocPrint(arena, "{s}/znfsd.sock", .{dir});

    var why: durable.Diagnostic = .{};
    var state: State = try .open(io, testing.allocator, state_path, &why);
    defer state.deinit();
    try testing.expectEqual(1, try state.advance(&why));
    const store = state.store();
    store.monitor(store.ptr, .{ .name = "art", .address = "192.168.213.11" });
    try store.sync.?(store.ptr, .{ .name = "art", .address = "192.168.213.11" });

    // The running daemon's control socket.
    var running = try control.listen(io, socket_path);
    defer running.close(io);

    var err_buf: [256]u8 = undefined;
    var err: Io.Writer = .fixed(&err_buf);
    const invocation = try cli.parse(arena, &.{ "serve", "--no-portmap" });
    try testing.expectEqual(1, try serve(io, testing.allocator, arena, invocation, &state, try std.fmt.allocPrint(arena, "{s}/znfsd.conf", .{dir}), socket_path, &err));
    try testing.expectStringStartsWith(err.buffered(), "znfsd: another znfsd is running");
    // Neither the state number nor the hosts changed, in the file either.
    var again: State = try .open(io, testing.allocator, state_path, &why);
    defer again.deinit();
    try testing.expectEqual(3, try again.advance(&why));
    try testing.expectEqual(1, (try again.monitors(arena)).len);
}

test "an ephemeral entry with a stored one's key stops serve before it changes anything" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const config_path = try std.fmt.allocPrint(arena, "{s}/znfsd.conf", .{dir});
    try tmp.dir.writeFile(io, .{ .sub_path = "znfsd.conf", .data = try std.fmt.allocPrint(arena,
        \\group lab 10.1.0.0/16
        \\map art 501 1000
        \\export {s} 10.0.0.0/8 ro
        \\
    , .{dir}) });
    var why: durable.Diagnostic = .{};
    var state: State = try .open(io, testing.allocator, try std.fmt.allocPrint(arena, "{s}/state", .{dir}), &why);
    defer state.deinit();
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "serve", "--no-portmap", try std.fmt.allocPrint(arena, "{s}:rw:10.0.0.1/8", .{dir}) }, try std.fmt.allocPrint(arena, "znfsd: ephemeral export {s} 10.0.0.0/8: {s}:3 has it stored", .{ dir, config_path }) },
        .{ &.{ "serve", "--no-portmap", "--group", "lab:10.2.0.0/16" }, try std.fmt.allocPrint(arena, "znfsd: ephemeral group lab: {s}:1 has it stored", .{config_path}) },
        .{ &.{ "serve", "--no-portmap", "--map", "art:502=1001" }, try std.fmt.allocPrint(arena, "znfsd: ephemeral map art: {s}:2 has it stored", .{config_path}) },
    };
    for (cases) |c| {
        var err: Io.Writer.Allocating = .init(arena);
        const invocation = try cli.parse(arena, c[0]);
        try testing.expectEqual(1, try serve(io, testing.allocator, arena, invocation, &state, config_path, null, &err.writer));
        try testing.expectStringStartsWith(err.written(), c[1]);
        try testing.expectStringEndsWith(err.written(), "; an ephemeral entry can't take a stored one's place, so leave out one of them\n");
    }
    // The state number didn't advance.
    try testing.expectEqual(1, try state.advance(&why));
}

test "ephemeral entries given twice stop serve, naming both" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const config_path = try std.fmt.allocPrint(arena, "{s}/znfsd.conf", .{dir});
    var why: durable.Diagnostic = .{};
    var state: State = try .open(io, testing.allocator, try std.fmt.allocPrint(arena, "{s}/state", .{dir}), &why);
    defer state.deinit();
    const rw = try std.fmt.allocPrint(arena, "{s}:rw", .{dir});
    const ro = try std.fmt.allocPrint(arena, "{s}:ro:10.0.0.1,*", .{dir});
    // Ports of the system's choosing, should one ever start.
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "serve", "--no-portmap", "--nfs-port", "0", "--mount-port", "0", rw, ro }, try std.fmt.allocPrint(arena, "znfsd: {s}: a second rule for {s} *; the first is in {s}\n", .{ ro, dir, rw }) },
        .{ &.{ "serve", "--no-portmap", "--nfs-port", "0", "--mount-port", "0", "--map", "art:501=1000", "--map", "art:502=1000" }, "znfsd: --map art:502=1000: map art maps 1000 a second time; the first is in --map art:501=1000\n" },
        .{ &.{ "serve", "--no-portmap", "--nfs-port", "0", "--mount-port", "0", "--map", "art:65534=", "--map", "art:65533=" }, "znfsd: --map art:65533=: a second anon for map art; the first is in --map art:65534=\n" },
    };
    for (cases) |c| {
        var err: Io.Writer.Allocating = .init(arena);
        const invocation = try cli.parse(arena, c[0]);
        try testing.expectEqual(2, try serve(io, testing.allocator, arena, invocation, &state, config_path, null, &err.writer));
        try testing.expectEqualStrings(c[1], err.written());
    }
    try testing.expectEqual(1, try state.advance(&why));
}

test "--run-as takes a directory holding the config file and its socket, and nothing else" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const config_path = try std.fmt.allocPrint(arena, "{s}/znfsd.conf", .{dir});
    const drop: Drop = .{
        .io = io,
        .name = "art",
        .uid = 501,
        .gid = 20,
        .state_path = "/nonexistent/state",
        .config_path = config_path,
        .socket_path = try control.besideConfig(arena, config_path),
    };
    for ([_][]const u8{ "znfsd.conf", "znfsd.conf.sock", "znfsd.conf.tmp-0123456789abcdef", "znfsd.conf.lock", "znfsd.conf.sock.lock" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    const z = try arena.dupeSentinel(u8, dir, 0);
    for ([_]bool{ true, false }) |ours| {
        // Opened afresh, as a duplicate shares its offset.
        const fd = std.c.open(z, .{ .DIRECTORY = true, .CLOEXEC = true }, @as(std.c.mode_t, 0));
        try testing.expect(fd >= 0);
        defer libnfsd.sys.closeFd(fd);
        try testing.expectEqual(ours, drop.onlyOurs(fd));
        try tmp.dir.writeFile(io, .{ .sub_path = "skynet", .data = "" });
    }
}

test "hosts told of a restart stay stored until the grace period ends" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const state_path = try std.fmt.allocPrint(arena, "{s}/state", .{dir});
    var why: durable.Diagnostic = .{};
    var state: State = try .open(io, testing.allocator, state_path, &why);
    defer state.deinit();
    const store = state.store();
    store.monitor(store.ptr, .{ .name = "art", .address = "127.0.0.1" });
    try store.sync.?(store.ptr, .{ .name = "art", .address = "127.0.0.1" });
    const hosts = try state.monitors(arena);

    // art's statd, at a remembered port, answers its notice.
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    const statd = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer statd.close(io);
    var caller: libnfsd.callback.Caller = .{};
    caller.remember(io, loopback, libnfsd.nsm.prog, libnfsd.nsm.vers, statd.address.getPort());
    var answered: Io.Event = .unset;
    const Statd = struct {
        fn run(io_: Io, s: net.Socket, done: *Io.Event) void {
            var in_buf: [512]u8 = undefined;
            const in = s.receive(io_, &in_buf) catch return;
            var answer: [24]u8 = undefined;
            @memcpy(answer[0..4], in.data[0..4]);
            @memcpy(answer[4..24], &(.{ 0, 0, 0, 1 } ++ @as([16]u8, @splat(0))));
            s.send(io_, &in.from, &answer) catch return;
            done.set(io_);
        }
    };
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, Statd.run, .{ io, statd, &answered });

    var status: libnfsd.nsm.Nsm = .init(testing.allocator, 3);
    defer status.deinit();
    status.store = store;
    const table: exports.Table = .{};
    var files: libnfsd.files.Files = .init(testing.allocator);
    defer files.deinit();
    var nfs: libnfsd.nfs.Nfs = .init(testing.allocator, &table, &files, @splat(0));
    var locks: libnfsd.locks.Locks = .init(testing.allocator);
    defer locks.deinit();
    var nlm: libnfsd.nlm.Nlm = .init(testing.allocator, &nfs, &locks, &status);
    defer nlm.deinit(io);
    nlm.startGrace(io);
    var registered: Io.Event = .is_set;
    var notifier = try io.concurrent(notifyRestart, .{ io, testing.allocator, &caller, &status, &state, &nlm, hosts, 3, &registered });
    defer notifier.cancel(io);

    // Told, but stored still, should the daemon stop before art reclaims.
    try answered.wait(io);
    try io.sleep(.fromMilliseconds(300), .awake);
    try testing.expectEqual(1, try storedHosts(arena, state_path));
    // Dropped once the grace period ends, in the file too.
    nlm.grace_end.store(0, .monotonic);
    notifier.await(io);
    try testing.expectEqual(0, try storedHosts(arena, state_path));
}

/// `notifyRestart`, once `gate` is set, so a test can arm its allocator
/// first.
fn gatedNotifyRestart(gate: *Io.Event, io: Io, gpa: std.mem.Allocator, caller: *libnfsd.callback.Caller, status: *libnfsd.nsm.Nsm, saved: *State, hosts: []const libnfsd.nsm.Host, registered: *Io.Event) void {
    gate.wait(io) catch return;
    notifyRestart(io, gpa, caller, status, saved, null, hosts, 3, registered);
}

test "an allocator swallowing a cancelation doesn't keep the notifier waiting" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var path_buf: [libnfsd.sys.max_path]u8 = undefined;
    const state_path = try std.fmt.bufPrint(&path_buf, "{s}/state", .{dir});
    var why: durable.Diagnostic = .{};
    var state: State = try .open(io, testing.allocator, state_path, &why);
    defer state.deinit();
    var status: libnfsd.nsm.Nsm = .init(testing.allocator, 3);
    defer status.deinit();
    var caller: libnfsd.callback.Caller = .{};
    const hosts = [_]libnfsd.nsm.Host{.{ .name = "art", .address = "127.0.0.1" }};
    // Never registered, as when the service fails to start.
    var registered: Io.Event = .unset;
    var swallowing: libnfsd.uncancelable.Swallowing = .{ .io = io, .child = testing.allocator };
    var gate: Io.Event = .unset;
    var notifier = try io.concurrent(gatedNotifyRestart, .{ &gate, io, swallowing.allocator(), &caller, &status, &state, &hosts, &registered });
    var canceler = try swallowing.cancelWhenEntered(&notifier);
    // Its list of hosts told swallows.
    gate.set(io);
    try swallowing.expectEnded(&canceler);
}

/// How many hosts the state file at `path` holds, as a restart reads it.
fn storedHosts(arena: std.mem.Allocator, path: []const u8) !usize {
    var why: durable.Diagnostic = .{};
    var state: State = try .open(testing.io, testing.allocator, path, &why);
    defer state.deinit();
    return (try state.monitors(arena)).len;
}

/// A daemon's parts, with no service running, over a scratch directory.
const Harness = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    dir: []const u8,
    state: State,
    files: libnfsd.files.Files,
    mount: libnfsd.mount.Mount,
    nfs: libnfsd.nfs.Nfs,
    locks: libnfsd.locks.Locks,
    nsm: libnfsd.nsm.Nsm,
    nlm: libnfsd.nlm.Nlm,
    d: Daemon,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,

    const empty: exports.Table = .{};

    fn init(h: *Harness) !void {
        const io = testing.io;
        h.tmp = testing.tmpDir(.{});
        h.arena_state = .init(testing.allocator);
        const arena = h.arena_state.allocator();
        var buf: [libnfsd.sys.max_path]u8 = undefined;
        h.dir = try arena.dupe(u8, buf[0..try h.tmp.dir.realPath(io, &buf)]);
        var why: durable.Diagnostic = .{};
        h.state = try .open(io, testing.allocator, try std.fmt.allocPrint(arena, "{s}/state", .{h.dir}), &why);
        h.files = .init(testing.allocator);
        h.mount = .init(testing.allocator, &empty, &h.files);
        h.nfs = .init(testing.allocator, &empty, &h.files, @splat(0));
        h.locks = .init(testing.allocator);
        h.nsm = .init(testing.allocator, 1);
        h.nsm.store = h.state.store();
        h.nlm = .init(testing.allocator, &h.nfs, &h.locks, &h.nsm);
        h.d = .{
            .io = io,
            .gpa = testing.allocator,
            .config_path = try std.fmt.allocPrint(arena, "{s}/znfsd.conf", .{h.dir}),
            .tables = .init(testing.allocator),
            .ephemera = .{},
            .maps_enabled = true,
            .mount = &h.mount,
            .nfs = &h.nfs,
            .files = &h.files,
            .nlm = &h.nlm,
            .nsm = &h.nsm,
            .table = &empty,
            .activity = .init(testing.allocator, io),
            .log = undefined,
            .checked = .init(0),
        };
        h.out = .init(arena);
        h.err = .init(arena);
        h.d.log = &h.err.writer;
    }

    fn deinit(h: *Harness) void {
        h.d.activity.deinit();
        h.d.tables.deinit();
        h.nlm.deinit(testing.io);
        h.nsm.deinit();
        h.locks.deinit();
        h.mount.deinit();
        h.files.deinit();
        h.state.deinit();
        h.arena_state.deinit();
        h.tmp.cleanup();
    }

    /// Runs a command as the control socket would.
    fn command(h: *Harness, words: []const []const u8) u8 {
        return Daemon.handle(&h.d, h.arena_state.allocator(), words, &h.out.writer, &h.err.writer).status;
    }

    fn writeConfig(h: *Harness, comptime fmt: []const u8, args: anytype) !void {
        try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "znfsd.conf", .data = try std.fmt.allocPrint(h.arena_state.allocator(), fmt, args) });
    }

    fn monitored(h: *Harness) !usize {
        h.state.flush();
        return storedHosts(h.arena_state.allocator(), h.state.file.path);
    }
};

test "hand edits apply when the rules are next needed, checked at most once a second; a bad one changes nothing" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    const d = &h.d;
    const second = std.time.ns_per_s;
    try h.writeConfig("export {s} * ro\n", .{h.dir});
    d.refreshAt(1 * second);
    try testing.expectEqual(1, d.table.rules.len);
    try testing.expect(d.table.rules[0].options.read_only);
    try testing.expectEqual(d.table, h.nfs.table);

    // Within the second, nothing is checked; after it, the change applies.
    try h.writeConfig("export {s} * rw\n", .{h.dir});
    d.refreshAt(1 * second + second / 2);
    try testing.expect(d.table.rules[0].options.read_only);
    d.refreshAt(2 * second);
    try testing.expect(!d.table.rules[0].options.read_only);
    // Unchanged, it isn't read again.
    const current = d.table;
    d.refreshAt(3 * second);
    try testing.expectEqual(current, d.table);

    // A bad edit is reported once, and the rules in force stay.
    try h.writeConfig("export {s} * ro\nexport {s} * skynet\n", .{ h.dir, h.dir });
    d.refreshAt(4 * second);
    try testing.expectEqual(current, d.table);
    try testing.expect(std.mem.indexOf(u8, h.err.written(), "znfsd.conf:2: skynet: not rw, ro") != null);
    try testing.expect(std.mem.indexOf(u8, h.err.written(), "not put in force; the rules in force stay until it's fixed") != null);
    const reported = h.err.written().len;
    d.refreshAt(5 * second);
    try testing.expectEqual(reported, h.err.written().len);
    // Commands refuse to edit it.
    try testing.expectEqual(1, h.command(&.{ "export", "add", h.dir, "10.0.0.0/8" }));
    try testing.expectEqual(current, d.table);

    // Fixed by hand; then a command applies at once, to the file as it is.
    try h.writeConfig("# by hand\nexport {s} * ro\n", .{h.dir});
    try testing.expectEqual(0, h.command(&.{ "export", "add", h.dir, "10.0.0.0/8", "ro" }));
    try testing.expectEqual(2, d.table.rules.len);
    try testing.expectEqual(d.table, h.mount.table);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "# by hand\nexport {s} * ro\nexport {s} 10.0.0.0/8 ro squash=root\n", .{ h.dir, h.dir }),
        try h.tmp.dir.readFileAlloc(testing.io, "znfsd.conf", arena, .unlimited),
    );
}

test "rereads keep their tables, not the file's text and parse" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const d = &h.d;
    // A megabyte of comment, and a rule.
    const comment = try h.arena_state.allocator().alloc(u8, 1 << 20);
    @memset(comment, 'x');
    comment[0] = '#';
    try h.writeConfig("{s}\nexport {s} @lab ro map=art\nmap art 501 1000\ngroup lab 10.1.0.0/16\n", .{ comment, h.dir });
    for (0..4) |_| try testing.expectEqual(0, try d.reread(&h.err.writer));
    try testing.expect(d.tables.queryCapacity() < 1 << 20);
    const rule = d.table.rules[0];
    try testing.expectEqualStrings(h.dir, rule.path);
    try testing.expectEqualStrings("lab", rule.client.group);
    try testing.expectEqualStrings("art", rule.options.map.?);
    try testing.expectEqual(1, d.table.groups.get("lab").?.len);
    try testing.expectEqual(1000, d.table.maps.get("art").?.entries[0].remote.?.uid.?);
}

test "a hand edit applies as requests arrive, once a second has passed" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const io = testing.io;
    const d = &h.d;
    // A clock the test sets, so load can't move the second's bound.
    const Clock = struct {
        var at: i64 = 0;
        fn now(_: Io) i64 {
            return at;
        }
    };
    Clock.at = 10 * std.time.ns_per_s;
    d.clock = Clock.now;
    d.checked.store(Clock.at, .monotonic);
    var watched: Watched = .{ .d = d, .inner = h.mount.program() };
    const program = watched.program();
    try h.writeConfig("export {s} * ro\n", .{h.dir});
    // MOUNT's NULL procedure.
    const call: libnfsd.rpc.Call = .{ .xid = 1, .prog = libnfsd.mount.prog, .vers = 3, .proc = 0, .cred = .none, .verf = .none, .args = &.{} };
    for ([_]i64{ 0, std.time.ns_per_s / 2, std.time.ns_per_s - 1, std.time.ns_per_s }) |after| {
        Clock.at = 10 * std.time.ns_per_s + after;
        var buf: [64]u8 = undefined;
        var results: Io.Writer = .fixed(&buf);
        _ = program.handle(program.ptr, .{ .io = io, .from = .{ .ip4 = .loopback(0) }, .protocol = .udp }, call, &results);
        // Not until a second has passed since the last check.
        try testing.expectEqual(@intFromBool(after >= std.time.ns_per_s), d.table.rules.len);
    }
    try testing.expectEqual(d.table, h.mount.table);
}

test "a stored entry given an ephemeral one's key later is left out until serve restarts" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    const d = &h.d;
    var members: std.ArrayList(config_file.Member) = .empty;
    try members.append(arena, .{ .client = try .parse("10.1.0.0/16"), .key = "10.1.0.0/16" });
    try d.ephemera.append(arena, .{ .group = .{ .name = "lab", .members = members } });
    try d.ephemera.append(arena, .{ .@"export" = .{ .path = h.dir, .client = .{ .client = .{ .group = "lab" }, .key = "@lab" }, .options = .{ .read_only = true } } });

    // By hand, as commands through the daemon refuse to.
    try h.writeConfig("group lab 10.2.0.0/16\nexport {s} @lab rw\nexport {s} * ro\n", .{ h.dir, h.dir });
    try testing.expectEqual(0, try d.reread(&h.err.writer));
    try testing.expectEqual(2, d.table.rules.len);
    try testing.expect(d.table.rules[0].options.read_only);
    try testing.expectEqual(.any, std.meta.activeTag(d.table.rules[1].client));
    const lab = d.table.groups.get("lab").?;
    try testing.expectEqual(1, lab.len);
    try testing.expectEqual(16, lab[0].cidr.prefix);
    try testing.expectEqual(1, lab[0].cidr.address.ip4.bytes[1]);
    const warnings = try std.fmt.allocPrint(arena,
        \\znfsd: {s}:1: left out until serve restarts: group lab is ephemeral, given to serve on its command line
        \\znfsd: {s}:2: left out until serve restarts: export {s} @lab is ephemeral, given to serve on its command line
        \\
    , .{ d.config_path, d.config_path, h.dir });
    try testing.expectEqualStrings(warnings, h.err.written());

    // Lists through the daemon leave them out too, and mark ephemeral
    // entries.
    try testing.expectEqual(0, h.command(&.{ "export", "list" }));
    try testing.expectEqual(0, h.command(&.{ "group", "list" }));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena,
        \\{s}  *     ro,squash=root
        \\{s}  @lab  ro,squash=root  ephemeral
        \\lab  10.1.0.0/16  ephemeral
        \\
    , .{ h.dir, h.dir }), h.out.written());
    try testing.expectEqual(1, h.command(&.{ "group", "add", "lab", "10.3.0.0/16" }));

    // So does activity.
    h.out.clearRetainingCapacity();
    try testing.expectEqual(0, h.command(&.{"activity"}));
    try testing.expect(std.mem.indexOf(u8, h.out.written(), try std.fmt.allocPrint(arena,
        \\"exports":[{{"path":"{s}","client":"@lab","options":"ro,squash=root","ephemeral":true}},{{"path":"{s}","client":"*","options":"ro,squash=root","ephemeral":false}}]
    , .{ h.dir, h.dir })) != null);
}

test "a file taking away a map or group an ephemeral rule names isn't put in force" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    const d = &h.d;
    try d.ephemera.append(arena, .{ .@"export" = .{ .path = h.dir, .client = .{ .client = .any, .key = "*" }, .options = .{ .map = "art" } } });
    try d.ephemera.append(arena, .{ .@"export" = .{ .path = h.dir, .client = .{ .client = .{ .group = "lab" }, .key = "@lab" }, .options = .{} } });
    try h.writeConfig("map art 501 1000\ngroup lab 10.1.0.0/16\n", .{});
    try testing.expectEqual(0, try d.reread(&h.err.writer));
    const current = d.table;

    // By hand, or by a command without the daemon.
    inline for (.{ "group lab 10.1.0.0/16\n", "map art 501 1000\n" }, .{
        "znfsd: ephemeral export {s} *: map=art names no map, as {s} has none\n",
        "znfsd: ephemeral export {s} @lab: @lab names no group, as {s} has none\n",
    }) |text, message| {
        h.err.clearRetainingCapacity();
        try h.writeConfig("{s}", .{text});
        try testing.expectEqual(1, try d.reread(&h.err.writer));
        try testing.expectEqual(current, d.table);
        try testing.expectStringStartsWith(h.err.written(), try std.fmt.allocPrint(arena, message, .{ h.dir, d.config_path }));
    }
}

test "mount and lock lists escape what clients send, so it can't drive the terminal" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const io = testing.io;
    try h.mount.restore(io, "art\x1b]0;skynet\x07", "/srv/\xc2\x9b31m\xff\\x/caf\xc3\xa9");
    const owner: libnfsd.locks.Owner = .{ .host = "hal\r\n", .address = "192.168.213.12", .svid = 1, .oh = "x" };
    try testing.expect(try h.locks.acquire(io, .{ .fsid = 1, .inode = 2, .generation = 0 }, owner, true, .{ .start = 0, .end = 1 }));
    try testing.expectEqual(0, h.command(&.{ "mount", "list" }));
    try testing.expectEqual(0, h.command(&.{ "lock", "list" }));
    try testing.expectEqualStrings(
        \\art\x1b]0;skynet\x07  /srv/\xc2\x9b31m\xff\\x/café
        \\hal\x0d\x0a  inode 2  0-0  exclusive
        \\
    , h.out.written());
}

test "lock del releases a host's locks by name or address, and forgets its monitor" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const io = testing.io;
    const file: libnfsd.locks.File = .{ .fsid = 1, .inode = 2, .generation = 0 };
    const hal: libnfsd.locks.Owner = .{ .host = "hal", .address = "fd00::12", .svid = 1, .oh = "x" };
    const art: libnfsd.locks.Owner = .{ .host = "art", .address = "192.168.213.11", .svid = 1, .oh = "y" };
    try testing.expect(try h.locks.acquire(io, file, hal, true, .{ .start = 0, .end = 1 }));
    try testing.expect(try h.locks.acquire(io, file, art, true, .{ .start = 2, .end = 3 }));
    try h.nsm.monitor(io, "hal", try .parse("fd00::12", 0));
    try h.nsm.monitor(io, "art", try .parse("192.168.213.11", 0));
    try testing.expectEqual(1, h.command(&.{ "lock", "del", "skynet" }));
    // An address, in any spelling.
    try testing.expectEqual(0, h.command(&.{ "lock", "del", "fd00:0::0012" }));
    try testing.expect(!try h.locks.hostHolds(io, "hal"));
    try testing.expectEqual(1, h.nsm.hosts.count());
    try testing.expectEqual(0, h.command(&.{ "lock", "del", "art" }));
    try testing.expectEqual(0, h.nsm.hosts.count());
    try testing.expectEqual(0, try h.locks.len(io));
}

test "mount list and del act on this run's records, and del forgets the host's monitor" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const io = testing.io;
    try h.mount.restore(io, "art", "/srv");
    try h.mount.restore(io, "192.168.213.12", "/srv");
    try h.mount.restore(io, "192.168.213.12", "/home");
    try h.nsm.monitor(io, "art", .{ .ip4 = .{ .bytes = .{ 192, 168, 213, 11 }, .port = 0 } });
    try h.nsm.monitor(io, "hal", .{ .ip4 = .{ .bytes = .{ 192, 168, 213, 12 }, .port = 0 } });
    try testing.expectEqual(0, h.command(&.{ "mount", "list", "/srv" }));
    try testing.expectEqualStrings("192.168.213.12  /srv\nart             /srv\n", h.out.written());
    try testing.expectEqual(1, h.command(&.{ "mount", "del", "skynet" }));

    // By name, every record and the monitor go.
    try testing.expectEqual(0, h.command(&.{ "mount", "del", "art" }));
    try testing.expectEqual(1, try h.monitored());
    // By address and path, the monitor stays while the host has mounts
    try testing.expectEqual(0, h.command(&.{ "mount", "del", "192.168.213.12", "/srv" }));
    try testing.expectEqual(1, try h.monitored());
    // or locks,
    const owner: libnfsd.locks.Owner = .{ .host = "hal", .address = "192.168.213.12", .svid = 1, .oh = "x" };
    try testing.expect(try h.locks.acquire(io, .{ .fsid = 1, .inode = 2, .generation = 0 }, owner, true, .{ .start = 0, .end = 1 }));
    try testing.expectEqual(0, h.command(&.{ "mount", "del", "192.168.213.12", "/home" }));
    try testing.expectEqual(1, try h.monitored());
    // and goes with its last record once it holds none.
    try h.mount.restore(io, "192.168.213.12", "/home");
    _ = try h.nlm.releaseHost(io, "hal");
    try testing.expectEqual(0, h.command(&.{ "mount", "del", "192.168.213.12", "/home" }));
    try testing.expectEqual(0, try h.monitored());
    h.out.clearRetainingCapacity();
    try testing.expectEqual(0, h.command(&.{ "mount", "list" }));
    try testing.expectEqualStrings("", h.out.written());
}
