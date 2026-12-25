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
        return openDirSafe(toZ(&p.dir_buf, dir) orelse return .NAMETOOLONG, &p.fd);
    }
};

/// `s` copied into `buf`, NUL-terminated; null if it's longer than a path.
pub fn toZ(buf: *[max_path + 1]u8, s: []const u8) ?[:0]const u8 {
    if (s.len > max_path) return null;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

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
        // macOS reports `st_gen` only to root, and APFS and HFS+ never
        // reuse inode numbers, so it adds nothing.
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

/// In tests, the inodes this thread's syncs flushed, in order, and the
/// error the next answers, if any, as a failing or full drive would.
pub const SyncLog = struct {
    inodes: [8]u64 = @splat(0),
    count: usize = 0,
    fail_next: ?E = null,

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

extern "c" fn sync_file_range(fd: Fd, off: i64, n: i64, flags: c_uint) c_int;

/// Starts writing `len` bytes at `off` of `fd` to disk without waiting
/// for them (Linux's `sync_file_range` with `SYNC_FILE_RANGE_WRITE`), so
/// the disk works while the network does and a later COMMIT finds them
/// written; elsewhere nothing. Best effort: a failure leaves the data to
/// the kernel's own writeback.
pub fn startWriteback(fd: Fd, off: u64, len: usize) void {
    if (builtin.os.tag != .linux) return;
    const sync_file_range_write = 2;
    _ = sync_file_range(fd, @intCast(off), @intCast(len), sync_file_range_write);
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
    defer sync_log.fail_next = null;
    return sync_log.fail_next;
}

pub fn truncateFd(fd: Fd, size: u64) E {
    return check(c.ftruncate(fd, std.math.cast(c.off_t, size) orelse return .FBIG));
}

/// Changes the mode of the file open at `fd`.
fn chmodFd(fd: Fd, mode: u32) E {
    return check(c.fchmod(fd, @intCast(mode & 0o7777)));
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

/// Changes the owner, the group, or both (null leaves one as it is) of
/// `dir`'s entry `name`, or of a link itself, never following one.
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
/// stripe.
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
/// file this process's user owns, briefly grants the owner read and write
/// to open it, as a local owner could: an owner may always change a file's
/// mode, and a file stays usable once open. Linux's kernel server calls
/// this the owner override. The mode is granted and restored through the
/// file itself (`Held`), and restored through the descriptor opened where
/// that's the file, so renaming or swapping its name meanwhile can't put
/// either change on another file.
pub fn openOwned(io: std.Io, path: [*:0]const u8, flags: c.O, ino: u64, fd: *Fd, attr: *Attr) std.Io.Cancelable!E {
    const e = openVerified(path, flags, ino, fd, attr);
    if (e != .ACCES) return e;
    const owner = c.geteuid();
    var parent: Parent = undefined;
    if (parent.open(path) != .SUCCESS) return e;
    defer closeFd(parent.fd);
    const dir = parent.fd;
    const name = parent.name;
    var found: Attr = undefined;
    if (statAt(dir, name, &found) != .SUCCESS or found.ino != ino) return .STALE;
    const m = overrideMutex(found.dev, ino);
    try m.lock(io);
    defer m.unlock(io);
    var held: Held = undefined;
    const he = held.take(dir, name, found.dev, ino);
    if (he != .SUCCESS) return he;
    defer held.release();
    const before = held.attr;
    if (before.uid != owner or before.mode & std.posix.S.IFMT != std.posix.S.IFREG) return e;
    const mode = before.mode & 0o7777;
    if (held.chmod(mode | 0o600) != .SUCCESS) return e;
    if (builtin.is_test) if (override_hook) |hook| hook(dir, name);
    var o = flags;
    o.NOFOLLOW = true;
    o.NONBLOCK = true;
    o.CLOEXEC = true;
    const r = c.openat(dir, name, o, @as(c.mode_t, 0));
    const open_errno = if (r < 0) errno() else E.SUCCESS;
    const opened = open_errno == .SUCCESS and fstat(r, attr) == .SUCCESS and attr.ino == ino and attr.dev == found.dev;
    _ = if (opened) chmodFd(r, mode) else held.chmod(mode);
    if (open_errno != .SUCCESS) return open_errno;
    if (!opened) {
        closeFd(r);
        return .STALE;
    }
    fd.* = r;
    return .SUCCESS;
}

/// In tests, called by `openOwned` between granting the mode and opening,
/// with the file's directory and name, to change what the name names.
pub var override_hook: ?*const fn (dir: Fd, name: [*:0]const u8) void = null;

/// `dir`'s entry `name`, checked to be the file `dev` and `ino`, held for
/// changing its mode, so a rename or swap of the name can't redirect a
/// change: on Linux, through a descriptor on the file itself, for its
/// metadata only (`O_PATH`), which needs no permission on it; on macOS,
/// which has no such descriptor for a file its owner can't read, by its
/// volume's lookup by ID (`/.vol/DEV/INODE`), or on volumes without one
/// (FAT, network volumes), by name, once a stat shows the name still
/// names the file.
const Held = struct {
    dir: Fd,
    name: [*:0]const u8,
    /// Linux's `O_PATH` descriptor.
    fd: Fd,
    /// As found when taken.
    attr: Attr,

    /// `STALE` if `name` isn't the file `dev` and `ino`.
    fn take(h: *Held, dir: Fd, name: [*:0]const u8, dev: u64, ino: u64) E {
        h.* = .{ .dir = dir, .name = name, .fd = -1, .attr = undefined };
        if (builtin.os.tag == .linux) {
            const r = c.openat(dir, name, .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c.mode_t, 0));
            if (r < 0) return if (errno() == .NOENT) .STALE else errno();
            h.fd = r;
            const e = fstat(r, &h.attr);
            if (e == .SUCCESS and h.attr.ino == ino and h.attr.dev == dev) return .SUCCESS;
            closeFd(r);
            return if (e != .SUCCESS) e else .STALE;
        }
        if (statAt(dir, name, &h.attr) != .SUCCESS or h.attr.ino != ino or h.attr.dev != dev) return .STALE;
        return .SUCCESS;
    }

    fn release(h: *Held) void {
        if (h.fd >= 0) closeFd(h.fd);
    }

    /// Changes the held file's mode: `fchmodat2` with `AT_EMPTY_PATH` on
    /// Linux; on macOS, by ID, else `chmodIn` if `name` still names the
    /// file, else `STALE`, changing nothing.
    fn chmod(h: *const Held, mode: u32) E {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            const rc = linux.syscall4(.fchmodat2, @bitCast(@as(isize, h.fd)), @intFromPtr(""), mode & 0o7777, linux.AT.EMPTY_PATH);
            return linux.errno(rc);
        }
        var by_id_buf: [64]u8 = undefined;
        const by_id = std.fmt.bufPrintSentinel(&by_id_buf, "/.vol/{d}/{d}", .{ h.attr.dev, h.attr.ino }, 0) catch unreachable;
        const e = check(c.fchmodat(c.AT.FDCWD, by_id, @intCast(mode & 0o7777), c.AT.SYMLINK_NOFOLLOW));
        // Volumes without lookup by ID answer NOENT, or ENOTSUP (Zig's
        // OPNOTSUPP, 45) or EOPNOTSUPP (102, which Zig's `E` doesn't name).
        if (e != .NOENT and e != .OPNOTSUPP and e != eopnotsupp_darwin) return e;
        var now: Attr = undefined;
        if (statAt(h.dir, h.name, &now) != .SUCCESS or now.ino != h.attr.ino or now.dev != h.attr.dev) return .STALE;
        return chmodIn(h.dir, h.name, mode);
    }
};

/// macOS's EOPNOTSUPP, apart from its ENOTSUP (Zig's `E.OPNOTSUPP`).
const eopnotsupp_darwin: E = @fromBackingInt(102);

/// Changes the mode of `dir`'s entry `name`, the file `ino`, through
/// `Held`, never during an owner override of it, which would restore the
/// mode it read before this change; `STALE` if `name` names another file.
pub fn chmodInOrdered(io: std.Io, dir: Fd, name: [*:0]const u8, ino: u64, mode: u32) std.Io.Cancelable!E {
    var found: Attr = undefined;
    const se = statAt(dir, name, &found);
    if (se != .SUCCESS) return se;
    if (found.ino != ino) return .STALE;
    const m = overrideMutex(found.dev, ino);
    try m.lock(io);
    defer m.unlock(io);
    var held: Held = undefined;
    const he = held.take(dir, name, found.dev, ino);
    if (he != .SUCCESS) return he;
    defer held.release();
    return held.chmod(mode);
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

/// The parts of a device number as `Attr` gives it (`rdev`), for NFS.
pub fn devParts(rdev: u64) struct { u32, u32 } {
    if (builtin.os.tag.isDarwin()) return .{ @intCast(rdev >> 24 & 0xff), @intCast(rdev & 0xffffff) };
    return .{ @truncate(rdev >> 32), @truncate(rdev) };
}

pub fn isRoot() bool {
    return c.geteuid() == 0;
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
    const type_bits: u32 = 0x300ff;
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
/// `open_by_handle_at`, which needs `CAP_DAC_READ_SEARCH`, raised in this
/// thread's effective set for the call alone where it's permitted, and
/// lowered after, so no other access reads past modes. Nothing between
/// waits, so the thread is the same throughout.
pub fn openByHandle(mount_fd: Fd, h: *const KernelHandle, fd: *Fd) E {
    if (builtin.os.tag != .linux) return .NOSYS;
    const linux = std.os.linux;
    var raw: RawHandle = .{ .bytes = h.len, .type = @bitCast(h.type), .f = h.bytes };
    const o: c.O = .{ .PATH = true, .CLOEXEC = true };
    var caps: ?Capabilities = .get();
    if (caps) |*k| if (!k.raiseReadSearch()) {
        caps = null;
    };
    defer if (caps) |*k| k.lowerReadSearch();
    const rc = linux.syscall3(.open_by_handle_at, @bitCast(@as(isize, mount_fd)), @intFromPtr(&raw), @as(u32, @bitCast(o)));
    const e = linux.errno(rc);
    if (e != .SUCCESS) return e;
    fd.* = @intCast(rc);
    return .SUCCESS;
}

/// Lowers `CAP_DAC_READ_SEARCH` from the calling thread's effective set
/// on Linux, keeping it permitted for `openByHandle`, so the thread's file
/// access is its user's alone. Threads made after inherit the lowered
/// set; capabilities are per thread, so threads made before keep theirs
/// until they call `openByHandle`. Elsewhere, nothing.
pub fn lowerReadSearch() void {
    if (builtin.os.tag != .linux) return;
    var caps = Capabilities.get() orelse return;
    if (caps.data[0].effective & Capabilities.read_search != 0) caps.lowerReadSearch();
}

/// The calling thread's capability sets on Linux (`capget`'s version 3,
/// two words each: std's `cap_user_header_t` has the wrong pid width).
const Capabilities = struct {
    header: Header,
    data: [2]Data,

    const Header = extern struct { version: u32, pid: c_int };
    const Data = extern struct { effective: u32, permitted: u32, inheritable: u32 };
    const version_3 = 0x20080522;
    /// `CAP_DAC_READ_SEARCH`, bit 2 of the first word.
    const read_search: u32 = 1 << 2;

    fn get() ?Capabilities {
        if (builtin.os.tag != .linux) return null;
        const linux = std.os.linux;
        var caps: Capabilities = .{ .header = .{ .version = version_3, .pid = 0 }, .data = @splat(.{ .effective = 0, .permitted = 0, .inheritable = 0 }) };
        if (linux.errno(linux.syscall2(.capget, @intFromPtr(&caps.header), @intFromPtr(&caps.data))) != .SUCCESS) return null;
        return caps;
    }

    /// Makes the sets as `data` says, for this thread.
    fn set(caps: *Capabilities) bool {
        const linux = std.os.linux;
        caps.header = .{ .version = version_3, .pid = 0 };
        return linux.errno(linux.syscall2(.capset, @intFromPtr(&caps.header), @intFromPtr(&caps.data))) == .SUCCESS;
    }

    /// Raises `CAP_DAC_READ_SEARCH` into the effective set; false if it
    /// isn't permitted, or the OS refuses.
    fn raiseReadSearch(caps: *Capabilities) bool {
        if (caps.data[0].permitted & read_search == 0) return false;
        caps.data[0].effective |= read_search;
        return caps.set();
    }

    fn lowerReadSearch(caps: *Capabilities) void {
        caps.data[0].effective &= ~read_search;
        // Refused, the set stays as it was: nothing more to do.
        _ = caps.set();
    }
};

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
    return openIn(dir, if (is_dir) name else ".", dir_search, 0, fd);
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

/// The device numbers of macOS's mounted file systems, as `Attr.dev`
/// gives them: `getfsstat`'s `f_fsid`'s first word. Owned by `gpa`; none
/// elsewhere, where nothing needs them.
pub fn mountedDevices(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u64 {
    var out: std.ArrayList(u64) = .empty;
    errdefer out.deinit(gpa);
    if (builtin.os.tag.isDarwin()) {
        const all = try fileSystems(gpa);
        defer gpa.free(all);
        for (all) |s| try out.append(gpa, @as(u32, @bitCast(s.fsid[0])));
    }
    return out.toOwnedSlice(gpa);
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

test "an owner override's mode changes stay on its file when its name is swapped meanwhile" {
    // docs/reference.md, Identity and access, Owner override
    if (isRoot()) return error.SkipZigTest; // root needs no override
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "9000" });
    try tmp.dir.writeFile(io, .{ .sub_path = "skynet", .data = "" });
    var buf: [max_path]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var z: [max_path + 1]u8 = undefined;
    const hal = try std.fmt.bufPrintSentinel(&z, "{s}/hal", .{root}, 0);
    var attr: Attr = undefined;
    try testing.expectEqual(E.SUCCESS, lstat(hal, &attr));
    // Unwritable by its owner, so opening it for writing overrides.
    try testing.expectEqual(0, c.chmod(hal, 0o044));
    var z2: [max_path + 1]u8 = undefined;
    try testing.expectEqual(0, c.chmod(try std.fmt.bufPrintSentinel(&z2, "{s}/skynet", .{root}, 0), 0o600));

    // Once the mode is granted, `skynet` takes `hal`'s name.
    const Swap = struct {
        fn run(dir: Fd, name: [*:0]const u8) void {
            _ = c.renameat(dir, name, dir, "moved");
            _ = c.renameat(dir, "skynet", dir, name);
        }
    };
    override_hook = Swap.run;
    defer override_hook = null;
    var fd: Fd = undefined;
    var at: Attr = undefined;
    try testing.expectEqual(E.STALE, try openOwned(io, hal, .{ .ACCMODE = .WRONLY }, attr.ino, &fd, &at));

    // The file now named `hal` keeps its mode.
    try testing.expectEqual(E.SUCCESS, lstat(hal, &at));
    try testing.expect(at.ino != attr.ino);
    try testing.expectEqual(0o600, at.mode & 0o7777);
    // And `hal`'s own is restored, under its new name.
    try testing.expectEqual(E.SUCCESS, lstat(try std.fmt.bufPrintSentinel(&z2, "{s}/moved", .{root}, 0), &at));
    try testing.expectEqual(0o044, at.mode & 0o7777);
}

test "owner overrides at once leave the file's mode as it was" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [max_path]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/ro", .{buf[0..n]}, 0);
    defer testing.allocator.free(path);
    const Override = struct {
        fn run(p: [*:0]const u8, ino: u64) std.Io.Cancelable!void {
            var fd: Fd = undefined;
            var at: Attr = undefined;
            const e = try openOwned(testing.io, p, .{ .ACCMODE = .WRONLY }, ino, &fd, &at);
            if (e == .SUCCESS) closeFd(fd);
        }
    };
    for (0..200) |_| {
        try tmp.dir.writeFile(io, .{ .sub_path = "ro", .data = "x" });
        try testing.expectEqual(0, c.chmod(path, 0o444));
        var a: Attr = undefined;
        try testing.expectEqual(E.SUCCESS, lstat(path, &a));
        var group: std.Io.Group = .init;
        defer group.cancel(io);
        for (0..8) |_| try group.concurrent(io, Override.run, .{ path.ptr, a.ino });
        try group.await(io);
        try testing.expectEqual(E.SUCCESS, lstat(path, &a));
        try testing.expectEqual(0o444, a.mode & 0o777);
        try tmp.dir.deleteFile(io, "ro");
    }
}

test "an override held up on one file holds up none of another stripe's" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [max_path]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    // hal, held up, and art, in another stripe.
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "9000" });
    var z: [max_path + 1]u8 = undefined;
    var hal: Attr = undefined;
    try testing.expectEqual(E.SUCCESS, lstat(try std.fmt.bufPrintSentinel(&z, "{s}/hal", .{root}, 0), &hal));
    var art_z: [max_path + 1]u8 = undefined;
    var art: Attr = undefined;
    const art_path = for (0..1000) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "art{d}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "2001" });
        const p = try std.fmt.bufPrintSentinel(&art_z, "{s}/{s}", .{ root, name }, 0);
        try testing.expectEqual(E.SUCCESS, lstat(p, &art));
        if (overrideMutex(art.dev, art.ino) != overrideMutex(hal.dev, hal.ino)) break p;
    } else return error.SkipZigTest;
    try testing.expectEqual(0, c.chmod(art_path, 0o444));

    // As an open blocking on hal would hold it.
    const held = overrideMutex(hal.dev, hal.ino);
    try held.lock(io);
    defer held.unlock(io);
    const Override = struct {
        fn run(p: [*:0]const u8, ino: u64, done: *std.atomic.Value(bool)) void {
            var fd: Fd = undefined;
            var at: Attr = undefined;
            const e = openOwned(testing.io, p, .{ .ACCMODE = .WRONLY }, ino, &fd, &at) catch return;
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
    try testing.expect(done.load(.acquire));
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

test "startWriteback works on a written file, and sync follows it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fd: Fd = undefined;
    try std.testing.expectEqual(E.SUCCESS, createIn(tmp.dir.handle, "f", 0o600, &fd));
    defer closeFd(fd);
    const data: [8192]u8 = @splat(0x5a);
    try std.testing.expectEqual(E.SUCCESS, writeAt(fd, 4096, &data));
    startWriteback(fd, 4096, data.len);
    try std.testing.expectEqual(E.SUCCESS, sync(fd));
    var a: Attr = undefined;
    try std.testing.expectEqual(E.SUCCESS, fstat(fd, &a));
    try std.testing.expectEqual(4096 + data.len, a.size);
}
