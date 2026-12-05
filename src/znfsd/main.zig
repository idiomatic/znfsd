//! znfsd: the CLI daemon built on libnfsd.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const libnfsd = @import("libnfsd");
const cli = @import("cli.zig");
const state = @import("state.zig");
const durable = @import("durable.zig");
const config = @import("config.zig");
const commands = @import("commands.zig");
const control = @import("control.zig");
const daemon = @import("daemon.zig");
const portmapper = @import("portmapper.zig");

const usage = cli.usage;
const version = @import("build_options").version;

pub fn main(init: std.process.Init) !u8 {
    // Connections and files each take a descriptor.
    std.process.raiseFileDescriptorLimit();
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    // Streaming, not positional: `std.log` and redirections that don't
    // append (`> FILE 2>&1`) share the file's offset, so lines don't land
    // on one another.
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer: Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    // Debug builds keep std's checking allocator, which finds leaks; the
    // others take libc's malloc, as std's would never reuse memory in
    // ReleaseSafe, mapping each call's buffers afresh. Not smp_allocator:
    // a block freed on another thread than it was allocated on (a record
    // buffer read on a connection's reader, freed by its call) joins the
    // freeing thread's list, which the allocating thread rarely searches,
    // so memory grew without bound.
    const gpa = if (builtin.mode == .debug) init.gpa else std.heap.c_allocator;
    const status = try runReporting(io, gpa, arena, init.environ_map, args[1..], stdout, stderr);
    try stdout.flush();
    try stderr.flush();
    return status;
}

/// `run`, reporting a failure it returns as one: exit 1, as usage errors
/// alone exit 2.
fn runReporting(
    io: Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    args: []const []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) Io.Writer.Error!u8 {
    return run(io, gpa, arena, environ, args, stdout, stderr) catch |err| {
        try stderr.print("znfsd: {t}\n", .{err});
        return 1;
    };
}

fn run(
    io: Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    args: []const []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    var noun: ?cli.Noun = null;
    const invocation = cli.parseNoting(arena, args, &noun) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            try cli.writeUsageError(stderr, err, noun);
            return 2;
        },
    };
    const c = invocation.command;
    if (c.noun == .help) {
        try stdout.writeAll(usage);
        return 0;
    }
    if (c.noun == .version) {
        try stdout.print("znfsd {s}\n", .{version});
        return 0;
    }
    // Shares nothing with the daemon: no control socket or files.
    if (c.noun == .portmap) return portmapper.run(io, gpa, arena, invocation, stderr);
    const config_path = try configPath(arena, invocation.globals, environ, stderr) orelse return 2;
    // `--socket none`: no control socket; null.
    const socket: ?[]const u8 = if (invocation.globals.socket) |given|
        (if (std.mem.eql(u8, given, "none")) null else given)
    else
        try control.besideConfig(arena, config_path);
    if (socket) |path| if (path.len > control.max_path) {
        try stderr.print("znfsd: control socket {s}: longer than {d} bytes; use a shorter --socket PATH, or --socket none\n", .{ path, control.max_path });
        return 2;
    };

    if (c.noun == .serve) {
        const state_path = invocation.globals.state orelse state.defaultPath(arena, environ, libnfsd.sys.isRoot()) catch |err| {
            try stderr.print("znfsd: no state file path: {t}; use --state PATH\n", .{err});
            return 2;
        };
        var diag: durable.Diagnostic = .{};
        var saved = state.State.open(io, gpa, state_path, &diag) catch |err| switch (err) {
            error.Failed => {
                try stderr.print("znfsd: {s}\n", .{diag.message()});
                return 1;
            },
            else => return err,
        };
        defer saved.deinit();
        return daemon.serve(io, gpa, arena, invocation, &saved, config_path, socket, stderr);
    }

    // Other commands go to a running daemon, so changes apply at once.
    const sent = if (socket) |path| control.send(io, arena, path, invocation.words) catch |err| switch (err) {
        error.UntrustedSocket => {
            try stderr.print("znfsd: control socket {s} belongs to neither you nor root, and others could have put it there; refusing to use it\n", .{path});
            return 1;
        },
        error.UntrustedPeer => {
            try stderr.print("znfsd: control socket {s} is served by neither you, root, nor its owner; refusing to use it\n", .{path});
            return 1;
        },
        else => return err,
    } else null;
    if (sent) |reply| {
        try stdout.writeAll(reply.out);
        try stderr.writeAll(reply.err);
        return reply.status;
    }
    const unreached: Unreached = if (socket) |path| .{ .path = path } else .none;
    switch (c.noun) {
        .stop, .activity => {
            try stderr.print("znfsd: {t}: {f}\n", .{ c.noun, unreached });
            return 1;
        },
        // Locks and mount records live in the daemon: without it, there
        // are none.
        .lock, .mount => switch (c.verb.?) {
            .list => {
                if (c.args.len > 1) {
                    try stderr.print("znfsd: usage: znfsd {t} list [PATH]\n", .{c.noun});
                    return 2;
                }
                return 0;
            },
            else => {
                try stderr.print("znfsd: {t}: needs the running daemon; {f}\n", .{ c.noun, unreached });
                return 1;
            },
        },
        .@"export", .group, .map => {
            const ctx: commands.Context = .{ .io = io, .config = config_path, .arena = arena, .out = stdout, .err = stderr };
            return commands.run(ctx, c.noun, c.verb.?, c.args);
        },
        .help, .version, .serve, .portmap => unreachable,
    }
}

