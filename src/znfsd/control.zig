//! The control socket: commands sent to a running daemon.
//!
//! A request is a command's words: a count, then each word's length and
//! bytes. A reply is the exit status, then the output and the error text,
//! each with its length. Integers are big-endian u32s; one request per
//! connection.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const sys = @import("libnfsd").sys;
const durable = @import("durable.zig");

const log = std.log.scoped(.znfsd);

/// The largest request or reply part.
const max_part = 16 * 1024 * 1024;

/// How long a peer has to send its request, and then to take the reply,
/// so a silent one can't hold up every other command.
pub const default_deadline: Io.Duration = .fromSeconds(5);

/// The longest socket path: `sockaddr_un`'s, less its terminating NUL
/// (103 bytes on macOS, 107 on Linux). std's conversion asserts a path
/// fits rather than refusing it, so every path is checked first.
pub const max_path = @typeInfo(@FieldType(std.c.sockaddr.un, "path")).array.len - 1;

/// A socket path checked to fit, with its NUL.
const Path = struct {
    buf: [max_path + 1]u8,
    len: usize,

    fn init(path: []const u8) error{PathTooLong}!Path {
        if (path.len > max_path) return error.PathTooLong;
        var p: Path = .{ .buf = undefined, .len = path.len };
        @memcpy(p.buf[0..path.len], path);
        p.buf[path.len] = 0;
        return p;
    }

    fn z(p: *const Path) [:0]const u8 {
        return p.buf[0..p.len :0];
    }

    /// The last component, relative to the directory holding it.
    fn name(p: *const Path) [:0]const u8 {
        const z_ = p.z();
        return z_[if (std.mem.lastIndexOfScalar(u8, z_, '/')) |slash| slash + 1 else 0.. :0];
    }

    fn address(p: *const Path) net.UnixAddress {
        return .{ .path = p.buf[0..p.len] };
    }
};

/// The default socket path: the config file's, plus `.sock`, so the
/// socket lives with the file it applies, in a directory that's the
/// daemon's (and, under `--run-as`, becomes its user's).
pub fn besideConfig(arena: std.mem.Allocator, config_path: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{s}.sock", .{config_path});
}

pub const Reply = struct {
    status: u8,
    out: []const u8,
    err: []const u8,
};

/// Sends `words` to the daemon at `path`; null when no daemon answers.
/// Refuses a path past `max_path` with `error.PathTooLong`, a socket
/// someone else could have put there with `error.UntrustedSocket`, and a
/// peer the socket doesn't vouch for with `error.UntrustedPeer`.
pub fn send(io: Io, arena: std.mem.Allocator, path: []const u8, words: []const []const u8) !?Reply {
    const p: Path = try .init(path);
    var socket: sys.Attr = undefined;
    if (sys.lstat(p.z(), &socket) != .SUCCESS or socket.mode & std.c.S.IFMT != std.c.S.IFSOCK) return null;
    const trust: Trust = .of(std.c.geteuid(), socket, dirAttr(path));
    if (!trust.admits(socket.uid)) return error.UntrustedSocket;
    const stream = p.address().connect(io) catch return null;
    defer stream.close(io);
    if (!trust.admits(peerUid(stream) orelse return error.UntrustedPeer)) return error.UntrustedPeer;

    var write_buf: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    const w = &writer.interface;
    try w.writeInt(u32, @intCast(words.len), .big);
    for (words) |word| {
        try w.writeInt(u32, @intCast(word.len), .big);
        try w.writeAll(word);
    }
    try w.flush();

    var read_buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;
    const status = try r.takeInt(u32, .big);
    return .{ .status = @intCast(@min(status, 255)), .out = try readPart(r, arena), .err = try readPart(r, arena) };
}

/// Whom a command trusts to be the daemon: itself, root, and the socket's
/// owner if the socket's directory is its own, root's, or that owner's,
/// and others can't write it (its group trusted, as its owner chose), so
/// only they could have put it there. A daemon run with --run-as hands its
/// user the socket and the config file's directory holding it; whoever
/// owns that directory can rewrite the config file, which commands trust
/// anyway. Anything else could be a socket planted to pass for the daemon.
const Trust = struct {
    self: u32,
    owner: ?u32,

    fn of(self: u32, socket: sys.Attr, dir: ?sys.Attr) Trust {
        const d = dir orelse return .{ .self = self, .owner = null };
        const safe = (d.uid == self or d.uid == 0 or d.uid == socket.uid) and d.mode & 0o002 == 0;
        return .{ .self = self, .owner = if (safe) socket.uid else null };
    }

    fn admits(t: Trust, uid: u32) bool {
        return uid == t.self or uid == 0 or uid == t.owner;
    }
};

