//! Handles to files: making them, and finding their files again through
//! the last-known path of each file handed out, kept in memory, else the
//! kernel. A path is trusted only while the file there is still the
//! handle's. Paths are kept per export, as a file reached through two
//! exports (hard links, say) must keep each one's rules.

const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");
const fh = @import("fh.zig");
const exports = @import("exports.zig");
const sys = @import("sys.zig");
pub const Volumes = @import("volumes.zig").Volumes;

/// A file as reached through one export: what a path is kept by.
pub const Key = struct {
    export_id: u32,
    fsid: u64,
    inode: u64,

    pub fn of(h: fh.Handle) Key {
        return .{ .export_id = h.export_id, .fsid = h.fsid, .inode = h.inode };
    }
};

/// A file's path, for caching many at once.
pub const Entry = struct {
    key: Key,
    path: []const u8,
};

/// Paths in two generations, so the cache stays bounded whatever clients
/// look up: paths cached or used go in the young one, and when it fills,
/// the old one is dropped and the young one becomes old. Each stays
/// within `max_paths` and `max_bytes` whatever renames do, a moved path
/// that won't fit being dropped, as aging drops paths.
const Generations = struct {
    young: Map = .empty,
    old: Map = .empty,
    young_bytes: usize = 0,
    old_bytes: usize = 0,

    const Map = std.AutoHashMapUnmanaged(Key, []u8);

    /// Each generation's most paths and bytes of paths, so the cache holds
    /// at most twice these.
    const max_paths = 65536;
    const max_bytes = 16 << 20;

    fn deinit(g: *Generations, gpa: std.mem.Allocator) void {
        for ([_]*Map{ &g.young, &g.old }) |m| {
            var it = m.valueIterator();
            while (it.next()) |p| gpa.free(p.*);
            m.deinit(gpa);
        }
    }

    /// Drops the old generation, making the young one old.
    fn age(g: *Generations, gpa: std.mem.Allocator) void {
        var it = g.old.valueIterator();
        while (it.next()) |p| gpa.free(p.*);
        g.old.clearRetainingCapacity();
        std.mem.swap(Map, &g.young, &g.old);
        g.old_bytes = g.young_bytes;
        g.young_bytes = 0;
    }

    /// Makes room in the young generation for a path of `len` bytes.
    fn room(g: *Generations, gpa: std.mem.Allocator, len: usize) void {
        if (g.young.count() >= max_paths or g.young_bytes + len > max_bytes) g.age(gpa);
    }

    /// `key`'s path, moved to the young generation if it was old.
    fn get(g: *Generations, gpa: std.mem.Allocator, key: Key) ?[]const u8 {
        if (g.young.get(key)) |p| return p;
        const kv = g.old.fetchRemove(key) orelse return null;
        g.old_bytes -= kv.value.len;
        g.room(gpa, kv.value.len);
        g.young.put(gpa, key, kv.value) catch {
            gpa.free(kv.value);
            return null;
        };
        g.young_bytes += kv.value.len;
        return kv.value;
    }

    /// `key`'s path, wherever it is, for tests.
    fn peek(g: *const Generations, key: Key) ?[]const u8 {
        return g.young.get(key) orelse g.old.get(key);
    }

    fn put(g: *Generations, gpa: std.mem.Allocator, key: Key, path: []const u8) std.mem.Allocator.Error!void {
        if (g.young.getPtr(key)) |p| {
            if (std.mem.eql(u8, p.*, path)) return;
            if (g.young_bytes - p.len + path.len <= max_bytes) {
                const copy = try gpa.dupe(u8, path);
                g.young_bytes = g.young_bytes - p.len + copy.len;
                gpa.free(p.*);
                p.* = copy;
                return;
            }
            // Longer, it won't fit: put it anew, aging if need be.
            const kv = g.young.fetchRemove(key).?;
            g.young_bytes -= kv.value.len;
            gpa.free(kv.value);
        } else if (g.old.fetchRemove(key)) |kv| {
            g.old_bytes -= kv.value.len;
            gpa.free(kv.value);
        }
        g.room(gpa, path.len);
        const copy = try gpa.dupe(u8, path);
        g.young.put(gpa, key, copy) catch |err| {
            gpa.free(copy);
            return err;
        };
        g.young_bytes += copy.len;
    }

    /// After a directory moves from `old` to `new`, moves the paths of
    /// everything beneath it too, dropping those grown too long to use,
    /// and those that would push their generation past `max_bytes`. It
    /// walks both generations, at most `2 * max_paths` paths.
    fn renamePrefix(g: *Generations, gpa: std.mem.Allocator, old: []const u8, new: []const u8) std.mem.Allocator.Error!void {
        for ([_]*Map{ &g.young, &g.old }, [_]*usize{ &g.young_bytes, &g.old_bytes }) |m, bytes| {
            var dropped: std.ArrayList(Key) = .empty;
            // What's being dropped, so what's kept is checked against
            // what's left.
            var dropping: usize = 0;
            // Removed and counted out together, however the walk ends, so
            // the count is what's held after a failed allocation too.
            defer {
                for (dropped.items) |k| if (m.fetchRemove(k)) |kv| {
                    bytes.* -= kv.value.len;
                    gpa.free(kv.value);
                };
                dropped.deinit(gpa);
            }
            var it = m.iterator();
            while (it.next()) |kv| {
                const path = kv.value_ptr.*;
                if (!std.mem.startsWith(u8, path, old) or path.len == old.len or path[old.len] != '/') continue;
                const len = new.len + path.len - old.len;
                if (len > sys.max_path or bytes.* - dropping - path.len + len > max_bytes) {
                    try dropped.append(gpa, kv.key_ptr.*);
                    dropping += path.len;
                    continue;
                }
                const moved = try std.mem.concat(gpa, u8, &.{ new, path[old.len..] });
                bytes.* = bytes.* - path.len + moved.len;
                gpa.free(path);
                kv.value_ptr.* = moved;
            }
        }
    }
};

