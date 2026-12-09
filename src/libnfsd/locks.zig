//! Byte-range locks with POSIX semantics, held for NFS clients.
//!
//! Locks are kept in memory and coordinate NFS clients with each other, not
//! with processes on the server.

const std = @import("std");
const Io = std.Io;
const quota = @import("quota.zig");

/// A file, by filesystem ID, inode, and generation, as its handle names
/// it: a file removed and remade with its inode number reused is another
/// file, so its predecessor's locks don't lock it.
pub const File = struct {
    fsid: u64,
    inode: u64,
    generation: u32,
};

/// Who holds a lock: a client host, by the name it gives and the address
/// it calls from, and one of its processes. The address keeps a host from
/// passing for another by sending its name and process.
pub const Owner = struct {
    host: []const u8,
    /// The caller's address as text (`nsm.addressText`).
    address: []const u8,
    svid: i32,
    oh: []const u8,

    pub fn eql(a: Owner, b: Owner) bool {
        return a.svid == b.svid and std.mem.eql(u8, a.host, b.host) and std.mem.eql(u8, a.address, b.address) and std.mem.eql(u8, a.oh, b.oh);
    }

    /// Whether this is `host` calling from `address`.
    pub fn of(o: Owner, host: []const u8, address: []const u8) bool {
        return std.mem.eql(u8, o.host, host) and std.mem.eql(u8, o.address, address);
    }

    fn at(o: Owner) At {
        return .{ .host = o.host, .address = o.address };
    }

    fn dupe(o: Owner, gpa: std.mem.Allocator) std.mem.Allocator.Error!Owner {
        const host = try gpa.dupe(u8, o.host);
        errdefer gpa.free(host);
        const address = try gpa.dupe(u8, o.address);
        errdefer gpa.free(address);
        return .{ .host = host, .address = address, .svid = o.svid, .oh = try gpa.dupe(u8, o.oh) };
    }
};

/// A host name at an address, as locks are counted by.
const At = struct {
    host: []const u8,
    address: []const u8,

    const Context = struct {
        pub fn hash(_: Context, a: At) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            hasher.update(a.address);
            // Addresses hold no NUL, so pairs can't run together.
            hasher.update("\x00");
            hasher.update(a.host);
            return hasher.final();
        }
        pub fn eql(_: Context, a: At, b: At) bool {
            return std.mem.eql(u8, a.host, b.host) and std.mem.eql(u8, a.address, b.address);
        }
    };
};

/// A byte range, `end` exclusive; `end == eof` means to the end of file.
pub const Range = struct {
    start: u64,
    end: u64,

    pub const eof = std.math.maxInt(u64);

    /// From NLM's offset and length, where length 0 means to end of file.
    pub fn fromLength(offset: u64, len: u64) Range {
        if (len == 0) return .{ .start = offset, .end = eof };
        return .{ .start = offset, .end = if (eof - offset < len) eof else offset + len };
    }

    pub fn length(r: Range) u64 {
        return if (r.end == eof) 0 else r.end - r.start;
    }

    fn overlaps(a: Range, b: Range) bool {
        return a.start < b.end and b.start < a.end;
    }
};

/// A held lock, as `Locks.snapshot` lists it.
pub const Lock = struct {
    file: File,
    owner: Owner,
    exclusive: bool,
    range: Range,
};

/// How many locks may be held, so no client can exhaust the server's
/// memory (at most about 2 KiB each), nor a few lock out the rest: twelve
/// addresses at their limit leave the reserve, room for 256 more holding
/// up to 32 each.
pub const default_limits: quota.Limits = .{
    .per_address = 2048,
    .total = 32768,
    .reserve = 8192,
    .reserve_each = 32,
};

