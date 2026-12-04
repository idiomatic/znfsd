//! znfsd: the CLI daemon built on libnfsd.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const libnfsd = @import("libnfsd");
const cli = @import("cli.zig");
const dbm = @import("db.zig");
const config = @import("config.zig");
const commands = @import("commands.zig");
const control = @import("control.zig");
const daemon = @import("daemon.zig");

const usage = @embedFile("usage.txt");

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
    const status: u8 = run(io, gpa, arena, init.environ_map, args[1..], stdout, stderr) catch |err| status: {
        try stderr.print("znfsd: {t}\n", .{err});
        break :status 2;
    };
    try stdout.flush();
    try stderr.flush();
    return status;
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
    const invocation = try cli.parse(arena, args);
    const c = invocation.command;
    if (c.noun == .help) {
        try stdout.writeAll(usage);
        return 0;
    }
    const socket = invocation.globals.socket orelse control.defaultPath(arena, environ, libnfsd.sys.isRoot()) catch |err| {
        try stderr.print("znfsd: no control socket path: {t}; use --socket PATH\n", .{err});
        return 2;
    };
    if (socket.len > control.max_path) {
        try stderr.print("znfsd: control socket {s}: longer than {d} bytes; use a shorter --socket PATH\n", .{ socket, control.max_path });
        return 2;
    }

    if (c.noun == .serve) {
        const config_path = try configPath(arena, invocation.globals, environ, stderr) orelse return 2;
        var db = try openDb(io, arena, invocation.globals, environ, stderr) orelse return 1;
        defer db.close();
        return daemon.serve(io, gpa, arena, invocation, &db, config_path, socket, stderr);
    }

    // Other commands go to a running daemon, so changes apply at once.
    const sent = control.send(io, arena, socket, invocation.words) catch |err| switch (err) {
        error.UntrustedSocket => {
            try stderr.print("znfsd: control socket {s} belongs to neither you nor root, and others could have put it there; refusing to use it\n", .{socket});
            return 1;
        },
        error.UntrustedPeer => {
            try stderr.print("znfsd: control socket {s} is served by neither you, root, nor its owner; refusing to use it\n", .{socket});
            return 1;
        },
        else => return err,
    };
    if (sent) |reply| {
        try stdout.writeAll(reply.out);
        try stderr.writeAll(reply.err);
        return reply.status;
    }
    switch (c.noun) {
        .stop, .reload, .activity => {
            try stderr.print("znfsd: no daemon answers at {s}\n", .{socket});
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
                try stderr.print("znfsd: {t}: needs the running daemon; none answers at {s}\n", .{ c.noun, socket });
                return 1;
            },
        },
        .@"export", .group, .map => {
            const config_path = try configPath(arena, invocation.globals, environ, stderr) orelse return 2;
            const ctx: commands.Context = .{ .io = io, .config = config_path, .arena = arena, .out = stdout, .err = stderr };
            return commands.run(ctx, c.noun, c.verb.?, c.args);
        },
        .help, .serve => unreachable,
    }
}

/// The config file's path: `--config`, else the default.
fn configPath(arena: std.mem.Allocator, globals: cli.Globals, environ: *const std.process.Environ.Map, stderr: *Io.Writer) !?[]const u8 {
    return globals.config orelse config.defaultPath(arena, environ, libnfsd.sys.isRoot()) catch |err| {
        try stderr.print("znfsd: no config file path: {t}; use --config PATH\n", .{err});
        return null;
    };
}

/// Opens the database at `--db` or the default path, creating its
/// directory; reports failures and returns null.
fn openDb(io: Io, arena: std.mem.Allocator, globals: cli.Globals, environ: *const std.process.Environ.Map, stderr: *Io.Writer) !?dbm.Db {
    const path: [:0]const u8 = if (globals.db) |p| try arena.dupeSentinel(u8, p, 0) else dbm.defaultPath(arena, environ, libnfsd.sys.isRoot()) catch |err| {
        try stderr.print("znfsd: no database path: {t}; use --db PATH\n", .{err});
        return null;
    };
    if (std.fs.path.dirname(path)) |dir| Io.Dir.cwd().createDirPath(io, dir) catch |err| {
        try stderr.print("znfsd: {s}: {t}\n", .{ dir, err });
        return null;
    };
    // Each a file of its own, so a link can't aim writes at another file.
    for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
        const file = try std.fmt.allocPrintSentinel(arena, "{s}{s}", .{ path, suffix }, 0);
        var attr: libnfsd.sys.Attr = undefined;
        if (libnfsd.sys.lstat(file, &attr) != .SUCCESS) continue;
        if (attr.mode & std.c.S.IFMT != std.c.S.IFREG or attr.nlink != 1) {
            try stderr.print("znfsd: {s}: not a file of its own\n", .{file});
            return null;
        }
    }
    return dbm.Db.open(path) catch {
        try stderr.print("znfsd: {s}: can't open the database\n", .{path});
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
    try std.testing.expectEqual(0, try run(std.testing.io, std.testing.allocator, arena, &environ, &.{ "--socket", socket, "lock", "list" }, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("", out.written());
    try std.testing.expectEqualStrings("", err.written());
    try std.testing.expectEqual(1, try run(std.testing.io, std.testing.allocator, arena, &environ, &.{ "--socket", socket, "lock", "del", "art" }, &out.writer, &err.writer));
    try std.testing.expectEqual(0, try run(std.testing.io, std.testing.allocator, arena, &environ, &.{ "--socket", socket, "mount", "list" }, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("", out.written());
    try std.testing.expectEqual(1, try run(std.testing.io, std.testing.allocator, arena, &environ, &.{ "--socket", socket, "mount", "del", "art" }, &out.writer, &err.writer));
    try std.testing.expectStringEndsWith(err.written(), "znfsd: mount: needs the running daemon; none answers at /nonexistent/skynet.sock\n");
}

test "a socket path too long is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const socket = try std.fmt.allocPrint(arena, "/{s}", .{@as([control.max_path]u8, @splat('a'))});
    try std.testing.expectEqual(2, try run(std.testing.io, std.testing.allocator, arena, &environ, &.{ "--socket", socket, "stop" }, &out.writer, &err.writer));
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "longer than") != null);
}

test {
    _ = cli;
    _ = @import("ephemeral.zig");
    _ = dbm;
    _ = config;
    _ = @import("durable.zig");
    _ = commands;
    _ = control;
    _ = daemon;
    _ = @import("activity.zig");
    _ = @import("web.zig");
}