/// The attributes of the directory holding `path`, following links to it.
fn dirAttr(path: []const u8) ?sys.Attr {
    const fd = openDir(path) orelse return null;
    defer sys.closeFd(fd);
    var attr: sys.Attr = undefined;
    return if (sys.fstat(fd, &attr) == .SUCCESS) attr else null;
}

/// Opens the directory holding `path`, following links to it.
fn openDir(path: []const u8) ?sys.Fd {
    var buf: [max_path + 1]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&buf, "{s}", .{std.fs.path.dirname(path) orelse "."}, 0) catch return null;
    const fd = std.c.open(dir, .{ .DIRECTORY = true, .CLOEXEC = true }, @as(std.c.mode_t, 0));
    return if (fd < 0) null else fd;
}

/// The effective UID of the process at the other end of `stream`, as of
/// its `connect` or `listen`: `getpeereid` on macOS, `SO_PEERCRED` on Linux.
fn peerUid(stream: net.Stream) ?u32 {
    const fd = stream.socket.handle;
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };
            var cred: Ucred = undefined;
            var len: std.c.socklen_t = @sizeOf(Ucred);
            if (std.c.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, &cred, &len) != 0) return null;
            return cred.uid;
        },
        else => {
            var uid: std.c.uid_t = undefined;
            var gid: std.c.gid_t = undefined;
            if (getpeereid(fd, &uid, &gid) != 0) return null;
            return uid;
        },
    }
}

extern "c" fn getpeereid(fd: std.c.fd_t, euid: *std.c.uid_t, egid: *std.c.gid_t) c_int;

fn readPart(r: *Io.Reader, arena: std.mem.Allocator) ![]const u8 {
    const len = try r.takeInt(u32, .big);
    if (len > max_part) return error.TooLong;
    const buf = try arena.alloc(u8, len);
    try r.readSliceAll(buf);
    return buf;
}

/// Runs one command for the daemon, writing to `out` and `err`. It runs
/// shielded from cancelation, so a command is never left half done.
pub const Handler = struct {
    ptr: *anyopaque,
    handle: *const fn (ptr: *anyopaque, arena: std.mem.Allocator, words: []const []const u8, out: *Io.Writer, err: *Io.Writer) Answer,
};

/// A command's exit status, and what the server does once it's replied.
pub const Answer = struct {
    status: u8,
    then: Then = .serve_on,
};

pub const Then = enum {
    /// Waits for the next command.
    serve_on,
    /// Returns from `serve`, the reply written, so the daemon can stop
    /// with its `stop` answered.
    stop,
};

pub const ListenError = error{ InUse, PathTooLong, NotSocket } || net.UnixAddress.ListenError;

/// A listening control socket, with what it takes to remove only its own
/// file when done.
pub const Listener = struct {
    server: net.Server,
    path: Path,
    /// The socket file's directory, held open so a later change to the
    /// path's directories can't aim the removal elsewhere; null if it
    /// couldn't be opened, and then nothing is removed.
    dir: ?sys.Fd,
    /// The socket file's device and inode, as bound.
    dev: u64,
    ino: u64,

    /// Takes `dir`, recording the file just bound in it; another's file,
    /// swapped in already, could only be swapped by someone who could
    /// remove it anyway.
    fn bound(server: net.Server, path: Path, dir: ?sys.Fd) Listener {
        var l: Listener = .{ .server = server, .path = path, .dir = dir, .dev = 0, .ino = 0 };
        var attr: sys.Attr = undefined;
        if (dir) |d| if (sys.statAt(d, path.name(), &attr) == .SUCCESS) {
            l.dev = attr.dev;
            l.ino = attr.ino;
        } else {
            sys.closeFd(d);
            l.dir = null;
        };
        return l;
    }

    /// Stops listening and removes the socket file, only if it's still the
    /// one bound: one swapped in meanwhile is left alone.
    pub fn close(l: *Listener, io: Io) void {
        l.server.deinit(io);
        const dir = l.dir orelse return;
        defer sys.closeFd(dir);
        const name = l.path.name();
        var attr: sys.Attr = undefined;
        if (sys.statAt(dir, name, &attr) == .SUCCESS and attr.dev == l.dev and attr.ino == l.ino)
            _ = sys.unlinkIn(dir, name);
    }
};

