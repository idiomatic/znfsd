//! The last-known path of each file handed out, for resolving handles back
//! to files. A path is trusted only while its inode still matches. Paths
//! are kept per export, as a file reached through two exports (hard links,
//! say) must keep each one's rules.

const std = @import("std");
const Io = std.Io;
const fh = @import("fh.zig");
const sys = @import("sys.zig");

/// A file as reached through one export: what a path is kept by.
pub const Key = struct {
    export_id: u32,
    fsid: [16]u8,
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
    store: ?Store = null,
    mutex: Io.Mutex = .init,
    paths: std.AutoHashMapUnmanaged(Key, []u8) = .empty,

    /// `ResumeFailed`: the thread couldn't act as the caller again after
    /// using the store, so the request must go no further.
    pub const Error = std.mem.Allocator.Error || Io.Cancelable || sys.ResumeError;

    pub fn init(gpa: std.mem.Allocator) Files {
        return .{ .gpa = gpa };
    }

    pub fn deinit(f: *Files) void {
        var it = f.paths.valueIterator();
        while (it.next()) |p| f.gpa.free(p.*);
        f.paths.deinit(f.gpa);
    }

    /// Locks `mutex`. A request acting as its caller waits for it as the
    /// server, so an `Io` that runs another task on this thread meanwhile,
    /// or moves this one to another, runs nothing as the wrong identity.
    fn lock(f: *Files, io: Io) (Io.Cancelable || sys.ResumeError)!void {
        if (f.mutex.tryLock()) return;
        const caller = sys.pause();
        f.mutex.lock(io) catch |err| {
            sys.@"resume"(caller) catch {};
            return err;
        };
        sys.@"resume"(caller) catch |err| {
            f.mutex.unlock(io);
            return err;
        };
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
    pub fn pathOf(f: *Files, io: Io, arena: std.mem.Allocator, fsid: [16]u8, inode: u64) !?[]const u8 {
        try f.lock(io);
        defer f.mutex.unlock(io);
        var it = f.paths.iterator();
        while (it.next()) |kv| {
            const k = kv.key_ptr.*;
            if (k.inode == inode and std.mem.eql(u8, &k.fsid, &fsid)) return try arena.dupe(u8, kv.value_ptr.*);
        }
        return null;
    }

    pub const ResolveError = error{Stale} || Io.Cancelable || sys.ResumeError;

    /// Copies `h`'s path into `out`, NUL-terminated, and stats it without
    /// following links; the file there must still be `h`'s.
    pub fn resolve(f: *Files, io: Io, h: fh.Handle, out: *[sys.max_path + 1]u8, attr: *sys.Attr) ResolveError![:0]const u8 {
        const cached = cached: {
            try f.lock(io);
            defer f.mutex.unlock(io);
            const p = f.paths.get(Key.of(h)) orelse break :cached false;
            if (p.len > sys.max_path) return error.Stale;
            @memcpy(out[0..p.len], p);
            out[p.len] = 0;
            break :cached true;
        };
        const len = if (cached)
            std.mem.indexOfScalar(u8, out, 0).?
        else if (f.store) |s| lookup: {
            const caller = sys.pause();
            const found = s.lookup(s.ptr, Key.of(h), out[0..sys.max_path]);
            try sys.@"resume"(caller);
            break :lookup found orelse return error.Stale;
        } else return error.Stale;
        out[len] = 0;
        const path = out[0..len :0];
        if (sys.lstatSafe(path, attr) != .SUCCESS) return error.Stale;
        if (attr.ino != h.inode or !h.eql(fh.Handle.fromAttr(h.export_id, attr.*))) return error.Stale;
        if (!cached) f.remember(io, h, path) catch |err| switch (err) {
            error.ResumeFailed => |e| return e,
            error.OutOfMemory, error.Canceled => {},
        };
        return path;
    }
};

const testing = std.testing;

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
    const fsid: [16]u8 = @splat(3);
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
            return .{ .export_id = 1, .fsid = @splat(0), .inode = ino, .generation = 0 };
        }
    }.of;
    try files.remember(io, h(1), "/srv/a");
    try files.remember(io, h(2), "/srv/a/b/c");
    try files.remember(io, h(3), "/srv/ab");
    try files.renamePrefix(io, "/srv/a", "/srv/z");
    try testing.expectEqualStrings("/srv/a", files.paths.get(.{ .export_id = 1, .fsid = @splat(0), .inode = 1 }).?);
    try testing.expectEqualStrings("/srv/z/b/c", files.paths.get(.{ .export_id = 1, .fsid = @splat(0), .inode = 2 }).?);
    try testing.expectEqualStrings("/srv/ab", files.paths.get(.{ .export_id = 1, .fsid = @splat(0), .inode = 3 }).?);

    // A path grown past the limit is forgotten, not kept to overflow later.
    var deep: [sys.max_path - 8]u8 = @splat('d');
    @memcpy(deep[0..7], "/srv/z/");
    try files.remember(io, h(4), &deep);
    var long: [256]u8 = @splat('n');
    @memcpy(long[0..5], "/srv/");
    try files.renamePrefix(io, "/srv/z", &long);
    try testing.expect(files.paths.get(.{ .export_id = 1, .fsid = @splat(0), .inode = 4 }) == null);
    try testing.expect(files.paths.get(.{ .export_id = 1, .fsid = @splat(0), .inode = 2 }) != null);
    var out: [sys.max_path + 1]u8 = undefined;
    var attr: sys.Attr = undefined;
    try testing.expectError(error.Stale, files.resolve(io, h(4), &out, &attr));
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

    var attr: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(path, &attr));
    const h: fh.Handle = .fromAttr(1, attr);

    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var out: [sys.max_path + 1]u8 = undefined;
    try testing.expectError(error.Stale, files.resolve(io, h, &out, &attr));
    try files.remember(io, h, path);
    try testing.expectEqualStrings(path, try files.resolve(io, h, &out, &attr));

    // A new file at the same path is a different file.
    try tmp.dir.deleteFile(io, "hal");
    try tmp.dir.writeFile(io, .{ .sub_path = "keep", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "9000" });
    var now: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(path, &now));
    if (now.ino != h.inode) try testing.expectError(error.Stale, files.resolve(io, h, &out, &attr));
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
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(path, &attr));
    const h: fh.Handle = .fromAttr(1, attr);
    try files.remember(io, h, path);
    try tmp.dir.deleteFile(io, "hal");
    try tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "skynet" });
    var now: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(path, &now));
    if (now.ino == h.inode) try testing.expectError(error.Stale, files.resolve(io, h, &out, &attr));
}

test "a file keeps a path per export" {
    const io = testing.io;
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    const in = struct {
        fn export_(id: u32) fh.Handle {
            return .{ .export_id = id, .fsid = @splat(0), .inode = 7, .generation = 0 };
        }
    }.export_;
    try files.remember(io, in(1), "/srv/a/hal");
    try files.remember(io, in(2), "/srv/b/hal");
    try testing.expectEqualStrings("/srv/a/hal", files.paths.get(.of(in(1))).?);
    try testing.expectEqualStrings("/srv/b/hal", files.paths.get(.of(in(2))).?);
}