/// The path cache and handle resolution, shared by `Mount` and `Nfs`:
/// each handle's last-known path, and file systems' stable IDs.
pub const Files = struct {
    gpa: std.mem.Allocator,
    volumes: Volumes,
    mutex: Io.Mutex = .init,
    paths: Generations = .{},
    /// Each export root's file system, by export ID, as last statted, so
    /// a file found on it needs no stat of the root; one not on it
    /// restats the root, which may have had a mount laid over it.
    roots: std.AutoHashMapUnmanaged(u32, RootFs) = .empty,

    /// The most roots kept; past it, they're forgotten and restatted.
    const max_roots = 4096;

    pub const Error = std.mem.Allocator.Error || Io.Cancelable;

    /// Lowers `CAP_DAC_READ_SEARCH` from the calling thread's effective
    /// set (`sys.lowerReadSearch`), which threads made after inherit, so
    /// make `Files` before other threads; finding files by kernel handle
    /// raises it for that call alone.
    pub fn init(gpa: std.mem.Allocator) Files {
        sys.lowerReadSearch();
        return .{ .gpa = gpa, .volumes = .init(gpa) };
    }

    pub fn deinit(f: *Files) void {
        f.volumes.deinit();
        f.paths.deinit(f.gpa);
        f.roots.deinit(f.gpa);
    }

    /// The handle, in the export `export_id`, of `dir`'s entry `name`,
    /// statted as `attr`: its file system's stable ID, and on Linux the
    /// kernel's handle.
    pub fn handleAt(f: *Files, io: Io, export_id: u32, dir: sys.Fd, name: [*:0]const u8, attr: sys.Attr) Volumes.Error!fh.Handle {
        var h: fh.Handle = .of(export_id, try f.volumes.idOf(io, attr, dir, name), attr);
        var k: sys.KernelHandle = undefined;
        if (sys.kernelHandle(dir, name, &k)) h.kernel = k;
        return h;
    }

    /// Stats `path`, reached without following links, into `attr`, and
    /// makes its handle in the export `export_id`.
    pub fn handleOf(f: *Files, io: Io, export_id: u32, path: [*:0]const u8, attr: *sys.Attr, h: *fh.Handle) Volumes.Error!sys.E {
        var parent: sys.Parent = undefined;
        const e = parent.open(path);
        if (e != .SUCCESS) return e;
        defer sys.closeFd(parent.fd);
        const se = sys.statAt(parent.fd, parent.name, attr);
        if (se != .SUCCESS) return se;
        h.* = try f.handleAt(io, export_id, parent.fd, parent.name, attr.*);
        return .SUCCESS;
    }

    /// Whether the file at `path`, reached without following links and
    /// statted into `attr`, is `h`'s.
    fn isHandles(f: *Files, io: Io, h: fh.Handle, path: [*:0]const u8, attr: *sys.Attr) Volumes.Error!bool {
        var parent: sys.Parent = undefined;
        if (parent.open(path) != .SUCCESS) return false;
        defer sys.closeFd(parent.fd);
        if (sys.statAt(parent.fd, parent.name, attr) != .SUCCESS) return false;
        if (attr.ino != h.inode or attr.gen != h.generation) return false;
        return try f.volumes.idOf(io, attr.*, parent.fd, parent.name) == h.fsid;
    }

    /// Records `path` as where `h`'s file is.
    pub fn remember(f: *Files, io: Io, h: fh.Handle, path: []const u8) Error!void {
        try f.mutex.lock(io);
        defer f.mutex.unlock(io);
        try f.paths.put(f.gpa, Key.of(h), path);
    }

    /// Records many paths at once. `entries` must stay valid during the
    /// call.
    pub fn rememberAll(f: *Files, io: Io, entries: []const Entry) Error!void {
        try f.mutex.lock(io);
        defer f.mutex.unlock(io);
        for (entries) |e| try f.paths.put(f.gpa, e.key, e.path);
    }

    /// After the directory `h` moves from `old` to `new`, records its path
    /// and moves those of everything beneath it.
    pub fn moveDir(f: *Files, io: Io, h: fh.Handle, old: []const u8, new: []const u8) Error!void {
        try f.mutex.lock(io);
        defer f.mutex.unlock(io);
        try f.paths.put(f.gpa, Key.of(h), new);
        try f.paths.renamePrefix(f.gpa, old, new);
    }

    pub const ResolveError = error{Stale} || Io.Cancelable;

    /// Finds `h`'s file in its export in `table`, on the file system its
    /// root is on, copying its path into `out`, NUL-terminated, and
    /// statting it into `attr` without following links: its last-known
    /// path, if it's still there; else, if it's an export root, the rule's
    /// path; else where the kernel finds it by handle (`byKernel`), if that
    /// lies in the export.
    pub fn resolve(f: *Files, io: Io, h: fh.Handle, table: *const exports.Table, out: *[sys.max_path + 1]u8, attr: *sys.Attr) ResolveError![:0]const u8 {
        const root = table.exportWithId(h.export_id) orelse return error.Stale;
        var known: ?RootFs = null;
        if (try f.cached(io, h, out, &known)) |path| {
            if (try f.isHandles(io, h, path, attr) and try f.onRootFileSystem(io, h.export_id, root, known, attr.*)) return path;
        }
        if (try f.exportRoot(io, h, table, out, attr)) |path| return path;
        if (byKernel(h, root, out)) |found| {
            // The kernel spells names as the disk does; export roots are
            // matched as their rules spell them, so a case-insensitive
            // volume's nested export keeps its own rules.
            var spelled_buf: [sys.max_path]u8 = undefined;
            const spelled = table.respell(found, &spelled_buf);
            std.mem.copyForwards(u8, out[0..spelled.len], spelled);
            out[spelled.len] = 0;
            const path = out[0..spelled.len :0];
            const in = table.exportOf(path);
            if (in != null and exports.exportId(in.?) == h.export_id and try f.isHandles(io, h, path, attr) and try f.onRootFileSystem(io, h.export_id, root, known, attr.*)) {
                try f.cacheQuietly(io, h, path);
                return path;
            }
        }
        return error.Stale;
    }

    /// Caches a path found, as long as memory allows.
    fn cacheQuietly(f: *Files, io: Io, h: fh.Handle, path: []const u8) Io.Cancelable!void {
        f.remember(io, h, path) catch |err| switch (err) {
            error.OutOfMemory => {},
            else => |e| return e,
        };
    }

    /// `h`'s last-known path, copied into `out`.
    /// `h`'s last-known path, copied into `out`, and its export root's
    /// file system into `root_fs`, if known, under one lock.
    fn cached(f: *Files, io: Io, h: fh.Handle, out: *[sys.max_path + 1]u8, root_fs: *?RootFs) Io.Cancelable!?[:0]const u8 {
        try f.mutex.lock(io);
        defer f.mutex.unlock(io);
        root_fs.* = f.roots.get(h.export_id);
        return sys.toZ(out, f.paths.get(f.gpa, Key.of(h)) orelse return null);
    }

    /// Whether a file statted as `attr` is on the file system of the
    /// export root `root`, whose ID is `export_id`: at once if it's on
    /// `known`, the root's as last statted; else as `onFileSystemOf`
    /// finds, remembering the root's.
    fn onRootFileSystem(f: *Files, io: Io, export_id: u32, root: []const u8, known: ?RootFs, attr: sys.Attr) Io.Cancelable!bool {
        if (known) |k| if (k.dev == attr.dev and k.mnt == attr.mnt) return true;
        var buf: [sys.max_path + 1]u8 = undefined;
        var r: sys.Attr = undefined;
        if (sys.lstatSafe(sys.toZ(&buf, root) orelse return false, &r) != .SUCCESS) return false;
        try f.mutex.lock(io);
        defer f.mutex.unlock(io);
        if (f.roots.count() >= max_roots) f.roots.clearRetainingCapacity();
        f.roots.put(f.gpa, export_id, .{ .dev = r.dev, .mnt = r.mnt }) catch {};
        return sameFileSystem(r, attr);
    }

    /// The export root `h` names, as its rule spells it, so root handles
    /// always resolve, even before any lookup.
    fn exportRoot(f: *Files, io: Io, h: fh.Handle, table: *const exports.Table, out: *[sys.max_path + 1]u8, attr: *sys.Attr) ResolveError!?[:0]const u8 {
        for (table.rules) |rule| {
            if (exports.exportId(rule.path) != h.export_id) continue;
            const path = sys.toZ(out, rule.path) orelse continue;
            if (!try f.isHandles(io, h, path, attr)) continue;
            try f.cacheQuietly(io, h, path);
            return path;
        }
        return null;
    }
};

