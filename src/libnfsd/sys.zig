//! File-system calls `std.Io` lacks, through libc. Each returns an errno,
//! so callers can map it to a protocol status.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const posix = std.posix;

pub const E = posix.E;

pub const Timespec = struct {
    sec: i64,
    nsec: u32,

    fn from(ts: c.timespec) Timespec {
        return .{ .sec = @intCast(ts.sec), .nsec = @intCast(ts.nsec) };
    }
};

/// The attributes NFS reports, from `stat`.
pub const Attr = struct {
    dev: u64,
    ino: u64,
    mode: u32,
    nlink: u32,
    uid: u32,
    gid: u32,
    rdev: u64,
    size: u64,
    /// 512-byte blocks allocated.
    blocks: u64,
    atime: Timespec,
    mtime: Timespec,
    ctime: Timespec,
    /// Inode generation, or 0 when unknown: on Linux, a hash of the birth
    /// time; on macOS, none, as APFS and HFS+ never reuse inode numbers.
    gen: u32,
    /// On Linux, the mount's ID (unique where the kernel offers one), so a
    /// device number reused by a later mount is told apart; else 0.
    mnt: u64 = 0,
};

/// `stat` without following a final symbolic link, but following any
/// before it: for the server's own paths. Clients' go through `lstatSafe`.
pub fn lstat(path: [*:0]const u8, attr: *Attr) E {
    return statAt(c.AT.FDCWD, path, attr);
}

/// `lstat` refusing symbolic links before the last component, as
/// `openSafe` does, so a path can't be redirected outside an export.
pub fn lstatSafe(path: [*:0]const u8, attr: *Attr) E {
    var parent: Parent = undefined;
    const e = parent.open(path);
    if (e != .SUCCESS) return e;
    defer closeFd(parent.fd);
    return statAt(parent.fd, parent.name, attr);
}

/// In tests, how many `Parent.open`s (`lstatSafe`'s among them) this
/// thread made, so tests can check what touches no file system.
pub threadlocal var parents_opened: usize = 0;

/// The directory holding a path's last component, opened for lookups
/// only, and that component (`.` when the path ends in `/`).
pub const Parent = struct {
    fd: Fd,
    name: [:0]const u8,
    dir_buf: [max_path + 1]u8,

    /// Opens the directory refusing symbolic links on the way; `path` must
    /// be absolute and outlive `name`.
    pub fn open(p: *Parent, path: [*:0]const u8) E {
        if (builtin.is_test) parents_opened += 1;
        const full = std.mem.span(path);
        const slash = std.mem.lastIndexOfScalar(u8, full, '/') orelse return .INVAL;
        const dir = if (slash + 1 == full.len) full else if (slash == 0) "/" else full[0..slash];
        p.name = if (slash + 1 == full.len) "." else full[slash + 1 ..];
        if (dir.len > max_path) return .NAMETOOLONG;
        @memcpy(p.dir_buf[0..dir.len], dir);
        p.dir_buf[dir.len] = 0;
        return openDirSafe(p.dir_buf[0..dir.len :0], &p.fd);
    }
};

/// `fstatat` relative to `dir`, without following a final symbolic link.
pub fn statAt(dir: c.fd_t, path: [*:0]const u8, attr: *Attr) E {
    return statAtFlags(dir, path, 0, attr);
}

fn statAtFlags(dir: c.fd_t, path: [*:0]const u8, flags: u32, attr: *Attr) E {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stx: linux.Statx = undefined;
        const mask: linux.STATX = .{
            .TYPE = true,
            .MODE = true,
            .NLINK = true,
            .UID = true,
            .GID = true,
            .ATIME = true,
            .MTIME = true,
            .CTIME = true,
            .INO = true,
            .SIZE = true,
            .BLOCKS = true,
            .BTIME = true,
            .MNT_ID = true,
            .MNT_ID_UNIQUE = true,
        };
        if (c.statx(dir, path, c.AT.SYMLINK_NOFOLLOW | flags, mask, &stx) != 0) return errno();
        attr.* = .{
            .dev = @as(u64, stx.dev_major) << 32 | stx.dev_minor,
            .ino = stx.ino,
            .mode = stx.mode,
            .nlink = stx.nlink,
            .uid = stx.uid,
            .gid = stx.gid,
            .rdev = @as(u64, stx.rdev_major) << 32 | stx.rdev_minor,
            .size = stx.size,
            .blocks = stx.blocks,
            .atime = .{ .sec = stx.atime.sec, .nsec = stx.atime.nsec },
            .mtime = .{ .sec = stx.mtime.sec, .nsec = stx.mtime.nsec },
            .ctime = .{ .sec = stx.ctime.sec, .nsec = stx.ctime.nsec },
            .gen = if (stx.mask.BTIME) birthGen(stx.btime.sec, stx.btime.nsec) else 0,
            .mnt = if (stx.mask.MNT_ID or stx.mask.MNT_ID_UNIQUE) stx.mnt_id else 0,
        };
        return .SUCCESS;
    }
    var st: c.Stat = undefined;
    if (c.fstatat(dir, path, &st, c.AT.SYMLINK_NOFOLLOW | flags) != 0) return errno();
    attr.* = fromStat(st);
    return .SUCCESS;
}

/// A generation from a birth time, for Linux, whose `statx` has none: a
/// file removed and remade with its inode number reused is born later, so
/// handles to the old one go stale. Never 0, which means unknown.
fn birthGen(sec: i64, nsec: u32) u32 {
    var b: [12]u8 = undefined;
    std.mem.writeInt(i64, b[0..8], sec, .little);
    std.mem.writeInt(u32, b[8..12], nsec, .little);
    const g: u32 = @truncate(std.hash.Wyhash.hash(0, &b));
    return if (g == 0) 1 else g;
}

fn fromStat(st: c.Stat) Attr {
    return .{
        .dev = @as(u32, @bitCast(st.dev)),
        .ino = st.ino,
        .mode = st.mode,
        .nlink = st.nlink,
        .uid = st.uid,
        .gid = st.gid,
        .rdev = @as(u32, @bitCast(st.rdev)),
        .size = @intCast(st.size),
        .blocks = @intCast(st.blocks),
        .atime = .from(st.atime()),
        .mtime = .from(st.mtime()),
        .ctime = .from(st.ctime()),
        // macOS reports `st_gen` only to root, so a root server acting as
        // a caller would read 0 where it read the generation as itself;
        // APFS and HFS+ never reuse inode numbers, so it adds nothing.
        .gen = 0,
    };
}

pub const Fd = c.fd_t;

/// Opens `path` refusing symbolic links in every component, so a path
/// can't be redirected outside an export: `O_NOFOLLOW_ANY` on macOS,
/// `openat2` with `RESOLVE_NO_SYMLINKS` on Linux.
pub fn openSafe(path: [*:0]const u8, flags: c.O, mode: u32, fd: *Fd) E {
    var o = flags;
    o.CLOEXEC = true;
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const How = extern struct { flags: u64, mode: u64, resolve: u64 };
        const RESOLVE_NO_SYMLINKS = 0x04;
        var how: How = .{ .flags = @as(u32, @bitCast(o)), .mode = mode, .resolve = RESOLVE_NO_SYMLINKS };
        const rc = linux.syscall4(.openat2, @bitCast(@as(isize, c.AT.FDCWD)), @intFromPtr(path), @intFromPtr(&how), @sizeOf(How));
        const e = linux.errno(rc);
        if (e != .SUCCESS) return e;
        fd.* = @intCast(rc);
        return .SUCCESS;
    }
    // `O_NOFOLLOW_ANY` shares its bit with the old `O_ALERT`.
    o.ALERT = true;
    const r = c.open(path, o, @as(c.mode_t, @intCast(mode)));
    if (r < 0) return errno();
    fd.* = r;
    return .SUCCESS;
}

/// Opens the directory `path` safely, for lookups and metadata only, so
/// it needs search permission, not read: `O_PATH` on Linux, `O_SEARCH` on
/// macOS.
pub fn openDirSafe(path: [*:0]const u8, fd: *Fd) E {
    return openSafe(path, dir_search, 0, fd);
}

/// As `openDirSafe`, also checking it's still the directory with inode
/// `ino`. Not `openVerified`, whose `O_NONBLOCK` `openat2` refuses with
/// `O_PATH`.
pub fn openDirVerified(path: [*:0]const u8, ino: u64, fd: *Fd, attr: *Attr) E {
    const e = openDirSafe(path, fd);
    if (e != .SUCCESS) return if (e == .LOOP) .STALE else e;
    return verify(fd.*, ino, attr);
}

/// A directory opened for lookups and metadata only.
const dir_search: c.O = if (builtin.os.tag == .linux)
    .{ .DIRECTORY = true, .PATH = true }
else
    // O_EXEC with O_DIRECTORY: O_SEARCH.
    @bitCast(@as(u32, @bitCast(c.O{ .DIRECTORY = true })) | 0x40000000);