/// Listens at `path`, replacing a stale socket but not a live daemon's,
/// nor anything else there, with mode 0600.
///
/// Binding comes first, so nothing is removed unless something is there.
/// What is there is then checked and removed through its directory, opened
/// once, so a path whose directories change between can't aim the removal
/// elsewhere; within that directory, only someone who may write it can
/// swap the entry, and they could remove what they swap in themselves.
/// Checking, removing, and binding again hold `PATH.lock` (`durable`'s
/// lock), so of two daemons finding one stale socket, the second finds the
/// first's rather than removing it; one waiting past `durable.lock_wait`
/// is taken for another daemon starting.
pub fn listen(io: Io, path: []const u8) ListenError!Listener {
    return listenWaiting(io, path, durable.lock_wait);
}

fn listenWaiting(io: Io, path: []const u8, wait: Io.Duration) ListenError!Listener {
    const p: Path = try .init(path);
    const address = p.address();
    // Only the owner may connect, from the moment the socket exists.
    const old = std.c.umask(0o177);
    defer _ = std.c.umask(old);
    if (address.listen(io, .{})) |server| return .bound(server, p, openDir(path)) else |err| if (err != error.AddressInUse) return err;

    const dir = openDir(path) orelse return error.AccessDenied;
    errdefer sys.closeFd(dir);
    const name = p.name();
    var claim: durable.File = .{ .dir = dir, .path = path, .name = name };
    var diag: durable.Diagnostic = .{};
    claim.lock(io, wait, &diag) catch |err| return switch (err) {
        error.Busy => error.InUse,
        error.Failed, error.OutOfMemory => error.AccessDenied,
    };
    defer claim.unlock();
    var attr: sys.Attr = undefined;
    switch (sys.statAt(dir, name, &attr)) {
        .SUCCESS => {
            // Connecting to anything but a socket is refused, and on macOS
            // fails as a bug in `std.Io.Threaded`.
            if (attr.mode & std.c.S.IFMT != std.c.S.IFSOCK) return error.NotSocket;
            if (address.connect(io)) |stream| {
                stream.close(io);
                return error.InUse;
            } else |_| {}
            _ = sys.unlinkIn(dir, name);
        },
        .NOENT => {},
        else => return error.AccessDenied,
    }
    // Taken again meanwhile: another daemon starting.
    const server = address.listen(io, .{}) catch |err| return if (err == error.AddressInUse) error.InUse else err;
    return .bound(server, p, dir);
}

/// Answers requests on `server`, one at a time, giving each peer
/// `deadline` to send its request and then to take the reply, until
/// canceled or a command answers `.stop`, returning once its reply is
/// written.
pub fn serve(io: Io, gpa: std.mem.Allocator, server: *net.Server, handler: Handler, deadline: Io.Duration) Io.Cancelable!void {
    while (true) {
        const stream = server.accept(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                log.warn("control accept: {t}", .{err});
                continue;
            },
        };
        defer stream.close(io);
        // Only the daemon's own user, or root, may command it, whatever
        // the socket's mode has become.
        const peer = peerUid(stream);
        if (peer == null or (peer.? != 0 and peer.? != std.c.geteuid())) {
            log.warn("control: refused a peer running as uid {?d}", .{peer});
            continue;
        }
        const then = answer(io, gpa, stream, handler, deadline) catch |err| switch (err) {
            // Ends the server, not just this request: swallowed, it would
            // leave the server waiting in `accept` for good, as a
            // cancelation is reported once.
            error.Canceled => return error.Canceled,
            // A connection closed without a request is another daemon's
            // check for this one, not an error.
            error.EndOfStream => continue,
            else => {
                log.warn("control request: {t}", .{err});
                continue;
            },
        };
        switch (then) {
            .serve_on => {},
            .stop => return,
        }
    }
}

