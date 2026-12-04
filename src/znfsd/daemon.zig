//! `serve`: the daemon. It builds the export table from the config file
//! and its ephemeral exports, runs libnfsd's service, and answers commands
//! on the control socket, applying changes at once; `reload` and SIGHUP
//! reread the config file.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const libnfsd = @import("libnfsd");
const exports = libnfsd.exports;
const cli = @import("cli.zig");
const ephemeral = @import("ephemeral.zig");
const dbm = @import("db.zig");
const config_file = @import("config.zig");
const durable = @import("durable.zig");
const commands = @import("commands.zig");
const control = @import("control.zig");
const activity_ = @import("activity.zig");
const web = @import("web.zig");

pub fn serve(
    io: Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    invocation: cli.Invocation,
    db: *dbm.Db,
    config_path: []const u8,
    socket_path: []const u8,
    stderr: *Io.Writer,
) !u8 {
    const options = try cli.parseServe(arena, invocation.command.args);

    var binds: std.ArrayList(net.IpAddress) = .empty;
    for (invocation.globals.binds) |text| {
        try binds.append(arena, net.IpAddress.parse(text, 0) catch {
            try stderr.print("znfsd: --bind {s}: not an IP address\n", .{text});
            return 2;
        });
    }
    if (binds.items.len == 0) {
        try binds.appendSlice(arena, &.{ .{ .ip4 = .unspecified(0) }, .{ .ip6 = .unspecified(0) } });
    }
    var ports: libnfsd.service.Ports = .{};
    if (options.nfs_port) |p| ports.nfs = p;
    if (options.mount_port) |p| ports.mount = p;
    if (options.stat_port) |p| ports.stat = p;
    if (options.lock_port) |p| ports.lock = p;
    var config: libnfsd.service.Config = .{
        .binds = binds.items,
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
        drop = Drop.init(io, arena, user, db.path, config_path, socket_path) catch {
            try stderr.print("znfsd: --run-as {s}: no such user\n", .{user});
            return 2;
        };
    }

    // Ephemeral groups, maps, and exports, checked once.
    var maps: std.StringArrayHashMapUnmanaged(std.ArrayList(exports.MapEntry)) = .empty;
    for (options.maps) |text| {
        const m = ephemeral.parseMap(arena, text) catch |err| {
            try stderr.print("znfsd: --map {s}: {t}\n", .{ text, err });
            return 2;
        };
        const gop = try maps.getOrPut(arena, m.name);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.appendSlice(arena, m.entries);
    }
    var groups: std.ArrayList(ephemeral.Group) = .empty;
    for (options.groups) |text| {
        try ephemeral.mergeGroup(arena, &groups, ephemeral.parseGroup(arena, text) catch |err| {
            try stderr.print("znfsd: --group {s}: {t}\n", .{ text, err });
            return 2;
        });
    }
    var rules: std.ArrayList(exports.Rule) = .empty;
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
        for (parsed.clients) |client| {
            try rules.append(arena, .{ .path = path, .client = client, .options = parsed.options });
        }
    }

    var d: Daemon = .{
        .io = io,
        .gpa = gpa,
        .db = db,
        .config_path = config_path,
        .tables = .init(gpa),
        .ephemeral_rules = rules.items,
        .ephemeral_groups = groups.items,
        .ephemeral_maps = &maps,
        .maps_enabled = drop == null,
        .mount = undefined,
        .nfs = undefined,
        .files = undefined,
        .nlm = undefined,
        .nsm = undefined,
        .table = undefined,
        .activity = .init(gpa, io),
    };
    defer d.activity.deinit();
    defer d.tables.deinit();
    const table = d.build(stderr) catch return 1;
    d.table = table;
    for (rules.items) |r| if (r.client == .group and !table.groups.contains(r.client.group)) {
        try stderr.print("znfsd: {s}: no group {s}\n", .{ r.path, r.client.group });
        return 2;
    };
    for (table.rules) |r| if (r.options.map) |m| {
        if (drop != null) {
            try stderr.print("znfsd: {s}: map={s} is ignored: --run-as disables maps\n", .{ r.path, m });
        } else if (!table.maps.contains(m)) {
            try stderr.print("znfsd: {s}: no map {s}\n", .{ r.path, m });
            return 2;
        }
    };

    // Before anything stored changes, so a second `serve` leaves the
    // running daemon's state alone.
    var socket = control.listen(io, socket_path) catch |err| {
        switch (err) {
            error.InUse => try stderr.print("znfsd: another znfsd is running, with control socket {s}\n", .{socket_path}),
            error.NotSocket => try stderr.print("znfsd: {s} isn't a socket; remove it or use --socket PATH\n", .{socket_path}),
            error.PathTooLong => try stderr.print("znfsd: control socket {s}: longer than {d} bytes; use a shorter --socket PATH\n", .{ socket_path, control.max_path }),
            else => try stderr.print("znfsd: control socket {s}: {t}\n", .{ socket_path, err }),
        }
        return 1;
    };
    defer socket.close(io);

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
    const state = try db.advanceNsmState();
    const previous = try db.monitors(arena);
    var locks: libnfsd.locks.Locks = .init(gpa);
    defer locks.deinit();
    var status: libnfsd.nsm.Nsm = .init(gpa, state);
    defer status.deinit();
    status.store = db.nsmStore();
    var nlm: libnfsd.nlm.Nlm = .init(gpa, &nfs, &locks, &status);
    defer nlm.deinit(io);
    status.rebooted = nlm.rebooted();
    const locking = !options.no_portmap;
    if (!locking) for (previous) |h| try db.deleteMonitor(h);
    var started: Started = .{ .io = io, .recovering = if (locking and previous.len > 0) &nlm else null };

    d.mount = &mount;
    d.nfs = &nfs;
    d.files = &files;
    d.nlm = &nlm;
    d.nsm = &status;
    var registrations: std.ArrayList(libnfsd.service.Registration) = .empty;
    try registrations.appendSlice(arena, &.{
        .{ .program = mount.program(), .service = .mount },
        .{ .program = nfs.program(), .service = .nfs },
    });
    if (locking) try registrations.appendSlice(arena, &.{
        .{ .program = nlm.program(), .service = .lock },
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

    // The activity monitor: wanted, not needed, so a taken port only warns.
    const web_address = web.parseAddress(options.web orelse "127.0.0.1:8049") catch {
        try stderr.print("znfsd: --web {s}: not [ADDR:]PORT\n", .{options.web.?});
        return 2;
    };
    var web_server: ?net.Server = web_address.listen(io, .{ .reuse_address = true }) catch |err| blk: {
        try stderr.print("znfsd: activity monitor: {f}: {t}\n", .{ web_address, err });
        try stderr.flush();
        break :blk null;
    };
    defer if (web_server) |*w| w.deinit(io);
    if (web_server != null and !web.isLoopback(web_address)) {
        try stderr.print("znfsd: activity monitor at {f} has no login: anyone who reaches it can read clients, exports, mounts, and locks\n", .{web_address});
        try stderr.flush();
    }
    var diag: libnfsd.service.Diagnostic = .{};
    var result: Outcome = .running;
    var service = try io.concurrent(runService, .{ io, gpa, config, registrations.items, &diag, &result });
    var controller = try io.concurrent(control.serve, .{ io, gpa, &socket.server, d.handler(), control.default_deadline });
    var caller: libnfsd.callback.Caller = .{};
    var notifier = try io.concurrent(notifyRestart, .{ io, gpa, &caller, &status, started.recovering, if (locking) previous else &.{}, state, &started.registered });
    var monitor: ?Io.Future(Io.Cancelable!void) = if (web_server) |*w|
        try io.concurrent(web.serve, .{ io, gpa, w, d.provider() })
    else
        null;
    // SIGHUP rereads the config file; the others stop.
    var signal: c_int = 0;
    while (true) {
        _ = std.c.sigwait(&signals, &signal);
        if (signal != @backingInt(posix.SIG.HUP)) break;
        _ = d.reload(stderr) catch {};
        stderr.flush() catch {};
    }
    if (monitor) |*m| m.cancel(io) catch {};
    notifier.cancel(io);
    _ = controller.cancel(io) catch {};
    _ = service.cancel(io);

    switch (result) {
        .running, .canceled => return 0,
        .failed => |err| {
            if (diag.len > 0) {
                try stderr.print("znfsd: {s}\n", .{diag.message()});
            } else {
                try stderr.print("znfsd: {t}\n", .{err});
            }
            return 1;
        },
    }
}

const Daemon = struct {
    io: Io,
    gpa: std.mem.Allocator,
    db: *dbm.Db,
    config_path: []const u8,
    /// Held by commands and reloads, so they apply one at a time.
    mutex: Io.Mutex = .init,
    /// Every table built, kept until exit: requests may still be reading
    /// a replaced one.
    tables: std.heap.ArenaAllocator,
    ephemeral_rules: []const exports.Rule,
    ephemeral_groups: []const ephemeral.Group,
    ephemeral_maps: *const std.StringArrayHashMapUnmanaged(std.ArrayList(exports.MapEntry)),
    /// False under --run-as, which can't act as other users.
    maps_enabled: bool,
    mount: *libnfsd.mount.Mount,
    nfs: *libnfsd.nfs.Nfs,
    files: *libnfsd.files.Files,
    nlm: *libnfsd.nlm.Nlm,
    nsm: *libnfsd.nsm.Nsm,
    /// The table in force, for the activity monitor.
    table: *const exports.Table,
    activity: activity_.Activity,

    /// Builds the table: the config file's rules, groups, and maps, with
    /// ephemeral ones laid over them by path and client, and by name.
    /// Reports a bad config file to `err`.
    fn build(d: *Daemon, err: *Io.Writer) !*const exports.Table {
        const arena = d.tables.allocator();
        const cfg = try config_file.read(d.io, arena, d.config_path, err) orelse return error.BadConfig;
        const stored = try cfg.load(arena);
        const table = try arena.create(exports.Table);
        table.* = .{};
        var it = stored.groups.iterator();
        while (it.next()) |g| try table.groups.put(arena, g.key_ptr.*, g.value_ptr.items);
        for (d.ephemeral_groups) |g| try table.groups.put(arena, g.name, g.clients);
        if (d.maps_enabled) {
            var maps = stored.maps.iterator();
            while (maps.next()) |m| try table.maps.put(arena, m.key_ptr.*, .{ .entries = m.value_ptr.items });
            var ephemeral_maps = d.ephemeral_maps.iterator();
            while (ephemeral_maps.next()) |m| try table.maps.put(arena, m.key_ptr.*, .{ .entries = m.value_ptr.items });
        }

        var rules: std.ArrayList(exports.Rule) = .empty;
        try rules.appendSlice(arena, d.ephemeral_rules);
        for (stored.rules.items) |r| {
            const shadowed = for (d.ephemeral_rules) |e| {
                if (std.mem.eql(u8, e.path, r.path) and sameClient(e.client, r.client)) break true;
            } else false;
            if (!shadowed) try rules.append(arena, r);
        }
        table.rules = rules.items;
        return table;
    }

    fn provider(d: *Daemon) web.Provider {
        return .{ .ptr = d, .write = writeSnapshot };
    }

    /// The activity monitor's snapshot: activity, exports, mounts, and locks.
    fn writeSnapshot(ptr: *anyopaque, arena: std.mem.Allocator, w: *Io.Writer) anyerror!void {
        const d: *Daemon = @ptrCast(@alignCast(ptr));
        const Row3 = struct { path: []const u8, client: []const u8, options: []const u8 };
        const LockRow = struct { host: []const u8, path: []const u8, range: []const u8, kind: []const u8 };
        const table = @atomicLoad(*const exports.Table, &d.table, .acquire);
        var export_rows: std.ArrayList(Row3) = .empty;
        for (table.rules) |r| {
            var cw: Io.Writer.Allocating = .init(arena);
            try r.client.format(&cw.writer);
            var ow: Io.Writer.Allocating = .init(arena);
            try dbm.formatOptions(r.options, &ow.writer);
            try export_rows.append(arena, .{ .path = r.path, .client = cw.written(), .options = ow.written() });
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

    /// Rereads the config file and puts it into force; a bad one is
    /// reported to `err` and changes nothing.
    fn reload(d: *Daemon, err: *Io.Writer) !u8 {
        try d.mutex.lock(d.io);
        defer d.mutex.unlock(d.io);
        return d.reloadLocked(err);
    }

    fn reloadLocked(d: *Daemon, err: *Io.Writer) !u8 {
        const table = d.build(err) catch |e| switch (e) {
            error.BadConfig => {
                try err.print("znfsd: {s}: not reloaded; the rules in force stay\n", .{d.config_path});
                return 1;
            },
            else => return e,
        };
        d.apply(table);
        return 0;
    }

    fn handle(ptr: *anyopaque, arena: std.mem.Allocator, words: []const []const u8, out: *Io.Writer, err: *Io.Writer) u8 {
        const d: *Daemon = @ptrCast(@alignCast(ptr));
        d.mutex.lock(d.io) catch return 1;
        defer d.mutex.unlock(d.io);
        return d.command(arena, words, out, err) catch |e| {
            if (e == error.Sqlite) {
                err.print("znfsd: database: {s}\n", .{d.db.errorMessage()}) catch {};
            } else err.print("znfsd: {t}\n", .{e}) catch {};
            return 1;
        };
    }

    fn command(d: *Daemon, arena: std.mem.Allocator, words: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
        const invocation = cli.parse(arena, words) catch |e| {
            try err.print("znfsd: {t}\n", .{e});
            return 2;
        };
        const c = invocation.command;
        switch (c.noun) {
            .stop => {
                _ = std.c.kill(std.c.getpid(), .TERM);
                return 0;
            },
            .reload => {
                if (c.args.len > 0) return usage(err, "reload");
                return d.reloadLocked(err);
            },
            .activity => {
                if (c.args.len > 0) return usage(err, "activity");
                try writeSnapshot(d, arena, out);
                try out.writeByte('\n');
                return 0;
            },
            .lock => return d.lockCommand(arena, c.verb.?, c.args, out, err),
            .mount => return d.mountCommand(arena, c.verb.?, c.args, out, err),
            .@"export", .group, .map => {
                const ctx: commands.Context = .{
                    .io = d.io,
                    .config = d.config_path,
                    .arena = arena,
                    .out = out,
                    .err = err,
                    .ephemera = .{ .maps = d.ephemeral_maps.keys(), .rules = d.ephemeral_rules },
                };
                const status = try commands.run(ctx, c.noun, c.verb.?, c.args);
                if (status != 0 or c.verb.? == .list) return status;
                // The file as written, hand edits since the last reload
                // included.
                return d.reloadLocked(err);
            },
            .serve, .help => {
                try err.print("znfsd: {t}: not a command for the daemon\n", .{c.noun});
                return 2;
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
                const released = if (args.len == 2) released: {
                    const file = try fileOf(d.io, d.files, args[1]) orelse {
                        try err.print("znfsd: {s}: no such file\n", .{args[1]});
                        return 1;
                    };
                    break :released try d.nlm.releaseHostFile(d.io, args[0], file);
                } else try d.nlm.releaseHost(d.io, args[0]);
                if (released == 0) {
                    try err.writeAll("znfsd: no such locks\n");
                    return 1;
                }
                if (args.len == 1) try d.nsm.forget(d.io, args[0]);
                return 0;
            },
            .add, .set => unreachable,
        }
    }
};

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
    db_path: []const u8,
    config_path: []const u8,
    socket_path: []const u8,
    nfs: ?*libnfsd.nfs.Nfs = null,

    fn init(io: Io, arena: std.mem.Allocator, user: []const u8, db_path: []const u8, config_path: []const u8, socket_path: []const u8) !Drop {
        const name = try arena.dupeSentinel(u8, user, 0);
        const pw = std.c.getpwnam(name) orelse return error.NoSuchUser;
        return .{ .io = io, .name = name, .uid = pw.uid, .gid = pw.gid, .db_path = db_path, .config_path = config_path, .socket_path = socket_path };
    }

    fn apply(d: *Drop, diag: *libnfsd.service.Diagnostic) bool {
        // The database's directory and files, the config file and its
        // directory, which commands edit, and the control socket.
        if (!d.giveDatabase(diag)) return false;
        if (!d.giveFile(d.config_path, "--config", diag)) return false;
        var buf: [libnfsd.sys.max_path + 1]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&buf, "{s}", .{d.socket_path}, 0)) |z| {
            _ = std.c.fchownat(std.c.AT.FDCWD, z, d.uid, d.gid, std.c.AT.SYMLINK_NOFOLLOW);
        } else |_| {}
        if (initgroups(d.name, @bitCast(d.gid)) != 0 or std.c.setgid(d.gid) != 0 or std.c.setuid(d.uid) != 0) {
            diag.set("--run-as {s}: can't drop root", .{d.name});
            return false;
        }
        if (std.c.setuid(0) == 0) {
            diag.set("--run-as {s}: root wasn't dropped", .{d.name});
            return false;
        }
        // Files are now reached as the user, who can't give them to others.
        if (d.nfs) |n| n.root = false;
        return true;
    }

    /// Gives the user the database's files, and its directory unless it
    /// holds anything else, refusing links, so no other file is given
    /// away, whatever the directory holds.
    fn giveDatabase(d: *const Drop, diag: *libnfsd.service.Diagnostic) bool {
        const sys = libnfsd.sys;
        const dir_path = std.fs.path.dirname(d.db_path) orelse ".";
        var buf: [sys.max_path + 1]u8 = undefined;
        const dir_z = std.fmt.bufPrintSentinel(&buf, "{s}", .{dir_path}, 0) catch return d.refuse(diag, dir_path, "too long");
        var dir: sys.Fd = undefined;
        if (sys.openSafe(dir_z, .{ .DIRECTORY = true }, 0, &dir) != .SUCCESS) return d.refuse(diag, dir_path, "can't be opened without following links");
        defer sys.closeFd(dir);
        var attr: sys.Attr = undefined;
        if (sys.fstat(dir, &attr) != .SUCCESS) return d.refuse(diag, dir_path, "can't be read");
        if (attr.uid != d.uid) {
            if (!d.onlyOurs(dir)) return d.refuse(diag, dir_path, "holds more than znfsd's files; give --db a directory of its own");
            if (sys.chownFd(dir, d.uid, d.gid) != .SUCCESS) return d.refuse(diag, dir_path, "can't be given to the user");
        }
        for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
            const path = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ d.db_path, suffix }, 0) catch return d.refuse(diag, d.db_path, "too long");
            var fd: sys.Fd = undefined;
            switch (sys.openSafe(path, .{ .NONBLOCK = true }, 0, &fd)) {
                .SUCCESS => {},
                .NOENT => continue,
                else => return d.refuse(diag, path, "can't be opened without following links"),
            }
            defer sys.closeFd(fd);
            if (sys.fstat(fd, &attr) != .SUCCESS or attr.mode & std.c.S.IFMT != std.c.S.IFREG or attr.nlink != 1)
                return d.refuse(diag, path, "isn't a file of its own");
            if (sys.chownFd(fd, d.uid, d.gid) != .SUCCESS) return d.refuse(diag, path, "can't be given to the user");
        }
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

    /// Whether the directory at `dir` holds only znfsd's files: the
    /// database's and the config file, with its temporary files.
    fn onlyOurs(d: *const Drop, dir: libnfsd.sys.Fd) bool {
        const sys = libnfsd.sys;
        const copy = std.c.dup(dir);
        if (copy < 0) return false;
        var reader: sys.DirReader = undefined;
        if (sys.DirReader.fromFd(copy, &reader) != .SUCCESS) return false;
        defer reader.close();
        const db_base = std.fs.path.basename(d.db_path);
        const config_base = std.fs.path.basename(d.config_path);
        while (reader.next()) |entry| {
            const name = entry.name;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (std.mem.startsWith(u8, name, config_base)) {
                const rest = name[config_base.len..];
                if (rest.len == 0 or std.mem.startsWith(u8, rest, ".tmp-")) continue;
            }
            if (!std.mem.startsWith(u8, name, db_base)) return false;
            const suffix = name[db_base.len..];
            for ([_][]const u8{ "", "-wal", "-shm", "-journal" }) |x| {
                if (std.mem.eql(u8, suffix, x)) break;
            } else return false;
        }
        return true;
    }

    fn refuse(d: *const Drop, diag: *libnfsd.service.Diagnostic, path: []const u8, why: []const u8) bool {
        diag.set("--run-as {s}: {s} {s}", .{ d.name, path, why });
        return false;
    }
};