/// Opens `path` safely and checks it's still the file with inode `ino`.
pub fn openVerified(path: [*:0]const u8, flags: c.O, ino: u64, fd: *Fd, attr: *Attr) E {
    var o = flags;
    o.NONBLOCK = true; // FIFOs and devices mustn't block the open
    const e = openSafe(path, o, 0, fd);
    if (e != .SUCCESS) return if (e == .LOOP) .STALE else e;
    return verify(fd.*, ino, attr);
}

/// Checks `fd` is still the file with inode `ino`, closing it if not.
fn verify(fd: Fd, ino: u64, attr: *Attr) E {
    const s = fstat(fd, attr);
    if (s != .SUCCESS or attr.ino != ino) {
        closeFd(fd);
        return if (s != .SUCCESS) s else .STALE;
    }
    return .SUCCESS;
}

pub fn closeFd(fd: Fd) void {
    _ = c.close(fd);
}

pub fn fstat(fd: Fd, attr: *Attr) E {
    if (builtin.os.tag == .linux) return statAtFlags(fd, "", std.os.linux.AT.EMPTY_PATH, attr);
    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) != 0) return errno();
    attr.* = fromStat(st);
    return .SUCCESS;
}

/// Writes all of `data` at `offset`.
/// `offset + done` as a file offset, or null past the largest.
fn fileOffset(offset: u64, done: usize) ?c.off_t {
    return std.math.cast(c.off_t, std.math.add(u64, offset, done) catch return null);
}

/// Writes all of `data` at `offset`; past the largest file offset, `FBIG`.
pub fn writeAt(fd: Fd, offset: u64, data: []const u8) E {
    if (fileOffset(offset, data.len) == null) return .FBIG;
    var done: usize = 0;
    while (done < data.len) {
        const r = c.pwrite(fd, data[done..].ptr, data.len - done, fileOffset(offset, done).?);
        if (r < 0) {
            if (errno() == .INTR) continue;
            return errno();
        }
        done += @intCast(r);
    }
    return .SUCCESS;
}

/// Reads up to `out.len` bytes at `offset`; nothing past the largest file
/// offset, as at the end of a file.
pub fn readFd(fd: Fd, offset: u64, out: []u8, n: *usize) E {
    var done: usize = 0;
    while (done < out.len) {
        const at = fileOffset(offset, done) orelse break;
        // Linux refuses reads that would end past the largest offset.
        const room: u64 = @intCast(std.math.maxInt(c.off_t) - at);
        if (room == 0) break;
        const r = c.pread(fd, out[done..].ptr, @intCast(@min(out.len - done, room)), at);
        if (r < 0) {
            if (errno() == .INTR) continue;
            return errno();
        }
        if (r == 0) break;
        done += @intCast(r);
    }
    n.* = done;
    return .SUCCESS;
}

/// In tests, the inodes this thread's syncs flushed, in order, and whether
/// the next fails, as a failing drive would.
pub const SyncLog = struct {
    inodes: [8]u64 = @splat(0),
    count: usize = 0,
    fail_next: bool = false,

    fn add(l: *SyncLog, ino: u64) void {
        if (l.count < l.inodes.len) l.inodes[l.count] = ino;
        l.count += 1;
    }

    /// The inodes flushed, if no more than fit.
    pub fn synced(l: *const SyncLog) []const u64 {
        return l.inodes[0..@min(l.count, l.inodes.len)];
    }
};

pub threadlocal var sync_log: SyncLog = .{};

fn check(rc: c_int) E {
    return if (rc == 0) .SUCCESS else errno();
}

/// Flushes `fd` to stable storage. macOS's `fsync` stops at the drive's
/// cache, so it asks for `F_FULLFSYNC` first, falling back to `fsync` on
/// file systems that refuse.
pub fn sync(fd: Fd) E {
    if (logSync(fd)) |e| return e;
    if (builtin.os.tag.isDarwin()) {
        const F_FULLFSYNC = 51;
        if (c.fcntl(fd, F_FULLFSYNC) == 0) return .SUCCESS;
    }
    return check(c.fsync(fd));
}

/// Flushes the directory `dir`, opened for lookups only (`openDirSafe`),
/// to stable storage. macOS syncs that descriptor; Linux refuses `O_PATH`
/// (`EBADF`), so there it's opened again for reading, which needs read
/// permission: `ACCES` without.
pub fn syncDir(dir: Fd) E {
    if (builtin.os.tag != .linux) return sync(dir);
    var fd: Fd = undefined;
    const e = openIn(dir, ".", .{ .DIRECTORY = true }, 0, &fd);
    if (e != .SUCCESS) return e;
    defer closeFd(fd);
    return sync(fd);
}

/// Flushes the file system holding the directory `dir`, opened for lookups
/// only (`openDirSafe`), to stable storage, for a change to a file that
/// can't be opened safely to sync it (a link, device, or FIFO): `syncfs` on
/// Linux, where a directory's sync carries only what changed with it; on
/// macOS, which has none, `dir` itself, which carries it only if APFS
/// commits the whole volume with it (inferred).
pub fn syncFileSystem(dir: Fd) E {
    if (builtin.os.tag != .linux) return sync(dir);
    const fd = switch (openReadableOnSameFs(dir)) {
        .fd => |fd| fd,
        .err => |e| return e,
    };
    defer closeFd(fd);
    if (logSync(fd)) |e| return e;
    const linux = std.os.linux;
    return linux.errno(linux.syscall1(.syncfs, @bitCast(@as(isize, fd))));
}

/// `syncfs` refuses `O_PATH`, so on Linux, the directory `dir` opened again
/// for reading, else, lacking read permission there, its nearest ancestor
/// that can be, on the same file system.
fn openReadableOnSameFs(dir: Fd) union(enum) { fd: Fd, err: E } {
    var at: Attr = undefined;
    const se = fstat(dir, &at);
    if (se != .SUCCESS) return .{ .err = se };
    var cur = dir;
    defer if (cur != dir) closeFd(cur);
    var fd: Fd = undefined;
    for (0..max_path / 2) |_| {
        const e = openIn(cur, ".", .{ .DIRECTORY = true }, 0, &fd);
        if (e != .ACCES) return if (e == .SUCCESS) .{ .fd = fd } else .{ .err = e };
        var up: Fd = undefined;
        var up_attr: Attr = undefined;
        if (openIn(cur, "..", .{ .DIRECTORY = true, .PATH = true }, 0, &up) != .SUCCESS) return .{ .err = e };
        if (fstat(up, &up_attr) != .SUCCESS or up_attr.dev != at.dev or up_attr.ino == at.ino) {
            closeFd(up);
            return .{ .err = e };
        }
        if (cur != dir) closeFd(cur);
        cur = up;
        at.ino = up_attr.ino;
    }
    return .{ .err = .ACCES };
}

/// In tests, logs a sync of `fd`'s file, and fails it if asked to.
fn logSync(fd: Fd) ?E {
    if (!builtin.is_test) return null;
    var a: Attr = undefined;
    sync_log.add(if (fstat(fd, &a) == .SUCCESS) a.ino else 0);
    if (sync_log.fail_next) {
        sync_log.fail_next = false;
        return .IO;
    }
    return null;
}

pub fn truncateFd(fd: Fd, size: u64) E {
    return check(c.ftruncate(fd, std.math.cast(c.off_t, size) orelse return .FBIG));
}

pub fn chmodFd(fd: Fd, mode: u32) E {
    return check(c.fchmod(fd, @intCast(mode & 0o7777)));
}

pub fn chownFd(fd: Fd, uid: ?u32, gid: ?u32) E {
    return check(c.fchown(fd, uid orelse std.math.maxInt(u32), gid orelse std.math.maxInt(u32)));
}

/// A time to set: unchanged, now, or a given time.
pub const SetTime = union(enum) {
    omit,
    now,
    at: Timespec,

    fn timespec(t: SetTime) c.timespec {
        return switch (t) {
            .omit => c.UTIME.OMIT,
            .now => c.UTIME.NOW,
            .at => |ts| .{ .sec = @intCast(ts.sec), .nsec = @intCast(ts.nsec) },
        };
    }
};

pub fn setTimesFd(fd: Fd, atime: SetTime, mtime: SetTime) E {
    const times: [2]c.timespec = .{ atime.timespec(), mtime.timespec() };
    return check(c.futimens(fd, &times));
}

pub fn chownIn(dir: Fd, name: [*:0]const u8, uid: ?u32, gid: ?u32) E {
    return check(c.fchownat(dir, name, uid orelse std.math.maxInt(u32), gid orelse std.math.maxInt(u32), c.AT.SYMLINK_NOFOLLOW));
}

/// Changes the mode of an entry of `dir`, never following a final symbolic
/// link: `fchmodat` with `AT_SYMLINK_NOFOLLOW` on macOS, `fchmodat2` on
/// Linux (6.6+), whose `fchmodat` lacks the flag. Links themselves can't be
/// changed on Linux, so callers skip them.
pub fn chmodIn(dir: Fd, name: [*:0]const u8, mode: u32) E {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const rc = linux.syscall4(.fchmodat2, @bitCast(@as(isize, dir)), @intFromPtr(name), mode & 0o7777, c.AT.SYMLINK_NOFOLLOW);
        return linux.errno(rc);
    }
    return check(c.fchmodat(dir, name, @intCast(mode & 0o7777), c.AT.SYMLINK_NOFOLLOW));
}