/// Why a command reached no daemon, for its error message.
const Unreached = union(enum) {
    /// `--socket none`.
    none,
    /// No daemon answers at this socket path.
    path: []const u8,

    pub fn format(u: Unreached, w: *Io.Writer) Io.Writer.Error!void {
        switch (u) {
            .none => try w.writeAll("--socket none reaches no daemon"),
            .path => |p| try w.print("no daemon answers at {s}", .{p}),
        }
    }
};

/// The config file's path: `--config`, else the default.
fn configPath(arena: std.mem.Allocator, globals: cli.Globals, environ: *const std.process.Environ.Map, stderr: *Io.Writer) !?[]const u8 {
    return globals.config orelse config.defaultPath(arena, environ, libnfsd.sys.isRoot()) catch |err| {
        try stderr.print("znfsd: no config file path: {t}; use --config PATH\n", .{err});
        return null;
    };
}

test "without the daemon, lock and mount lists are empty and their del fails" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const socket = "/nonexistent/skynet.sock";
    try std.testing.expectEqual(0, try run(std.testing.io, std.testing.allocator, arena, &environ, &.{ "--config", "/nonexistent/skynet.conf", "--socket", socket, "lock", "list" }, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("", out.written());
    try std.testing.expectEqualStrings("", err.written());
    try std.testing.expectEqual(1, try run(std.testing.io, std.testing.allocator, arena, &environ, &.{ "--config", "/nonexistent/skynet.conf", "--socket", socket, "lock", "del", "art" }, &out.writer, &err.writer));
    try std.testing.expectEqual(0, try run(std.testing.io, std.testing.allocator, arena, &environ, &.{ "--config", "/nonexistent/skynet.conf", "--socket", socket, "mount", "list" }, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("", out.written());
    try std.testing.expectEqual(1, try run(std.testing.io, std.testing.allocator, arena, &environ, &.{ "--config", "/nonexistent/skynet.conf", "--socket", socket, "mount", "del", "art" }, &out.writer, &err.writer));
    try std.testing.expectStringEndsWith(err.written(), "znfsd: mount: needs the running daemon; no daemon answers at /nonexistent/skynet.sock\n");
}

test "failures exit 1, and usage errors 2 with the command's synopsis" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const io = std.testing.io;
    try std.testing.expectEqual(2, try runReporting(io, std.testing.allocator, arena, &environ, &.{ "--config", "/nonexistent/hal.conf", "stop", "now" }, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("znfsd: this command takes no arguments\nusage: znfsd stop\n", err.written());

    // Out of memory parsing: a failure, not a usage error.
    err.clearRetainingCapacity();
    var failing: std.testing.FailingAllocator = .init(arena, .{ .fail_index = 0 });
    try std.testing.expectEqual(1, try runReporting(io, std.testing.allocator, failing.allocator(), &environ, &.{ "--bind", "::1", "stop" }, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("znfsd: OutOfMemory\n", err.written());
}

test "the control socket defaults to the config file's path plus .sock" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    try std.testing.expectEqual(1, try run(std.testing.io, std.testing.allocator, arena, &environ, &.{ "--config", "/nonexistent/hal.conf", "stop" }, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("znfsd: stop: no daemon answers at /nonexistent/hal.conf.sock\n", err.written());
    // Too long once `.sock` is added: refused, not run without a socket.
    err.clearRetainingCapacity();
    const config_path = try std.fmt.allocPrint(arena, "/{s}", .{@as([control.max_path - 5]u8, @splat('a'))});
    try std.testing.expectEqual(2, try run(std.testing.io, std.testing.allocator, arena, &environ, &.{ "--config", config_path, "stop" }, &out.writer, &err.writer));
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "or --socket none") != null);
}

test "--socket none reaches no daemon, and commands edit the config file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const config_path = try std.fmt.allocPrint(arena, "{s}/znfsd.conf", .{dir});
    var environ: std.process.Environ.Map = .init(arena);
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    try std.testing.expectEqual(1, try run(io, std.testing.allocator, arena, &environ, &.{ "--socket", "none", "--config", config_path, "activity" }, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("znfsd: activity: --socket none reaches no daemon\n", err.written());
    err.clearRetainingCapacity();
    try std.testing.expectEqual(0, try run(io, std.testing.allocator, arena, &environ, &.{ "--socket", "none", "--config", config_path, "export", "add", dir, "*" }, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("", err.written());
    const text = try tmp.dir.readFileAlloc(io, "znfsd.conf", arena, .limited(4096));
    try std.testing.expect(std.mem.indexOf(u8, text, "export ") != null);
}

test "a socket path too long is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const socket = try std.fmt.allocPrint(arena, "/{s}", .{@as([control.max_path]u8, @splat('a'))});
    try std.testing.expectEqual(2, try run(std.testing.io, std.testing.allocator, arena, &environ, &.{ "--config", "/nonexistent/skynet.conf", "--socket", socket, "stop" }, &out.writer, &err.writer));
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "longer than") != null);
}

test {
    _ = cli;
    _ = @import("ephemeral.zig");
    _ = config;
    _ = durable;
    _ = state;
    _ = commands;
    _ = control;
    _ = daemon;
    _ = portmapper;
    _ = @import("activity.zig");
}