extern "c" fn initgroups(user: [*:0]const u8, group: c_int) c_int;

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
    return .{ .fsid = h.fsid, .inode = h.inode };
}

/// After a restart, tells the hosts that held locks, once our services are
/// `registered`, retrying those that don't answer; the grace period runs
/// on from the end of the first round.
/// Hosts stay in the database until the grace period ends, told or not,
/// so if the daemon stops before they reclaim, the next start tells them
/// again and opens another; one that locked again meanwhile stays.
fn notifyRestart(io: Io, gpa: std.mem.Allocator, caller: *libnfsd.callback.Caller, status: *libnfsd.nsm.Nsm, recovering: ?*libnfsd.nlm.Nlm, hosts: []const libnfsd.nsm.Host, state: u32, registered: *Io.Event) void {
    const told = gpa.alloc(bool, hosts.len) catch return;
    defer gpa.free(told);
    @memset(told, false);
    registered.wait(io) catch return;
    var answered: usize = 0;
    for (0..5) |attempt| {
        if (attempt > 0) io.sleep(.fromSeconds(2), .awake) catch return;
        answered += libnfsd.nsm.notify(io, caller, hosts, state, told);
        if (attempt == 0) if (recovering) |n| n.noticesSent(io);
        if (answered == hosts.len) break;
    }
    if (recovering) |n| n.awaitGraceEnd(io) catch return;
    for (hosts) |h| status.dropRecorded(io, h) catch {};
}

