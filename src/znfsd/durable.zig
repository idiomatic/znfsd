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

pub const LockError = Error || error{
    /// Another held the lock past the wait.
    Busy,
};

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

/// A temporary file's suffix: `.tmp-`, then 16 random lowercase hex digits.
const tmp_infix = ".tmp-";
const tmp_digits = 16;
const tmp_suffix_len = tmp_infix.len + tmp_digits;

/// The temporary file's name for `name`, from 8 random bytes.
fn temporaryName(buf: *[256]u8, name: []const u8, random: [8]u8) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}" ++ tmp_infix ++ "{x}", .{ name, random }, 0) catch unreachable;
}

/// Whether `name` is exactly one of the file `base`'s temporary names, as
/// `temporaryName` makes them, so removing leftovers touches nothing else.
pub fn isTemporary(base: []const u8, name: []const u8) bool {
    if (name.len != base.len + tmp_suffix_len) return false;
    if (!std.mem.startsWith(u8, name, base) or !std.mem.startsWith(u8, name[base.len..], tmp_infix)) return false;
    for (name[base.len + tmp_infix.len ..]) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// The lock file's suffix: edits lock `NAME.lock` beside the file.
pub const lock_suffix = ".lock";

/// How long an edit waits for another's lock before giving up, so nothing
/// waits on it for good, a command shielded from cancelation included.
pub const lock_wait: Io.Duration = .fromSeconds(5);

/// Whether `name` is the file `base`'s, its lock file's, or one of its
/// temporary files'.
pub fn owns(base: []const u8, name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, base)) return false;
    const rest = name[base.len..];
    return rest.len == 0 or std.mem.eql(u8, rest, lock_suffix) or std.mem.startsWith(u8, rest, ".tmp-");
}

