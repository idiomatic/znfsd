//! znfsd: the CLI daemon built on libnfsd.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const cli = @import("cli.zig");
const arguments = @import("arguments.zig");
const daemon = @import("daemon.zig");
const portmapper = @import("portmapper.zig");
const users = @import("users.zig");
const bench = @import("bench");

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
    const status = try runReporting(io, gpa, arena, args[1..], stdout, stderr);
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
    args: []const []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) Io.Writer.Error!u8 {
    return run(io, gpa, arena, args, stdout, stderr) catch |err| {
        try stderr.print("znfsd: {t}\n", .{err});
        return 1;
    };
}

fn run(
    io: Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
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
    switch (invocation.command.noun) {
        .help => {
            try stdout.writeAll(usage);
            return 0;
        },
        .version => {
            try stdout.print("znfsd {s}\n", .{version});
            return 0;
        },
        .serve => return daemon.serve(io, gpa, arena, invocation, stderr),
        .portmap => return portmapper.run(io, gpa, arena, invocation, stderr),
        .bench => return benchCommand(io, gpa, invocation.command.args, stdout, stderr),
    }
}

/// `bench seed DIR ...` or `bench run ROOT ...`, which open nothing of
/// libnfsd's.
fn benchCommand(io: Io, gpa: std.mem.Allocator, args: []const []const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    const o = bench.Options.parse(args) catch |err| {
        try cli.writeCommandError(stderr, .bench, err);
        return 2;
    };
    const program = "znfsd " ++ version;
    var why: bench.Failure = .{};
    (switch (o.mode) {
        .seed => bench.seed(gpa, io, o, program, &why),
        .run => bench.run(gpa, io, o, program, stdout, &why),
    }) catch |err| {
        try stdout.flush();
        try stderr.print("znfsd: bench: {s}: {s}\n", .{ why.step, bench.describe(err) });
        return 1;
    };
    return 0;
}

test "failures exit 1, and usage errors 2 with the command's synopsis" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const io = std.testing.io;
    try std.testing.expectEqual(2, try runReporting(io, std.testing.allocator, arena, &.{ "help", "now" }, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("znfsd: this command takes no arguments\nusage: znfsd help\n", err.written());

    // An unknown command: the whole usage.
    err.clearRetainingCapacity();
    try std.testing.expectEqual(2, try runReporting(io, std.testing.allocator, arena, &.{"stop"}, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("znfsd: unknown command\n" ++ usage, err.written());

    // Out of memory parsing: a failure, not a usage error.
    err.clearRetainingCapacity();
    var failing: std.testing.FailingAllocator = .init(arena, .{ .fail_index = 0 });
    try std.testing.expectEqual(1, try runReporting(io, std.testing.allocator, failing.allocator(), &.{ "--bind", "::1", "serve" }, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("znfsd: OutOfMemory\n", err.written());
}

test "bench: usage errors exit 2, failures 1 naming the step" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const io = std.testing.io;
    try std.testing.expectEqual(2, try run(io, std.testing.allocator, arena, &.{ "bench", "run" }, &out.writer, &err.writer));
    try std.testing.expectStringStartsWith(err.written(), "znfsd: bench: arguments don't fit its synopsis\nusage: znfsd bench seed DIR");
    err.clearRetainingCapacity();
    try std.testing.expectEqual(1, try run(io, std.testing.allocator, arena, &.{ "bench", "run", "/nonexistent-znfsd-test" }, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("znfsd: bench: /nonexistent-znfsd-test: no such file or directory\n", err.written());
}

test "help and --version" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const io = std.testing.io;
    try std.testing.expectEqual(0, try run(io, std.testing.allocator, arena, &.{"help"}, &out.writer, &err.writer));
    try std.testing.expectEqualStrings(usage, out.written());
    out.clearRetainingCapacity();
    try std.testing.expectEqual(0, try run(io, std.testing.allocator, arena, &.{"--version"}, &out.writer, &err.writer));
    try std.testing.expectEqualStrings("znfsd " ++ version ++ "\n", out.written());
    try std.testing.expectEqualStrings("", err.written());
}

test {
    _ = cli;
    _ = arguments;
    _ = daemon;
    _ = portmapper;
    _ = users;
}