fn sameClient(a: exports.Client, b: exports.Client) bool {
    var abuf: [300]u8 = undefined;
    var bbuf: [300]u8 = undefined;
    var aw: Io.Writer = .fixed(&abuf);
    var bw: Io.Writer = .fixed(&bbuf);
    a.format(&aw) catch return false;
    b.format(&bw) catch return false;
    return std.mem.eql(u8, aw.buffered(), bw.buffered());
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
    const db_path = try std.fmt.allocPrintSentinel(arena, "{s}/znfsd.db", .{dir}, 0);
    const socket_path = try std.fmt.allocPrint(arena, "{s}/znfsd.sock", .{dir});

    var db: dbm.Db = try .open(db_path);
    defer db.close();
    try testing.expectEqual(1, try db.advanceNsmState());
    const store = db.nsmStore();
    store.monitor(store.ptr, .{ .name = "art", .address = "192.168.213.11" });

    // The running daemon's control socket.
    var running = try control.listen(io, socket_path);
    defer running.close(io);

    var err_buf: [256]u8 = undefined;
    var err: Io.Writer = .fixed(&err_buf);
    const invocation = try cli.parse(arena, &.{ "serve", "--no-portmap" });
    try testing.expectEqual(1, try serve(io, testing.allocator, arena, invocation, &db, try std.fmt.allocPrint(arena, "{s}/znfsd.conf", .{dir}), socket_path, &err));
    try testing.expectStringStartsWith(err.buffered(), "znfsd: another znfsd is running");
    try testing.expectEqual(3, try db.advanceNsmState());
    try testing.expectEqual(1, (try db.monitors(arena)).len);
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
    var db: dbm.Db = try .open(try std.fmt.allocPrintSentinel(arena, "{s}/znfsd.db", .{dir}, 0));
    defer db.close();
    const store = db.nsmStore();
    store.monitor(store.ptr, .{ .name = "art", .address = "127.0.0.1" });
    const hosts = try db.monitors(arena);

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
    var notifier = try io.concurrent(notifyRestart, .{ io, testing.allocator, &caller, &status, &nlm, hosts, 3, &registered });
    defer notifier.cancel(io);

    // Told, but stored still, should the daemon stop before art reclaims.
    try answered.wait(io);
    try io.sleep(.fromMilliseconds(300), .awake);
    try testing.expectEqual(1, (try db.monitors(arena)).len);
    // Dropped once the grace period ends.
    nlm.grace_end.store(0, .monotonic);
    notifier.await(io);
    try testing.expectEqual(0, (try db.monitors(arena)).len);
}

