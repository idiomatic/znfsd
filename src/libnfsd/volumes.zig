//! File systems by stable ID, so handles outlive reboots and device
//! renumbering, and where to find files on them by handle: on Linux a
//! directory on each, for `open_by_handle_at`; on macOS its `f_fsid`, for
//! `fsgetpath`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const sys = @import("sys.zig");
const exports = @import("exports.zig");

pub const Volumes = struct {
    gpa: std.mem.Allocator,
    mutex: Io.Mutex = .init,
    /// IDs by device and mount, each worked out once.
    ids: std.AutoHashMapUnmanaged(Key, u64) = .empty,
    /// The same by device alone, for folding fileids.
    by_dev: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    /// The export roots and the mounts beneath them, from the last scan.
    mounts: []Mount = &.{},
    /// When that was (the awake clock), to scan at most once a second.
    scanned_at: ?i96 = null,
    /// When IDs of devices no longer mounted were last dropped (macOS).
    pruned_at: ?i96 = null,
    /// The devices mounted now; a field so tests can stand in for the OS.
    mountedDevices: *const fn (gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u64 = sys.mountedDevices,

    /// The most file systems remembered; past it, IDs are worked out
    /// afresh each time.
    pub const max_ids = 4096;
    const scan_interval_ns = std.time.ns_per_s;

    const Key = struct { dev: u64, mnt: u64 };

    pub const Mount = struct {
        id: u64,
        /// An export root, or a mount point beneath one: on Linux, opened
        /// for each lookup, not held, so it can be unmounted.
        path: [:0]u8,
        /// Its device and mount, to check it's the same when opened again.
        dev: u64,
        mnt: u64,
        /// On macOS, its `f_fsid`, for `fsgetpath`.
        fsid: [2]i32,
    };

    /// Where to look for a file by handle: a descriptor of the caller's
    /// own to close (Linux), or an `f_fsid` (macOS).
    pub const Candidate = struct { fd: sys.Fd, fsid: [2]i32 };

    pub const Error = Io.Cancelable || sys.ResumeError;

    pub fn init(gpa: std.mem.Allocator) Volumes {
        return .{ .gpa = gpa };
    }

    pub fn deinit(v: *Volumes) void {
        v.freeMounts(v.mounts);
        v.ids.deinit(v.gpa);
        v.by_dev.deinit(v.gpa);
    }

    fn freeMounts(v: *Volumes, mounts: []Mount) void {
        for (mounts) |m| v.gpa.free(m.path);
        v.gpa.free(mounts);
    }

    /// The ID of the file system holding `dir`'s entry `name`, statted as
    /// `attr`: from its UUID where it has one (`sys.volumeOf`), else its
    /// device number. The first file system seen with an ID keeps it while
    /// it's mounted; another with the same (a cloned disk image, say) gets
    /// its device number.
    pub fn idOf(v: *Volumes, io: Io, attr: sys.Attr, dir: sys.Fd, name: [*:0]const u8) Error!u64 {
        const key: Key = .{ .dev = attr.dev, .mnt = attr.mnt };
        {
            try sys.lockAsServer(&v.mutex, io);
            defer v.mutex.unlock(io);
            // macOS keys file systems by device number alone, which a
            // volume mounted later may reuse: forget those unmounted.
            if (builtin.os.tag.isDarwin()) {
                const now = Io.Clock.awake.now(io).nanoseconds;
                if (v.pruned_at == null or now - v.pruned_at.? >= scan_interval_ns) {
                    v.pruned_at = now;
                    v.pruneUnmounted();
                }
            }
            if (v.ids.get(key)) |id| return id;
        }
        // The file system's directory may not be the caller's to open.
        const caller = sys.pause();
        const id = v.learn(io, key, attr, dir, name);
        try sys.@"resume"(caller);
        return id;
    }

    /// Works out and remembers an ID, as the server.
    fn learn(v: *Volumes, io: Io, key: Key, attr: sys.Attr, dir: sys.Fd, name: [*:0]const u8) Io.Cancelable!u64 {
        var fd: sys.Fd = undefined;
        const is_dir = attr.mode & std.posix.S.IFMT == std.posix.S.IFDIR;
        if (sys.openForVolume(dir, name, is_dir, &fd) != .SUCCESS) return attr.dev;
        defer sys.closeFd(fd);
        var vol: sys.Volume = undefined;
        // Not the file system statted: nothing learned.
        if (sys.volumeOf(fd, &vol) != .SUCCESS or vol.dev != key.dev or vol.mnt != key.mnt) return attr.dev;
        try v.mutex.lock(io);
        defer v.mutex.unlock(io);
        return v.add(key, vol);
    }

    fn add(v: *Volumes, key: Key, vol: sys.Volume) u64 {
        if (v.ids.get(key)) |id| return id;
        var id = vol.uuid_id orelse vol.dev;
        if (vol.uuid_id != null) {
            // A file system remounted under another device number takes its
            // ID back; one whose holder is still mounted is a clone.
            while (v.holderOtherThan(id, key.dev)) |holder| {
                if (!v.forgetIfUnmounted(holder)) {
                    id = vol.dev;
                    break;
                }
            }
        }
        if (v.ids.count() < max_ids) {
            v.ids.put(v.gpa, key, id) catch return id;
            v.by_dev.put(v.gpa, key.dev, id) catch {};
        }
        return id;
    }

    /// A device other than `dev` holding `id`, if any.
    fn holderOtherThan(v: *const Volumes, id: u64, dev: u64) ?u64 {
        var it = v.ids.iterator();
        while (it.next()) |kv| if (kv.value_ptr.* == id and kv.key_ptr.dev != dev) return kv.key_ptr.dev;
        return null;
    }

    /// Forgets the IDs of devices no longer mounted, keeping all if the
    /// mounts can't be read. Not on Linux, where a Btrfs subvolume's device
    /// is in no mount's entry.
    fn pruneUnmounted(v: *Volumes) void {
        const mounted = v.mountedDevices(v.gpa) catch return;
        defer v.gpa.free(mounted);
        var gone: std.ArrayList(u64) = .empty;
        defer gone.deinit(v.gpa);
        var it = v.ids.keyIterator();
        while (it.next()) |k| {
            if (std.mem.indexOfScalar(u64, mounted, k.dev) == null) gone.append(v.gpa, k.dev) catch return;
        }
        for (gone.items) |dev| v.forget(dev);
    }

    /// Forgets `dev`'s IDs if it's no longer mounted, and says whether it
    /// did; not if the mounts can't be read.
    fn forgetIfUnmounted(v: *Volumes, dev: u64) bool {
        const mounted = v.mountedDevices(v.gpa) catch return false;
        defer v.gpa.free(mounted);
        if (std.mem.indexOfScalar(u64, mounted, dev) != null) return false;
        v.forget(dev);
        return true;
    }

    /// Forgets the IDs of device `dev`, in any mount.
    fn forget(v: *Volumes, dev: u64) void {
        _ = v.by_dev.remove(dev);
        var it = v.ids.iterator();
        while (it.next()) |kv| if (kv.key_ptr.dev == dev) {
            v.ids.removeByPtr(kv.key_ptr);
            it = v.ids.iterator(); // removal invalidates the iterator
        };
    }

    /// The ID of the file system with device `dev`, if known, for folding
    /// fileids.
    pub fn idOfDev(v: *Volumes, io: Io, dev: u64) Error!?u64 {
        try sys.lockAsServer(&v.mutex, io);
        defer v.mutex.unlock(io);
        return v.by_dev.get(dev);
    }

    /// Where to look for a file on file system `id` in the export rooted
    /// at `root`, as the server: the scanned mounts with that ID, else
    /// (a Btrfs subvolume, which has no mount of its own) the export
    /// root's. Scans `rules`' export roots and the mounts beneath them
    /// first when `id` isn't known, at most once a second.
    pub fn candidates(v: *Volumes, io: Io, id: u64, rules: []const exports.Rule, root: ?[]const u8, out: *[4]Candidate) Io.Cancelable!usize {
        std.debug.assert(sys.actingAsServer());
        try v.mutex.lock(io);
        var known = v.has(id);
        const now = Io.Clock.awake.now(io).nanoseconds;
        const due = v.scanned_at == null or now - v.scanned_at.? >= scan_interval_ns;
        if (!known and due) {
            v.scanned_at = now;
            v.mutex.unlock(io);
            try v.scan(io, rules);
            try v.mutex.lock(io);
            known = v.has(id);
        }
        // Copied, to open them once the lock is released, as an open can
        // block (a dead network mount).
        var taken: [out.len]struct { path: [sys.max_path + 1]u8, len: usize, dev: u64, mnt: u64, fsid: [2]i32 } = undefined;
        var count: usize = 0;
        for (v.mounts) |m| {
            if (count == out.len) break;
            const take = if (known) m.id == id else root != null and std.mem.eql(u8, m.path, root.?);
            if (!take) continue;
            const t = &taken[count];
            @memcpy(t.path[0..m.path.len], m.path);
            t.path[m.path.len] = 0;
            t.len = m.path.len;
            t.dev = m.dev;
            t.mnt = m.mnt;
            t.fsid = m.fsid;
            count += 1;
        }
        v.mutex.unlock(io);
        var n: usize = 0;
        for (taken[0..count]) |*t| {
            var fd: sys.Fd = -1;
            if (builtin.os.tag == .linux) {
                // For `open_by_handle_at`, on the same mount as scanned.
                if (sys.openSafe(t.path[0..t.len :0], .{ .DIRECTORY = true }, 0, &fd) != .SUCCESS) continue;
                var a: sys.Attr = undefined;
                if (sys.fstat(fd, &a) != .SUCCESS or a.dev != t.dev or a.mnt != t.mnt) {
                    sys.closeFd(fd);
                    continue;
                }
            }
            out[n] = .{ .fd = fd, .fsid = t.fsid };
            n += 1;
        }
        return n;
    }

    fn has(v: *const Volumes, id: u64) bool {
        for (v.mounts) |m| if (m.id == id) return true;
        return false;
    }

    /// Finds the export roots in `rules`, and the mounts beneath them in
    /// the order mounted, as the server.
    fn scan(v: *Volumes, io: Io, rules: []const exports.Rule) Io.Cancelable!void {
        var found: std.ArrayList(Mount) = .empty;
        defer {
            for (found.items) |m| v.gpa.free(m.path);
            found.deinit(v.gpa);
        }
        const points = sys.mountPoints(v.gpa) catch &.{};
        defer {
            for (points) |p| v.gpa.free(p);
            v.gpa.free(points);
        }
        for (rules, 0..) |r, i| {
            const seen = for (rules[0..i]) |o| {
                if (std.mem.eql(u8, o.path, r.path)) break true;
            } else false;
            if (!seen) try v.keep(io, &found, r.path);
        }
        for (points) |p| {
            for (rules) |r| if (exports.contains(r.path, p) and !std.mem.eql(u8, std.mem.trimEnd(u8, r.path, "/"), p)) {
                try v.keep(io, &found, p);
                break;
            };
        }
        const mounts = found.toOwnedSlice(v.gpa) catch return;
        try v.mutex.lock(io);
        const old = v.mounts;
        v.mounts = mounts;
        v.mutex.unlock(io);
        v.freeMounts(old);
    }

    fn keep(v: *Volumes, io: Io, list: *std.ArrayList(Mount), path: []const u8) Io.Cancelable!void {
        if (path.len > sys.max_path) return;
        const z = v.gpa.dupeSentinel(u8, path, 0) catch return;
        var fd: sys.Fd = undefined;
        // XFS's UUID needs it open for reading.
        const e = if (builtin.os.tag == .linux) sys.openSafe(z, .{ .DIRECTORY = true }, 0, &fd) else sys.openDirSafe(z, &fd);
        var vol: sys.Volume = undefined;
        if (e != .SUCCESS or sys.volumeOf(fd, &vol) != .SUCCESS) {
            if (e == .SUCCESS) sys.closeFd(fd);
            v.gpa.free(z);
            return;
        }
        sys.closeFd(fd);
        try v.mutex.lock(io);
        const id = v.add(.{ .dev = vol.dev, .mnt = vol.mnt }, vol);
        v.mutex.unlock(io);
        list.append(v.gpa, .{ .id = id, .path = z, .dev = vol.dev, .mnt = vol.mnt, .fsid = vol.fsid }) catch v.gpa.free(z);
    }
};

const testing = std.testing;

test "a file system's ID is stable, and found by scanning" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "share/dir");
    var buf: [sys.max_path]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/share", .{buf[0..n]}, 0);
    defer testing.allocator.free(root);

    var v: Volumes = .init(testing.allocator);
    defer v.deinit();
    var parent: sys.Parent = undefined;
    try testing.expectEqual(sys.E.SUCCESS, parent.open(root));
    defer sys.closeFd(parent.fd);
    var attr: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.statAt(parent.fd, parent.name, &attr));
    const id = try v.idOf(io, attr, parent.fd, parent.name);
    try testing.expectEqual(id, try v.idOf(io, attr, parent.fd, parent.name));
    try testing.expectEqual(id, (try v.idOfDev(io, attr.dev)).?);
    // APFS and ext4 have UUIDs; a test directory elsewhere may not.
    if (builtin.os.tag.isDarwin()) try testing.expect(id != attr.dev);

    const rules = [_]exports.Rule{.{ .path = root, .client = .any, .options = .{} }};
    var out: [4]Volumes.Candidate = undefined;
    const got = try v.candidates(io, id, &rules, root, &out);
    try testing.expectEqual(1, got);
    if (builtin.os.tag == .linux) sys.closeFd(out[0].fd) else try testing.expectEqual(-1, out[0].fd);
    // An unknown ID gets the export root's, scanned at most once a second.
    try testing.expectEqual(1, try v.candidates(io, id +% 1, &rules, root, &out));
    if (builtin.os.tag == .linux) sys.closeFd(out[0].fd);
    try testing.expectEqual(0, try v.candidates(io, id +% 1, &rules, null, &out));
}