/// The byte-range lock table NLM keeps, in memory only.
pub const Locks = struct {
    gpa: std.mem.Allocator,
    limits: quota.Limits = default_limits,
    mutex: Io.Mutex = .init,
    /// Each file's locks, owning their owners' strings; no file's list is
    /// empty. An owner's locks on a file never overlap.
    files: std.AutoHashMapUnmanaged(File, std.ArrayList(Lock)) = .empty,
    /// How many locks are held in all, under each host name, from each
    /// peer and site (`quota.Tally`), and under each name from each
    /// address; the maps own their keys, and hold no zeros.
    count: usize = 0,
    by_name: std.StringHashMapUnmanaged(usize) = .empty,
    by_peer: quota.Tally = .{},
    by_host: std.HashMapUnmanaged(At, usize, At.Context, std.hash_map.default_max_load_percentage) = .empty,

    pub const Error = error{TooManyLocks} || std.mem.Allocator.Error || Io.Cancelable;

    pub fn init(gpa: std.mem.Allocator) Locks {
        return .{ .gpa = gpa };
    }

    pub fn deinit(l: *Locks) void {
        var it = l.files.valueIterator();
        while (it.next()) |list| {
            for (list.items) |lock| l.free(lock);
            list.deinit(l.gpa);
        }
        l.files.deinit(l.gpa);
        var names = l.by_name.keyIterator();
        while (names.next()) |k| l.gpa.free(k.*);
        l.by_name.deinit(l.gpa);
        l.by_peer.deinit(l.gpa);
        var keys = l.by_host.keyIterator();
        while (keys.next()) |k| l.freeAt(k.*);
        l.by_host.deinit(l.gpa);
    }

    fn freeAt(l: *Locks, a: At) void {
        l.gpa.free(a.host);
        l.gpa.free(a.address);
    }

    fn free(l: *Locks, lock: Lock) void {
        l.freeOwner(lock.owner);
    }

    fn freeOwner(l: *Locks, o: Owner) void {
        l.gpa.free(o.host);
        l.gpa.free(o.address);
        l.gpa.free(o.oh);
    }

    /// Makes room to count one more of `owner`'s locks.
    fn reserve(l: *Locks, owner: Owner) std.mem.Allocator.Error!void {
        try l.by_name.ensureUnusedCapacity(l.gpa, 1);
        try l.by_peer.ensureUnusedCapacity(l.gpa);
        const name = if (l.by_name.contains(owner.host)) null else try l.gpa.dupe(u8, owner.host);
        errdefer if (name) |x| l.gpa.free(x);
        try l.by_host.ensureUnusedCapacity(l.gpa, 1);
        if (!l.by_host.contains(owner.at())) {
            const host = try l.gpa.dupe(u8, owner.host);
            errdefer l.gpa.free(host);
            l.by_host.putAssumeCapacityNoClobber(.{ .host = host, .address = try l.gpa.dupe(u8, owner.address) }, 0);
        }
        if (name) |x| l.by_name.putAssumeCapacityNoClobber(x, 0);
    }

    /// Counts a lock added, after `reserve`.
    fn counted(l: *Locks, owner: Owner) void {
        l.count += 1;
        l.by_name.getPtr(owner.host).?.* += 1;
        l.by_peer.add(owner.address, 1);
        l.by_host.getPtr(owner.at()).?.* += 1;
    }

    /// Counts a lock removed, or none after `reserve`.
    fn uncounted(l: *Locks, owner: Owner, n: usize) void {
        l.count -= n;
        const named = l.by_name.getEntry(owner.host).?;
        named.value_ptr.* -= n;
        if (named.value_ptr.* == 0) {
            const key = named.key_ptr.*;
            l.by_name.removeByPtr(named.key_ptr);
            l.gpa.free(key);
        }
        l.by_peer.remove(owner.address, n);
        const entry = l.by_host.getEntry(owner.at()).?;
        entry.value_ptr.* -= n;
        if (entry.value_ptr.* == 0) {
            const key = entry.key_ptr.*;
            l.by_host.removeByPtr(entry.key_ptr);
            l.freeAt(key);
        }
    }

    /// The first lock another owner holds that conflicts with this request.
    /// The result's strings are valid until the next change.
    fn conflictLocked(l: *const Locks, file: File, owner: Owner, exclusive: bool, range: Range) ?Lock {
        const list = l.files.get(file) orelse return null;
        for (list.items) |h| {
            if (h.owner.eql(owner) or !h.range.overlaps(range)) continue;
            if (exclusive or h.exclusive) return h;
        }
        return null;
    }

    /// Copies the conflicting lock's owner into `arena`, for replies.
    pub fn conflict(l: *Locks, io: Io, arena: std.mem.Allocator, file: File, owner: Owner, exclusive: bool, range: Range) !?Lock {
        try l.mutex.lock(io);
        defer l.mutex.unlock(io);
        var c = l.conflictLocked(file, owner, exclusive, range) orelse return null;
        c.owner = try c.owner.dupe(arena);
        return c;
    }

    /// Whether the owner may hold `more` locks than it does, within
    /// `limits`; none more always.
    fn admitsMore(l: *const Locks, owner: Owner, more: isize) bool {
        const held = l.by_peer.held(owner.address);
        var i: usize = 0;
        while (i < more) : (i += 1) {
            if (!l.limits.admitsHeld(l.count + i, if (held) |h| h.plus(i) else null)) return false;
        }
        return true;
    }

    /// How many more locks the owner holds on a file, among `list`, once
    /// it takes `range` (fewer, below zero, when the range replaces some
    /// or joins their neighbors), as `acquire` leaves them.
    fn acquiredChange(list: []const Lock, owner: Owner, exclusive: bool, range: Range) isize {
        var change: isize = 1;
        for (list) |h| {
            if (!h.owner.eql(owner)) continue;
            const before = h.range.start < range.start;
            const after = h.range.end > range.end;
            if (h.range.overlaps(range)) {
                if (!before and !after) {
                    change -= 1; // replaced
                    continue;
                }
                const parts: isize = if (before and after) 2 else 1;
                change += parts - 1;
                // What's left touches the range; the same kind joins it.
                if (h.exclusive == exclusive) change -= parts;
            } else if (h.exclusive == exclusive and (h.range.end == range.start or h.range.start == range.end)) {
                change -= 1;
            }
        }
        return change;
    }

    /// Whether releasing `range` splits one of the owner's locks among
    /// `list` in two, adding one.
    fn splits(list: []const Lock, owner: Owner, range: Range) bool {
        for (list) |h| {
            if (h.owner.eql(owner) and h.range.start < range.start and h.range.end > range.end) return true;
        }
        return false;
    }

    /// Takes the lock unless another owner's conflicts; returns whether it
    /// was taken. The owner's own locks over the range are replaced. Fails
    /// with `TooManyLocks` if the owner would hold more past `limits`, as
    /// counted once its locks are split and joined.
    pub fn acquire(l: *Locks, io: Io, file: File, owner: Owner, exclusive: bool, range: Range) Error!bool {
        try l.mutex.lock(io);
        defer l.mutex.unlock(io);
        if (l.conflictLocked(file, owner, exclusive, range) != null) return false;
        const existing: []const Lock = if (l.files.get(file)) |list| list.items else &.{};
        if (!l.admitsMore(owner, acquiredChange(existing, owner, exclusive, range))) return error.TooManyLocks;

        // Everything that can fail comes first: the new lock, and a spare
        // for splitting one the range falls inside.
        try l.reserve(owner);
        errdefer l.uncounted(owner, 0);
        const gop = try l.files.getOrPut(l.gpa, file);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        errdefer if (gop.value_ptr.items.len == 0) {
            gop.value_ptr.deinit(l.gpa);
            l.files.removeByPtr(gop.key_ptr);
        };
        const list = gop.value_ptr;
        try list.ensureUnusedCapacity(l.gpa, 2);
        var lock: Lock = .{
            .file = file,
            .owner = try owner.dupe(l.gpa),
            .exclusive = exclusive,
            .range = range,
        };
        errdefer l.free(lock);
        var spare: ?Owner = try owner.dupe(l.gpa);
        defer if (spare) |o| l.freeOwner(o);

        // Counted first, so removing the owner's others never drops its
        // counts to zero.
        l.counted(owner);
        l.removeLocked(list, owner, range, &spare);
        // Join neighbors of the same kind; the owner's locks don't overlap,
        // so at most one ends where this starts, and one starts where it ends.
        var i: usize = 0;
        while (i < list.items.len) {
            const h = list.items[i];
            if (h.exclusive != exclusive or !h.owner.eql(owner) or (h.range.end != lock.range.start and h.range.start != lock.range.end)) {
                i += 1;
                continue;
            }
            lock.range = .{ .start = @min(h.range.start, lock.range.start), .end = @max(h.range.end, lock.range.end) };
            l.free(list.swapRemove(i));
            l.uncounted(owner, 1);
        }
        list.appendAssumeCapacity(lock);
        return true;
    }

    /// Releases the owner's locks over `range`, splitting any that extend
    /// beyond it. Fails with `TooManyLocks` if a split would take the owner
    /// past `limits`, so unlocking the middles of locks can't grow them
    /// without end.
    pub fn release(l: *Locks, io: Io, file: File, owner: Owner, range: Range) Error!void {
        try l.mutex.lock(io);
        defer l.mutex.unlock(io);
        const list = l.files.getPtr(file) orelse return;
        if (splits(list.items, owner, range) and !l.admitsMore(owner, 1)) return error.TooManyLocks;
        try l.releaseLocked(file, list, owner, range);
    }

    /// Releases as `release` does, whatever the limits, for the server
    /// undoing a lock it took for a client, which took the range as one:
    /// a split leaves at most the locks there were before.
    pub fn revoke(l: *Locks, io: Io, file: File, owner: Owner, range: Range) (std.mem.Allocator.Error || Io.Cancelable)!void {
        try l.mutex.lock(io);
        defer l.mutex.unlock(io);
        const list = l.files.getPtr(file) orelse return;
        try l.releaseLocked(file, list, owner, range);
    }

    fn releaseLocked(l: *Locks, file: File, list: *std.ArrayList(Lock), owner: Owner, range: Range) std.mem.Allocator.Error!void {
        try list.ensureUnusedCapacity(l.gpa, 1);
        var spare: ?Owner = try owner.dupe(l.gpa);
        defer if (spare) |o| l.freeOwner(o);
        l.removeLocked(list, owner, range, &spare);
        if (list.items.len == 0) {
            list.deinit(l.gpa);
            _ = l.files.remove(file);
        }
    }

    /// Removes the owner's locks over `range` from a file's `list`. A lock
    /// the range falls inside splits in two, taking `spare` for the second
    /// part's owner, with room for it in `list`.
    fn removeLocked(l: *Locks, list: *std.ArrayList(Lock), owner: Owner, range: Range, spare: *?Owner) void {
        var i: usize = 0;
        while (i < list.items.len) {
            const h = list.items[i];
            if (!h.owner.eql(owner) or !h.range.overlaps(range)) {
                i += 1;
                continue;
            }
            const before = h.range.start < range.start;
            const after = h.range.end > range.end;
            if (before and after) {
                // Split: keep the part before here, add the part after.
                var tail = h;
                tail.range.start = range.end;
                tail.owner = spare.*.?;
                spare.* = null;
                list.items[i].range.end = range.start;
                list.appendAssumeCapacity(tail);
                l.counted(owner);
                // Only the owner's one lock can hold the whole range.
                return;
            } else if (before) {
                list.items[i].range.end = range.start;
                i += 1;
            } else if (after) {
                list.items[i].range.start = range.end;
                i += 1;
            } else {
                l.free(list.swapRemove(i));
                l.uncounted(owner, 1);
            }
        }
    }

    /// Releases every lock held under the name `key`, or from the address
    /// `key` (`nsm.addressText`); returns how many.
    pub fn releaseHost(l: *Locks, io: Io, key: []const u8) (std.mem.Allocator.Error || Io.Cancelable)!usize {
        try l.mutex.lock(io);
        defer l.mutex.unlock(io);
        return l.releaseWhere(KeyMatch{ .key = key });
    }

    /// Releases the locks on `file` held under the name `key`, or from the
    /// address `key`; returns how many.
    pub fn releaseHostFile(l: *Locks, io: Io, key: []const u8, file: File) (std.mem.Allocator.Error || Io.Cancelable)!usize {
        try l.mutex.lock(io);
        defer l.mutex.unlock(io);
        return l.releaseWhereIn(file, KeyMatch{ .key = key });
    }

    const KeyMatch = struct {
        key: []const u8,
        fn matches(m: KeyMatch, o: Owner) bool {
            return std.mem.eql(u8, o.host, m.key) or std.mem.eql(u8, o.address, m.key);
        }
    };

    /// Releases every lock `host` holds from `address`; returns how many.
    pub fn releaseHostAt(l: *Locks, io: Io, host: []const u8, address: []const u8) !usize {
        try l.mutex.lock(io);
        defer l.mutex.unlock(io);
        const Match = struct {
            host: []const u8,
            address: []const u8,
            fn matches(m: @This(), o: Owner) bool {
                return o.of(m.host, m.address);
            }
        };
        return l.releaseWhere(Match{ .host = host, .address = address });
    }

    /// Releases every lock whose owner `match.matches`; returns how many.
    fn releaseWhere(l: *Locks, match: anytype) usize {
        var n: usize = 0;
        var it = l.files.iterator();
        // Removing entries leaves the iterator valid.
        while (it.next()) |e| n += l.releaseFrom(e.key_ptr, e.value_ptr, match);
        return n;
    }

    /// Releases the locks on `file` whose owner `match.matches`; returns
    /// how many.
    fn releaseWhereIn(l: *Locks, file: File, match: anytype) usize {
        const entry = l.files.getEntry(file) orelse return 0;
        return l.releaseFrom(entry.key_ptr, entry.value_ptr, match);
    }

    /// Releases from one file's `list`, forgetting the file if none are left.
    fn releaseFrom(l: *Locks, key: *File, list: *std.ArrayList(Lock), match: anytype) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < list.items.len) {
            if (match.matches(list.items[i].owner)) {
                const lock = list.swapRemove(i);
                l.uncounted(lock.owner, 1);
                l.free(lock);
                n += 1;
            } else i += 1;
        }
        if (list.items.len == 0) {
            list.deinit(l.gpa);
            l.files.removeByPtr(key);
        }
        return n;
    }

    /// Whether `host` holds any lock.
    pub fn hostHolds(l: *Locks, io: Io, host: []const u8) !bool {
        try l.mutex.lock(io);
        defer l.mutex.unlock(io);
        return l.by_name.contains(host);
    }

    /// Whether `host` holds any lock from `address`.
    pub fn hostHoldsAt(l: *Locks, io: Io, host: []const u8, address: []const u8) !bool {
        try l.mutex.lock(io);
        defer l.mutex.unlock(io);
        return l.by_host.contains(.{ .host = host, .address = address });
    }

    /// Whether any host holds a lock from `address`.
    pub fn addressHolds(l: *Locks, io: Io, address: []const u8) !bool {
        try l.mutex.lock(io);
        defer l.mutex.unlock(io);
        var keys = l.by_host.keyIterator();
        while (keys.next()) |k| if (std.mem.eql(u8, k.address, address)) return true;
        return false;
    }

    /// How many locks are held.
    pub fn len(l: *Locks, io: Io) !usize {
        try l.mutex.lock(io);
        defer l.mutex.unlock(io);
        return l.count;
    }

    /// A copy of every lock, in `arena`.
    pub fn snapshot(l: *Locks, io: Io, arena: std.mem.Allocator) (std.mem.Allocator.Error || Io.Cancelable)![]Lock {
        try l.mutex.lock(io);
        defer l.mutex.unlock(io);
        const out = try arena.alloc(Lock, l.count);
        var n: usize = 0;
        var it = l.files.valueIterator();
        while (it.next()) |list| for (list.items) |h| {
            out[n] = h;
            out[n].owner = try h.owner.dupe(arena);
            n += 1;
        };
        return out;
    }
};

