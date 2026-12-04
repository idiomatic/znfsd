//! The last-known path of each file handed out, for resolving handles back
//! to files. A path is trusted only while its inode still matches. Paths
//! are kept per export, as a file reached through two exports (hard links,
//! say) must keep each one's rules.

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

/// A file's path, for storing.
pub const Entry = struct {
    key: Key,
    path: []const u8,
};

/// Where an embedder keeps paths across restarts, so handles stay valid.
pub const Store = struct {
    ptr: *anyopaque,
    remember: *const fn (ptr: *anyopaque, key: Key, path: []const u8) void,
    /// Stores many at once, as in one transaction; without it, `remember`
    /// is called for each.
    rememberMany: ?*const fn (ptr: *anyopaque, entries: []const Entry) void = null,
    /// Copies the stored path into `out` and returns its length, if known.
    lookup: *const fn (ptr: *anyopaque, key: Key, out: []u8) ?usize,
    renamePrefix: *const fn (ptr: *anyopaque, old: []const u8, new: []const u8) void,
    /// Stores a renamed directory's path, `new`, and moves its
    /// descendants' from beneath `old` to beneath `new`, as one change, so
    /// a crash keeps all or none; without it, `remember`, then
    /// `renamePrefix`.
    moveDir: ?*const fn (ptr: *anyopaque, key: Key, old: []const u8, new: []const u8) void = null,
    /// Makes everything stored so far survive a crash, before replies that
    /// hand out or move a handle; without it, the embedder's store decides.
    sync: ?*const fn (ptr: *anyopaque) void = null,
};

