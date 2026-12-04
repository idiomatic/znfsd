//! The config and state files: each a regular file of its own, read whole
//! and replaced whole: written to a temporary file beside it, synced,
//! renamed over it, and its directory synced, so a crash leaves the old
//! file or the new, never a mix.
//!
//! The directory's path is followed as given (an administrator's); the
//! file itself is never a link, as a replacement would turn a symbolic
//! link into a copy and leave a hard link's other names behind, and
//! `--run-as` gives the file to its user.

const std = @import("std");
const Io = std.Io;
const libnfsd = @import("libnfsd");
const sys = libnfsd.sys;

pub const Error = error{ Failed, OutOfMemory };

pub const OpenError = Error || error{
    /// The directory doesn't exist, nor was it to be created.
    Missing,
};

/// Why an operation failed, for showing.
pub const Diagnostic = struct {
    buf: [600]u8 = undefined,
    len: usize = 0,

    pub fn set(d: *Diagnostic, comptime fmt: []const u8, args: anytype) void {
        d.len = if (std.fmt.bufPrint(&d.buf, fmt, args)) |m| m.len else |_| d.buf.len;
    }

    pub fn message(d: *const Diagnostic) []const u8 {
        return d.buf[0..d.len];
    }
};

/// A system error in everyday words.
pub fn describe(e: sys.E) []const u8 {
    return switch (e) {
        .ACCES, .PERM => "permission denied",
        .NOENT => "no such file or directory",
        .NOTDIR => "a component of the path isn't a directory",
        .NOSPC, .DQUOT => "no space left",
        .ROFS => "read-only file system",
        .IO => "I/O error",
        .NAMETOOLONG => "name too long",
        .LOOP => "a symbolic link",
        else => @tagName(e),
    };
}

/// The longest file name the temporary file's suffix leaves room for.
const tmp_suffix_len = ".tmp-".len + 16;