const testing = std.testing;

const file_a: File = .{ .fsid = 1, .inode = 7, .generation = 0 };
const file_b: File = .{ .fsid = 1, .inode = 8, .generation = 0 };
const hal: Owner = .{ .host = "hal", .address = "192.168.213.12", .svid = 1, .oh = "x" };
const art: Owner = .{ .host = "art", .address = "192.168.213.11", .svid = 2, .oh = "y" };

test "shared locks coexist; exclusive ones conflict" {
    const io = testing.io;
    var l: Locks = .init(testing.allocator);
    defer l.deinit();
    try testing.expect(try l.acquire(io, file_a, hal, false, .fromLength(0, 100)));
    try testing.expect(try l.acquire(io, file_a, art, false, .fromLength(50, 100)));
    try testing.expect(!try l.acquire(io, file_a, art, true, .fromLength(90, 1)));
    try testing.expect(try l.acquire(io, file_a, art, true, .fromLength(200, 0)));
    try testing.expect(try l.acquire(io, file_b, hal, true, .fromLength(0, 0)));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const c = (try l.conflict(io, arena_state.allocator(), file_a, hal, true, .fromLength(1000, 5))).?;
    try testing.expectEqualStrings("art", c.owner.host);
    try testing.expect(c.exclusive);
}