/// A file's directory, held open, and the file's name in it.
pub const File = struct {
    dir: sys.Fd,
    /// The file's path as given, for messages.
    path: []const u8,
    name: [:0]const u8,
    /// The lock file, while locked.
    lock_fd: sys.Fd = -1,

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
        f.unlock();
        sys.closeFd(f.dir);
        f.dir = -1;
    }

    pub const Create = enum { create, existing };

    /// Locks the file for an edit, so edits don't lose one another's
    /// changes, waiting up to `wait` for another's to end; closing releases
    /// it. The lock is `NAME.lock` beside the file, mode 0600, never a
    /// link, and its owner's: a lock others could open, such as the
    /// directory, would let any local user hold every edit up.
    pub fn lock(f: *File, io: Io, wait: Io.Duration, diag: *Diagnostic) LockError!void {
        var buf: [256]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ f.name, lock_suffix }, 0) catch unreachable;
        const flags: std.c.O = .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true };
        var created = flags;
        created.CREAT = true;
        created.EXCL = true;
        var fd = std.c.openat(f.dir, name, created, @as(std.c.mode_t, 0o600));
        const new = fd >= 0;
        if (!new and std.posix.errno(fd) == .EXIST) fd = std.c.openat(f.dir, name, flags, @as(std.c.mode_t, 0));
        if (fd < 0) {
            diag.set("{s}{s}: can't be opened to lock {s} for editing: {s}", .{ f.path, lock_suffix, f.path, describe(std.posix.errno(fd)) });
            return error.Failed;
        }
        errdefer sys.closeFd(fd);
        var attr: sys.Attr = undefined;
        if (sys.fstat(fd, &attr) != .SUCCESS or !ownFile(attr) or (attr.uid != std.c.geteuid() and !sys.isRoot())) {
            diag.set("{s}{s}: not a file of its own, nor this user's; remove it", .{ f.path, lock_suffix });
            return error.Failed;
        }
        // Made by root for a directory of another's (--run-as's user), it's
        // theirs, as the daemon edits as them.
        var dir_attr: sys.Attr = undefined;
        if (new and sys.isRoot() and sys.fstat(f.dir, &dir_attr) == .SUCCESS and dir_attr.uid != 0)
            _ = sys.chownFd(fd, dir_attr.uid, dir_attr.gid);
        const handle: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        const deadline = Io.Clock.awake.now(io).addDuration(wait);
        while (true) {
            const locked = handle.tryLock(io, .exclusive) catch |err| {
                diag.set("{s}: can't be locked for editing: {t}", .{ f.path, err });
                return error.Failed;
            };
            if (locked) break;
            if (Io.Clock.awake.now(io).nanoseconds >= deadline.nanoseconds) {
                diag.set("{s}: another edit has held it for {d} s; try again", .{ f.path, wait.toSeconds() });
                return error.Busy;
            }
            io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        f.lock_fd = fd;
    }

    /// Releases the lock, if held.
    pub fn unlock(f: *File) void {
        if (f.lock_fd >= 0) sys.closeFd(f.lock_fd);
        f.lock_fd = -1;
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
    /// owner; a new file gets `mode`. The rename is synced too, so the new
    /// file survives a crash.
    pub fn replace(f: *const File, io: Io, bytes: []const u8, mode: u32, diag: *Diagnostic) Error!void {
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
        const tmp = temporaryName(&tmp_buf, f.name, random);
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
        e = sys.sync(f.dir);
        if (e != .SUCCESS) {
            diag.set("{s}: its directory can't be synced: {s}", .{ f.path, describe(e) });
            return error.Failed;
        }
    }

    /// Removes the temporary files a writer killed before its rename left
    /// behind: only names exactly `isTemporary`'s, each unlinked by name, so
    /// a link goes without what it names, and a directory or another
    /// user's file in a sticky directory stays. Call it only where no live
    /// writer can own one: the state file's daemon, once it has claimed the
    /// control socket; the config file's edits, holding its lock. Returns
    /// how many it removed.
    pub fn removeTemporaries(f: *const File) usize {
        const copy = std.c.dup(f.dir);
        if (copy < 0) return 0;
        var reader: sys.DirReader = undefined;
        if (sys.DirReader.fromFd(copy, &reader) != .SUCCESS) return 0;
        defer reader.close();
        var removed: usize = 0;
        // POSIX lets an entry removed while reading be returned or not;
        // either way, no other is skipped.
        while (reader.next()) |entry| {
            if (!isTemporary(f.name, entry.name)) continue;
            if (sys.unlinkIn(f.dir, entry.name) == .SUCCESS) removed += 1;
        }
        return removed;
    }

    /// Gives the file and its lock file, where there are, to `uid` and
    /// `gid`, refusing links.
    pub fn give(f: *const File, uid: u32, gid: u32, diag: *Diagnostic) Error!void {
        try f.giveNamed(f.name, uid, gid, diag);
        var buf: [256]u8 = undefined;
        try f.giveNamed(std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ f.name, lock_suffix }, 0) catch unreachable, uid, gid, diag);
    }

    fn giveNamed(f: *const File, name: [:0]const u8, uid: u32, gid: u32, diag: *Diagnostic) Error!void {
        const fd = std.c.openat(f.dir, name, .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, @as(std.c.mode_t, 0));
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
    try f.replace(testing.io, "state 1\n", 0o600, &diag);
    var file_attr: sys.Attr = undefined;
    try testing.expectEqual(.SUCCESS, sys.statAt(f.dir, f.name, &file_attr));
    var dir_attr: sys.Attr = undefined;
    try testing.expectEqual(.SUCCESS, sys.fstat(f.dir, &dir_attr));
    // The file the rename put in place was synced first, then the directory.
    try testing.expectEqualSlices(u64, &.{ file_attr.ino, dir_attr.ino }, sys.sync_log.synced());
    try testing.expectEqual(0o600, file_attr.mode & 0o7777);
    try testing.expectEqualStrings("state 1\n", (try f.read(arena, 1024, &diag)).?);

    // A mode the administrator chose is kept.
    try testing.expectEqual(.SUCCESS, sys.chmodIn(f.dir, f.name, 0o640));
    sys.sync_log = .{};
    try f.replace(testing.io, "state 3\n", 0o600, &diag);
    try testing.expectEqual(2, sys.sync_log.synced().len);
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
    try f.replace(testing.io, "old\n", 0o644, &diag);
    sys.sync_log = .{};
    defer sys.sync_log = .{};
    sys.sync_log.fail_next = true;
    try testing.expectError(error.Failed, f.replace(testing.io, "new\n", 0o644, &diag));
    try testing.expectStringEndsWith(diag.message(), "can't be written: I/O error");
    try testing.expectEqualStrings("old\n", (try f.read(arena, 1024, &diag)).?);
    var it = tmp.dir.iterate();
    var names: usize = 0;
    while (try it.next(testing.io)) |_| names += 1;
    try testing.expectEqual(1, names);
}

test "edits lock a 0600 file of their own, not the directory, and wait for it only so long" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    const path = try scratch(&tmp, arena, "znfsd.conf");

    // A lock on the directory, which anyone who can read it may take,
    // holds nothing up.
    var other: File = try .open(io, arena, path, .existing, &diag);
    defer other.close();
    const dir: Io.File = .{ .handle = other.dir, .flags = .{ .nonblocking = false } };
    try dir.lock(io, .exclusive);
    var f: File = try .open(io, arena, path, .existing, &diag);
    try f.lock(io, .fromSeconds(1), &diag);
    var attr: sys.Attr = undefined;
    try testing.expectEqual(.SUCCESS, sys.statAt(f.dir, "znfsd.conf.lock", &attr));
    try testing.expectEqual(0o600, attr.mode & 0o7777);

    // Another edit waits, then gives up.
    var second: File = try .open(io, arena, path, .existing, &diag);
    defer second.close();
    try testing.expectError(error.Busy, second.lock(io, .fromMilliseconds(100), &diag));
    try testing.expectStringEndsWith(diag.message(), "znfsd.conf: another edit has held it for 0 s; try again");
    // Once the first ends, it goes ahead.
    f.close();
    try second.lock(io, .fromSeconds(1), &diag);
    second.close();

    // A link in the lock file's place is refused.
    try tmp.dir.deleteFile(io, "znfsd.conf.lock");
    try tmp.dir.symLink(io, "skynet", "znfsd.conf.lock", .{});
    var third: File = try .open(io, arena, path, .existing, &diag);
    defer third.close();
    try testing.expectError(error.Failed, third.lock(io, .fromSeconds(1), &diag));
}

