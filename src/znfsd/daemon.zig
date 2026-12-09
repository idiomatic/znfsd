//! `serve`: the daemon. It refuses root, builds the export table from its
//! arguments, and runs libnfsd's service, MOUNT and NFS, as the user who
//! started it, until SIGINT or SIGTERM; nothing is stored.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const libnfsd = @import("libnfsd");
const exports = libnfsd.exports;
const cli = @import("cli.zig");
const arguments = @import("arguments.zig");

pub fn serve(io: Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, invocation: cli.Invocation, stderr: *Io.Writer) !u8 {
    // Every file access is the daemon's own, so as root every caller a
    // writer list admits could reach any file.
    if (libnfsd.sys.isRoot()) {
        try stderr.writeAll("znfsd: serve won't run as root; run it as the user who owns the exports (systemd's User=, launchd's UserName)\n");
        return 2;
    }
    const prepared = try prepare(arena, invocation, stderr) orelse return 2;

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

/// What `serve` runs: the service's configuration and the export table.
const Prepared = struct {
    config: libnfsd.service.Config,
    table: *const exports.Table,
};

/// Parses `serve`'s arguments; null, reported to `stderr`, on a usage
/// error or a bad value, for exit 2.
fn prepare(arena: std.mem.Allocator, invocation: cli.Invocation, stderr: *Io.Writer) !?Prepared {
    const options = cli.parseServe(arena, invocation.command.args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try cli.writeCommandError(stderr, .serve, err);
            return null;
        },
    };
    const binds = try parseBinds(arena, invocation.globals, stderr) orelse return null;
    const table = try arguments.table(arena, options.groups, options.exports, stderr) orelse return null;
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
    };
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
    return prepare(arena, try cli.parse(arena, args), err);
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

    const p = (try prepareTest(arena, &.{ "--bind", "::1", "serve", "--no-portmap", "--nfs-port", "12049", dir }, &err.writer)).?;
    try testing.expectEqualStrings("", err.written());
    try testing.expectEqual(12049, p.config.ports.nfs);
    try testing.expectEqual(20048, p.config.ports.mount);
    try testing.expectEqual(.off, p.config.portmap);
    try testing.expectEqual(1, p.config.binds.len);
    try testing.expectEqual(1, p.table.rules.len);

    const defaults = (try prepareTest(arena, &.{ "serve", dir }, &err.writer)).?;
    try testing.expectEqual(2049, defaults.config.ports.nfs);
    try testing.expectEqual(.auto, defaults.config.portmap);
    try testing.expectEqual(2, defaults.config.binds.len);
}

test "serve's usage errors print its synopsis, and bad values name themselves without it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "serve", "--no-portmap" }, "znfsd: serve: give at least one export\nusage: znfsd serve " },
        .{ &.{ "serve", "--run-as", "art", "/srv" }, "znfsd: serve: unknown option\nusage: znfsd serve " },
        .{ &.{ "--bind", "hal", "serve", "/" }, "znfsd: --bind hal: not an IP address\n" },
        .{ &.{ "serve", "/:rw" }, "znfsd: /:rw: an option isn't " },
        .{ &.{ "serve", "/nonexistent/skynet" }, "znfsd: /nonexistent/skynet: /nonexistent/skynet can't be reached: NOENT\n" },
    };
    for (cases) |c| {
        var err: Io.Writer.Allocating = .init(arena);
        try testing.expectEqual(null, try prepareTest(arena, c[0], &err.writer));
        try testing.expectStringStartsWith(err.written(), c[1]);
        // A synopsis only for usage errors.
        try testing.expectEqual(std.mem.endsWith(u8, c[1], "usage: znfsd serve "), std.mem.indexOf(u8, err.written(), "usage:") != null);
    }
}