test "a file remade with its inode number reused isn't locked by its predecessor's locks" {
    const io = testing.io;
    var l: Locks = .init(testing.allocator);
    defer l.deinit();
    var successor = file_a;
    successor.generation += 1;
    try testing.expect(try l.acquire(io, file_a, hal, true, .fromLength(0, 0)));
    try testing.expect(try l.acquire(io, successor, art, true, .fromLength(0, 0)));
    // The removed file's owner still unlocks it by its old handle.
    try l.release(io, file_a, hal, .fromLength(0, 0));
    try testing.expect(!try l.acquire(io, successor, hal, true, .fromLength(0, 0)));
}

test "an owner's locks split, merge, and change kind" {
    const io = testing.io;
    var l: Locks = .init(testing.allocator);
    defer l.deinit();
    try testing.expect(try l.acquire(io, file_a, hal, true, .fromLength(0, 100)));
    // Downgrading the middle leaves exclusive 0-40 and 60-100.
    try testing.expect(try l.acquire(io, file_a, hal, false, .fromLength(40, 20)));
    try testing.expectEqual(3, l.count);
    try testing.expect(try l.acquire(io, file_a, art, false, .fromLength(45, 10)));
    try testing.expect(!try l.acquire(io, file_a, art, false, .fromLength(30, 20)));

    try l.release(io, file_a, hal, .fromLength(0, 0));
    try testing.expectEqual(1, l.count);
    try testing.expect(try l.acquire(io, file_a, art, false, .fromLength(55, 10)));
    try testing.expectEqual(1, l.count); // merged with 45-55
    try testing.expectEqual(Range{ .start = 45, .end = 65 }, l.files.get(file_a).?.items[0].range);
}

