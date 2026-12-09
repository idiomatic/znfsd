//! `serve`: the daemon. It refuses root unless told whom to run as, builds
//! the export table from its arguments, and runs libnfsd's service, MOUNT
//! and NFS, as the user who started it or `--run-as`'s, until SIGINT or
//! SIGTERM; nothing is stored.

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
    try stderr.flush();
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

    // Signals are taken by `sigwait` below, so block them before any thread
    // starts; threads inherit the mask.
    var signals = posix.sigemptyset();
    posix.sigaddset(&signals, .INT);
    posix.sigaddset(&signals, .TERM);
    posix.sigaddset(&signals, .HUP);
    posix.sigprocmask(posix.SIG.BLOCK, &signals, null);

    var diag: libnfsd.service.Diagnostic = .{};
    var result: Outcome = .running;
    var service = try io.concurrent(runService, .{ io, gpa, prepared.config, &registrations, &diag, &result });
    // SIGHUP does nothing, as there's nothing to reload, but isn't left to
    // end the daemon, as by default; the others stop it.
    var signal: c_int = 0;
    while (true) {
        _ = std.c.sigwait(&signals, &signal);
        if (signal != @backingInt(posix.SIG.HUP)) break;
    }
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
    const run_as = try runAs(arena, options.run_as, stderr) orelse return null;
    const binds = try parseBinds(arena, invocation.globals, stderr) orelse return null;
    var context: arguments.Context = .{
        .own_uid = if (run_as.user) |u| u.uid else std.c.geteuid(),
        .db = db,
    };
    const table = try arguments.table(arena, options.groups, options.exports, &context, stderr) orelse return null;
    var ports: libnfsd.service.Ports = .{};
    if (options.nfs_port) |p| ports.nfs = p;
    if (options.mount_port) |p| ports.mount = p;
    return .{
        .config = .{
            .binds = binds,
            .ports = ports,
            .portmap = if (options.no_portmap) .off else .auto,
        },
        .table = table,
        .run_as = run_as.user,
    };
}

/// Whom `serve` runs as: itself, or as root, `--run-as`'s user; null,
/// reported to `stderr`, for root without `--run-as`, `--run-as` without
/// root, or a user no one is.
fn runAs(arena: std.mem.Allocator, name: ?[]const u8, stderr: *Io.Writer) !?struct { user: ?users.User } {
    const root = libnfsd.sys.isRoot();
    const n = name orelse {
        // Every file access is the daemon's own, so as root every caller
        // a writer list admits could reach any file.
        if (!root) return .{ .user = null };
        try stderr.writeAll("znfsd: serve won't run as root; run it as the user who owns the exports (systemd's User=, launchd's UserName), or give --run-as USER\n");
        return null;
    };
    if (!root) {
        try stderr.writeAll("znfsd: --run-as needs root\n");
        return null;
    }
    const user = try users.lookup(arena, n) orelse {
        try stderr.print("znfsd: --run-as {s}: no such user\n", .{n});
        return null;
    };
    if (user.uid == 0) {
        try stderr.print("znfsd: --run-as {s}: that user is root\n", .{n});
        return null;
    }
    return .{ .user = user };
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

    // As root, serve needs --run-as.
    const as: []const []const u8 = if (libnfsd.sys.isRoot()) &.{ "--run-as", "nobody" } else &.{};
    const p = (try prepareTest(arena, try std.mem.concat(arena, []const u8, &.{ &.{ "--bind", "::1", "serve", "--no-portmap", "--nfs-port", "12049", dir }, as }), &err.writer)).?;
    try testing.expectEqualStrings("", err.written());
    try testing.expectEqual(12049, p.config.ports.nfs);
    try testing.expectEqual(20048, p.config.ports.mount);
    try testing.expectEqual(.off, p.config.portmap);
    try testing.expectEqual(1, p.config.binds.len);
    try testing.expectEqual(1, p.table.rules.len);

    const defaults = (try prepareTest(arena, try std.mem.concat(arena, []const u8, &.{ &.{ "serve", dir }, as }), &err.writer)).?;
    try testing.expectEqual(2049, defaults.config.ports.nfs);
    try testing.expectEqual(.auto, defaults.config.portmap);
    try testing.expectEqual(2, defaults.config.binds.len);
    if (libnfsd.sys.isRoot()) {
        // The default writer is --run-as's user.
        const nobody = std.c.getpwnam("nobody").?;
        try testing.expectEqual(nobody.uid, defaults.run_as.?.uid);
        try testing.expectEqualSlices(u32, &.{nobody.uid}, defaults.table.rules[0].options.writers.list);
    } else {
        try testing.expectEqual(null, defaults.run_as);
    }
}

