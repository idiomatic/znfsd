//! `serve`: the daemon. It refuses to serve as root, builds the export
//! table from its arguments, and runs libnfsd's service, MOUNT and NFS, as
//! the user who started it or `--run-as`'s, until SIGINT or SIGTERM;
//! nothing is stored.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const libnfsd = @import("libnfsd");
const exports = libnfsd.exports;
const cli = @import("cli.zig");
const users = @import("users.zig");
const arguments = @import("arguments.zig");

pub fn serve(io: Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, invocation: cli.Invocation, stderr: *Io.Writer) !u8 {
    var system: users.System = .{ .arena = arena };
    var prepared = try prepare(arena, invocation, system.database(), stderr) orelse return 2;
    try arguments.writeRules(stderr, prepared.table, system.database());
    if (prepared.table.rules.len == 0) try stderr.writeAll("znfsd: exporting nothing, so every MNT is refused\n");
    try stderr.flush();
    // Without a portmapper, it serves unregistered, saying so.
    var warn: Unregistered = .{ .stderr = stderr };
    prepared.config.unregistered = warn.notice();
    // Root is dropped once every port is bound and registered (from a
    // reserved port, so the registrations are the superuser's), before
    // anything is served.
    var drop: Drop = undefined;
    if (prepared.run_as) |user| {
        drop = .{ .user = user };
        prepared.config.after_bind = drop.hook();
    }

    var files: libnfsd.files.Files = .init(gpa);
    defer files.deinit();
    var mount: libnfsd.mount.Mount = .init(gpa, prepared.table, &files);
    defer mount.deinit();
    // Mount records live in memory only: no client depends on DUMP's
    // list, which RFC 1813 lets go stale (section 5.2.2).
    var nfs: libnfsd.nfs.Nfs = .init(gpa, prepared.table, &files, libnfsd.nfs.startVerifier(io));
    const registrations = [_]libnfsd.service.Registration{
        .{ .program = mount.program(), .service = .mount },
        .{ .program = nfs.program(), .service = .nfs },
    };

    const signals = blockSignals();
    var diag: libnfsd.service.Diagnostic = .{};
    var failure: ?anyerror = null;
    var service = try io.concurrent(runService, .{ io, gpa, prepared.config, &registrations, &diag, &failure });
    waitToStop(signals);
    service.cancel(io);

    const err = failure orelse return 0;
    if (diag.len > 0) {
        try stderr.print("znfsd: {s}\n", .{diag.message()});
    } else {
        try stderr.print("znfsd: {t}\n", .{err});
    }
    return 1;
}

/// Blocks the signals `waitToStop` takes, SIGINT, SIGTERM, and SIGHUP;
/// called before any thread starts, as threads inherit the mask. SIGINT
/// is left out if it was ignored at start, as a non-interactive shell
/// starts a `&` job, so it stays ignored: Linux hands `sigwait` a blocked
/// signal though it's ignored, where macOS discards it.
pub fn blockSignals() posix.sigset_t {
    var signals = posix.sigemptyset();
    if (!ignored(.INT)) posix.sigaddset(&signals, .INT);
    posix.sigaddset(&signals, .TERM);
    posix.sigaddset(&signals, .HUP);
    posix.sigprocmask(posix.SIG.BLOCK, &signals, null);
    return signals;
}

/// Whether `sig`'s disposition is SIG_IGN.
fn ignored(sig: posix.SIG) bool {
    var old: posix.Sigaction = undefined;
    posix.sigaction(sig, null, &old);
    return old.handler.handler == posix.SIG.IGN;
}

/// Waits for SIGINT or SIGTERM. SIGHUP does nothing, as there's nothing
/// to reload, rather than ending the daemon, as by default.
pub fn waitToStop(signals: posix.sigset_t) void {
    var set = signals;
    var signal: c_int = 0;
    while (true) {
        _ = std.c.sigwait(&set, &signal);
        if (signal != @backingInt(posix.SIG.HUP)) return;
    }
}