test "release a host's locks" {
    const io = testing.io;
    var l: Locks = .init(testing.allocator);
    defer l.deinit();
    try testing.expect(try l.acquire(io, file_a, hal, true, .fromLength(0, 10)));
    try testing.expect(try l.acquire(io, file_b, hal, true, .fromLength(0, 10)));
    try testing.expect(try l.acquire(io, file_b, art, true, .fromLength(20, 10)));
    try testing.expectEqual(1, try l.releaseHostFile(io, "hal", file_b));
    try testing.expect(try l.hostHolds(io, "hal"));
    try testing.expectEqual(1, try l.releaseHost(io, "hal"));
    try testing.expect(!try l.hostHolds(io, "hal"));
    try testing.expectEqual(1, l.count);
    // By address, too.
    try testing.expectEqual(0, try l.releaseHostFile(io, art.address, file_a));
    try testing.expectEqual(1, try l.releaseHost(io, art.address));
    try testing.expectEqual(0, l.count);
}

test "only the owner's own address releases its locks" {
    const io = testing.io;
    var l: Locks = .init(testing.allocator);
    defer l.deinit();
    try testing.expect(try l.acquire(io, file_a, art, true, .fromLength(0, 10)));
    var skynet = art;
    skynet.address = "192.168.213.66";
    try l.release(io, file_a, skynet, .fromLength(0, 0));
    try testing.expect(!try l.acquire(io, file_a, skynet, true, .fromLength(0, 10)));
    try testing.expectEqual(0, try l.releaseHostAt(io, "art", skynet.address));
    try testing.expect(try l.hostHoldsAt(io, "art", art.address));
    try testing.expect(try l.addressHolds(io, art.address));
    try testing.expect(!try l.addressHolds(io, skynet.address));
    try testing.expect(!try l.hostHoldsAt(io, "art", skynet.address));
    try testing.expectEqual(1, try l.releaseHostAt(io, "art", art.address));
    try testing.expectEqual(0, l.count);
}