/// An export root's device, and on Linux its mount.
const RootFs = struct { dev: u64, mnt: u64 };

/// Whether a file statted as `attr` is on the file system the export root
/// `root` is on: its device, and on Linux its mount, so a bind mount is
/// another. False if the root can't be statted.
pub fn onFileSystemOf(root: []const u8, attr: sys.Attr) bool {
    var buf: [sys.max_path + 1]u8 = undefined;
    var r: sys.Attr = undefined;
    if (sys.lstatSafe(sys.toZ(&buf, root) orelse return false, &r) != .SUCCESS) return false;
    return sameFileSystem(r, attr);
}

/// Whether two files statted as `a` and `b` are on one file system, in
/// one mount (Linux).
pub fn sameFileSystem(a: sys.Attr, b: sys.Attr) bool {
    return a.dev == b.dev and a.mnt == b.mnt;
}

/// Where the kernel finds `h`'s file now, through its export root `root`:
/// on Linux by its kernel handle (`open_by_handle_at`, which needs
/// `CAP_DAC_READ_SEARCH`, raised for that call alone) through the root, opened for each lookup so it
/// stays free to unmount, then its path from `/proc/self/fd`; on macOS by
/// inode (`fsgetpath`) on the root's volume. Unchecked: the caller checks
/// it lies in the export and is the file.
fn byKernel(h: fh.Handle, root: []const u8, out: *[sys.max_path + 1]u8) ?[:0]const u8 {
    switch (builtin.os.tag) {
        .linux => if (h.kernel == null) return null,
        .macos, .ios, .tvos, .watchos, .visionos => {},
        else => return null,
    }
    var z: [sys.max_path + 1]u8 = undefined;
    const root_z = sys.toZ(&z, root) orelse return null;
    var dir: sys.Fd = undefined;
    var path: [:0]const u8 = undefined;
    if (builtin.os.tag == .linux) {
        if (sys.openSafe(root_z, .{ .DIRECTORY = true }, 0, &dir) != .SUCCESS) return null;
        defer sys.closeFd(dir);
        var fd: sys.Fd = undefined;
        if (sys.openByHandle(dir, &h.kernel.?, &fd) != .SUCCESS) return null;
        defer sys.closeFd(fd);
        if (sys.fdPath(fd, out, &path) != .SUCCESS) return null;
    } else {
        if (sys.openDirSafe(root_z, &dir) != .SUCCESS) return null;
        defer sys.closeFd(dir);
        var vol: sys.Volume = undefined;
        if (sys.volumeOf(dir, &vol) != .SUCCESS) return null;
        if (sys.pathById(vol.fsid, h.inode, out, &path) != .SUCCESS) return null;
    }
    if (std.mem.endsWith(u8, path, " (deleted)")) return null;
    return path;
}