// An allocator may wait on a cancelable lock and drop the cancelation
// (`DebugAllocator`'s stack traces do, on macOS), after which `std.Io`
// makes every wait uncancelable, leaving `serve` in `accept` for good, so
// `answer` allocates and frees with cancelation blocked: its arena through
// `Uncancelable`, and the watchdog's task, which `Io` allocates, in
// `startWatchdog` and `stopWatchdog`. Needless from the Zig release after
// 0.17.1, which has https://codeberg.org/ziglang/zig/pulls/36010.

/// `child`, with cancelation blocked in each call.
const Uncancelable = struct {
    io: Io,
    child: std.mem.Allocator,

    fn allocator(u: *Uncancelable) std.mem.Allocator {
        return .{ .ptr = u, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const u: *Uncancelable = @ptrCast(@alignCast(ptr));
        const protection = u.io.swapCancelProtection(.blocked);
        defer _ = u.io.swapCancelProtection(protection);
        return u.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const u: *Uncancelable = @ptrCast(@alignCast(ptr));
        const protection = u.io.swapCancelProtection(.blocked);
        defer _ = u.io.swapCancelProtection(protection);
        return u.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const u: *Uncancelable = @ptrCast(@alignCast(ptr));
        const protection = u.io.swapCancelProtection(.blocked);
        defer _ = u.io.swapCancelProtection(protection);
        return u.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const u: *Uncancelable = @ptrCast(@alignCast(ptr));
        const protection = u.io.swapCancelProtection(.blocked);
        defer _ = u.io.swapCancelProtection(protection);
        u.child.rawFree(memory, alignment, ret_addr);
    }
};

const Watchdog = Io.Future(Io.Cancelable!void);

fn startWatchdog(io: Io, stream: net.Stream, deadline: Io.Duration) Io.ConcurrentError!Watchdog {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    return io.concurrent(watchdog, .{ io, stream, deadline });
}

fn stopWatchdog(io: Io, timer: *Watchdog) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    timer.cancel(io) catch {};
}

fn answer(io: Io, gpa: std.mem.Allocator, stream: net.Stream, handler: Handler, deadline: Io.Duration) !Then {
    var uncancelable: Uncancelable = .{ .io = io, .child = gpa };
    var arena_state: std.heap.ArenaAllocator = .init(uncancelable.allocator());
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const words = words: {
        var timer = try startWatchdog(io, stream, deadline);
        defer stopWatchdog(io, &timer);
        var read_buf: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        // The stream's own error, cancelation included, hides behind
        // the interface's ReadFailed.
        break :words readRequest(&reader.interface, arena) catch |err| return if (reader.err) |e| e else err;
    };

    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const reply = reply: {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        break :reply handler.handle(handler.ptr, arena, words, &out.writer, &err.writer);
    };

    var timer = try startWatchdog(io, stream, deadline);
    defer stopWatchdog(io, &timer);
    var write_buf: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    writeReply(&writer.interface, reply.status, &.{ out.written(), err.written() }) catch |e| return writer.err orelse e;
    return reply.then;
}

fn readRequest(r: *Io.Reader, arena: std.mem.Allocator) ![]const []const u8 {
    const count = try r.takeInt(u32, .big);
    if (count > 4096) return error.TooLong;
    const words = try arena.alloc([]const u8, count);
    for (words) |*word| word.* = try readPart(r, arena);
    return words;
}

fn writeReply(w: *Io.Writer, status: u8, parts: []const []const u8) Io.Writer.Error!void {
    try w.writeInt(u32, status, .big);
    for (parts) |part| {
        try w.writeInt(u32, @intCast(part.len), .big);
        try w.writeAll(part);
    }
    try w.flush();
}

/// Shuts `stream` down once `deadline` passes, unless canceled first,
/// ending any read or write waiting on it.
fn watchdog(io: Io, stream: net.Stream, deadline: Io.Duration) Io.Cancelable!void {
    try io.sleep(deadline, .awake);
    stream.shutdown(io, .both) catch {};
}

const testing = std.testing;