test "limits, per address and in all" {
    const io = testing.io;
    var l: Locks = .init(testing.allocator);
    defer l.deinit();
    l.limits = .{ .per_address = 2, .total = 3, .reserve = 0, .reserve_each = 0 };
    try testing.expect(try l.acquire(io, file_a, hal, true, .fromLength(0, 10)));
    try testing.expect(try l.acquire(io, file_b, hal, true, .fromLength(0, 10)));
    try testing.expectError(error.TooManyLocks, l.acquire(io, file_a, hal, true, .fromLength(20, 10)));
    // At its limit, a host can still join, replace, and shrink its locks,
    // but not split them.
    try testing.expect(try l.acquire(io, file_a, hal, true, .fromLength(10, 10)));
    try testing.expect(try l.acquire(io, file_a, hal, false, .fromLength(0, 20)));
    try testing.expect(try l.acquire(io, file_a, hal, true, .fromLength(0, 20)));
    try testing.expectError(error.TooManyLocks, l.acquire(io, file_a, hal, false, .fromLength(4, 2)));
    try l.release(io, file_a, hal, .fromLength(16, 4));
    try testing.expectError(error.TooManyLocks, l.release(io, file_a, hal, .fromLength(4, 2)));
    try testing.expectEqual(2, l.count);
    // Below it, a split may take it to the limit, and no past.
    try testing.expectEqual(1, try l.releaseHostFile(io, "hal", file_b));
    try l.release(io, file_a, hal, .fromLength(4, 2));
    try testing.expectEqual(2, l.count);
    try testing.expectError(error.TooManyLocks, l.release(io, file_a, hal, .fromLength(1, 1)));
    // The server undoing its own grant may split whatever the limit.
    try l.revoke(io, file_a, hal, .fromLength(1, 1));
    try testing.expectEqual(3, l.count);
    try testing.expectError(error.TooManyLocks, l.acquire(io, file_a, art, true, .fromLength(20, 10)));
    try testing.expectEqual(3, try l.releaseHost(io, "hal"));
    try testing.expectEqual(0, l.files.count());
    try testing.expectEqual(0, l.by_name.count());
    try testing.expectEqual(0, l.by_peer.peers.count());
    try testing.expectEqual(0, l.by_host.count());
    try testing.expect(try l.acquire(io, file_a, art, true, .fromLength(20, 10)));
}