test "the first file system with an ID keeps it" {
    var v: Volumes = .init(testing.allocator);
    defer v.deinit();
    v.mountedDevices = struct {
        fn both(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u64 {
            return gpa.dupe(u64, &.{ 1, 2 });
        }
    }.both;
    const vol: sys.Volume = .{ .dev = 1, .mnt = 1, .uuid_id = 0x2001, .fsid = .{ 0, 0 } };
    try testing.expectEqual(0x2001, v.add(.{ .dev = 1, .mnt = 1 }, vol));
    // Another mount of the same file system shares it.
    try testing.expectEqual(0x2001, v.add(.{ .dev = 1, .mnt = 2 }, vol));
    var clone = vol;
    clone.dev = 2;
    try testing.expectEqual(2, v.add(.{ .dev = 2, .mnt = 3 }, clone));
}

test "a file system remounted under another device number keeps its ID" {
    const Mounted = struct {
        var devs: []const u64 = &.{};
        fn get(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u64 {
            return gpa.dupe(u64, devs);
        }
    };
    var v: Volumes = .init(testing.allocator);
    defer v.deinit();
    v.mountedDevices = Mounted.get;
    const vol: sys.Volume = .{ .dev = 1, .mnt = 1, .uuid_id = 0x2001, .fsid = .{ 0, 0 } };
    try testing.expectEqual(0x2001, v.add(.{ .dev = 1, .mnt = 1 }, vol));
    // Unmounted, then mounted as device 2: the ID goes with it.
    Mounted.devs = &.{ 2, 3 };
    var again = vol;
    again.dev = 2;
    try testing.expectEqual(0x2001, v.add(.{ .dev = 2, .mnt = 2 }, again));
    try testing.expectEqual(null, v.ids.get(.{ .dev = 1, .mnt = 1 }));
    try testing.expectEqual(null, v.by_dev.get(1));
    // A clone, while it's mounted, doesn't.
    var clone = vol;
    clone.dev = 3;
    try testing.expectEqual(3, v.add(.{ .dev = 3, .mnt = 3 }, clone));
    // Nor does any, when the mounts can't be read.
    const Unreadable = struct {
        fn get(_: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u64 {
            return error.Unexpected;
        }
    };
    v.mountedDevices = Unreadable.get;
    clone.dev = 4;
    try testing.expectEqual(4, v.add(.{ .dev = 4, .mnt = 4 }, clone));
}

test "a device number mounted again is learned again" {
    const io = testing.io;
    const Mounted = struct {
        var devs: []const u64 = &.{};
        fn get(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u64 {
            return gpa.dupe(u64, devs);
        }
    };
    var v: Volumes = .init(testing.allocator);
    defer v.deinit();
    v.mountedDevices = Mounted.get;
    _ = v.add(.{ .dev = 7, .mnt = 0 }, .{ .dev = 7, .mnt = 0, .uuid_id = 0x2001, .fsid = .{ 0, 0 } });
    // Device 7 unmounted: what it knew of it goes, so whatever reuses its
    // number is learned afresh.
    Mounted.devs = &.{};
    v.pruneUnmounted();
    try testing.expectEqual(0, v.ids.count());
    try testing.expectEqual(null, try v.idOfDev(io, 7));
}

test "mounted devices include the root's" {
    const devs = try sys.mountedDevices(testing.allocator);
    defer testing.allocator.free(devs);
    var attr: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat("/", &attr));
    try testing.expect(std.mem.indexOfScalar(u64, devs, attr.dev) != null);
}

test "a scan leaves the mounts beneath exports free to unmount" {
    if (builtin.os.tag != .linux or !sys.isRoot()) return error.SkipZigTest;
    const io = testing.io;
    const linux = std.os.linux;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "share/m");
    var buf: [sys.max_path]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/share", .{buf[0..n]}, 0);
    defer testing.allocator.free(root);
    const point = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/m", .{root}, 0);
    defer testing.allocator.free(point);
    if (linux.errno(linux.mount("none", point, "tmpfs", 0, 0)) != .SUCCESS) return error.SkipZigTest;
    var mounted = true;
    defer if (mounted) {
        _ = linux.umount2(point, linux.MNT.DETACH);
    };
    var v: Volumes = .init(testing.allocator);
    defer v.deinit();
    const rules = [_]exports.Rule{.{ .path = root, .client = .any, .options = .{} }};
    var out: [4]Volumes.Candidate = undefined;
    const got = try v.candidates(io, 12345, &rules, root, &out);
    for (out[0..got]) |c| sys.closeFd(c.fd);
    try testing.expectEqual(2, v.mounts.len);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.umount(point)));
    mounted = false;
}

test "mount points unescaped" {
    const p = try sys.mountPoints(testing.allocator);
    defer {
        for (p) |x| testing.allocator.free(x);
        testing.allocator.free(p);
    }
    try testing.expect(p.len > 0);
    try testing.expectEqualStrings("/", p[0]);
}