test "send a command to a listening daemon" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var path_buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/c.sock", .{dir});

    const Echo = struct {
        fn handle(ptr: *anyopaque, arena: std.mem.Allocator, words: []const []const u8, out: *Io.Writer, err: *Io.Writer) Answer {
            _ = .{ ptr, arena };
            for (words) |word| out.print("{s};", .{word}) catch {};
            err.writeAll("hal") catch {};
            return .{ .status = 3 };
        }
    };
    var dummy: u8 = 0;
    var listener = try listen(io, path);
    defer listener.close(io);
    try testing.expectError(error.InUse, listen(io, path));
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, serve, .{ io, testing.allocator, &listener.server, Handler{ .ptr = &dummy, .handle = Echo.handle }, Io.Duration.fromMilliseconds(500) });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const reply = (try send(io, arena_state.allocator(), path, &.{ "export", "list" })).?;
    try testing.expectEqual(3, reply.status);
    try testing.expectEqualStrings("export;list;", reply.out);
    try testing.expectEqualStrings("hal", reply.err);

    try testing.expectEqual(null, try send(io, arena_state.allocator(), "/nonexistent/skynet.sock", &.{"stop"}));

    // A peer that never sends a request is dropped, and others answered.
    const address = try net.UnixAddress.init(path);
    const silent = try address.connect(io);
    defer silent.close(io);
    const again = (try send(io, arena_state.allocator(), path, &.{"stop"})).?;
    try testing.expectEqualStrings("stop;", again.out);
}

test "a command answered with stop gets its reply, then serve returns" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var path_buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/c.sock", .{dir});

    const Stop = struct {
        fn handle(ptr: *anyopaque, arena: std.mem.Allocator, words: []const []const u8, out: *Io.Writer, err: *Io.Writer) Answer {
            _ = .{ ptr, arena, err };
            out.writeAll("stopping") catch {};
            return .{ .status = 0, .then = if (std.mem.eql(u8, words[0], "stop")) .stop else .serve_on };
        }
    };
    var dummy: u8 = 0;
    var listener = try listen(io, path);
    defer listener.close(io);
    var server = try io.concurrent(serve, .{ io, testing.allocator, &listener.server, Handler{ .ptr = &dummy, .handle = Stop.handle }, Io.Duration.fromSeconds(60) });
    defer server.cancel(io) catch {};

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    _ = (try send(io, arena_state.allocator(), path, &.{"activity"})).?;
    const reply = (try send(io, arena_state.allocator(), path, &.{"stop"})).?;
    try testing.expectEqual(0, reply.status);
    try testing.expectEqualStrings("stopping", reply.out);
    // Returned on its own, not canceled.
    try server.await(io);
}

test "canceled while writing a reply, serve returns Canceled" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var path_buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/c.sock", .{dir});

    // A reply far past the socket's buffer, never read, so writing it
    // waits until canceled.
    const Large = struct {
        answered: Io.Event = .unset,
        io: Io,

        fn handle(ptr: *anyopaque, arena: std.mem.Allocator, words: []const []const u8, out: *Io.Writer, err: *Io.Writer) Answer {
            _ = .{ arena, words, err };
            const l: *@This() = @ptrCast(@alignCast(ptr));
            out.splatByteAll('x', 8 * 1024 * 1024) catch {};
            l.answered.set(l.io);
            return .{ .status = 0 };
        }
    };
    var large: Large = .{ .io = io };
    var listener = try listen(io, path);
    defer listener.close(io);
    var server = try io.concurrent(serve, .{ io, testing.allocator, &listener.server, Handler{ .ptr = &large, .handle = Large.handle }, Io.Duration.fromSeconds(60) });
    defer server.cancel(io) catch {};

    const p: Path = try .init(path);
    const stream = try p.address().connect(io);
    defer stream.close(io);
    var write_buf: [64]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeInt(u32, 1, .big);
    try writer.interface.writeInt(u32, 3, .big);
    try writer.interface.writeAll("hal");
    try writer.interface.flush();
    try large.answered.wait(io);
    try testing.expectError(error.Canceled, server.cancel(io));
}

