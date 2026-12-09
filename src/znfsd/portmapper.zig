//! `portmap`: a portmapper of znfsd's own, for hosts without `rpcbind`, in
//! a process apart from `serve`, which registers with it as with any.

const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const libnfsd = @import("libnfsd");
const service = libnfsd.service;
const cli = @import("cli.zig");
const users = @import("users.zig");
const daemon = @import("daemon.zig");

/// Runs the portmapper until SIGINT or SIGTERM.
pub fn run(io: Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, invocation: cli.Invocation, stderr: *Io.Writer) !u8 {
    var table: libnfsd.portmap.Server = .init(gpa);
    defer table.deinit();
    var pmap = switch (try start(io, gpa, arena, invocation, &table, stderr)) {
        .exit => |status| return status,
        .bound => |p| p,
    };
    defer pmap.deinit(io);

    // Signals are taken by `sigwait` below, so block them before any thread
    // starts; threads inherit the mask.
    var signals = posix.sigemptyset();
    posix.sigaddset(&signals, .INT);
    posix.sigaddset(&signals, .TERM);
    posix.sigaddset(&signals, .HUP);
    posix.sigprocmask(posix.SIG.BLOCK, &signals, null);

    var failure: ?anyerror = null;
    var task = try io.concurrent(serve, .{ &pmap, io, gpa, &failure });
    // SIGHUP does nothing, as `serve`'s doesn't; the others stop it.
    var signal: c_int = 0;
    while (true) {
        _ = std.c.sigwait(&signals, &signal);
        if (signal != @backingInt(posix.SIG.HUP)) break;
    }
    task.cancel(io);
    if (failure) |err| {
        try stderr.print("znfsd: portmap: {t}\n", .{err});
        return 1;
    }
    return 0;
}

const Start = union(enum) {
    /// Not started: the exit status, the reason reported.
    exit: u8,
    bound: service.Portmapper,
};

/// Parses `portmap`'s arguments, binds its ports, and drops root for
/// --run-as.
fn start(io: Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, invocation: cli.Invocation, table: *libnfsd.portmap.Server, stderr: *Io.Writer) !Start {
    const options = cli.parsePortmap(invocation.command.args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try cli.writeCommandError(stderr, .portmap, err);
            return .{ .exit = 2 };
        },
    };
    const binds = try daemon.parseBinds(arena, invocation.globals, stderr) orelse return .{ .exit = 2 };
    const user: ?users.User = switch (try users.runAs(arena, options.run_as, stderr)) {
        .stay => null,
        .become => |u| u,
        .refused => return .{ .exit = 2 },
    };

    var diag: service.Diagnostic = .{};
    var pmap = service.Portmapper.bind(io, gpa, table, .{ .binds = binds, .port = options.port }, &diag) catch |err| {
        switch (err) {
            error.PortmapperRunning, error.PortInUse => try stderr.print("znfsd: {s}\n", .{diag.message()}),
            error.AccessDenied => try stderr.print("znfsd: portmap: binding port {d} needs root\n", .{options.port}),
            else => try stderr.print("znfsd: portmap: {t}\n", .{err}),
        }
        return .{ .exit = 1 };
    };
    if (user) |u| if (!users.become(u, &diag)) {
        pmap.deinit(io);
        try stderr.print("znfsd: {s}\n", .{diag.message()});
        return .{ .exit = 1 };
    };
    return .{ .bound = pmap };
}

/// Serves until canceled; if it stops on its own, wakes `run`'s `sigwait`.
fn serve(pmap: *service.Portmapper, io: Io, gpa: std.mem.Allocator, failure: *?anyerror) void {
    pmap.serve(io, gpa) catch |err| {
        if (err == error.Canceled) return;
        failure.* = err;
    };
    _ = std.c.kill(std.c.getpid(), .TERM);
}

const testing = std.testing;

fn startTest(args: []const []const u8, err: *Io.Writer) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var table: libnfsd.portmap.Server = .init(testing.allocator);
    defer table.deinit();
    switch (try start(testing.io, testing.allocator, arena, try cli.parse(arena, args), &table, err)) {
        .exit => |status| return status,
        .bound => |p| {
            var pmap = p;
            pmap.deinit(testing.io);
            return 0;
        },
    }
}

test "portmap's usage errors print its synopsis" {
    var buf: [512]u8 = undefined;
    var err: Io.Writer = .fixed(&buf);
    try testing.expectEqual(2, try startTest(&.{ "portmap", "--port", "skynet" }, &err));
    try testing.expectStringStartsWith(err.buffered(), "znfsd: portmap: port not a number from 0 to 65535\nusage: znfsd portmap [--port PORT] [--run-as USER]");
    err.end = 0;
    try testing.expectEqual(2, try startTest(&.{ "--bind", "hal", "portmap" }, &err));
    try testing.expectEqualStrings("znfsd: --bind hal: not an IP address\n", err.buffered());
    // --run-as: only to a user who exists, and only root to another.
    for ([_][]const u8{ "znfsd-no-such-user", if (libnfsd.sys.isRoot()) "znfsd-no-such-user" else "root" }) |user| {
        err.end = 0;
        try testing.expectEqual(2, try startTest(&.{ "portmap", "--port", "0", "--run-as", user }, &err));
        try testing.expectStringStartsWith(err.buffered(), "znfsd: --run-as ");
        try testing.expect(std.mem.indexOf(u8, err.buffered(), "usage") == null);
    }
}

test "portmap --run-as of its own user, without root, changes nothing" {
    if (libnfsd.sys.isRoot()) return error.SkipZigTest;
    var buf: [512]u8 = undefined;
    var err: Io.Writer = .fixed(&buf);
    const own = std.mem.span(std.c.getpwuid(std.c.geteuid()).?.name.?);
    try testing.expectEqual(0, try startTest(&.{ "--bind", "127.0.0.1", "portmap", "--port", "0", "--run-as", own }, &err));
    try testing.expectEqualStrings("", err.buffered());
}

test "portmap refuses to start where a portmapper answers" {
    const io = testing.io;
    var incumbent: libnfsd.portmap.Server = .init(testing.allocator);
    defer incumbent.deinit();
    const programs = [_]libnfsd.server.Program{incumbent.program()};
    const loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const udp = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer udp.close(io);
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, libnfsd.server.serveUdp, .{ io, testing.allocator, &programs, udp, null });

    var port_buf: [8]u8 = undefined;
    const port = try std.fmt.bufPrint(&port_buf, "{d}", .{udp.address.getPort()});
    var buf: [512]u8 = undefined;
    var err: Io.Writer = .fixed(&buf);
    try testing.expectEqual(1, try startTest(&.{ "--bind", "127.0.0.1", "portmap", "--port", port }, &err));
    try testing.expectStringStartsWith(err.buffered(), "znfsd: a portmapper already answers at 127.0.0.1:");
}