const testing = std.testing;
/// No exports, so nothing resolves.
const no_exports: exports.Table = .{};

test "the cache stays bounded, keeping what's used" {
    const gpa = testing.allocator;
    var g: Generations = .{};
    defer g.deinit(gpa);
    const key = struct {
        fn of(ino: u64) Key {
            return .{ .export_id = 1, .fsid = 0, .inode = ino };
        }
    }.of;
    try g.put(gpa, key(0), "/srv/hal");
    var i: u64 = 1;
    while (i < Generations.max_paths) : (i += 1) try g.put(gpa, key(i), "/srv/x");
    // The young generation is full: the next ages it.
    try g.put(gpa, key(i), "/srv/x");
    try testing.expectEqual(1, g.young.count());
    try testing.expectEqual(Generations.max_paths, g.old.count());
    // Used, an old path comes back young, and survives the next aging.
    try testing.expectEqualStrings("/srv/hal", g.get(gpa, key(0)).?);
    try testing.expectEqual(2, g.young.count());
    g.age(gpa);
    try testing.expectEqualStrings("/srv/hal", g.peek(key(0)).?);
    try testing.expectEqual(null, g.peek(key(1)));
    // Bytes bound it too.
    var big: [4096]u8 = @splat('b');
    big[0] = '/';
    g.age(gpa);
    g.age(gpa);
    i = 0;
    while (i < Generations.max_bytes / big.len) : (i += 1) try g.put(gpa, key(i), &big);
    try testing.expectEqual(Generations.max_bytes, g.young_bytes);
    try g.put(gpa, key(i), &big);
    try testing.expectEqual(big.len, g.young_bytes);
}