/// The warning that `serve` runs unregistered, as `Config.unregistered`,
/// written while the main task waits for signals.
const Unregistered = struct {
    stderr: *Io.Writer,

    fn notice(u: *Unregistered) libnfsd.service.Notice {
        return .{ .ptr = u, .call = call };
    }

    fn call(ptr: *anyopaque, why: []const u8) void {
        const u: *Unregistered = @ptrCast(@alignCast(ptr));
        u.stderr.print("znfsd: {s}, so NFS and MOUNT are unregistered and clients must name their ports; start the system's rpcbind, or `znfsd portmap` as root, or give --no-portmap to run without and silence this\n", .{why}) catch return;
        u.stderr.flush() catch {};
    }
};

/// `--run-as`'s drop, as `Config.after_bind`.
const Drop = struct {
    user: users.User,

    fn hook(d: *Drop) libnfsd.service.AfterBind {
        return .{ .ptr = d, .call = call };
    }

    fn call(ptr: *anyopaque, diag: *libnfsd.service.Diagnostic) bool {
        const d: *Drop = @ptrCast(@alignCast(ptr));
        return users.become(d.user, diag);
    }
};

/// What `serve` runs: the service's configuration, the export table, and
/// the user to drop root for.
const Prepared = struct {
    config: libnfsd.service.Config,
    table: *const exports.Table,
    run_as: ?users.User,
};

/// Parses `serve`'s arguments, names looked up in `db`; null, reported to
/// `stderr`, on a usage error or a bad value, for exit 2.
fn prepare(arena: std.mem.Allocator, invocation: cli.Invocation, db: users.Database, stderr: *Io.Writer) !?Prepared {
    const options = cli.parseServe(arena, invocation.command.args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try cli.writeCommandError(stderr, .serve, err);
            return null;
        },
    };
    const run_as: ?users.User = switch (try runAs(arena, options.run_as, stderr)) {
        .stay => null,
        .become => |u| u,
        .refused => return null,
    };
    const binds = try parseBinds(arena, invocation.globals, stderr) orelse return null;
    var context: arguments.Context = .{
        .own_uid = if (run_as) |u| u.uid else std.c.geteuid(),
        .db = db,
    };
    const table = try arguments.table(arena, options.exports, &context, stderr) orelse return null;
    var ports: libnfsd.service.Ports = .{};
    if (options.nfs_port) |p| ports.nfs = p;
    if (options.mount_port) |p| ports.mount = p;
    return .{
        .config = .{
            .binds = binds,
            .ports = ports,
            .portmap = if (options.no_portmap) .off else .optional,
        },
        .table = table,
        .run_as = run_as,
    };
}

/// Whom `serve` runs as: itself (`.stay`), or, started as root,
/// `--run-as`'s user; `.refused`, reported to `stderr`, for root without
/// `--run-as`, root kept otherwise (`users.retained`), or as `users.runAs`
/// refuses. Every file access is the daemon's own, so as root writers
/// could make set-ID root programs and device nodes and read past file
/// modes, taking the server over.
fn runAs(arena: std.mem.Allocator, name: ?[]const u8, stderr: *Io.Writer) !users.RunAs {
    const run_as = try users.runAs(arena, name, stderr);
    if (run_as != .stay) return run_as;
    if (libnfsd.sys.isRoot()) {
        try stderr.writeAll("znfsd: serve won't run as root; run it as the user who owns the exports (systemd's User=, launchd's UserName), or give --run-as USER\n");
        return .refused;
    }
    switch (users.retained()) {
        .none => return .stay,
        .root_uid => try stderr.writeAll("znfsd: serve won't run with a real or saved UID of 0, from which root could be taken back; start it as the user who owns the exports alone, or as root with --run-as USER\n"),
        .capabilities => try stderr.writeAll("znfsd: serve won't run with capabilities but CAP_DAC_READ_SEARCH, as writers could use them; grant that one alone (systemd's AmbientCapabilities=), or none\n"),
    }
    return .refused;
}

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

/// Runs the service until canceled; if it stops on its own, sets
/// `failure` if it failed, and wakes `serve`'s `waitToStop`.
fn runService(
    io: Io,
    gpa: std.mem.Allocator,
    config: libnfsd.service.Config,
    registrations: []const libnfsd.service.Registration,
    diag: *libnfsd.service.Diagnostic,
    failure: *?anyerror,
) void {
    libnfsd.service.run(io, gpa, config, registrations, diag) catch |err| {
        if (err == error.Canceled) return;
        failure.* = err;
    };
    _ = std.c.kill(std.c.getpid(), .TERM);
}

