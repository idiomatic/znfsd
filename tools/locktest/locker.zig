//! locker: takes an fcntl write lock on a file, waiting for it (F_SETLKW),
//! holds it for some seconds, then exits, logging when it started, got the
//! lock, and let it go, so two of them time a blocked lock's grant.
//!
//! Usage: locker PATH SECONDS LOG
//!
//! PATH is opened, or created if missing; LOG is replaced, each line flushed as it's
//! written: `start`, `acquired` (with the wait), and `released`, each with
//! the wall-clock time in seconds since the epoch, to compare with a
//! server's capture.

const std = @import("std");
const Io = std.Io;
const c = std.c;

const usage = "usage: locker PATH SECONDS LOG\n";

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) {
        try Io.File.stderr().writeStreamingAll(io, usage);
        return 2;
    }
    const seconds = std.fmt.parseUnsigned(u32, args[2], 10) catch {
        try Io.File.stderr().writeStreamingAll(io, usage);
        return 2;
    };

    const log = try Io.Dir.cwd().createFile(io, args[3], .{});
    defer log.close(io);
    var log_buffer: [256]u8 = undefined;
    var log_writer: Io.File.Writer = .initStreaming(log, io, &log_buffer);
    const out = &log_writer.interface;

    const start = Io.Clock.real.now(io);
    try out.print("start {f}\n", .{fmtTime(start)});
    try out.flush();

    // Read and write, as a write lock needs a descriptor open for writing.
    // An existing file opens without O_CREAT, which Linux refuses for
    // another user's file in a sticky directory (fs.protected_regular).
    const file = Io.Dir.cwd().openFile(io, args[1], .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => try Io.Dir.cwd().createFile(io, args[1], .{ .read = true, .truncate = false }),
        else => return err,
    };
    defer file.close(io);

    var lock: c.Flock = std.mem.zeroes(c.Flock);
    lock.type = c.F.WRLCK;
    lock.whence = 0; // SEEK_SET; start 0 and len 0 cover the whole file.
    while (c.fcntl(file.handle, c.F.SETLKW, &lock) != 0) {
        const err = c.errno(@as(c_int, -1));
        if (err == .INTR) continue;
        try out.print("error fcntl {t}\n", .{err});
        try out.flush();
        return 1;
    }

    const acquired = Io.Clock.real.now(io);
    try out.print("acquired {f} waited {f}\n", .{ fmtTime(acquired), fmtTime(.{ .nanoseconds = acquired.nanoseconds - start.nanoseconds }) });
    try out.flush();

    try io.sleep(.fromSeconds(seconds), .awake);

    // Closing the descriptor releases the lock, as exiting would.
    lock.type = c.F.UNLCK;
    if (c.fcntl(file.handle, c.F.SETLK, &lock) != 0) {
        try out.print("error unlock {t}\n", .{c.errno(@as(c_int, -1))});
        try out.flush();
        return 1;
    }
    try out.print("released {f}\n", .{fmtTime(Io.Clock.real.now(io))});
    try out.flush();
    return 0;
}

/// Seconds with millisecond precision.
fn fmtTime(t: Io.Timestamp) std.fmt.Alt(Io.Timestamp, formatTime) {
    return .{ .data = t };
}

fn formatTime(t: Io.Timestamp, w: *Io.Writer) Io.Writer.Error!void {
    const ms: u64 = @intCast(t.toMilliseconds());
    try w.print("{d}.{d:0>3}", .{ ms / 1000, ms % 1000 });
}
