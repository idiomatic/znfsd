//! File systems by stable ID, so handles outlive reboots, remounts, and
//! device renumbering.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const sys = @import("sys.zig");

pub const Volumes = struct {
    gpa: std.mem.Allocator,
    mutex: Io.Mutex = .init,
    /// IDs by device and mount, each worked out once.
    ids: std.AutoHashMapUnmanaged(Key, u64) = .empty,
    /// When IDs of devices no longer mounted were last dropped (macOS).
    pruned_at: ?i96 = null,
    /// The devices mounted now; a field so tests can stand in for the OS.
    mountedDevices: *const fn (gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u64 = sys.mountedDevices,

    /// The most file systems remembered; past it, IDs are worked out
    /// afresh each time.
    pub const max_ids = 4096;
    const prune_interval_ns = std.time.ns_per_s;

    const Key = struct { dev: u64, mnt: u64 };

    pub const Error = Io.Cancelable;

    pub fn init(gpa: std.mem.Allocator) Volumes {
        return .{ .gpa = gpa };
    }

    pub fn deinit(v: *Volumes) void {
        v.ids.deinit(v.gpa);
    }

    /// The ID of the file system holding `dir`'s entry `name`, statted as
    /// `attr`: from its UUID where it has one (`sys.volumeOf`), else its
    /// device number. Worked out for each device and mount, so a file
    /// system remounted under another device number keeps it.
    pub fn idOf(v: *Volumes, io: Io, attr: sys.Attr, dir: sys.Fd, name: [*:0]const u8) Error!u64 {
        const key: Key = .{ .dev = attr.dev, .mnt = attr.mnt };
        {
            try v.mutex.lock(io);
            defer v.mutex.unlock(io);
            // macOS keys file systems by device number alone, which a
            // volume mounted later may reuse: forget those unmounted. Linux's
            // mount IDs are never reused.
            if (builtin.os.tag.isDarwin()) {
                const now = Io.Clock.awake.now(io).nanoseconds;
                if (v.pruned_at == null or now - v.pruned_at.? >= prune_interval_ns) {
                    v.pruned_at = now;
                    v.pruneUnmounted();
                }
            }
            if (v.ids.get(key)) |id| return id;
        }
        var fd: sys.Fd = undefined;
        const is_dir = attr.mode & std.posix.S.IFMT == std.posix.S.IFDIR;
        if (sys.openForVolume(dir, name, is_dir, &fd) != .SUCCESS) return attr.dev;
        defer sys.closeFd(fd);
        var vol: sys.Volume = undefined;
        // Not the file system statted: nothing learned.
        if (sys.volumeOf(fd, &vol) != .SUCCESS or vol.dev != key.dev or vol.mnt != key.mnt) return attr.dev;
        const id = vol.uuid_id orelse vol.dev;
        try v.mutex.lock(io);
        defer v.mutex.unlock(io);
        if (v.ids.count() < max_ids) v.ids.put(v.gpa, key, id) catch {};
        return id;
    }

    /// Forgets the IDs of devices no longer mounted, keeping all if the
    /// mounts can't be read.
    fn pruneUnmounted(v: *Volumes) void {
        const mounted = v.mountedDevices(v.gpa) catch return;
        defer v.gpa.free(mounted);
        var it = v.ids.iterator();
        while (it.next()) |kv| if (std.mem.indexOfScalar(u64, mounted, kv.key_ptr.dev) == null) {
            v.ids.removeByPtr(kv.key_ptr);
            it = v.ids.iterator(); // removal invalidates the iterator
        };
    }
};

const testing = std.testing;

test "a file system's ID is stable" {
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
    try testing.expectEqual(id, v.ids.get(.{ .dev = attr.dev, .mnt = attr.mnt }).?);
    // APFS and ext4 have UUIDs; a test directory elsewhere may not.
    if (builtin.os.tag.isDarwin()) try testing.expect(id != attr.dev);
}

test "a device number mounted again is learned again" {
    const Mounted = struct {
        var devs: []const u64 = &.{};
        fn get(gpa: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]u64 {
            return gpa.dupe(u64, devs);
        }
    };
    var v: Volumes = .init(testing.allocator);
    defer v.deinit();
    v.mountedDevices = Mounted.get;
    try v.ids.put(testing.allocator, .{ .dev = 7, .mnt = 0 }, 0x2001);
    try v.ids.put(testing.allocator, .{ .dev = 8, .mnt = 0 }, 0x2002);
    // Device 7 unmounted: what it knew of it goes, so whatever reuses its
    // number is learned afresh.
    Mounted.devs = &.{8};
    v.pruneUnmounted();
    try testing.expectEqual(null, v.ids.get(.{ .dev = 7, .mnt = 0 }));
    try testing.expectEqual(0x2002, v.ids.get(.{ .dev = 8, .mnt = 0 }).?);
}

test "mounted devices include the root's" {
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const devs = try sys.mountedDevices(testing.allocator);
    defer testing.allocator.free(devs);
    var attr: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat("/", &attr));
    try testing.expect(std.mem.indexOfScalar(u64, devs, attr.dev) != null);
}