const testing = std.testing;

fn prepareTest(arena: std.mem.Allocator, args: []const []const u8, err: *Io.Writer) !?Prepared {
    var system: users.System = .{ .arena = arena };
    return prepare(arena, try cli.parse(arena, args), system.database(), err);
}

test "serve's ports, binds, and portmapper from its arguments" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var err: Io.Writer.Allocating = .init(arena);

    const p = (try prepareTest(arena, try asUser(arena, &.{ "--bind", "::1", "serve", "--no-portmap", "--nfs-port", "12049", dir }), &err.writer)).?;
    try testing.expectEqualStrings("", err.written());
    try testing.expectEqual(12049, p.config.ports.nfs);
    try testing.expectEqual(20048, p.config.ports.mount);
    try testing.expectEqual(.off, p.config.portmap);
    try testing.expectEqual(1, p.config.binds.len);
    try testing.expectEqual(1, p.table.rules.len);

    // Registered if a portmapper answers, else served unregistered.
    const defaults = (try prepareTest(arena, try asUser(arena, &.{ "serve", dir }), &err.writer)).?;
    try testing.expectEqual(2049, defaults.config.ports.nfs);
    try testing.expectEqual(.optional, defaults.config.portmap);
    try testing.expectEqual(2, defaults.config.binds.len);

    // No exports: it serves nothing, but runs.
    const none = (try prepareTest(arena, try asUser(arena, &.{ "serve", "--no-portmap" }), &err.writer)).?;
    try testing.expectEqual(0, none.table.rules.len);
    try testing.expectEqualStrings("", err.written());
}

test "--run-as: root becomes the user, its UID the default writer; without root, one's own name changes nothing" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var err: Io.Writer.Allocating = .init(arena);
    if (libnfsd.sys.isRoot()) {
        const nobody = std.c.getpwnam("nobody").?;
        const p = (try prepareTest(arena, &.{ "serve", "--run-as", "nobody", dir }, &err.writer)).?;
        try testing.expectEqual(nobody.uid, p.run_as.?.uid);
        try testing.expectEqualSlices(u32, &.{nobody.uid}, p.table.rules[0].options.writers.list);
    } else {
        const own = std.mem.span(std.c.getpwuid(std.c.geteuid()).?.name.?);
        const p = (try prepareTest(arena, &.{ "serve", "--run-as", own, dir }, &err.writer)).?;
        try testing.expectEqual(null, p.run_as);
        try testing.expectEqualSlices(u32, &.{std.c.geteuid()}, p.table.rules[0].options.writers.list);
    }
    try testing.expectEqualStrings("", err.written());
}

test "serve's default writer is its own user, --run-as's as root, and names are the system's" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var err: Io.Writer.Allocating = .init(arena);

    const p = (try prepareTest(arena, try asUser(arena, &.{ "serve", dir }), &err.writer)).?;
    const own = if (libnfsd.sys.isRoot()) std.c.getpwnam("nobody").?.uid else std.c.geteuid();
    try testing.expectEqualSlices(u32, &.{own}, p.table.rules[0].options.writers.list);
    try testing.expectEqual(0, p.table.rules[0].options.readers.list.len);

    // `root` is a name every host has, UID 0.
    const named = (try prepareTest(arena, try asUser(arena, &.{ "serve", try std.fmt.allocPrint(arena, "{s}:readers=root", .{dir}) }), &err.writer)).?;
    try testing.expectEqualSlices(u32, &.{0}, named.table.rules[0].options.readers.list);
    try testing.expectEqualStrings("", err.written());

    // The log names root beside its UID.
    var system: users.System = .{ .arena = arena };
    try arguments.writeRules(&err.writer, named.table, system.database());
    try testing.expect(std.mem.indexOf(u8, err.written(), "; readers 0 (root)\n") != null);
}