test "limits count what taking and releasing a range leaves" {
    const io = testing.io;
    var l: Locks = .init(testing.allocator);
    defer l.deinit();
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    for (0..2000) |_| {
        const start = random.uintLessThan(u64, 32);
        const range: Range = if (random.uintLessThan(u8, 8) == 0)
            .{ .start = start, .end = Range.eof }
        else
            .{ .start = start, .end = start + 1 + random.uintLessThan(u64, 8) };
        const exclusive = random.boolean();
        const before: isize = @intCast(l.count);
        const list: []const Lock = if (l.files.get(file_a)) |x| x.items else &.{};
        if (random.boolean()) {
            const change = Locks.acquiredChange(list, hal, exclusive, range);
            try testing.expect(try l.acquire(io, file_a, hal, exclusive, range));
            try testing.expectEqual(before + change, @as(isize, @intCast(l.count)));
        } else {
            const split = Locks.splits(list, hal, range);
            try l.release(io, file_a, hal, range);
            if (split) try testing.expectEqual(before + 1, @as(isize, @intCast(l.count)));
            if (!split) try testing.expect(@as(isize, @intCast(l.count)) <= before);
        }
    }
}

test "IPv6 counts by /64, and a few addresses leave the reserve to the rest" {
    const io = testing.io;
    var l: Locks = .init(testing.allocator);
    defer l.deinit();
    l.limits = .{ .per_address = 2, .total = 6, .reserve = 2, .reserve_each = 1 };
    // One /64's addresses share its limit.
    const skynet1: Owner = .{ .host = "skynet", .address = "2001:db8::1", .svid = 1, .oh = "s" };
    const skynet2: Owner = .{ .host = "skynet", .address = "2001:db8::2", .svid = 1, .oh = "s" };
    const skynet3: Owner = .{ .host = "skynet", .address = "2001:db8:0:1::3", .svid = 1, .oh = "s" };
    try testing.expect(try l.acquire(io, file_a, skynet1, true, .fromLength(0, 1)));
    try testing.expect(try l.acquire(io, file_a, skynet2, true, .fromLength(2, 1)));
    try testing.expectError(error.TooManyLocks, l.acquire(io, file_a, skynet1, true, .fromLength(4, 1)));
    // Another /64 fills the rest but the reserve, which it can't take.
    try testing.expect(try l.acquire(io, file_a, skynet3, true, .fromLength(6, 1)));
    try testing.expect(try l.acquire(io, file_a, skynet3, true, .fromLength(8, 1)));
    // Holding nothing, hal and art still get one each.
    try testing.expect(try l.acquire(io, file_b, hal, true, .fromLength(0, 1)));
    try testing.expectError(error.TooManyLocks, l.acquire(io, file_b, hal, true, .fromLength(2, 1)));
    try testing.expect(try l.acquire(io, file_b, art, true, .fromLength(4, 1)));
    try testing.expectEqual(6, l.count);
}