/// A file's directory, held open, and the file's name in it.
pub const File = struct {
    dir: sys.Fd,
    /// The file's path as given, for messages.
    path: []const u8,
    name: [:0]const u8,

    /// Opens the directory holding `path`, creating it (and its parents)
    /// with `create`.
    pub fn open(io: Io, arena: std.mem.Allocator, path: []const u8, create: Create, diag: *Diagnostic) OpenError!File {
        const name = std.fs.path.basename(path);
        if (name.len == 0 or name.len + tmp_suffix_len > 255) {
            diag.set("{s}: not a file name of 1 to {d} bytes", .{ path, 255 - tmp_suffix_len });
            return error.Failed;
        }
        const dir_path = std.fs.path.dirname(path) orelse ".";
        if (create == .create) Io.Dir.cwd().createDirPath(io, dir_path) catch |err| {
            diag.set("{s}: can't be created: {t}", .{ dir_path, err });
            return error.Failed;
        };
        const dir_z = try arena.dupeSentinel(u8, dir_path, 0);
        const fd = std.c.open(dir_z, .{ .DIRECTORY = true, .CLOEXEC = true }, @as(std.c.mode_t, 0));
        if (fd < 0) {
            const e = std.posix.errno(fd);
            diag.set("{s}: {s}", .{ dir_path, describe(e) });
            return if (e == .NOENT) error.Missing else error.Failed;
        }
        return .{ .dir = fd, .path = path, .name = try arena.dupeSentinel(u8, name, 0) };
    }

    pub fn close(f: *File) void {
        sys.closeFd(f.dir);
        f.dir = -1;
    }

    pub const Create = enum { create, existing };

    /// Locks the directory for an edit, waiting for any other's to end, so
    /// edits don't lose one another's changes; closing releases it.
    pub fn lock(f: *const File, io: Io, diag: *Diagnostic) Error!void {
        const handle: Io.File = .{ .handle = f.dir, .flags = .{ .nonblocking = false } };
        handle.lock(io, .exclusive) catch |err| {
            diag.set("{s}: can't be locked for editing: {t}", .{ f.path, err });
            return error.Failed;
        };
    }

    /// The file's contents, at most `max` bytes, or null if there's none.
    pub fn read(f: *const File, arena: std.mem.Allocator, max: usize, diag: *Diagnostic) Error!?[]u8 {
        const fd = std.c.openat(f.dir, f.name, .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, @as(std.c.mode_t, 0));
        if (fd < 0) switch (std.posix.errno(fd)) {
            .NOENT => return null,
            .LOOP => return f.notOwn(diag),
            else => |e| {
                diag.set("{s}: can't be read: {s}", .{ f.path, describe(e) });
                return error.Failed;
            },
        };
        defer sys.closeFd(fd);
        var attr: sys.Attr = undefined;
        if (sys.fstat(fd, &attr) != .SUCCESS or !ownFile(attr)) return f.notOwn(diag);
        if (attr.size > max) {
            diag.set("{s}: larger than {d} bytes", .{ f.path, max });
            return error.Failed;
        }
        const out = try arena.alloc(u8, @intCast(attr.size));
        var n: usize = 0;
        const e = sys.readFd(fd, 0, out, &n);
        if (e != .SUCCESS) {
            diag.set("{s}: can't be read: {s}", .{ f.path, describe(e) });
            return error.Failed;
        }
        return out[0..n];
    }

    fn notOwn(f: *const File, diag: *Diagnostic) Error {
        diag.set("{s}: not a file of its own (a link, or not a regular file)", .{f.path});
        return error.Failed;
    }

    /// Replaces the file with `bytes`, keeping its mode and, as root, its
    /// owner; a new file gets `mode`. With `.durable`, the rename is synced
    /// too, so the new file survives a crash; `.eventual` leaves that to
    /// the file system, for changes whose loss is harmless.
    pub fn replace(f: *const File, io: Io, bytes: []const u8, mode: u32, sync: Sync, diag: *Diagnostic) Error!void {
        var keep: struct { mode: u32, uid: ?u32 = null, gid: ?u32 = null } = .{ .mode = mode };
        var attr: sys.Attr = undefined;
        switch (sys.statAt(f.dir, f.name, &attr)) {
            .SUCCESS => {
                if (!ownFile(attr)) return f.notOwn(diag);
                keep = .{ .mode = attr.mode & 0o7777, .uid = attr.uid, .gid = attr.gid };
            },
            .NOENT => {},
            else => |e| {
                diag.set("{s}: {s}", .{ f.path, describe(e) });
                return error.Failed;
            },
        }

        var tmp_buf: [256]u8 = undefined;
        var random: [8]u8 = undefined;
        io.random(&random);
        const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.tmp-{x}", .{ f.name, random }, 0) catch unreachable;
        var fd: sys.Fd = undefined;
        var e = sys.createIn(f.dir, tmp, 0o600, &fd);
        if (e != .SUCCESS) {
            diag.set("{s}: can't be written: {s}", .{ f.path, describe(e) });
            return error.Failed;
        }
        var renamed = false;
        defer if (!renamed) {
            _ = sys.unlinkIn(f.dir, tmp);
        };
        {
            defer sys.closeFd(fd);
            e = sys.writeAt(fd, 0, bytes);
            if (e == .SUCCESS and sys.isRoot() and keep.uid != null) e = sys.chownFd(fd, keep.uid, keep.gid);
            if (e == .SUCCESS) e = sys.chmodFd(fd, keep.mode);
            if (e == .SUCCESS) e = sys.sync(fd);
            if (e != .SUCCESS) {
                diag.set("{s}: can't be written: {s}", .{ f.path, describe(e) });
                return error.Failed;
            }
        }
        e = sys.renameIn(f.dir, tmp, f.dir, f.name);
        if (e != .SUCCESS) {
            diag.set("{s}: can't be replaced: {s}", .{ f.path, describe(e) });
            return error.Failed;
        }
        renamed = true;
        if (sync == .eventual) return;
        e = sys.sync(f.dir);
        if (e != .SUCCESS) {
            diag.set("{s}: its directory can't be synced: {s}", .{ f.path, describe(e) });
            return error.Failed;
        }
    }

    pub const Sync = enum { durable, eventual };

    /// Gives the file, if there is one, to `uid` and `gid`, refusing links.
    pub fn give(f: *const File, uid: u32, gid: u32, diag: *Diagnostic) Error!void {
        const fd = std.c.openat(f.dir, f.name, .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, @as(std.c.mode_t, 0));
        if (fd < 0) switch (std.posix.errno(fd)) {
            .NOENT => return,
            .LOOP => return f.notOwn(diag),
            else => |e| {
                diag.set("{s}: {s}", .{ f.path, describe(e) });
                return error.Failed;
            },
        };
        defer sys.closeFd(fd);
        var attr: sys.Attr = undefined;
        if (sys.fstat(fd, &attr) != .SUCCESS or !ownFile(attr)) return f.notOwn(diag);
        const e = sys.chownFd(fd, uid, gid);
        if (e != .SUCCESS) {
            diag.set("{s}: can't be given to the user: {s}", .{ f.path, describe(e) });
            return error.Failed;
        }
    }

    /// Whether `name` in the directory is this file or one of its
    /// temporary files.
    pub fn owns(f: *const File, name: []const u8) bool {
        if (!std.mem.startsWith(u8, name, f.name)) return false;
        const rest = name[f.name.len..];
        return rest.len == 0 or std.mem.startsWith(u8, rest, ".tmp-");
    }
};