/// An allocator that, once armed, waits a while in its next allocation or
/// free, swallowing a cancelation, as `DebugAllocator` can on macOS in Zig
/// 0.17.1 (see `libnfsd.server`'s `Slot`).
const Swallowing = struct {
    io: Io = undefined,
    child: std.mem.Allocator,
    armed: std.atomic.Value(bool) = .init(false),
    entered: Io.Event = .unset,

    fn allocator(s: *Swallowing) std.mem.Allocator {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn swallow(s: *Swallowing) void {
        if (!s.armed.swap(false, .acq_rel)) return;
        s.entered.set(s.io);
        s.io.sleep(.fromMilliseconds(100), .awake) catch {};
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const s: *Swallowing = @ptrCast(@alignCast(ptr));
        s.swallow();
        return s.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const s: *Swallowing = @ptrCast(@alignCast(ptr));
        return s.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const s: *Swallowing = @ptrCast(@alignCast(ptr));
        return s.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const s: *Swallowing = @ptrCast(@alignCast(ptr));
        s.swallow();
        s.child.rawFree(memory, alignment, ret_addr);
    }
};

/// Cancels `serve` while a request's allocation swallows the cancelation,
/// in the `Io`'s allocator (the watchdog's task) or `serve`'s, and fails
/// unless it ends soon after, rather than waiting in `accept` for good.
fn expectCanceledWhileAllocating(swallower: enum { io, gpa }) !void {
    var swallowing: Swallowing = .{ .child = testing.allocator };
    var threaded: Io.Threaded = .init(if (swallower == .io) swallowing.allocator() else testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    swallowing.io = io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var path_buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/c.sock", .{dir});

    const Echo = struct {
        fn handle(ptr: *anyopaque, arena: std.mem.Allocator, words: []const []const u8, out: *Io.Writer, err: *Io.Writer) Answer {
            _ = .{ ptr, arena, words, err };
            out.writeAll("hal") catch {};
            return .{ .status = 0 };
        }
    };
    const Canceler = struct {
        fn run(io_: Io, f: *Io.Future(Io.Cancelable!void), entered: *Io.Event, done: *Io.Event) void {
            entered.waitUncancelable(io_);
            f.cancel(io_) catch {};
            done.set(io_);
        }
    };
    var dummy: u8 = 0;
    var listener = try listen(io, path);
    defer listener.close(io);
    const gpa = if (swallower == .gpa) swallowing.allocator() else testing.allocator;
    var serving = try io.concurrent(serve, .{ io, gpa, &listener.server, Handler{ .ptr = &dummy, .handle = Echo.handle }, Io.Duration.fromSeconds(5) });
    var done: Io.Event = .unset;
    var canceler = try io.concurrent(Canceler.run, .{ io, &serving, &swallowing.entered, &done });
    swallowing.armed.store(true, .release);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    // Answered or not, as the cancelation lands mid-request.
    _ = send(io, arena_state.allocator(), path, &.{"activity"}) catch null;
    done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch |err| switch (err) {
        // Unrecoverable: the server would never end, nor the test.
        error.Timeout => @panic("serve went on after its cancelation"),
        error.Canceled => return error.Canceled,
    };
    canceler.await(io);
}

test "canceled while its task's allocator swallows it, serve returns" {
    try expectCanceledWhileAllocating(.io);
}

test "canceled while serve's allocator swallows it, serve returns" {
    try expectCanceledWhileAllocating(.gpa);
}

test "paths too long for a socket address are refused" {
    const io = testing.io;
    var buf: [net.UnixAddress.max_len + 2]u8 = @splat('a');
    buf[0] = '/';
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    // Each length past ours, up to one past std's own limit.
    for (max_path + 1..buf.len + 1) |len| {
        try testing.expectError(error.PathTooLong, listen(io, buf[0..len]));
        try testing.expectError(error.PathTooLong, send(io, arena_state.allocator(), buf[0..len], &.{"stop"}));
    }
}

test "commands trust only themselves, root, and sockets only they could have put there" {
    var socket = std.mem.zeroes(sys.Attr);
    socket.uid = 666;
    var dir = std.mem.zeroes(sys.Attr);
    dir.uid = 0;
    dir.mode = std.c.S.IFDIR | 0o775;
    // A --run-as daemon's socket in a directory of root's.
    const run_as: Trust = .of(0, socket, dir);
    try testing.expect(run_as.admits(666));
    try testing.expect(run_as.admits(0));
    try testing.expect(!run_as.admits(667));
    // A socket planted in /tmp, or in a directory others can write.
    dir.mode = std.c.S.IFDIR | 0o1777;
    const planted: Trust = .of(501, socket, dir);
    try testing.expect(!planted.admits(666));
    try testing.expect(planted.admits(501));
    try testing.expect(planted.admits(0));
    // Beside the config file, in the directory --run-as gave its user.
    dir.uid = 666;
    dir.mode = std.c.S.IFDIR | 0o755;
    try testing.expect(Trust.of(0, socket, dir).admits(666));
    dir.mode = std.c.S.IFDIR | 0o757;
    try testing.expect(!Trust.of(0, socket, dir).admits(666));
    // In a third user's directory.
    dir.uid = 667;
    dir.mode = std.c.S.IFDIR | 0o755;
    try testing.expect(!Trust.of(501, socket, dir).admits(666));
    try testing.expect(!Trust.of(501, socket, null).admits(666));
}

test "each end of the control socket knows the other's user" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var path_buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/c.sock", .{dir});
    var listener = try listen(io, path);
    defer listener.close(io);
    const p: Path = try .init(path);
    const client = try p.address().connect(io);
    defer client.close(io);
    const accepted = try listener.server.accept(io);
    defer accepted.close(io);
    try testing.expectEqual(std.c.geteuid(), peerUid(client));
    try testing.expectEqual(std.c.geteuid(), peerUid(accepted));
    try testing.expectEqual(std.c.geteuid(), dirAttr(path).?.uid);
}

test "listen replaces only a socket" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var path_buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/c.sock", .{dir});
    try tmp.dir.writeFile(io, .{ .sub_path = "c.sock", .data = "hal" });
    try testing.expectError(error.NotSocket, listen(io, path));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqual(null, try send(io, arena_state.allocator(), path, &.{"stop"}));
    try tmp.dir.deleteFile(io, "c.sock");

    // Nor through a link, even to a stale socket.
    try tmp.dir.symLink(io, "s.sock", "c.sock", .{});
    var stale_buf: [300]u8 = undefined;
    var target = try listen(io, try std.fmt.bufPrint(&stale_buf, "{s}/s.sock", .{dir}));
    abandon(&target, io);
    try testing.expectError(error.NotSocket, listen(io, path));
    _ = try tmp.dir.statFile(io, "s.sock", .{ .follow_symlinks = false });
    try tmp.dir.deleteFile(io, "c.sock");

    // A stale socket, nobody answering on it, is replaced.
    var stale = try listen(io, path);
    abandon(&stale, io);
    var server = try listen(io, path);
    server.close(io);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "c.sock", .{ .follow_symlinks = false }));
}