/// Serialize owner overrides of a file, and mode changes made meanwhile,
/// so none restores a mode another set briefly as the file's own: one per
/// stripe of files, by device and inode, so an open that blocks (a hung
/// network or FUSE file system) holds up only the files sharing its
/// stripe. Taken as the server.
var override_mutexes: [override_stripes]std.Io.Mutex = @splat(.init);
const override_stripes = 64;

/// The mutex for overrides of the file `dev` and `ino` name.
fn overrideMutex(dev: u64, ino: u64) *std.Io.Mutex {
    var h: std.hash.Wyhash = .init(0);
    h.update(std.mem.asBytes(&dev));
    h.update(std.mem.asBytes(&ino));
    return &override_mutexes[h.final() % override_stripes];
}

/// Opens like `openVerified`, but when refused for want of permission on a
/// file the effective user owns (the caller being acted as, else this
/// process), briefly grants the owner read and write to open it, as a local
/// owner could: an owner may always change a file's mode, and a file stays
/// usable once open. Linux's kernel server calls this the owner override.
pub fn openOwned(io: std.Io, path: [*:0]const u8, flags: c.O, ino: u64, fd: *Fd, attr: *Attr) (std.Io.Cancelable || ResumeError)!E {
    const e = openVerified(path, flags, ino, fd, attr);
    if (e != .ACCES) return e;
    const owner = if (acting) |a| a.uid else c.geteuid();
    const full = std.mem.span(path);
    const dir_path = std.fs.path.dirname(full) orelse return e;
    const base = std.fs.path.basename(full);
    var dir_buf: [max_path + 1]u8 = undefined;
    @memcpy(dir_buf[0..dir_path.len], dir_path);
    dir_buf[dir_path.len] = 0;
    var dir: Fd = undefined;
    if (openDirSafe(dir_buf[0..dir_path.len :0], &dir) != .SUCCESS) return e;
    defer closeFd(dir);
    var name_buf: [max_path + 1]u8 = undefined;
    @memcpy(name_buf[0..base.len], base);
    name_buf[base.len] = 0;
    const name = name_buf[0..base.len :0];
    var found: Attr = undefined;
    if (statAt(dir, name, &found) != .SUCCESS or found.ino != ino) return .STALE;
    const m = overrideMutex(found.dev, ino);
    try lockAsServer(m, io);
    defer m.unlock(io);
    var before: Attr = undefined;
    if (statAt(dir, name, &before) != .SUCCESS or before.ino != ino or before.dev != found.dev) return .STALE;
    if (before.uid != owner or before.mode & std.posix.S.IFMT != std.posix.S.IFREG) return e;
    const mode = before.mode & 0o7777;
    if (chmodIn(dir, name, mode | 0o600) != .SUCCESS) return e;
    var o = flags;
    o.NOFOLLOW = true;
    o.NONBLOCK = true;
    o.CLOEXEC = true;
    const r = c.openat(dir, name, o, @as(c.mode_t, 0));
    const open_errno = if (r < 0) errno() else E.SUCCESS;
    _ = chmodIn(dir, name, mode);
    if (open_errno != .SUCCESS) return open_errno;
    fd.* = r;
    if (fstat(r, attr) != .SUCCESS or attr.ino != ino) {
        closeFd(r);
        return .STALE;
    }
    return .SUCCESS;
}

/// `chmodIn` of the file `ino`, never during an owner override of it,
/// which would restore the mode it read before this change; `STALE` if
/// `name` names another file.
pub fn chmodInOrdered(io: std.Io, dir: Fd, name: [*:0]const u8, ino: u64, mode: u32) (std.Io.Cancelable || ResumeError)!E {
    var found: Attr = undefined;
    const se = statAt(dir, name, &found);
    if (se != .SUCCESS) return se;
    if (found.ino != ino) return .STALE;
    const m = overrideMutex(found.dev, ino);
    try lockAsServer(m, io);
    defer m.unlock(io);
    var now: Attr = undefined;
    if (statAt(dir, name, &now) != .SUCCESS or now.ino != ino or now.dev != found.dev) return .STALE;
    return chmodIn(dir, name, mode);
}

pub fn setTimesIn(dir: Fd, name: [*:0]const u8, atime: SetTime, mtime: SetTime) E {
    const times: [2]c.timespec = .{ atime.timespec(), mtime.timespec() };
    return check(c.utimensat(dir, name, &times, c.AT.SYMLINK_NOFOLLOW));
}

/// Creates a regular file in `dir`, `EXIST` if there's anything there.
pub fn createIn(dir: Fd, name: [*:0]const u8, mode: u32, fd: *Fd) E {
    return openIn(dir, name, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }, mode, fd);
}

/// Opens an entry of `dir`, never following a link there.
fn openIn(dir: Fd, name: [*:0]const u8, flags: c.O, mode: u32, fd: *Fd) E {
    var o = flags;
    o.NOFOLLOW = true;
    o.CLOEXEC = true;
    o.NONBLOCK = true;
    const r = c.openat(dir, name, o, @as(c.mode_t, @intCast(mode & 0o7777)));
    if (r < 0) return errno();
    fd.* = r;
    return .SUCCESS;
}

/// Opens a directory entry of `dir` to read, never following a link there.
pub fn openDirIn(dir: Fd, name: [*:0]const u8, fd: *Fd) E {
    return openIn(dir, name, .{ .DIRECTORY = true }, 0, fd);
}

pub fn mkdirIn(dir: Fd, name: [*:0]const u8, mode: u32) E {
    return check(c.mkdirat(dir, name, @intCast(mode & 0o7777)));
}

pub fn symlinkIn(target: [*:0]const u8, dir: Fd, name: [*:0]const u8) E {
    return check(c.symlinkat(target, dir, name));
}

extern "c" fn mknodat(dir: Fd, path: [*:0]const u8, mode: c.mode_t, dev: c.dev_t) c_int;

/// `mode` holds the file type and permissions; a `dev` too large for the
/// host is `INVAL`.
pub fn mknodIn(dir: Fd, name: [*:0]const u8, mode: u32, dev: u64) E {
    const d: c.dev_t = if (@typeInfo(c.dev_t).int.signedness == .signed)
        std.math.cast(c.dev_t, @as(i64, @bitCast(dev))) orelse return .INVAL
    else
        std.math.cast(c.dev_t, dev) orelse return .INVAL;
    return check(mknodat(dir, name, @intCast(mode & 0o177777), d));
}

pub fn unlinkIn(dir: Fd, name: [*:0]const u8) E {
    return check(c.unlinkat(dir, name, 0));
}

pub fn rmdirIn(dir: Fd, name: [*:0]const u8) E {
    return check(c.unlinkat(dir, name, c.AT.REMOVEDIR));
}

pub fn renameIn(from_dir: Fd, from: [*:0]const u8, to_dir: Fd, to: [*:0]const u8) E {
    return check(c.renameat(from_dir, from, to_dir, to));
}

/// Hard-links `from_dir`'s `from` as `to_dir`'s `to`, not following links.
pub fn linkIn(from_dir: Fd, from: [*:0]const u8, to_dir: Fd, to: [*:0]const u8) E {
    return check(c.linkat(from_dir, from, to_dir, to, 0));
}

/// A device number from its parts, as this system encodes them.
pub fn makeDev(major: u32, minor: u32) u64 {
    if (builtin.os.tag.isDarwin()) return (@as(u64, major) << 24) | (minor & 0xffffff);
    return (@as(u64, major & 0xfff) << 8) | (@as(u64, major & ~@as(u32, 0xfff)) << 32) |
        (minor & 0xff) | (@as(u64, minor & ~@as(u32, 0xff)) << 12);
}

/// A caller's identity, for acting as them in file-system calls.
pub const Identity = struct {
    uid: u32,
    gid: u32,
    /// Supplementary groups; on macOS, the host's own membership for `uid`
    /// applies instead.
    gids: []const u32 = &.{},
};

const max_groups = 32;

/// An identity acted as, its groups held by value.
pub const Acting = struct {
    uid: u32,
    gid: u32,
    gids: [max_groups]u32,
    n: u8,

    fn identity(a: *const Acting) Identity {
        return .{ .uid = a.uid, .gid = a.gid, .gids = a.gids[0..a.n] };
    }
};

/// The identity this thread is acting as, if any; per thread. Identity
/// belongs to the OS thread, not the task, so an `Io` must run a task
/// acting as a caller on one thread, and nothing else on it meanwhile:
/// libnfsd waits on nothing while acting but as the server (see `pause`).
threadlocal var acting: ?Acting = null;

/// Whether this thread acts as the server itself; tasks are started only
/// then, so none inherits a caller's identity (threads would, on Linux).
pub fn actingAsServer() bool {
    return acting == null;
}