test "serve's default writer is its own user, and names are the system's" {
    // As root, serve needs --run-as, which its own test covers.
    if (libnfsd.sys.isRoot()) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var err: Io.Writer.Allocating = .init(arena);

    const p = (try prepareTest(arena, &.{ "serve", dir }, &err.writer)).?;
    try testing.expectEqualSlices(u32, &.{std.c.geteuid()}, p.table.rules[0].options.writers.list);
    try testing.expectEqual(0, p.table.rules[0].options.readers.list.len);

    // `root` is a name every host has, UID 0.
    const named = (try prepareTest(arena, &.{ "serve", try std.fmt.allocPrint(arena, "{s}:readers=root", .{dir}) }, &err.writer)).?;
    try testing.expectEqualSlices(u32, &.{0}, named.table.rules[0].options.readers.list);
    try testing.expectEqualStrings("", err.written());

    // The log names root beside its UID.
    var system: users.System = .{ .arena = arena };
    try arguments.writeRules(&err.writer, named.table, system.database());
    try testing.expect(std.mem.endsWith(u8, err.written(), "; readers 0 (root)\n"));
}

test "serve's usage errors print its synopsis, and bad values name themselves without it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "serve", "--no-portmap" }, "znfsd: serve: give at least one export\nusage: znfsd serve " },
        .{ &.{ "serve", "--stat-port", "1", "/srv" }, "znfsd: serve: unknown option\nusage: znfsd serve " },
        .{ &.{ "serve", "/:writers=znfsd-no-such-user" }, "znfsd: /:writers=znfsd-no-such-user: no user is named znfsd-no-such-user\n" },
        // Only root drops to a user, and only to one that exists.
        if (libnfsd.sys.isRoot())
            .{ &.{ "serve", "--run-as", "znfsd-no-such-user", "/" }, "znfsd: --run-as znfsd-no-such-user: no such user\n" }
        else
            .{ &.{ "serve", "--run-as", "nobody", "/" }, "znfsd: --run-as needs root\n" },
        if (libnfsd.sys.isRoot())
            .{ &.{ "serve", "--run-as", "root", "/" }, "znfsd: --run-as root: that user is root\n" }
        else
            .{ &.{ "serve", "--run-as", "root", "/" }, "znfsd: --run-as needs root\n" },
        .{ &.{ "--bind", "hal", "serve", "/" }, "znfsd: --bind hal: not an IP address\n" },
        .{ &.{ "serve", "/:rw" }, "znfsd: /:rw: an option isn't " },
        .{ &.{ "serve", "/nonexistent/skynet" }, "znfsd: /nonexistent/skynet: /nonexistent/skynet can't be reached: NOENT\n" },
    };
    for (cases) |c| {
        var err: Io.Writer.Allocating = .init(arena);
        // As root, serve needs --run-as, lest it refuse before the error
        // the case is for.
        var args = c[0];
        const runs_as = for (args) |a| {
            if (std.mem.eql(u8, a, "--run-as")) break true;
        } else false;
        if (libnfsd.sys.isRoot() and !runs_as) {
            args = try std.mem.concat(arena, []const u8, &.{ args, &.{ "--run-as", "nobody" } });
        }
        try testing.expectEqual(null, try prepareTest(arena, args, &err.writer));
        try testing.expectStringStartsWith(err.written(), c[1]);
        // A synopsis only for usage errors.
        try testing.expectEqual(std.mem.endsWith(u8, c[1], "usage: znfsd serve "), std.mem.indexOf(u8, err.written(), "usage:") != null);
    }
    // As root, without --run-as: refused, naming whom to run as.
    if (libnfsd.sys.isRoot()) {
        var err: Io.Writer.Allocating = .init(arena);
        try testing.expectEqual(null, try prepareTest(arena, &.{ "serve", "/" }, &err.writer));
        try testing.expectStringStartsWith(err.written(), "znfsd: serve won't run as root; ");
        try testing.expect(std.mem.indexOf(u8, err.written(), "--run-as") != null);
    }
}