test "one IPv6 /48's /64s share four /64s' limits" {
    const io = testing.io;
    var l: Locks = .init(testing.allocator);
    defer l.deinit();
    l.limits = .{ .per_address = 2, .total = 100, .reserve = 0, .reserve_each = 0 };
    var addresses: [5][32]u8 = undefined;
    for (&addresses, 0..) |*text, i| {
        const owner: Owner = .{ .host = "skynet", .address = try std.fmt.bufPrint(text, "2001:db8:66:{d}::1", .{i}), .svid = 1, .oh = "s" };
        for (0..2) |j| {
            const taken = l.acquire(io, file_a, owner, true, .fromLength(i * 10 + j * 2, 1));
            if (i < 4) try testing.expect(try taken) else try testing.expectError(error.TooManyLocks, taken);
        }
    }
    try testing.expectEqual(8, l.count);
    // Another /48 isn't held back.
    try testing.expect(try l.acquire(io, file_b, .{ .host = "art", .address = "2001:db8:11::1", .svid = 1, .oh = "a" }, true, .fromLength(0, 1)));
    try testing.expectEqual(1, try l.releaseHost(io, "art"));
    try testing.expectEqual(8, try l.releaseHost(io, "skynet"));
    try testing.expectEqual(0, l.by_peer.peers.count() + l.by_peer.sites.count());
}

test "many locks on many files stay quick" {
    const io = testing.io;
    var l: Locks = .init(testing.allocator);
    defer l.deinit();
    l.limits = .{ .per_address = 1 << 20, .total = 1 << 20, .reserve = 0, .reserve_each = 0 };
    // Each is its own file's; coalescing and lookups touch only that file's.
    for (0..20000) |i| {
        const f: File = .{ .fsid = 1, .inode = i, .generation = 0 };
        try testing.expect(try l.acquire(io, f, hal, true, .fromLength(0, 10)));
        try testing.expect(try l.acquire(io, f, hal, true, .fromLength(10, 10)));
    }
    try testing.expectEqual(20000, l.count);
    try testing.expect(try l.hostHolds(io, "hal"));
}

test "ranges from offsets and lengths" {
    try testing.expectEqual(Range{ .start = 5, .end = Range.eof }, Range.fromLength(5, 0));
    try testing.expectEqual(Range.eof, Range.fromLength(10, std.math.maxInt(u64)).end);
    try testing.expectEqual(0, Range.fromLength(5, 0).length());
}