/// Checks that each generation holds what it counts, within its bounds.
fn expectBounded(g: *const Generations) !void {
    for ([_]*const Generations.Map{ &g.young, &g.old }, [_]usize{ g.young_bytes, g.old_bytes }) |m, counted| {
        var bytes: usize = 0;
        var it = m.valueIterator();
        while (it.next()) |p| bytes += p.len;
        try testing.expectEqual(counted, bytes);
        try testing.expect(bytes <= Generations.max_bytes);
        try testing.expect(m.count() <= Generations.max_paths);
    }
}

test "a path replaced by a longer one keeps the cache bounded" {
    const gpa = testing.allocator;
    var g: Generations = .{};
    defer g.deinit(gpa);
    const key = struct {
        fn of(ino: u64) Key {
            return .{ .export_id = 1, .fsid = 0, .inode = ino };
        }
    }.of;
    var half: [2048]u8 = @splat('h');
    half[0] = '/';
    var i: u64 = 0;
    while (i < Generations.max_bytes / half.len) : (i += 1) try g.put(gpa, key(i), &half);
    try testing.expectEqual(Generations.max_bytes, g.young_bytes);
    // Grown, the path no longer fits the full young generation: it ages.
    var whole: [4096]u8 = @splat('w');
    whole[0] = '/';
    try g.put(gpa, key(0), &whole);
    try expectBounded(&g);
    try testing.expectEqualStrings(&whole, g.peek(key(0)).?);
    try testing.expectEqualStrings(&half, g.peek(key(1)).?);
}

test "renames keep each generation within its bound" {
    const gpa = testing.allocator;
    const key = struct {
        fn of(ino: u64) Key {
            return .{ .export_id = 1, .fsid = 0, .inode = ino };
        }
    }.of;
    // A 1000-byte directory path, in names of at most 199 bytes.
    var long: [1000]u8 = @splat('n');
    var j: usize = 0;
    while (j < long.len) : (j += 200) long[j] = '/';
    const paths = 30000;
    // In the young generation, then in the old.
    for ([_]bool{ false, true }) |aged| {
        var g: Generations = .{};
        defer g.deinit(gpa);
        var buf: [32]u8 = undefined;
        var i: u64 = 0;
        while (i < paths) : (i += 1) try g.put(gpa, key(i), try std.fmt.bufPrint(&buf, "/srv/a/{d}", .{i}));
        if (aged) g.age(gpa);
        try g.renamePrefix(gpa, "/srv/a", &long);
        try expectBounded(&g);
        // What's kept has moved; what isn't is found again by lookup.
        const m = if (aged) &g.old else &g.young;
        try testing.expect(m.count() > 0 and m.count() < paths);
        var it = m.valueIterator();
        while (it.next()) |p| try testing.expect(std.mem.startsWith(u8, p.*, &long));
    }
}