/// Linux's NGROUPS_MAX, the most supplementary groups a thread can have.
const ngroups_max = 65536;

/// The server's supplementary groups, all of them, restored after acting as
/// a caller; untouched pages cost nothing.
var server_groups: [if (builtin.os.tag == .linux) ngroups_max else 0]u32 = undefined;
var server_groups_len: usize = 0;
var server_groups_state: std.atomic.Value(enum(u8) { unsaved, saving, saved }) = .init(.unsaved);

fn saveServerGroups() void {
    if (server_groups_state.load(.acquire) == .saved) return;
    if (server_groups_state.cmpxchgStrong(.unsaved, .saving, .acquire, .acquire) == null) {
        const n = std.os.linux.getgroups(server_groups.len, &server_groups);
        server_groups_len = if (std.os.linux.errno(n) == .SUCCESS) n else 0;
        server_groups_state.store(.saved, .release);
        return;
    }
    while (server_groups_state.load(.acquire) != .saved) std.atomic.spinLoopHint();
}

extern "c" fn pthread_setugid_np(uid: c.uid_t, gid: c.gid_t) c_int;
/// KAUTH_UID_NONE and KAUTH_GID_NONE: back to the process's identity.
const kauth_none: u32 = std.math.maxInt(u32) - 100;

/// Makes this thread's file-system calls act as `id`, until `revert`.
/// Only root can; per thread, so other requests are unaffected.
pub fn become(id: Identity) E {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        saveServerGroups();
        // From another identity, regain the capabilities setgroups needs.
        const re = raiseCapabilities();
        if (re != .SUCCESS) return restoreLinux(re);
        const n = @min(id.gids.len, max_groups);
        const rc = linux.syscall2(.setgroups, n, @intFromPtr(id.gids.ptr));
        if (linux.errno(rc) != .SUCCESS) return restoreLinux(linux.errno(rc));
        // setfsuid and setfsgid report the previous ID, never an error, so
        // a second call checks the first took. A failure after the first
        // change restores the server's own identity, so no thread is left
        // half-changed.
        _ = linux.syscall1(.setfsgid, id.gid);
        if (linux.syscall1(.setfsgid, id.gid) != id.gid) return restoreLinux(.PERM);
        _ = linux.syscall1(.setfsuid, id.uid);
        if (linux.syscall1(.setfsuid, id.uid) != id.uid) return restoreLinux(.PERM);
        // setfsuid drops only the file-system capabilities; the rest (quota
        // and reserved blocks, among others) go too, last, as setgroups
        // needs CAP_SETGID. Acting as root keeps them, as root on the host.
        if (id.uid != 0) {
            const e = dropCapabilities();
            if (e != .SUCCESS) return restoreLinux(e);
        }
    } else if (builtin.os.tag.isDarwin()) {
        // From another identity, return to the process's first.
        if (acting != null) _ = pthread_setugid_np(kauth_none, kauth_none);
        if (pthread_setugid_np(id.uid, id.gid) != 0) return errno();
    } else return .NOSYS;
    var saved: Acting = .{ .uid = id.uid, .gid = id.gid, .gids = undefined, .n = @intCast(@min(id.gids.len, max_groups)) };
    @memcpy(saved.gids[0..saved.n], id.gids[0..saved.n]);
    acting = saved;
    return .SUCCESS;
}

/// Puts this thread's Linux identity back to the server's, returning `e`:
/// its capabilities come back first, and its file-system IDs follow its
/// effective ones again.
fn restoreLinux(e: E) E {
    const linux = std.os.linux;
    _ = raiseCapabilities();
    _ = linux.syscall1(.setfsuid, linux.geteuid());
    _ = linux.syscall1(.setfsgid, linux.getegid());
    _ = linux.syscall2(.setgroups, server_groups_len, @intFromPtr(&server_groups));
    return e;
}

/// Linux's capability sets, in version 3's two 32-bit words.
const CapHeader = extern struct { version: u32 = 0x20080522, pid: i32 = 0 };
const CapData = [2]extern struct { effective: u32, permitted: u32, inheritable: u32 };

/// This thread's capabilities; pid 0 names the calling thread.
fn capabilities(data: *CapData) E {
    var header: CapHeader = .{};
    return std.os.linux.errno(std.os.linux.syscall2(.capget, @intFromPtr(&header), @intFromPtr(data)));
}

fn setCapabilities(data: *const CapData) E {
    var header: CapHeader = .{};
    return std.os.linux.errno(std.os.linux.syscall2(.capset, @intFromPtr(&header), @intFromPtr(data)));
}

/// This thread's effective capabilities before `dropCapabilities`, until
/// `raiseCapabilities` restores them.
threadlocal var dropped_effective: ?[2]u32 = null;

/// Clears this thread's effective capabilities, keeping them permitted.
fn dropCapabilities() E {
    var data: CapData = undefined;
    const e = capabilities(&data);
    if (e != .SUCCESS) return e;
    const effective: [2]u32 = .{ data[0].effective, data[1].effective };
    for (&data) |*d| d.effective = 0;
    const se = setCapabilities(&data);
    if (se == .SUCCESS) dropped_effective = effective;
    return se;
}

/// Restores the effective capabilities `dropCapabilities` cleared, if any.
fn raiseCapabilities() E {
    const effective = dropped_effective orelse return .SUCCESS;
    var data: CapData = undefined;
    const e = capabilities(&data);
    if (e != .SUCCESS) return e;
    for (&data, effective) |*d, eff| d.effective = eff;
    const se = setCapabilities(&data);
    if (se == .SUCCESS) dropped_effective = null;
    return se;
}

/// Returns this thread to the server's own identity.
pub fn revert() void {
    if (acting == null) return;
    if (builtin.os.tag == .linux) {
        _ = restoreLinux(.SUCCESS);
    } else if (builtin.os.tag.isDarwin()) {
        _ = pthread_setugid_np(kauth_none, kauth_none);
    }
    acting = null;
}

/// Suspends acting as a caller, for the server's own files
/// or for waiting, returning what to `resume`, by value, as the task may
/// resume on another thread.
pub fn pause() ?Acting {
    const a = acting orelse return null;
    revert();
    return a;
}

pub const ResumeError = error{ResumeFailed};

/// In tests, makes this thread's next `resume` fail, as when the OS
/// refuses the caller's identity, even when nothing was paused.
pub threadlocal var fail_next_resume = false;

/// Acts as the paused caller again. On failure the thread is left as the
/// server, so the request must go no further: callers return the error.
pub fn @"resume"(paused: ?Acting) ResumeError!void {
    if (builtin.is_test and fail_next_resume) {
        fail_next_resume = false;
        return error.ResumeFailed;
    }
    if (paused) |*a| if (become(a.identity()) != .SUCCESS) return error.ResumeFailed;
}

/// Locks `m`. A thread acting as a caller waits for it as the server, so
/// an `Io` that runs another task on this thread meanwhile, or moves this
/// one to another, runs nothing as the wrong identity.
pub fn lockAsServer(m: *std.Io.Mutex, io: std.Io) (std.Io.Cancelable || ResumeError)!void {
    if (m.tryLock()) return;
    const caller = pause();
    m.lock(io) catch |err| {
        @"resume"(caller) catch {};
        return err;
    };
    @"resume"(caller) catch |err| {
        m.unlock(io);
        return err;
    };
}

pub fn isRoot() bool {
    return switch (builtin.os.tag) {
        .linux => std.os.linux.geteuid() == 0,
        else => c.geteuid() == 0,
    };
}

/// File-system capacity, from `statfs` (macOS) or `statvfs` (Linux).
pub const FsStat = struct {
    block_size: u64,
    blocks: u64,
    blocks_free: u64,
    blocks_avail: u64,
    files: u64,
    files_free: u64,
    /// Free to unprivileged users; on macOS, which doesn't say, the free count.
    files_avail: u64,
};

const MacStatfs = extern struct {
    bsize: u32,
    iosize: i32,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    owner: u32,
    type: u32,
    flags: u32,
    fssubtype: u32,
    fstypename: [16]u8,
    mntonname: [1024]u8,
    mntfromname: [1024]u8,
    flags_ext: u32,
    reserved: [7]u32,
};

const LinuxStatvfs = extern struct {
    bsize: c_ulong,
    frsize: c_ulong,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    favail: u64,
    fsid: c_ulong,
    flag: c_ulong,
    namemax: c_ulong,
    spare: [16]c_int,
};

const fstatfs_symbol = if (builtin.os.tag.isDarwin() and builtin.cpu.arch == .x86_64) "fstatfs$INODE64" else "fstatfs";
const macFstatfs = @extern(*const fn (Fd, *MacStatfs) callconv(.c) c_int, .{ .name = fstatfs_symbol });
extern "c" fn fstatvfs(fd: Fd, buf: *LinuxStatvfs) c_int;

/// Opens, safely, a directory on the file system holding `path`: the
/// directory itself, else (a file or a link) the one holding it.
fn openFsOf(path: [*:0]const u8, fd: *Fd) E {
    const e = openDirSafe(path, fd);
    if (e != .NOTDIR and e != .LOOP) return e;
    var parent: Parent = undefined;
    const pe = parent.open(path);
    fd.* = parent.fd;
    return pe;
}