/// A daemon's parts, with no service running, over a scratch directory.
const Harness = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    dir: []const u8,
    db: dbm.Db,
    files: libnfsd.files.Files,
    mount: libnfsd.mount.Mount,
    nfs: libnfsd.nfs.Nfs,
    locks: libnfsd.locks.Locks,
    nsm: libnfsd.nsm.Nsm,
    nlm: libnfsd.nlm.Nlm,
    maps: std.StringArrayHashMapUnmanaged(std.ArrayList(exports.MapEntry)) = .empty,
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
        h.db = try .open(try std.fmt.allocPrintSentinel(arena, "{s}/znfsd.db", .{h.dir}, 0));
        h.files = .init(testing.allocator);
        h.mount = .init(testing.allocator, &empty, &h.files);
        h.nfs = .init(testing.allocator, &empty, &h.files, @splat(0));
        h.locks = .init(testing.allocator);
        h.nsm = .init(testing.allocator, 1);
        h.nsm.store = h.db.nsmStore();
        h.nlm = .init(testing.allocator, &h.nfs, &h.locks, &h.nsm);
        h.maps = .empty;
        h.d = .{
            .io = io,
            .gpa = testing.allocator,
            .db = &h.db,
            .config_path = try std.fmt.allocPrint(arena, "{s}/znfsd.conf", .{h.dir}),
            .tables = .init(testing.allocator),
            .ephemeral_rules = &.{},
            .ephemeral_groups = &.{},
            .ephemeral_maps = &h.maps,
            .maps_enabled = true,
            .mount = &h.mount,
            .nfs = &h.nfs,
            .files = &h.files,
            .nlm = &h.nlm,
            .nsm = &h.nsm,
            .table = &empty,
            .activity = .init(testing.allocator, io),
        };
        h.out = .init(arena);
        h.err = .init(arena);
    }

    fn deinit(h: *Harness) void {
        h.d.activity.deinit();
        h.d.tables.deinit();
        h.nlm.deinit(testing.io);
        h.nsm.deinit();
        h.locks.deinit();
        h.mount.deinit();
        h.files.deinit();
        h.db.close();
        h.arena_state.deinit();
        h.tmp.cleanup();
    }

    /// Runs a command as the control socket would.
    fn command(h: *Harness, words: []const []const u8) u8 {
        return Daemon.handle(&h.d, h.arena_state.allocator(), words, &h.out.writer, &h.err.writer);
    }

    fn writeConfig(h: *Harness, comptime fmt: []const u8, args: anytype) !void {
        try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "znfsd.conf", .data = try std.fmt.allocPrint(h.arena_state.allocator(), fmt, args) });
    }

    fn monitored(h: *Harness) !usize {
        return (try h.db.monitors(h.arena_state.allocator())).len;
    }
};