test "a rename failing to allocate still counts what each generation holds" {
    // docs/reference.md, File handles, Last-known paths (bounded)
    const gpa = testing.allocator;
    const key = struct {
        fn of(ino: u64) Key {
            return .{ .export_id = 1, .fsid = 0, .inode = ino };
        }
    }.of;
    // Paths some of which grow past the limit, and are dropped, and some
    // of which move, so the drop list and moved paths both allocate.
    var long: [sys.max_path - 16]u8 = @splat('n');
    @memcpy(long[0..7], "/srv/a/");
    var longer: [32]u8 = @splat('z');
    @memcpy(longer[0..5], "/srv/");
    var index: usize = 0;
    while (true) : (index += 1) {
        var g: Generations = .{};
        defer g.deinit(gpa);
        var buf: [sys.max_path]u8 = undefined;
        for (0..64) |i| {
            const path = if (i % 2 == 0)
                try std.fmt.bufPrint(&buf, "{s}{d:0>4}", .{ long[0 .. long.len - 4], i })
            else
                try std.fmt.bufPrint(&buf, "/srv/a/{d}", .{i});
            try g.put(gpa, key(i), path);
        }
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = index });
        const result = g.renamePrefix(failing.allocator(), "/srv/a", &longer);
        try expectBounded(&g);
        if (result) |_| break else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
    try testing.expect(index > 2);
}

test "renaming a directory moves the paths beneath it" {
    const io = testing.io;
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    const h = struct {
        fn of(ino: u64) fh.Handle {
            return .{ .export_id = 1, .fsid = 0, .inode = ino, .generation = 0 };
        }
    }.of;
    try files.remember(io, h(1), "/srv/a");
    try files.remember(io, h(2), "/srv/a/b/c");
    try files.remember(io, h(3), "/srv/ab");
    try files.moveDir(io, h(1), "/srv/a", "/srv/z");
    try testing.expectEqualStrings("/srv/z", files.paths.get(testing.allocator, .of(h(1))).?);
    try testing.expectEqualStrings("/srv/z/b/c", files.paths.peek(.of(h(2))).?);
    try testing.expectEqualStrings("/srv/ab", files.paths.peek(.of(h(3))).?);

    // A path grown past the limit is forgotten, not kept to overflow later.
    var deep: [sys.max_path - 8]u8 = @splat('d');
    @memcpy(deep[0..7], "/srv/z/");
    try files.remember(io, h(4), &deep);
    var long: [256]u8 = @splat('n');
    @memcpy(long[0..5], "/srv/");
    try files.moveDir(io, h(1), "/srv/z", &long);
    try testing.expect(files.paths.peek(.of(h(4))) == null);
    try testing.expect(files.paths.peek(.of(h(2))) != null);
    var out: [sys.max_path + 1]u8 = undefined;
    var attr: sys.Attr = undefined;
    try testing.expectError(error.Stale, files.resolve(io, h(4), &no_exports, &out, &attr));
}

test "resolve while the inode matches, and go stale after replacement" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "9000" });
    var root_buf: [sys.max_path]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/hal", .{root_buf[0..root_len]}, 0);
    defer testing.allocator.free(path);

    const rules = [_]exports.Rule{.{ .path = root_buf[0..root_len], .client = .any, .options = .{} }};
    const table: exports.Table = .{ .rules = &rules };
    const id = exports.exportId(rules[0].path);

    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var attr: sys.Attr = undefined;
    var h: fh.Handle = undefined;
    try testing.expectEqual(sys.E.SUCCESS, try files.handleOf(io, id, path, &attr, &h));
    var out: [sys.max_path + 1]u8 = undefined;
    // Outside any export, nothing resolves.
    try files.remember(io, h, path);
    try testing.expectError(error.Stale, files.resolve(io, h, &no_exports, &out, &attr));
    try testing.expectEqualStrings(path, try files.resolve(io, h, &table, &out, &attr));

    // A new file at the same path is a different file.
    try tmp.dir.deleteFile(io, "hal");
    try tmp.dir.writeFile(io, .{ .sub_path = "keep", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "9000" });
    var now: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(path, &now));
    if (now.ino != h.inode) try testing.expectError(error.Stale, files.resolve(io, h, &table, &out, &attr));
}