/// The capacity of the file system holding `path`, reached safely.
pub fn fsStat(path: [*:0]const u8, out: *FsStat) E {
    var fd: Fd = undefined;
    const e = openFsOf(path, &fd);
    if (e != .SUCCESS) return e;
    defer closeFd(fd);
    if (builtin.os.tag.isDarwin()) {
        var s: MacStatfs = undefined;
        if (macFstatfs(fd, &s) != 0) return errno();
        out.* = .{ .block_size = s.bsize, .blocks = s.blocks, .blocks_free = s.bfree, .blocks_avail = s.bavail, .files = s.files, .files_free = s.ffree, .files_avail = s.ffree };
    } else {
        var s: LinuxStatvfs = undefined;
        if (fstatvfs(fd, &s) != 0) return errno();
        out.* = .{ .block_size = s.frsize, .blocks = s.blocks, .blocks_free = s.bfree, .blocks_avail = s.bavail, .files = s.files, .files_free = s.ffree, .files_avail = s.favail };
    }
    return .SUCCESS;
}

/// Whether names on the file system holding `path`, reached safely, are
/// case-sensitive.
pub fn caseSensitive(path: [*:0]const u8) bool {
    if (!builtin.os.tag.isDarwin()) return true;
    var fd: Fd = undefined;
    if (openFsOf(path, &fd) != .SUCCESS) return true;
    defer closeFd(fd);
    const _PC_CASE_SENSITIVE = 11;
    return fpathconf(fd, _PC_CASE_SENSITIVE) != 0;
}
extern "c" fn fpathconf(fd: Fd, name: c_int) c_long;

/// Reads the target of the symbolic link at `path` into `out`, refusing
/// links before it as `lstatSafe` does.
pub fn readLinkSafe(path: [*:0]const u8, out: []u8, result: *[]const u8) E {
    var parent: Parent = undefined;
    const e = parent.open(path);
    if (e != .SUCCESS) return e;
    defer closeFd(parent.fd);
    const n = c.readlinkat(parent.fd, parent.name, out.ptr, out.len);
    if (n < 0) return errno();
    result.* = out[0..@intCast(n)];
    return .SUCCESS;
}

/// A directory's entries, read in order.
pub const DirReader = struct {
    dir: *c.DIR,

    /// Reads the directory open at `fd`, taking ownership of it.
    pub fn fromFd(fd: Fd, out: *DirReader) E {
        out.dir = c.fdopendir(fd) orelse {
            const e = errno();
            closeFd(fd);
            return e;
        };
        return .SUCCESS;
    }

    pub fn close(r: *DirReader) void {
        _ = c.closedir(r.dir);
    }

    pub const Entry = struct { ino: u64, name: [:0]const u8 };

    pub fn next(r: *DirReader) ?Entry {
        const ent = c.readdir(r.dir) orelse return null;
        return .{ .ino = ent.ino, .name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.name)), 0) };
    }
};

/// The user and group IDs of `nobody`, for squashing.
pub fn nobody() struct { uid: u32, gid: u32 } {
    if (c.getpwnam("nobody")) |pw| return .{ .uid = pw.uid, .gid = pw.gid };
    return .{ .uid = 65534, .gid = 65534 };
}

/// The most bytes of a kernel file handle a handle of ours carries.
pub const max_kernel_handle = 36;

/// A Linux file handle, from `name_to_handle_at`, for `open_by_handle_at`.
pub const KernelHandle = struct {
    /// The file system's handle type, with the kernel's flags for
    /// connectable (`FILEID_IS_CONNECTABLE`) and directory handles.
    type: u32,
    len: u8,
    bytes: [max_kernel_handle]u8,

    /// The type bits a handle of ours can carry: its low byte (file
    /// systems' types are all below 256) and the two flags.
    pub const type_bits: u32 = 0x300ff;
};

/// `struct file_handle`, with room for what a handle of ours carries.
const RawHandle = extern struct {
    bytes: u32,
    type: i32,
    f: [max_kernel_handle]u8,
};

/// Asks for a handle encoding the file's directory too (Linux 6.13+).
const AT_HANDLE_CONNECTABLE = 0x002;

/// The kernel's handle for `dir`'s entry `name`, not following a final
/// link: connectable where the file system offers it, so a file the kernel
/// no longer caches opens connected through its directory (a plain handle
/// opens it with no path), else plain. False where there's none that fits
/// (macOS; file systems without handles; types or sizes ours can't carry).
pub fn kernelHandle(dir: Fd, name: [*:0]const u8, out: *KernelHandle) bool {
    if (builtin.os.tag != .linux) return false;
    const linux = std.os.linux;
    for ([_]usize{ AT_HANDLE_CONNECTABLE, 0 }) |flags| {
        var raw: RawHandle = .{ .bytes = max_kernel_handle, .type = 0, .f = undefined };
        var mount_id: i32 = 0;
        const rc = linux.syscall5(.name_to_handle_at, @bitCast(@as(isize, dir)), @intFromPtr(name), @intFromPtr(&raw), @intFromPtr(&mount_id), flags);
        if (linux.errno(rc) != .SUCCESS) continue;
        const t: u32 = @bitCast(raw.type);
        if (t & ~KernelHandle.type_bits != 0 or raw.bytes > max_kernel_handle) continue;
        out.* = .{ .type = t, .len = @intCast(raw.bytes), .bytes = @splat(0) };
        @memcpy(out.bytes[0..raw.bytes], raw.f[0..raw.bytes]);
        return true;
    }
    return false;
}

/// Opens the file `h` names, for paths and metadata only (`O_PATH`), on
/// the file system of `mount_fd`, a directory opened for reading:
/// `open_by_handle_at`, which needs `CAP_DAC_READ_SEARCH`.
pub fn openByHandle(mount_fd: Fd, h: *const KernelHandle, fd: *Fd) E {
    if (builtin.os.tag != .linux) return .NOSYS;
    const linux = std.os.linux;
    var raw: RawHandle = .{ .bytes = h.len, .type = @bitCast(h.type), .f = h.bytes };
    const o: c.O = .{ .PATH = true, .CLOEXEC = true };
    const rc = linux.syscall3(.open_by_handle_at, @bitCast(@as(isize, mount_fd)), @intFromPtr(&raw), @as(u32, @bitCast(o)));
    const e = linux.errno(rc);
    if (e != .SUCCESS) return e;
    fd.* = @intCast(rc);
    return .SUCCESS;
}