test "reload and commands put the config file in force; a bad one changes nothing" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    const d = &h.d;
    try h.writeConfig("export {s} * ro\n", .{h.dir});
    try testing.expectEqual(0, try d.reload(&h.err.writer));
    try testing.expectEqual(1, d.table.rules.len);
    try testing.expect(d.table.rules[0].options.read_only);
    try testing.expectEqual(d.table, h.nfs.table);

    // A bad file is refused, and the rules in force stay.
    const before = d.table;
    try h.writeConfig("export {s} * ro\nexport {s} * skynet\n", .{ h.dir, h.dir });
    try testing.expectEqual(1, h.command(&.{"reload"}));
    try testing.expectEqual(before, d.table);
    try testing.expect(std.mem.indexOf(u8, h.err.written(), "znfsd.conf:2: skynet: not rw, ro") != null);
    try testing.expect(std.mem.indexOf(u8, h.err.written(), "not reloaded; the rules in force stay") != null);
    // Commands refuse to edit it.
    try testing.expectEqual(1, h.command(&.{ "export", "add", h.dir, "10.0.0.0/8" }));
    try testing.expectEqual(before, d.table);

    // Fixed by hand and reloaded; then a command applies at once, to the
    // file as it is.
    try h.writeConfig("# by hand\nexport {s} * rw\n", .{h.dir});
    try testing.expectEqual(0, h.command(&.{"reload"}));
    try testing.expect(!d.table.rules[0].options.read_only);
    try testing.expectEqual(0, h.command(&.{ "export", "add", h.dir, "10.0.0.0/8", "ro" }));
    try testing.expectEqual(2, d.table.rules.len);
    try testing.expectEqual(d.table, h.mount.table);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "# by hand\nexport {s} * rw\nexport {s} 10.0.0.0/8 ro squash=root\n", .{ h.dir, h.dir }),
        try h.tmp.dir.readFileAlloc(testing.io, "znfsd.conf", arena, .unlimited),
    );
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
    try testing.expect(try h.locks.acquire(io, .{ .fsid = 1, .inode = 2 }, owner, true, .{ .start = 0, .end = 1 }));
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