test "a file on another file system than its export root's is stale" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "9000" });
    var root_buf: [sys.max_path]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/hal", .{root_buf[0..root_len]}, 0);
    defer testing.allocator.free(path);
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var attr: sys.Attr = undefined;
    var h: fh.Handle = undefined;
    // `/dev` (devfs, devtmpfs, or a container's tmpfs) stands in for an
    // export root on another file system than the file's.
    var dev: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat("/dev", &dev));
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(path, &attr));
    if (sameFileSystem(dev, attr)) return error.SkipZigTest;
    try testing.expect(!onFileSystemOf("/dev", attr));
    try testing.expect(onFileSystemOf(root_buf[0..root_len], attr));
    // Its path known, as if it had been in the export once.
    const rules = [_]exports.Rule{.{ .path = "/dev", .client = .any, .options = .{} }};
    const table: exports.Table = .{ .rules = &rules };
    try testing.expectEqual(sys.E.SUCCESS, try files.handleOf(io, exports.exportId("/dev"), path, &attr, &h));
    try files.remember(io, h, path);
    var out: [sys.max_path + 1]u8 = undefined;
    try testing.expectError(error.Stale, files.resolve(io, h, &table, &out, &attr));
}

test "an export root's file system is remembered, and restatted when a file isn't on it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [sys.max_path]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var attr: sys.Attr = undefined;
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var root_z: [sys.max_path + 1]u8 = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(sys.toZ(&root_z, root).?, &attr));
    const fs: RootFs = .{ .dev = attr.dev, .mnt = attr.mnt };
    // Known, it needs no stat: a root that's gone still matches.
    try testing.expect(try files.onRootFileSystem(io, 1, "/znfsd-no-such-root", fs, attr));
    try testing.expectEqual(@as(usize, 0), files.roots.count());
    // Unknown, or known wrongly, the root is statted and remembered.
    try testing.expect(try files.onRootFileSystem(io, 1, root, null, attr));
    try testing.expectEqual(fs, files.roots.get(1).?);
    try testing.expect(try files.onRootFileSystem(io, 2, root, .{ .dev = attr.dev +% 1, .mnt = attr.mnt }, attr));
    try testing.expectEqual(fs, files.roots.get(2).?);
    // A root that can't be statted holds nothing.
    try testing.expect(!try files.onRootFileSystem(io, 3, "/znfsd-no-such-root", null, attr));
}

test "a file remade with its inode number reused is a different file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [sys.max_path]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/hal", .{root_buf[0..root_len]}, 0);
    defer testing.allocator.free(path);
    const rules = [_]exports.Rule{.{ .path = root_buf[0..root_len], .client = .any, .options = .{} }};
    const table: exports.Table = .{ .rules = &rules };
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var out: [sys.max_path + 1]u8 = undefined;

    // ext4, XFS, and Btrfs reuse a freed inode number at once; APFS never
    // does, so there's nothing to tell apart.
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "9000" });
    var attr: sys.Attr = undefined;
    var h: fh.Handle = undefined;
    try testing.expectEqual(sys.E.SUCCESS, try files.handleOf(io, exports.exportId(rules[0].path), path, &attr, &h));
    try files.remember(io, h, path);
    try testing.expectEqualStrings(path, try files.resolve(io, h, &table, &out, &attr));
    try tmp.dir.deleteFile(io, "hal");
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "skynet" });
    var now: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(path, &now));
    if (now.ino == h.inode) try testing.expectError(error.Stale, files.resolve(io, h, &table, &out, &attr));
}

test "a file keeps a path per export" {
    const io = testing.io;
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    const in = struct {
        fn export_(id: u32) fh.Handle {
            return .{ .export_id = id, .fsid = 0, .inode = 7, .generation = 0 };
        }
    }.export_;
    try files.remember(io, in(1), "/srv/a/hal");
    try files.remember(io, in(2), "/srv/b/hal");
    try testing.expectEqualStrings("/srv/a/hal", files.paths.peek(.of(in(1))).?);
    try testing.expectEqualStrings("/srv/b/hal", files.paths.peek(.of(in(2))).?);
}