/// The path the kernel gives `fd`'s file, from `/proc/self/fd`: where it
/// was reached, ` (deleted)` appended once it's removed, or only its name
/// for a file reached by handle without its directory (a plain handle to
/// a file the kernel no longer caches); callers check it.
pub fn fdPath(fd: Fd, out: *[max_path + 1]u8, result: *[:0]const u8) E {
    var link_buf: [32]u8 = undefined;
    const link = std.fmt.bufPrintSentinel(&link_buf, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
    const n = c.readlink(link, out, max_path);
    if (n < 0) return errno();
    out[@intCast(n)] = 0;
    result.* = out[0..@intCast(n) :0];
    return .SUCCESS;
}

extern "c" fn fsgetpath(buf: [*]u8, size: usize, fsid: *const [2]i32, objid: u64) isize;

/// The path of the file with inode `ino` on the volume `fsid` (`statfs`'s
/// `f_fsid`), from macOS's `fsgetpath`, as the file system knows it now.
pub fn pathById(fsid: [2]i32, ino: u64, out: *[max_path + 1]u8, result: *[:0]const u8) E {
    if (!builtin.os.tag.isDarwin()) return .NOSYS;
    const n = fsgetpath(out, out.len, &fsid, ino);
    if (n < 0) return errno();
    const len = std.mem.indexOfScalar(u8, out[0..@intCast(n)], 0) orelse return .NAMETOOLONG;
    result.* = out[0..len :0];
    return .SUCCESS;
}

/// What identifies a file system: its device number and mount (Linux),
/// an ID from its UUID where it has one, and on macOS, `f_fsid`.
pub const Volume = struct {
    dev: u64,
    mnt: u64,
    /// From the file system's UUID, stable across reboots and device
    /// renumbering; null where there's none.
    uuid_id: ?u64,
    /// macOS's `f_fsid`, for `fsgetpath`.
    fsid: [2]i32,
};

/// Opens, for `volumeOf`, `dir`'s entry `name` if it's a directory, else
/// `dir` itself, on the same file system unless the entry is a mount of
/// its own (on Linux, it's opened for paths only instead, so even those
/// count). A directory is opened for reading where it can be, for XFS.
pub fn openForVolume(dir: Fd, name: [*:0]const u8, is_dir: bool, fd: *Fd) E {
    if (builtin.os.tag == .linux) {
        if (is_dir and openIn(dir, name, .{ .DIRECTORY = true }, 0, fd) == .SUCCESS) return .SUCCESS;
        return openIn(dir, name, .{ .PATH = true }, 0, fd);
    }
    const O_EXEC: u32 = 0x40000000; // with O_DIRECTORY, O_SEARCH
    const search: c.O = @bitCast(@as(u32, @bitCast(c.O{ .DIRECTORY = true })) | O_EXEC);
    return openIn(dir, if (is_dir) name else ".", search, 0, fd);
}

/// Linux's `struct statfs` on 64-bit systems.
const LinuxStatfs = extern struct {
    type: isize,
    bsize: isize,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    namelen: isize,
    frsize: isize,
    flags: isize,
    spare: [4]isize,
};

/// File systems whose Linux `f_fsid` comes from their UUID: ext2, 3, and
/// 4; Btrfs (each subvolume its own); ZFS; and F2FS.
const uuid_fsid_types = [_]u32{ 0xEF53, 0x9123683E, 0x2FC12FC1, 0xF2F52010 };
/// XFS, whose `f_fsid` is its device number; its UUID comes by ioctl.
const xfs_type = 0x58465342;
/// `FS_IOC_GETFSUUID`: `_IOR(0x15, 0, struct fsuuid2)`, 17 bytes.
const FS_IOC_GETFSUUID = 0x80111500;

extern "c" fn fgetattrlist(fd: Fd, list: *const anyopaque, buf: *anyopaque, size: usize, options: u32) c_int;

/// The volume holding the directory open at `dir`: opened for search
/// (`O_PATH` or `O_SEARCH`) suffices, but on Linux XFS's UUID needs it
/// opened for reading.
pub fn volumeOf(dir: Fd, out: *Volume) E {
    var a: Attr = undefined;
    const se = fstat(dir, &a);
    if (se != .SUCCESS) return se;
    out.* = .{ .dev = a.dev, .mnt = a.mnt, .uuid_id = null, .fsid = .{ 0, 0 } };
    if (builtin.os.tag == .linux) {
        comptime std.debug.assert(@sizeOf(usize) == 8);
        const linux = std.os.linux;
        var s: LinuxStatfs = undefined;
        const e = linux.errno(linux.syscall2(.fstatfs, @bitCast(@as(isize, dir)), @intFromPtr(&s)));
        if (e != .SUCCESS) return e;
        const t: u32 = @truncate(@as(usize, @bitCast(s.type)));
        const fsid: u64 = @as(u64, @as(u32, @bitCast(s.fsid[1]))) << 32 | @as(u32, @bitCast(s.fsid[0]));
        if (std.mem.indexOfScalar(u32, &uuid_fsid_types, t) != null and fsid != 0) {
            out.uuid_id = fsid;
        } else if (t == xfs_type) {
            var u: extern struct { len: u8, uuid: [16]u8 } = .{ .len = 16, .uuid = @splat(0) };
            if (linux.errno(linux.syscall3(.ioctl, @bitCast(@as(isize, dir)), FS_IOC_GETFSUUID, @intFromPtr(&u))) == .SUCCESS and u.len > 0)
                out.uuid_id = std.hash.Wyhash.hash(xfs_type, u.uuid[0..@min(u.len, 16)]);
        }
    } else if (builtin.os.tag.isDarwin()) {
        var s: MacStatfs = undefined;
        if (macFstatfs(dir, &s) != 0) return errno();
        out.fsid = s.fsid;
        const AttrList = extern struct {
            bitmapcount: u16 = 5, // ATTR_BIT_MAP_COUNT
            reserved: u16 = 0,
            commonattr: u32 = 0,
            volattr: u32 = 0x80000000 | 0x00040000, // ATTR_VOL_INFO | ATTR_VOL_UUID
            dirattr: u32 = 0,
            fileattr: u32 = 0,
            forkattr: u32 = 0,
        };
        var buf: extern struct { len: u32 align(1), uuid: [16]u8 align(1) } = undefined;
        if (fgetattrlist(dir, &AttrList{}, &buf, @sizeOf(@TypeOf(buf)), 0) == 0 and buf.len >= 20 and !std.mem.allEqual(u8, &buf.uuid, 0))
            out.uuid_id = std.hash.Wyhash.hash(0, &buf.uuid);
    }
    return .SUCCESS;
}

/// The mount points, in the order mounted: Linux's `/proc/self/mountinfo`,
/// macOS's `getfsstat`. Owned by `gpa`.
pub fn mountPoints(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![][:0]u8 {
    var out: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (out.items) |p| gpa.free(p);
        out.deinit(gpa);
    }
    if (builtin.os.tag == .linux) {
        const text = try mountInfo(gpa);
        defer gpa.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            // ID, parent ID, major:minor, root, mount point, ...
            var fields = std.mem.splitScalar(u8, line, ' ');
            for (0..4) |_| _ = fields.next() orelse break;
            const escaped = fields.next() orelse continue;
            const point = try unescapeMountPoint(gpa, escaped);
            out.append(gpa, point) catch |err| {
                gpa.free(point);
                return err;
            };
        }
    } else if (builtin.os.tag.isDarwin()) {
        const all = try fileSystems(gpa);
        defer gpa.free(all);
        for (all) |*s| {
            const point = try gpa.dupeSentinel(u8, std.mem.sliceTo(&s.mntonname, 0), 0);
            out.append(gpa, point) catch |err| {
                gpa.free(point);
                return err;
            };
        }
    }
    return out.toOwnedSlice(gpa);
}

/// The device numbers of the mounted file systems, as `Attr.dev` gives
/// them: Linux's `/proc/self/mountinfo`, macOS's `getfsstat` (`f_fsid`'s
/// first word). Owned by `gpa`.
pub fn mountedDevices(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u64 {
    var out: std.ArrayList(u64) = .empty;
    errdefer out.deinit(gpa);
    if (builtin.os.tag == .linux) {
        const text = try mountInfo(gpa);
        defer gpa.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var fields = std.mem.splitScalar(u8, line, ' ');
            for (0..2) |_| _ = fields.next() orelse break;
            const dev = fields.next() orelse continue;
            const colon = std.mem.indexOfScalar(u8, dev, ':') orelse continue;
            const major = std.fmt.parseInt(u32, dev[0..colon], 10) catch continue;
            const minor = std.fmt.parseInt(u32, dev[colon + 1 ..], 10) catch continue;
            try out.append(gpa, @as(u64, major) << 32 | minor);
        }
    } else if (builtin.os.tag.isDarwin()) {
        const all = try fileSystems(gpa);
        defer gpa.free(all);
        for (all) |s| try out.append(gpa, @as(u32, @bitCast(s.fsid[0])));
    }
    return out.toOwnedSlice(gpa);
}

/// Linux's `/proc/self/mountinfo`, whole. Owned by `gpa`.
fn mountInfo(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u8 {
    const fd = c.open("/proc/self/mountinfo", .{ .CLOEXEC = true }, @as(c.mode_t, 0));
    if (fd < 0) return error.Unexpected;
    defer closeFd(fd);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    while (true) {
        try text.ensureUnusedCapacity(gpa, 16384);
        const r = c.read(fd, text.unusedCapacitySlice().ptr, text.unusedCapacitySlice().len);
        if (r < 0) {
            if (errno() == .INTR) continue;
            return error.Unexpected;
        }
        if (r == 0) break;
        text.items.len += @intCast(r);
    }
    return text.toOwnedSlice(gpa);
}

/// macOS's mounted file systems, from `getfsstat`. Owned by `gpa`.
fn fileSystems(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]MacStatfs {
    const MNT_NOWAIT = 2;
    const n = getfsstat(null, 0, MNT_NOWAIT);
    if (n < 0) return error.Unexpected;
    const all = try gpa.alloc(MacStatfs, @intCast(n + 8));
    errdefer gpa.free(all);
    const got = getfsstat(all.ptr, @intCast(all.len * @sizeOf(MacStatfs)), MNT_NOWAIT);
    if (got < 0) return error.Unexpected;
    if (!gpa.resize(all, @intCast(got))) {
        const fit = try gpa.dupe(MacStatfs, all[0..@intCast(got)]);
        gpa.free(all);
        return fit;
    }
    return all[0..@intCast(got)];
}

const getfsstat_symbol = if (builtin.os.tag.isDarwin() and builtin.cpu.arch == .x86_64) "getfsstat$INODE64" else "getfsstat";
const getfsstat = @extern(*const fn (?[*]MacStatfs, c_int, c_int) callconv(.c) c_int, .{ .name = getfsstat_symbol });

/// A mount point as `/proc/self/mountinfo` writes it, its spaces, tabs,
/// newlines, and backslashes as octal escapes.
pub fn unescapeMountPoint(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![:0]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(gpa, text.len + 1);
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\\' and i + 4 <= text.len) {
            if (std.fmt.parseInt(u8, text[i + 1 .. i + 4], 8)) |b| {
                out.appendAssumeCapacity(b);
                i += 4;
                continue;
            } else |_| {}
        }
        out.appendAssumeCapacity(text[i]);
        i += 1;
    }
    return out.toOwnedSliceSentinel(gpa, 0);
}