/// A regular file with no other name.
fn ownFile(attr: sys.Attr) bool {
    return attr.mode & std.c.S.IFMT == std.c.S.IFREG and attr.nlink == 1;
}

const testing = std.testing;

fn scratch(tmp: *testing.TmpDir, arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    var buf: [sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name });
}

test "replace syncs the new file, renames it into place, then syncs its directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    var f: File = try .open(testing.io, arena, try scratch(&tmp, arena, "sub/state"), .create, &diag);
    defer f.close();
    try testing.expectEqual(null, try f.read(arena, 1024, &diag));

    sys.sync_log = .{};
    defer sys.sync_log = .{};
    try f.replace(testing.io, "state 1\n", 0o600, .durable, &diag);
    var file_attr: sys.Attr = undefined;
    try testing.expectEqual(.SUCCESS, sys.statAt(f.dir, f.name, &file_attr));
    var dir_attr: sys.Attr = undefined;
    try testing.expectEqual(.SUCCESS, sys.fstat(f.dir, &dir_attr));
    // The file the rename put in place was synced first, then the directory.
    try testing.expectEqualSlices(u64, &.{ file_attr.ino, dir_attr.ino }, sys.sync_log.synced());
    try testing.expectEqual(0o600, file_attr.mode & 0o7777);
    try testing.expectEqualStrings("state 1\n", (try f.read(arena, 1024, &diag)).?);

    // A mode the administrator chose is kept; eventual replaces skip the
    // directory's sync.
    try testing.expectEqual(.SUCCESS, sys.chmodIn(f.dir, f.name, 0o640));
    sys.sync_log = .{};
    try f.replace(testing.io, "state 3\n", 0o600, .eventual, &diag);
    try testing.expectEqual(1, sys.sync_log.synced().len);
    try testing.expectEqual(.SUCCESS, sys.statAt(f.dir, f.name, &file_attr));
    try testing.expectEqual(0o640, file_attr.mode & 0o7777);
}

test "a failed sync leaves the old file and no temporary one" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    var f: File = try .open(testing.io, arena, try scratch(&tmp, arena, "znfsd.conf"), .create, &diag);
    defer f.close();
    try f.replace(testing.io, "old\n", 0o644, .durable, &diag);
    sys.sync_log = .{};
    defer sys.sync_log = .{};
    sys.sync_log.fail_next = true;
    try testing.expectError(error.Failed, f.replace(testing.io, "new\n", 0o644, .durable, &diag));
    try testing.expectStringEndsWith(diag.message(), "can't be written: I/O error");
    try testing.expectEqualStrings("old\n", (try f.read(arena, 1024, &diag)).?);
    var it = tmp.dir.iterate();
    var names: usize = 0;
    while (try it.next(testing.io)) |_| names += 1;
    try testing.expectEqual(1, names);
}

test "links are refused, for reading, replacing, and giving" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    var other: File = try .open(testing.io, arena, try scratch(&tmp, arena, "other"), .create, &diag);
    defer other.close();
    try other.replace(testing.io, "skynet\n", 0o644, .durable, &diag);

    try testing.expectEqual(.SUCCESS, sys.symlinkIn("other", other.dir, "symbolic"));
    var symbolic: File = try .open(testing.io, arena, try scratch(&tmp, arena, "symbolic"), .existing, &diag);
    defer symbolic.close();
    try testing.expectError(error.Failed, symbolic.read(arena, 1024, &diag));
    try testing.expectError(error.Failed, symbolic.replace(testing.io, "hal\n", 0o644, .durable, &diag));
    try testing.expectError(error.Failed, symbolic.give(0, 0, &diag));

    try testing.expectEqual(.SUCCESS, sys.linkIn(other.dir, "other", other.dir, "hard"));
    var hard: File = try .open(testing.io, arena, try scratch(&tmp, arena, "hard"), .existing, &diag);
    defer hard.close();
    try testing.expectError(error.Failed, hard.read(arena, 1024, &diag));
    try testing.expectError(error.Failed, hard.replace(testing.io, "hal\n", 0o644, .durable, &diag));
    try testing.expectStringEndsWith(diag.message(), "not a file of its own (a link, or not a regular file)");
    try testing.expectEqual(.SUCCESS, sys.unlinkIn(other.dir, "hard"));
    try testing.expectEqualStrings("skynet\n", (try other.read(arena, 1024, &diag)).?);
}