test "serve's usage errors print its synopsis, and bad values name themselves without it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "serve", "--stat-port", "1", "/srv" }, "znfsd: serve: unknown option\nusage: znfsd serve " },
        .{ &.{ "serve", "/:writers=znfsd-no-such-user" }, "znfsd: /:writers=znfsd-no-such-user: no user is named znfsd-no-such-user\n" },
        // Only to a user who exists, and only root to another.
        .{ &.{ "serve", "--run-as", "znfsd-no-such-user", "/" }, "znfsd: --run-as znfsd-no-such-user: no such user\n" },
        .{ &.{ "serve", "--group", "lab:10.0.0.0/8", "/" }, "znfsd: serve: unknown option\nusage: znfsd serve " },
        // Host names, domains, and groups are bad values, as any client
        // but a CIDR, an address, or `*`.
        .{ &.{ "serve", "/::hal.example.com" }, "znfsd: /::hal.example.com: a client isn't a CIDR, an address, or *\n" },
        .{ &.{ "serve", "/::@lab" }, "znfsd: /::@lab: a client isn't a CIDR, an address, or *\n" },
        .{ &.{ "serve", "/::*.example.com" }, "znfsd: /::*.example.com: a client isn't a CIDR, an address, or *\n" },
        .{ &.{ "--bind", "hal", "serve", "/" }, "znfsd: --bind hal: not an IP address\n" },
        .{ &.{ "serve", "/:rw" }, "znfsd: /:rw: an option isn't " },
        .{ &.{ "serve", "/nonexistent/skynet" }, "znfsd: /nonexistent/skynet: /nonexistent/skynet can't be reached: NOENT\n" },
    };
    for (cases) |c| {
        var err: Io.Writer.Allocating = .init(arena);
        // As root, serve needs --run-as, lest it refuse before the error
        // the case is for.
        try testing.expectEqual(null, try prepareTest(arena, try asUser(arena, c[0]), &err.writer));
        try testing.expectStringStartsWith(err.written(), c[1]);
        // A synopsis only for usage errors.
        try testing.expectEqual(std.mem.endsWith(u8, c[1], "usage: znfsd serve "), std.mem.indexOf(u8, err.written(), "usage:") != null);
    }
}

// docs/reference.md, serve, Not root: "started as root without `--run-as
// USER`, it exits 2"; and `--run-as USER`: "a USER whose UID is 0 ...
// exits 2, naming the argument".
test "serve refuses root: started as root without --run-as, and --run-as a user whose UID is 0" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var err: Io.Writer.Allocating = .init(arena);
    if (libnfsd.sys.isRoot()) {
        try testing.expectEqual(null, try prepareTest(arena, &.{ "serve", "--no-portmap", "/" }, &err.writer));
        try testing.expectEqualStrings("znfsd: serve won't run as root; run it as the user who owns the exports (systemd's User=, launchd's UserName), or give --run-as USER\n", err.written());
        err.clearRetainingCapacity();
    } else {
        // Unprivileged, it serves as its user, refusing nothing.
        const p = (try prepareTest(arena, &.{ "serve", "--no-portmap", "/" }, &err.writer)).?;
        try testing.expectEqual(null, p.run_as);
        try testing.expectEqualStrings("", err.written());
    }
    // Root by name: refused as root, and without root, as another user.
    try testing.expectEqual(null, try prepareTest(arena, &.{ "serve", "--run-as", "root", "/" }, &err.writer));
    try testing.expectEqualStrings(if (libnfsd.sys.isRoot())
        "znfsd: --run-as root: that user is root\n"
    else
        "znfsd: --run-as root: switching users needs root\n", err.written());
}

/// `args`, with `--run-as nobody` added to `serve`'s when running as root
/// without one, as serve refuses root.
fn asUser(arena: std.mem.Allocator, args: []const []const u8) ![]const []const u8 {
    if (!libnfsd.sys.isRoot()) return args;
    for (args) |a| if (std.mem.eql(u8, a, "--run-as")) return args;
    const at = for (args, 0..) |a, i| {
        if (std.mem.eql(u8, a, "serve")) break i + 1;
    } else return args;
    return std.mem.concat(arena, []const u8, &.{ args[0..at], &.{ "--run-as", "nobody" }, args[at..] });
}