test "leftover temporary files are removed by exact name, links without what they name" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    var f: File = try .open(io, arena, try scratch(&tmp, arena, "state"), .create, &diag);
    defer f.close();
    try f.replace(io, "state 1\n", 0o600, &diag);

    // What a writer killed before its rename leaves, named as `replace`
    // names it, and a link in such a name.
    var buf: [256]u8 = undefined;
    const left = temporaryName(&buf, "state", @splat(0xa5));
    try tmp.dir.writeFile(io, .{ .sub_path = left, .data = "state 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "perihelion", .data = "kept\n" });
    try tmp.dir.symLink(io, "perihelion", "state.tmp-0123456789abcdef", .{});
    // Near misses, and another file's temporary, stay.
    const kept = [_][]const u8{
        "state.tmp-0123456789abcde",
        "state.tmp-0123456789abcdef0",
        "state.tmp-0123456789abcdeg",
        "statex.tmp-0123456789abcdef",
        "znfsd.conf.tmp-0123456789abcdef",
        "state.lock",
    };
    for (kept) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    try tmp.dir.createDir(io, "state.tmp-fedcba9876543210", .default_dir);

    try testing.expectEqual(2, f.removeTemporaries());
    try testing.expectEqualStrings("state 1\n", (try f.read(arena, 1024, &diag)).?);
    try testing.expectEqualStrings("kept\n", try tmp.dir.readFileAlloc(io, "perihelion", arena, .unlimited));
    var names: std.ArrayList([]const u8) = .empty;
    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| try names.append(arena, try arena.dupe(u8, entry.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        "perihelion",
        "state",
        "state.lock",
        "state.tmp-0123456789abcde",
        "state.tmp-0123456789abcdef0",
        "state.tmp-0123456789abcdeg",
        "state.tmp-fedcba9876543210",
        "statex.tmp-0123456789abcdef",
        "znfsd.conf.tmp-0123456789abcdef",
    }), names.items);
    try testing.expect(isTemporary("state", left));
    // Upper case isn't `replace`'s (and is the link's name on a
    // case-insensitive file system).
    try testing.expect(!isTemporary("state", "state.tmp-0123456789ABCDEF"));
}

test "a file owns its lock and temporary files, and nothing else" {
    try testing.expect(owns("znfsd.conf", "znfsd.conf"));
    try testing.expect(owns("znfsd.conf", "znfsd.conf.lock"));
    try testing.expect(owns("znfsd.conf", "znfsd.conf.tmp-0123456789abcdef"));
    try testing.expect(!owns("znfsd.conf", "znfsd.conf.sock"));
    try testing.expect(!owns("znfsd.conf", "znfsd.conf.lockx"));
    try testing.expect(!owns("znfsd.conf", "znfsd"));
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
    try other.replace(testing.io, "skynet\n", 0o644, &diag);

    try testing.expectEqual(.SUCCESS, sys.symlinkIn("other", other.dir, "symbolic"));
    var symbolic: File = try .open(testing.io, arena, try scratch(&tmp, arena, "symbolic"), .existing, &diag);
    defer symbolic.close();
    try testing.expectError(error.Failed, symbolic.read(arena, 1024, &diag));
    try testing.expectError(error.Failed, symbolic.replace(testing.io, "hal\n", 0o644, &diag));
    try testing.expectError(error.Failed, symbolic.give(0, 0, &diag));

    try testing.expectEqual(.SUCCESS, sys.linkIn(other.dir, "other", other.dir, "hard"));
    var hard: File = try .open(testing.io, arena, try scratch(&tmp, arena, "hard"), .existing, &diag);
    defer hard.close();
    try testing.expectError(error.Failed, hard.read(arena, 1024, &diag));
    try testing.expectError(error.Failed, hard.replace(testing.io, "hal\n", 0o644, &diag));
    try testing.expectStringEndsWith(diag.message(), "not a file of its own (a link, or not a regular file)");
    try testing.expectEqual(.SUCCESS, sys.unlinkIn(other.dir, "hard"));
    try testing.expectEqualStrings("skynet\n", (try other.read(arena, 1024, &diag)).?);
}