test "a stale socket is claimed under its lock, so two daemons can't both claim it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var path_buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/c.sock", .{dir});
    var stale = try listen(io, path);
    abandon(&stale, io);

    // Another daemon, claiming it meanwhile, holds the lock: this one
    // waits, then takes it for another daemon starting, and leaves the
    // socket alone.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: durable.Diagnostic = .{};
    var other: durable.File = try .open(io, arena_state.allocator(), path, .existing, &diag);
    try other.lock(io, .fromSeconds(1), &diag);
    const before = try tmp.dir.statFile(io, "c.sock", .{ .follow_symlinks = false });
    try testing.expectError(error.InUse, listenWaiting(io, path, .fromMilliseconds(100)));
    const after = try tmp.dir.statFile(io, "c.sock", .{ .follow_symlinks = false });
    try testing.expectEqual(before.inode, after.inode);

    // Released, it's claimed.
    other.close();
    var server = try listenWaiting(io, path, .fromMilliseconds(100));
    server.close(io);
}

test "closing removes only the socket file bound" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var path_buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/c.sock", .{dir});
    var listener = try listen(io, path);
    try tmp.dir.rename("c.sock", tmp.dir, "old.sock", io);
    try tmp.dir.writeFile(io, .{ .sub_path = "c.sock", .data = "hal" });
    listener.close(io);
    _ = try tmp.dir.statFile(io, "c.sock", .{});
}

/// Stops listening and leaves the socket file, as a daemon that crashed.
fn abandon(l: *Listener, io: Io) void {
    l.server.deinit(io);
    if (l.dir) |d| sys.closeFd(d);
}