extern "c" fn realpath(noalias path: [*:0]const u8, noalias resolved: [*]u8) ?[*:0]u8;

pub const max_path = c.PATH_MAX;

/// Sets `result` to the canonical absolute path of `path`, resolving `.`,
/// `..`, and symbolic links, in `out`.
pub fn canonical(path: []const u8, out: *[max_path]u8, result: *[]const u8) E {
    var z: [max_path]u8 = undefined;
    if (path.len >= z.len) return .NAMETOOLONG;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    const resolved = realpath(z[0..path.len :0], out) orelse return errno();
    result.* = std.mem.span(resolved);
    return .SUCCESS;
}

fn errno() E {
    return @fromBackingInt(@intCast(c._errno().*));
}

const testing = std.testing;

test "safe opens refuse links in any component; descriptor-relative calls" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.symLink(io, "real", "alias", .{});
    var root_buf: [max_path]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    var buf: [max_path + 1]u8 = undefined;
    const real = try std.fmt.bufPrintSentinel(&buf, "{s}/real", .{root}, 0);
    var dir: Fd = undefined;
    try testing.expectEqual(E.SUCCESS, openSafe(real, .{ .DIRECTORY = true }, 0, &dir));
    defer closeFd(dir);

    var fd: Fd = undefined;
    try testing.expectEqual(E.SUCCESS, createIn(dir, "hal", 0o600, &fd));
    try testing.expectEqual(E.EXIST, createIn(dir, "hal", 0o600, &fd)); // fd unchanged
    try testing.expectEqual(E.SUCCESS, writeAt(fd, 3, "9000"));
    try testing.expectEqual(E.SUCCESS, sync(fd));
    var out: [16]u8 = undefined;
    var n: usize = 0;
    try testing.expectEqual(E.SUCCESS, readFd(fd, 0, &out, &n));
    try testing.expectEqualSlices(u8, "\x00\x00\x009000", out[0..n]);
    try testing.expectEqual(E.SUCCESS, truncateFd(fd, 2));
    try testing.expectEqual(E.SUCCESS, chmodFd(fd, 0o640));
    try testing.expectEqual(E.SUCCESS, setTimesFd(fd, .omit, .{ .at = .{ .sec = 1_000_000_000, .nsec = 7 } }));
    var attr: Attr = undefined;
    try testing.expectEqual(E.SUCCESS, fstat(fd, &attr));
    try testing.expectEqual(2, attr.size);
    try testing.expectEqual(0o640, attr.mode & 0o777);
    try testing.expectEqual(1_000_000_000, attr.mtime.sec);
    closeFd(fd);

    // The same directory through a link in the path is refused.
    const through = try std.fmt.bufPrintSentinel(&buf, "{s}/alias/hal", .{root}, 0);
    try testing.expect(openSafe(through, .{}, 0, &fd) != .SUCCESS);
    const direct = try std.fmt.bufPrintSentinel(&buf, "{s}/real/hal", .{root}, 0);
    try testing.expectEqual(E.SUCCESS, openVerified(direct, .{}, attr.ino, &fd, &attr));
    closeFd(fd);
    try testing.expectEqual(E.STALE, openVerified(direct, .{}, attr.ino + 1, &fd, &attr));

    try testing.expectEqual(E.SUCCESS, mkdirIn(dir, "sub", 0o755));
    try testing.expectEqual(E.SUCCESS, symlinkIn("hal", dir, "link"));
    try testing.expectEqual(E.SUCCESS, chownIn(dir, "link", null, null));
    try testing.expectEqual(E.SUCCESS, setTimesIn(dir, "link", .now, .now));
    try testing.expectEqual(E.SUCCESS, chmodIn(dir, "sub", 0o700));
    try testing.expectEqual(E.SUCCESS, linkIn(dir, "hal", dir, "hal2"));
    try testing.expectEqual(E.SUCCESS, statAt(dir, "hal2", &attr));
    try testing.expectEqual(2, attr.nlink);
    try testing.expectEqual(E.SUCCESS, renameIn(dir, "hal2", dir, "sub/hal3"));
    try testing.expectEqual(E.SUCCESS, mknodIn(dir, "fifo", std.posix.S.IFIFO | 0o600, 0));
    try testing.expectEqual(E.SUCCESS, statAt(dir, "fifo", &attr));
    try testing.expectEqual(std.posix.S.IFIFO, attr.mode & std.posix.S.IFMT);
    try testing.expectEqual(E.NOTEMPTY, rmdirIn(dir, "sub"));
    try testing.expectEqual(E.SUCCESS, unlinkIn(dir, "sub/hal3"));
    try testing.expectEqual(E.SUCCESS, rmdirIn(dir, "sub"));
}

test "safe stats and link reads refuse links before the last component" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/hal", .data = "9000" });
    try tmp.dir.symLink(io, "hal", "real/link", .{});
    try tmp.dir.symLink(io, "real", "alias", .{});
    var root_buf: [max_path]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var buf: [max_path + 1]u8 = undefined;
    var attr: Attr = undefined;
    var out: [16]u8 = undefined;
    var target: []const u8 = undefined;
    var s: FsStat = undefined;

    // Direct paths work, and a final link is the link itself.
    var path = try std.fmt.bufPrintSentinel(&buf, "{s}/real/link", .{root}, 0);
    try testing.expectEqual(E.SUCCESS, lstatSafe(path, &attr));
    try testing.expectEqual(posix.S.IFLNK, attr.mode & posix.S.IFMT);
    try testing.expectEqual(E.SUCCESS, readLinkSafe(path, &out, &target));
    try testing.expectEqualStrings("hal", target);
    try testing.expectEqual(E.SUCCESS, fsStat(path, &s));
    try testing.expect(s.files_avail <= s.files_free);
    path = try std.fmt.bufPrintSentinel(&buf, "{s}/real", .{root}, 0);
    try testing.expectEqual(E.SUCCESS, fsStat(path, &s));
    try testing.expectEqual(E.SUCCESS, lstatSafe("/", &attr));
    try testing.expectEqual(posix.S.IFDIR, attr.mode & posix.S.IFMT);

    // Through a link mid-path, all are refused, though `lstat` follows it.
    for ([_][]const u8{ "hal", "link" }) |name| {
        path = try std.fmt.bufPrintSentinel(&buf, "{s}/alias/{s}", .{ root, name }, 0);
        try testing.expectEqual(E.SUCCESS, lstat(path, &attr));
        try testing.expectEqual(E.LOOP, lstatSafe(path, &attr));
        try testing.expectEqual(E.LOOP, readLinkSafe(path, &out, &target));
        try testing.expectEqual(E.LOOP, fsStat(path, &s));
    }
    path = try std.fmt.bufPrintSentinel(&buf, "{s}/alias/", .{root}, 0);
    try testing.expectEqual(E.LOOP, lstatSafe(path, &attr));
    try testing.expectEqual(E.LOOP, fsStat(path, &s));
}

test "act as another user, then revert" {
    if (!isRoot()) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [max_path]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var dir: Fd = undefined;
    var z: [max_path + 1]u8 = undefined;
    try testing.expectEqual(E.SUCCESS, openSafe(try std.fmt.bufPrintSentinel(&z, "{s}", .{root}, 0), .{ .DIRECTORY = true }, 0, &dir));
    defer closeFd(dir);
    try testing.expectEqual(E.SUCCESS, chmodFd(dir, 0o777));

    try testing.expectEqual(E.SUCCESS, become(.{ .uid = 4242, .gid = 4242 }));
    defer revert();
    var fd: Fd = undefined;
    try testing.expectEqual(E.SUCCESS, createIn(dir, "theirs", 0o600, &fd));
    closeFd(fd);
    // Acting as 4242, root's directory isn't theirs to change.
    try testing.expectEqual(E.PERM, chmodFd(dir, 0o755));
    const paused = pause();
    try testing.expectEqual(E.SUCCESS, createIn(dir, "server", 0o600, &fd));
    closeFd(fd);
    try @"resume"(paused);
    // Root's override is gone: root's private file can't be opened.
    try testing.expectEqual(E.ACCES, openIn(dir, "server", .{ .ACCMODE = .RDWR }, 0, &fd));
    revert();

    var attr: Attr = undefined;
    try testing.expectEqual(E.SUCCESS, statAt(dir, "theirs", &attr));
    try testing.expectEqual(4242, attr.uid);
    try testing.expectEqual(E.SUCCESS, statAt(dir, "server", &attr));
    try testing.expectEqual(0, attr.uid);
}