pub const Files = struct {
    gpa: std.mem.Allocator,
    volumes: Volumes,
    store: ?Store = null,
    mutex: Io.Mutex = .init,
    paths: std.AutoHashMapUnmanaged(Key, []u8) = .empty,

    /// `ResumeFailed`: the thread couldn't act as the caller again after
    /// using the store, so the request must go no further.
    pub const Error = std.mem.Allocator.Error || Io.Cancelable || sys.ResumeError;

    pub fn init(gpa: std.mem.Allocator) Files {
        return .{ .gpa = gpa, .volumes = .init(gpa) };
    }

    pub fn deinit(f: *Files) void {
        f.volumes.deinit();
        var it = f.paths.valueIterator();
        while (it.next()) |p| f.gpa.free(p.*);
        f.paths.deinit(f.gpa);
    }

    fn lock(f: *Files, io: Io) (Io.Cancelable || sys.ResumeError)!void {
        return sys.lockAsServer(&f.mutex, io);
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
    pub fn isHandles(f: *Files, io: Io, h: fh.Handle, path: [*:0]const u8, attr: *sys.Attr) Volumes.Error!bool {
        var parent: sys.Parent = undefined;
        if (parent.open(path) != .SUCCESS) return false;
        defer sys.closeFd(parent.fd);
        if (sys.statAt(parent.fd, parent.name, attr) != .SUCCESS) return false;
        if (attr.ino != h.inode or attr.gen != h.generation) return false;
        return try f.volumes.idOf(io, attr.*, parent.fd, parent.name) == h.fsid;
    }

    /// Records `path` as where `h`'s file is.
    pub fn remember(f: *Files, io: Io, h: fh.Handle, path: []const u8) Error!void {
        if (!try f.cache(io, h, path)) return;
        if (f.store) |s| {
            // The store is the server's own: never touched as a caller.
            const caller = sys.pause();
            s.remember(s.ptr, Key.of(h), path);
            try sys.@"resume"(caller);
        }
    }

    /// Records `path` as where `h`'s file is, durably if it's new, as for
    /// a reply handing out its handle, which a crash mustn't make stale.
    pub fn rememberDurably(f: *Files, io: Io, h: fh.Handle, path: []const u8) Error!void {
        if (!try f.cache(io, h, path)) return;
        if (f.store) |s| {
            const caller = sys.pause();
            s.remember(s.ptr, Key.of(h), path);
            if (s.sync) |sync| sync(s.ptr);
            try sys.@"resume"(caller);
        }
    }

    /// Caches `path` as `h`'s; returns whether it's new.
    fn cache(f: *Files, io: Io, h: fh.Handle, path: []const u8) Error!bool {
        // The store can be slow, so the lock isn't held across it.
        try f.lock(io);
        defer f.mutex.unlock(io);
        const gop = try f.paths.getOrPut(f.gpa, Key.of(h));
        if (gop.found_existing) {
            if (std.mem.eql(u8, gop.value_ptr.*, path)) return false;
            f.gpa.free(gop.value_ptr.*);
        }
        gop.value_ptr.* = f.gpa.dupe(u8, path) catch |err| {
            f.paths.removeByPtr(gop.key_ptr);
            return err;
        };
        return true;
    }

    /// After the directory `h` moves from `old` to `new`, records its path
    /// and moves those of everything beneath it, storing them as one
    /// change, durably.
    pub fn moveDir(f: *Files, io: Io, h: fh.Handle, old: []const u8, new: []const u8) Error!void {
        _ = try f.cache(io, h, new);
        try f.cacheRenamePrefix(io, old, new);
        const s = f.store orelse return;
        const caller = sys.pause();
        if (s.moveDir) |move| {
            move(s.ptr, Key.of(h), old, new);
        } else {
            s.remember(s.ptr, Key.of(h), new);
            s.renamePrefix(s.ptr, old, new);
        }
        if (s.sync) |sync| sync(s.ptr);
        try sys.@"resume"(caller);
    }

    /// Records many paths, storing only those new or changed, all at once.
    /// `entries` must stay valid during the call.
    pub fn rememberAll(f: *Files, io: Io, entries: []const Entry) Error!void {
        var changed: std.ArrayList(Entry) = .empty;
        defer changed.deinit(f.gpa);
        {
            try f.lock(io);
            defer f.mutex.unlock(io);
            for (entries) |e| {
                const gop = try f.paths.getOrPut(f.gpa, e.key);
                if (gop.found_existing) {
                    if (std.mem.eql(u8, gop.value_ptr.*, e.path)) continue;
                    f.gpa.free(gop.value_ptr.*);
                }
                gop.value_ptr.* = f.gpa.dupe(u8, e.path) catch |err| {
                    f.paths.removeByPtr(gop.key_ptr);
                    return err;
                };
                try changed.append(f.gpa, e);
            }
        }
        if (changed.items.len == 0) return;
        const s = f.store orelse return;
        const caller = sys.pause();
        if (s.rememberMany) |many| {
            many(s.ptr, changed.items);
        } else for (changed.items) |e| s.remember(s.ptr, e.key, e.path);
        try sys.@"resume"(caller);
    }

    pub fn forget(f: *Files, io: Io, h: fh.Handle) (Io.Cancelable || sys.ResumeError)!void {
        try f.lock(io);
        defer f.mutex.unlock(io);
        if (f.paths.fetchRemove(Key.of(h))) |kv| f.gpa.free(kv.value);
    }

    /// After a directory moves from `old` to `new`, moves the cached paths
    /// of everything beneath it too, forgetting those grown too long to use.
    pub fn renamePrefix(f: *Files, io: Io, old: []const u8, new: []const u8) Error!void {
        try f.cacheRenamePrefix(io, old, new);
        if (f.store) |s| {
            const caller = sys.pause();
            s.renamePrefix(s.ptr, old, new);
            try sys.@"resume"(caller);
        }
    }

    fn cacheRenamePrefix(f: *Files, io: Io, old: []const u8, new: []const u8) Error!void {
        try f.lock(io);
        defer f.mutex.unlock(io);
        var too_long: std.ArrayList(Key) = .empty;
        defer too_long.deinit(f.gpa);
        var it = f.paths.iterator();
        while (it.next()) |kv| {
            const path = kv.value_ptr.*;
            if (!std.mem.startsWith(u8, path, old) or path.len == old.len or path[old.len] != '/') continue;
            if (new.len + path.len - old.len > sys.max_path) {
                try too_long.append(f.gpa, kv.key_ptr.*);
                continue;
            }
            const moved = try std.mem.concat(f.gpa, u8, &.{ new, path[old.len..] });
            f.gpa.free(path);
            kv.value_ptr.* = moved;
        }
        for (too_long.items) |k| if (f.paths.fetchRemove(k)) |kv| f.gpa.free(kv.value);
    }

    /// A last-known path of a file, through any export, copied into
    /// `arena`, for showing.
    pub fn pathOf(f: *Files, io: Io, arena: std.mem.Allocator, fsid: u64, inode: u64) !?[]const u8 {
        try f.lock(io);
        defer f.mutex.unlock(io);
        var it = f.paths.iterator();
        while (it.next()) |kv| {
            const k = kv.key_ptr.*;
            if (k.inode == inode and k.fsid == fsid) return try arena.dupe(u8, kv.value_ptr.*);
        }
        return null;
    }

    pub const ResolveError = error{Stale} || Io.Cancelable || sys.ResumeError;

    /// Finds `h`'s file in its export in `table`, copying its path into
    /// `out`, NUL-terminated, and statting it into `attr` without following
    /// links: its last-known path, if it's still there; else, if it's an
    /// export root, the rule's path; else its stored path; else where the
    /// kernel finds it by handle (`byKernel`), if that lies in the export.
    pub fn resolve(f: *Files, io: Io, h: fh.Handle, table: *const exports.Table, out: *[sys.max_path + 1]u8, attr: *sys.Attr) ResolveError![:0]const u8 {
        if (try f.cached(io, h, out)) |path| {
            if (try f.isHandles(io, h, path, attr)) return path;
        }
        if (try f.exportRoot(io, h, table, out, attr)) |path| return path;
        if (f.store) |s| {
            const caller = sys.pause();
            const found = s.lookup(s.ptr, Key.of(h), out[0..sys.max_path]);
            try sys.@"resume"(caller);
            if (found) |len| {
                out[len] = 0;
                const path = out[0..len :0];
                if (try f.isHandles(io, h, path, attr)) {
                    try f.cacheQuietly(io, h, path);
                    return path;
                }
            }
        }
        if (try f.byKernel(io, h, table, out)) |path| {
            const in = table.exportOf(path);
            if (in != null and exports.exportId(in.?) == h.export_id and try f.isHandles(io, h, path, attr)) {
                try f.cacheQuietly(io, h, path);
                return path;
            }
        }
        return error.Stale;
    }

    /// Caches a path found, as long as memory allows.
    fn cacheQuietly(f: *Files, io: Io, h: fh.Handle, path: []const u8) (Io.Cancelable || sys.ResumeError)!void {
        f.remember(io, h, path) catch |err| switch (err) {
            error.OutOfMemory => {},
            else => |e| return e,
        };
    }

    /// `h`'s last-known path, copied into `out`.
    fn cached(f: *Files, io: Io, h: fh.Handle, out: *[sys.max_path + 1]u8) (Io.Cancelable || sys.ResumeError)!?[:0]const u8 {
        try f.lock(io);
        defer f.mutex.unlock(io);
        const p = f.paths.get(Key.of(h)) orelse return null;
        if (p.len > sys.max_path) return null;
        @memcpy(out[0..p.len], p);
        out[p.len] = 0;
        return out[0..p.len :0];
    }

    /// The export root `h` names, as its rule spells it, so root handles
    /// always resolve, even before any lookup.
    fn exportRoot(f: *Files, io: Io, h: fh.Handle, table: *const exports.Table, out: *[sys.max_path + 1]u8, attr: *sys.Attr) ResolveError!?[:0]const u8 {
        for (table.rules) |rule| {
            if (exports.exportId(rule.path) != h.export_id or rule.path.len > sys.max_path) continue;
            @memcpy(out[0..rule.path.len], rule.path);
            out[rule.path.len] = 0;
            const path = out[0..rule.path.len :0];
            if (!try f.isHandles(io, h, path, attr)) continue;
            try f.cacheQuietly(io, h, path);
            return path;
        }
        return null;
    }

    /// Where the kernel finds `h`'s file now, as the server: on Linux by
    /// its kernel handle (`open_by_handle_at`, which needs
    /// `CAP_DAC_READ_SEARCH`), then its path from `/proc/self/fd`; on
    /// macOS by inode (`fsgetpath`). Unchecked: the caller checks it lies
    /// in the export and is the file.
    fn byKernel(f: *Files, io: Io, h: fh.Handle, table: *const exports.Table, out: *[sys.max_path + 1]u8) (Io.Cancelable || sys.ResumeError)!?[:0]const u8 {
        switch (builtin.os.tag) {
            .linux => if (h.kernel == null) return null,
            .macos, .ios, .tvos, .watchos, .visionos => {},
            else => return null,
        }
        const root = table.exportWithId(h.export_id) orelse return null;
        const caller = sys.pause();
        const found = f.byKernelAsServer(io, h, table.rules, root, out);
        try sys.@"resume"(caller);
        return found;
    }

    fn byKernelAsServer(f: *Files, io: Io, h: fh.Handle, rules: []const exports.Rule, root: []const u8, out: *[sys.max_path + 1]u8) Io.Cancelable!?[:0]const u8 {
        var candidates: [4]Volumes.Candidate = undefined;
        const n = try f.volumes.candidates(io, h.fsid, rules, root, &candidates);
        defer for (candidates[0..n]) |c| if (c.fd >= 0) sys.closeFd(c.fd);
        for (candidates[0..n]) |c| {
            var path: [:0]const u8 = undefined;
            if (builtin.os.tag == .linux) {
                var fd: sys.Fd = undefined;
                if (sys.openByHandle(c.fd, &h.kernel.?, &fd) != .SUCCESS) continue;
                defer sys.closeFd(fd);
                if (sys.fdPath(fd, out, &path) != .SUCCESS) continue;
            } else if (sys.pathById(c.fsid, h.inode, out, &path) != .SUCCESS) continue;
            if (std.mem.endsWith(u8, path, " (deleted)")) continue;
            return path;
        }
        return null;
    }
};

const testing = std.testing;
/// No exports, so nothing resolves but through the path cache.
const no_exports: exports.Table = .{};

test "remember many at once, storing only what changed" {
    const io = testing.io;
    const Counting = struct {
        singles: usize = 0,
        batches: usize = 0,
        stored: usize = 0,
        fn remember(ptr: *anyopaque, _: Key, _: []const u8) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            c.singles += 1;
        }
        fn many(ptr: *anyopaque, entries: []const Entry) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            c.batches += 1;
            c.stored += entries.len;
        }
        fn lookup(_: *anyopaque, _: Key, _: []u8) ?usize {
            return null;
        }
        fn rename(_: *anyopaque, _: []const u8, _: []const u8) void {}
    };
    var counting: Counting = .{};
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    files.store = .{ .ptr = &counting, .remember = Counting.remember, .rememberMany = Counting.many, .lookup = Counting.lookup, .renamePrefix = Counting.rename };
    const fsid: u64 = 3;
    const first = [_]Entry{
        .{ .key = .{ .export_id = 1, .fsid = fsid, .inode = 1 }, .path = "/srv/a" },
        .{ .key = .{ .export_id = 1, .fsid = fsid, .inode = 2 }, .path = "/srv/b" },
    };
    try files.rememberAll(io, &first);
    const again = [_]Entry{
        .{ .key = .{ .export_id = 1, .fsid = fsid, .inode = 1 }, .path = "/srv/a" },
        .{ .key = .{ .export_id = 1, .fsid = fsid, .inode = 2 }, .path = "/srv/c" },
    };
    try files.rememberAll(io, &again);
    try files.rememberAll(io, &again);
    try testing.expectEqual(2, counting.batches);
    try testing.expectEqual(3, counting.stored);
    try testing.expectEqual(0, counting.singles);
    try testing.expectEqualStrings("/srv/c", files.paths.get(.{ .export_id = 1, .fsid = fsid, .inode = 2 }).?);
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
    try files.renamePrefix(io, "/srv/a", "/srv/z");
    try testing.expectEqualStrings("/srv/a", files.paths.get(.{ .export_id = 1, .fsid = 0, .inode = 1 }).?);
    try testing.expectEqualStrings("/srv/z/b/c", files.paths.get(.{ .export_id = 1, .fsid = 0, .inode = 2 }).?);
    try testing.expectEqualStrings("/srv/ab", files.paths.get(.{ .export_id = 1, .fsid = 0, .inode = 3 }).?);

    // A path grown past the limit is forgotten, not kept to overflow later.
    var deep: [sys.max_path - 8]u8 = @splat('d');
    @memcpy(deep[0..7], "/srv/z/");
    try files.remember(io, h(4), &deep);
    var long: [256]u8 = @splat('n');
    @memcpy(long[0..5], "/srv/");
    try files.renamePrefix(io, "/srv/z", &long);
    try testing.expect(files.paths.get(.{ .export_id = 1, .fsid = 0, .inode = 4 }) == null);
    try testing.expect(files.paths.get(.{ .export_id = 1, .fsid = 0, .inode = 2 }) != null);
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

    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var attr: sys.Attr = undefined;
    var h: fh.Handle = undefined;
    try testing.expectEqual(sys.E.SUCCESS, try files.handleOf(io, 1, path, &attr, &h));
    var out: [sys.max_path + 1]u8 = undefined;
    try testing.expectError(error.Stale, files.resolve(io, h, &no_exports, &out, &attr));
    try files.remember(io, h, path);
    try testing.expectEqualStrings(path, try files.resolve(io, h, &no_exports, &out, &attr));

    // A new file at the same path is a different file.
    try tmp.dir.deleteFile(io, "hal");
    try tmp.dir.writeFile(io, .{ .sub_path = "keep", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "9000" });
    var now: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(path, &now));
    if (now.ino != h.inode) try testing.expectError(error.Stale, files.resolve(io, h, &no_exports, &out, &attr));
}

test "a file remade with its inode number reused is a different file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [sys.max_path]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/hal", .{root_buf[0..root_len]}, 0);
    defer testing.allocator.free(path);
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var out: [sys.max_path + 1]u8 = undefined;

    // ext4, XFS, and Btrfs reuse a freed inode number at once; APFS never
    // does, so there's nothing to tell apart.
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "9000" });
    var attr: sys.Attr = undefined;
    var h: fh.Handle = undefined;
    try testing.expectEqual(sys.E.SUCCESS, try files.handleOf(io, 1, path, &attr, &h));
    try files.remember(io, h, path);
    try tmp.dir.deleteFile(io, "hal");
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "skynet" });
    var now: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(path, &now));
    if (now.ino == h.inode) try testing.expectError(error.Stale, files.resolve(io, h, &no_exports, &out, &attr));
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
    try testing.expectEqualStrings("/srv/a/hal", files.paths.get(.of(in(1))).?);
    try testing.expectEqualStrings("/srv/b/hal", files.paths.get(.of(in(2))).?);
}