test "reverting restores all the server's groups and its own IDs" {
    if (builtin.os.tag != .linux or !isRoot()) return error.SkipZigTest;
    const linux = std.os.linux;
    const none = std.math.maxInt(u32);
    // This thread alone, through raw system calls, takes many groups and an
    // effective GID other than 0, and saves them afresh.
    var original: [64]u32 = undefined;
    const n = linux.getgroups(original.len, &original);
    try testing.expectEqual(E.SUCCESS, linux.errno(n));
    var many: [40]u32 = undefined;
    for (&many, 0..) |*g, i| g.* = @intCast(5000 + i);
    try testing.expectEqual(E.SUCCESS, linux.errno(linux.setgroups(many.len, &many)));
    defer _ = linux.setgroups(n, &original);
    const egid = linux.getegid();
    try testing.expectEqual(E.SUCCESS, linux.errno(linux.setresgid(none, 4243, none)));
    defer _ = linux.setresgid(none, egid, none);
    server_groups_state.store(.unsaved, .release);
    defer server_groups_state.store(.unsaved, .release);

    try testing.expectEqual(E.SUCCESS, become(.{ .uid = 4242, .gid = 4242 }));
    revert();
    var now: [64]u32 = undefined;
    const got = linux.getgroups(now.len, &now);
    try testing.expectEqualSlices(u32, &many, now[0..got]);
    // An invalid ID changes nothing, reporting the current one.
    try testing.expectEqual(4243, linux.syscall1(.setfsgid, none));
    try testing.expectEqual(linux.geteuid(), linux.syscall1(.setfsuid, none));
}

/// This thread's effective capabilities, from `/proc`.
pub fn effectiveCapabilities() !u64 {
    const linux = std.os.linux;
    const rc = linux.open("/proc/thread-self/status", .{}, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Unexpected;
    const fd: Fd = @intCast(rc);
    defer closeFd(fd);
    var buf: [4096]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return error.Unexpected;
    const key = "\nCapEff:\t";
    const i = std.mem.indexOf(u8, buf[0..n], key) orelse return error.Unexpected;
    const start = i + key.len;
    const end = std.mem.indexOfScalarPos(u8, buf[0..n], start, '\n') orelse return error.Unexpected;
    return std.fmt.parseInt(u64, buf[start..end], 16);
}

test "acting as a caller drops root's capabilities, and reverting restores them" {
    if (builtin.os.tag != .linux or !isRoot()) return error.SkipZigTest;
    const server = try effectiveCapabilities();

    try testing.expectEqual(E.SUCCESS, become(.{ .uid = 4242, .gid = 4242 }));
    try testing.expectEqual(0, try effectiveCapabilities());
    // Another identity, then a pause, leave none, and need some to change.
    try testing.expectEqual(E.SUCCESS, become(.{ .uid = 4243, .gid = 4243 }));
    try testing.expectEqual(0, try effectiveCapabilities());
    const paused = pause();
    try testing.expectEqual(server, try effectiveCapabilities());
    try @"resume"(paused);
    try testing.expectEqual(0, try effectiveCapabilities());
    // Acting as root keeps them, as root on the host.
    try testing.expectEqual(E.SUCCESS, become(.{ .uid = 0, .gid = 0 }));
    try testing.expectEqual(server, try effectiveCapabilities());
    try testing.expectEqual(E.SUCCESS, become(.{ .uid = 4242, .gid = 4242 }));
    revert();
    try testing.expectEqual(server, try effectiveCapabilities());
}

test "a failed resume is an error" {
    if (isRoot()) return error.SkipZigTest; // root can become anyone
    try testing.expectError(error.ResumeFailed, @"resume"(.{ .uid = 4242, .gid = 4242, .gids = undefined, .n = 0 }));
    try @"resume"(null);
}

test "an owner opens their own file whatever its mode" {
    if (isRoot()) return error.SkipZigTest; // root needs no override
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "9000" });
    var buf: [max_path]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var z: [max_path + 1]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&z, "{s}/hal", .{root}, 0);
    var attr: Attr = undefined;
    try testing.expectEqual(E.SUCCESS, lstat(path, &attr));
    var fd: Fd = undefined;
    try testing.expectEqual(E.SUCCESS, openSafe(path, .{}, 0, &fd));
    try testing.expectEqual(E.SUCCESS, chmodFd(fd, 0));
    closeFd(fd);

    try testing.expectEqual(E.ACCES, openVerified(path, .{ .ACCMODE = .WRONLY }, attr.ino, &fd, &attr));
    try testing.expectEqual(E.SUCCESS, try openOwned(testing.io, path, .{ .ACCMODE = .WRONLY }, attr.ino, &fd, &attr));
    try testing.expectEqual(E.SUCCESS, writeAt(fd, 0, "2001"));
    closeFd(fd);
    // The mode is as it was.
    try testing.expectEqual(E.SUCCESS, lstat(path, &attr));
    try testing.expectEqual(0, attr.mode & 0o7777);
}

test "owner overrides at once leave the file's mode as it was" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [max_path]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/ro", .{buf[0..n]}, 0);
    defer std.testing.allocator.free(path);
    const Override = struct {
        fn run(p: [*:0]const u8, ino: u64) std.Io.Cancelable!void {
            var fd: Fd = undefined;
            var at: Attr = undefined;
            const e = openOwned(std.testing.io, p, .{ .ACCMODE = .WRONLY }, ino, &fd, &at) catch |err| switch (err) {
                error.ResumeFailed => unreachable, // nothing paused
                else => |x| return x,
            };
            if (e == .SUCCESS) closeFd(fd);
        }
    };
    for (0..200) |_| {
        try tmp.dir.writeFile(io, .{ .sub_path = "ro", .data = "x" });
        try std.testing.expectEqual(0, c.chmod(path, 0o444));
        var a: Attr = undefined;
        try std.testing.expectEqual(E.SUCCESS, lstat(path, &a));
        var group: std.Io.Group = .init;
        defer group.cancel(io);
        for (0..8) |_| try group.concurrent(io, Override.run, .{ path.ptr, a.ino });
        try group.await(io);
        try std.testing.expectEqual(E.SUCCESS, lstat(path, &a));
        try std.testing.expectEqual(0o444, a.mode & 0o777);
        try tmp.dir.deleteFile(io, "ro");
    }
}

test "an override held up on one file holds up none of another stripe's" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [max_path]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    // hal, held up, and art, in another stripe.
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "9000" });
    var z: [max_path + 1]u8 = undefined;
    var hal: Attr = undefined;
    try std.testing.expectEqual(E.SUCCESS, lstat(try std.fmt.bufPrintSentinel(&z, "{s}/hal", .{root}, 0), &hal));
    var art_z: [max_path + 1]u8 = undefined;
    var art: Attr = undefined;
    const art_path = for (0..1000) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "art{d}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "2001" });
        const p = try std.fmt.bufPrintSentinel(&art_z, "{s}/{s}", .{ root, name }, 0);
        try std.testing.expectEqual(E.SUCCESS, lstat(p, &art));
        if (overrideMutex(art.dev, art.ino) != overrideMutex(hal.dev, hal.ino)) break p;
    } else return error.SkipZigTest;
    try std.testing.expectEqual(0, c.chmod(art_path, 0o444));

    // As an open blocking on hal would hold it.
    const held = overrideMutex(hal.dev, hal.ino);
    try held.lock(io);
    defer held.unlock(io);
    const Override = struct {
        fn run(p: [*:0]const u8, ino: u64, done: *std.atomic.Value(bool)) void {
            var fd: Fd = undefined;
            var at: Attr = undefined;
            const e = openOwned(std.testing.io, p, .{ .ACCMODE = .WRONLY }, ino, &fd, &at) catch return;
            if (e == .SUCCESS) closeFd(fd);
            done.store(true, .release);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    var task = try io.concurrent(Override.run, .{ art_path.ptr, art.ino, &done });
    defer task.cancel(io);
    for (0..200) |_| {
        if (done.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(done.load(.acquire));
}

test "offsets past the largest file offset" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "9000" });
    var buf: [max_path]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var z: [max_path + 1]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&z, "{s}/hal", .{root}, 0);
    var fd: Fd = undefined;
    try testing.expectEqual(E.SUCCESS, openSafe(path, .{ .ACCMODE = .RDWR }, 0, &fd));
    defer closeFd(fd);
    var out: [4]u8 = undefined;
    var n: usize = 1;
    for ([_]u64{ std.math.maxInt(i64), std.math.maxInt(i64) + 1, std.math.maxInt(u64) }) |offset| {
        try testing.expectEqual(E.SUCCESS, readFd(fd, offset, &out, &n));
        try testing.expectEqual(0, n);
        try testing.expectEqual(E.FBIG, writeAt(fd, offset, "2001"));
    }
    try testing.expectEqual(E.FBIG, truncateFd(fd, std.math.maxInt(u64)));
}

test "lstat a directory and a missing path" {
    var attr: Attr = undefined;
    try testing.expectEqual(E.SUCCESS, lstat("/", &attr));
    try testing.expectEqual(posix.S.IFDIR, attr.mode & posix.S.IFMT);
    try testing.expect(attr.ino != 0);
    try testing.expectEqual(E.NOENT, lstat("/skynet/does/not/exist", &attr));
}

test "mount points unescape as mountinfo escapes them" {
    const p = try unescapeMountPoint(testing.allocator, "/srv/hal\\0409000\\134x\\");
    defer testing.allocator.free(p);
    try testing.expectEqualStrings("/srv/hal 9000\\x\\", p);
}
