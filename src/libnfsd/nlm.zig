//! NLM, the network lock manager (lockd), version 4 (RFC 1813, appendix II;
//! X/Open XNFS for the rest).
//!
//! Synchronous procedures reply directly, as Linux clients use them. The
//! asynchronous `_MSG` procedures, as macOS clients use them, get no reply;
//! their results go back as `_RES` calls to the client's lock manager.
//! Blocked requests wait in a queue and are granted with `GRANTED_MSG`.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const rpc = @import("rpc.zig");
const xdr = @import("xdr.zig");
const server = @import("server.zig");
const fh = @import("fh.zig");
const locks_ = @import("locks.zig");
const Locks = locks_.Locks;
const Nfs = @import("nfs.zig").Nfs;
const nsm_ = @import("nsm.zig");
const callback = @import("callback.zig");
const quota = @import("quota.zig");
const sys = @import("sys.zig");

const log = std.log.scoped(.libnfsd);

pub const prog: u32 = 100021;
pub const vers: u32 = 4;
pub const max_string = 1024;
pub const max_netobj = 1024;

/// How long after a restart's first round of notices only reclaims are
/// granted.
pub const grace_seconds = 90;

/// The longest the first round of restart notices holds the grace period
/// open before its `grace_seconds` begin.
pub const notice_seconds = 60;

/// Callbacks sent at once; more are dropped, as lost datagrams would be.
pub const max_callbacks = 64;

/// Callbacks sent at once per client address (IPv6 by /64) and in all, so
/// one admitted client whose portmapper stays silent, holding each of its
/// callbacks about 4 s, can't hold them all: eight addresses at their
/// limit leave the reserve, room for 8 more with up to 2 each.
pub const callback_limits: quota.Limits = .{
    .per_address = 8,
    .total = max_callbacks,
    .reserve = 16,
    .reserve_each = 2,
};

/// How long `_RES` callbacks to a host whose portmapper didn't answer are
/// dropped at once, rather than each waiting for it in vain. Grants are
/// sent regardless, as their client loses the lock if none arrives.
pub const silent_life: Io.Clock.Duration = .{ .raw = .fromSeconds(30), .clock = .awake };

/// The most hosts remembered as silent; the soonest to expire makes way.
const silent_capacity = 256;

/// The length of the cookies GRANTED_MSG sends.
const grant_cookie_len = 8;

/// The most bytes of results a call has: TEST's refusal, with its cookie
/// and the holder's owner handle, each up to `max_netobj`.
pub const max_results = max_netobj * 2 + 64;

/// GRANTED_MSG sends before an unconfirmed grant is released.
pub const grant_sends = 5;

/// How many blocked requests may wait, granted ones awaiting confirmation
/// included, so no client can exhaust the server's memory, nor a few shut
/// out the rest: twelve addresses at their limit leave the reserve, room
/// for 64 more with up to 4 each.
pub const default_limits: quota.Limits = .{
    .per_address = 64,
    .total = 1024,
    .reserve = 256,
    .reserve_each = 4,
};

pub const Proc = enum(u32) {
    null = 0,
    @"test" = 1,
    lock = 2,
    cancel = 3,
    unlock = 4,
    granted = 5,
    test_msg = 6,
    lock_msg = 7,
    cancel_msg = 8,
    unlock_msg = 9,
    granted_msg = 10,
    test_res = 11,
    lock_res = 12,
    cancel_res = 13,
    unlock_res = 14,
    granted_res = 15,
    share = 20,
    unshare = 21,
    nm_lock = 22,
    free_all = 23,
    _,
};

pub const Stat = enum(u32) {
    granted = 0,
    denied = 1,
    denied_nolocks = 2,
    blocked = 3,
    denied_grace_period = 4,
    deadlck = 5,
    rofs = 6,
    stale_fh = 7,
    fbig = 8,
    failed = 9,
};

/// nlm4_lock.
const LockArgs = struct {
    caller_name: []const u8,
    fh: []const u8,
    oh: []const u8,
    svid: i32,
    offset: u64,
    len: u64,

    fn decode(d: *xdr.Decoder) xdr.DecodeError!LockArgs {
        return .{
            .caller_name = try d.string(max_string),
            .fh = try d.opaque_(max_netobj),
            .oh = try d.opaque_(max_netobj),
            .svid = try d.i32_(),
            .offset = try d.u64_(),
            .len = try d.u64_(),
        };
    }

    fn encode(l: LockArgs, e: xdr.Encoder) Io.Writer.Error!void {
        try e.string(l.caller_name);
        try e.opaque_(l.fh);
        try e.opaque_(l.oh);
        try e.i32_(l.svid);
        try e.u64_(l.offset);
        try e.u64_(l.len);
    }

    /// The lock's owner, calling from `address` (`nsm.addressText`).
    fn owner(l: LockArgs, address: []const u8) locks_.Owner {
        return .{ .host = l.caller_name, .address = address, .svid = l.svid, .oh = l.oh };
    }

    fn range(l: LockArgs) locks_.Range {
        return .fromLength(l.offset, l.len);
    }
};

/// Client bytes for a log line, as `{f}`: printable ASCII as is, but for
/// `\`, and other bytes as `\xHH`, so a name a client gives can't drive
/// the administrator's terminal.
const Printable = struct {
    bytes: []const u8,

    pub fn format(p: Printable, w: *Io.Writer) Io.Writer.Error!void {
        for (p.bytes) |b| switch (b) {
            ' '...'[', ']'...'~' => try w.writeByte(b),
            else => try w.print("\\x{x:0>2}", .{b}),
        };
    }
};

/// Whether a lock's host is monitored: LOCK's are, NM_LOCK's never.
const Monitoring = enum { monitored, unmonitored };

/// A blocked request, waiting for a conflicting lock to go.
const Waiter = struct {
    file: locks_.File,
    exclusive: bool,
    monitoring: Monitoring,
    /// The request's nlm4_lock, owned.
    lock: LockArgs,
    address: net.IpAddress,

    fn owner(w: *const Waiter, buf: []u8) locks_.Owner {
        return w.lock.owner(nsm_.addressText(w.address, buf));
    }
};

/// A granted request its client hasn't confirmed with GRANTED_RES.
const Grant = struct {
    waiter: Waiter,
    /// GRANTED_MSG's cookie, the server's own and random, so another
    /// client at the waiter's address can't confirm or refuse it.
    cookie: [grant_cookie_len]u8,
    /// GRANTED_MSG's arguments, owned.
    args: []u8,
    /// GRANTED_MSGs sent so far.
    sent: u8,
    /// When to send again, or, after the last send, to give up.
    due: Io.Clock.Timestamp,
};

/// The NLM program (version 4): locks taken in `locks` on files `nfs`
/// names, their hosts monitored through `nsm`, blocked requests granted
/// by callback.
pub const Nlm = struct {
    gpa: std.mem.Allocator,
    nfs: *Nfs,
    locks: *Locks,
    nsm: *nsm_.Nsm,
    limits: quota.Limits = default_limits,
    /// Until this time on the awake clock, in nanoseconds, only reclaims
    /// are granted; 0 before any restart.
    grace_end: std.atomic.Value(i64) = .init(0),
    /// Held while taking locks and monitoring their hosts, and while
    /// unmonitoring hosts that hold none, so no host holding a lock goes
    /// unmonitored. Taken before `mutex`.
    monitoring: Io.Mutex = .init,
    mutex: Io.Mutex = .init,
    waiters: std.ArrayList(Waiter) = .empty,
    /// Grants resent until confirmed, and after `grant_sends` released.
    grants: std.ArrayList(Grant) = .empty,
    /// Whether a task is resending grants.
    resending: bool = false,
    /// The wait before a grant is first resent, doubling after each send.
    grant_interval: Io.Clock.Duration = .{ .raw = .fromSeconds(1), .clock = .awake },
    /// Callbacks in flight, so replies, and UDP's one loop, needn't wait
    /// for clients' portmappers.
    callbacks: Io.Group = .init,
    /// Where they go, within `callback_limits`.
    flights: Flights = .{},
    caller: callback.Caller = .{},

    pub fn init(gpa: std.mem.Allocator, nfs: *Nfs, locks: *Locks, nsm: *nsm_.Nsm) Nlm {
        return .{ .gpa = gpa, .nfs = nfs, .locks = locks, .nsm = nsm };
    }

    pub fn deinit(n: *Nlm, io: Io) void {
        n.callbacks.cancel(io);
        for (n.waiters.items) |w| n.freeWaiter(w);
        n.waiters.deinit(n.gpa);
        for (n.grants.items) |g| n.freeGrant(g);
        n.grants.deinit(n.gpa);
    }

    pub fn program(n: *Nlm) server.Program {
        return .{ .prog = prog, .low = vers, .high = vers, .ptr = n, .handle = handle, .reply_bound = replyBound, .failure = failure };
    }

    fn replyBound(_: *anyopaque, _: rpc.Call) usize {
        return max_results;
    }

    /// A synchronous procedure's refusal, after its cookie, for observers;
    /// `blocked` isn't one.
    fn failure(call: rpc.Call, results: []const u8) ?[]const u8 {
        switch (@as(Proc, @fromBackingInt(@intCast(call.proc)))) {
            .@"test", .lock, .cancel, .unlock, .nm_lock, .share, .unshare => {},
            else => return null,
        }
        var d: xdr.Decoder = .init(results);
        _ = d.opaque_(max_netobj) catch return null;
        const code = d.u32_() catch return null;
        if (code == @backingInt(Stat.blocked)) return null;
        return server.statusName(Stat, code);
    }

    /// Starts the grace period after a restart, for clients to reclaim. It
    /// stays open while the first round of restart notices goes out, at
    /// most `notice_seconds`, then lasts `grace_seconds` (see `noticesSent`).
    pub fn startGrace(n: *Nlm, io: Io) void {
        n.grace_end.store(awakeIn(io, notice_seconds + grace_seconds), .monotonic);
    }

    /// Ends the grace period `grace_seconds` from now, once the first round
    /// of restart notices has finished, unless it ends sooner.
    pub fn noticesSent(n: *Nlm, io: Io) void {
        _ = n.grace_end.fetchMin(awakeIn(io, grace_seconds), .monotonic);
    }

    fn awakeIn(io: Io, seconds: i64) i64 {
        const now = Io.Clock.awake.now(io).nanoseconds;
        return @intCast(now + seconds * std.time.ns_per_s);
    }

    fn inGrace(n: *Nlm, io: Io) bool {
        return n.grace_end.load(.monotonic) > Io.Clock.awake.now(io).nanoseconds;
    }

    /// Returns once the grace period has ended, rechecking each second, as
    /// it can end sooner than first set.
    pub fn awaitGraceEnd(n: *Nlm, io: Io) Io.Cancelable!void {
        while (true) {
            const left = n.grace_end.load(.monotonic) - Io.Clock.awake.now(io).nanoseconds;
            if (left <= 0) return;
            try io.sleep(.fromNanoseconds(@min(left, std.time.ns_per_s)), .awake);
        }
    }

    /// For NSM: a client host restarted, so its locks and waits go, and
    /// the ports its programs had, which may have moved.
    pub fn rebooted(n: *Nlm) nsm_.Rebooted {
        const S = struct {
            fn call(ptr: *anyopaque, io: Io, name: []const u8, address: []const u8) void {
                const self: *Nlm = @ptrCast(@alignCast(ptr));
                if (net.IpAddress.parse(address, 0)) |a| self.caller.forgetHost(io, a) else |_| {}
                _ = self.releaseHostAt(io, name, address) catch {};
            }
        };
        return .{ .ptr = n, .call = S.call };
    }

    /// Releases the locks and waits held under the name `key`, or from the
    /// address `key` (`nsm.addressText`), everywhere, as for an
    /// administrator, then grants what waited on them. Returns how many
    /// locks went.
    pub fn releaseHost(n: *Nlm, io: Io, key: []const u8) (std.mem.Allocator.Error || Io.Cancelable)!usize {
        const released = try n.locks.releaseHost(io, key);
        const Match = struct {
            key: []const u8,
            fn matches(m: @This(), w: Waiter) bool {
                return keyMatches(w, m.key);
            }
        };
        try n.dropWaits(io, Match{ .key = key });
        try n.unmonitorIdleMatching(io, key);
        try n.wake(io);
        return released;
    }

    /// Releases the locks and waits on `file` held under the name `key`, or
    /// from the address `key`, then grants what waited on them. Returns how
    /// many locks went.
    pub fn releaseHostFile(n: *Nlm, io: Io, key: []const u8, file: locks_.File) (std.mem.Allocator.Error || Io.Cancelable)!usize {
        const released = try n.locks.releaseHostFile(io, key, file);
        const Match = struct {
            key: []const u8,
            file: locks_.File,
            fn matches(m: @This(), w: Waiter) bool {
                return keyMatches(w, m.key) and std.meta.eql(w.file, m.file);
            }
        };
        try n.dropWaits(io, Match{ .key = key, .file = file });
        try n.unmonitorIdleMatching(io, key);
        try n.wake(io);
        return released;
    }

    /// Whether `w` waits under the name `key`, or from the address `key`.
    fn keyMatches(w: Waiter, key: []const u8) bool {
        var buf: [64]u8 = undefined;
        return std.mem.eql(u8, w.lock.caller_name, key) or std.mem.eql(u8, nsm_.addressText(w.address, &buf), key);
    }

    /// Releases the locks and waits `host` holds from `address`, as when it
    /// says it restarted, then grants what waited on them. Returns how many
    /// locks went.
    fn releaseHostAt(n: *Nlm, io: Io, host: []const u8, address: []const u8) !usize {
        const released = try n.locks.releaseHostAt(io, host, address);
        const Match = struct {
            host: []const u8,
            address: []const u8,
            fn matches(m: @This(), w: Waiter) bool {
                var buf: [64]u8 = undefined;
                return w.owner(&buf).of(m.host, m.address);
            }
        };
        try n.dropWaits(io, Match{ .host = host, .address = address });
        try n.unmonitorIdle(io, .{ .name = host, .address = address });
        try n.wake(io);
        return released;
    }

    /// Drops the waits, and the grants awaiting confirmation, whose waiter
    /// `match.matches`.
    fn dropWaits(n: *Nlm, io: Io, match: anytype) !void {
        try n.mutex.lock(io);
        defer n.mutex.unlock(io);
        var i: usize = 0;
        while (i < n.waiters.items.len) {
            if (match.matches(n.waiters.items[i])) {
                n.freeWaiter(n.waiters.orderedRemove(i));
            } else i += 1;
        }
        i = 0;
        while (i < n.grants.items.len) {
            if (match.matches(n.grants.items[i].waiter)) {
                n.freeGrant(n.grants.orderedRemove(i));
            } else i += 1;
        }
    }

    /// Unmonitors `host` if it holds no locks from its address.
    fn unmonitorIdle(n: *Nlm, io: Io, host: nsm_.Host) !void {
        try n.monitoring.lock(io);
        defer n.monitoring.unlock(io);
        try n.unmonitorIdleLocked(io, host);
    }

    /// As `unmonitorIdle`, `monitoring` held.
    fn unmonitorIdleLocked(n: *Nlm, io: Io, host: nsm_.Host) !void {
        if (!try n.locks.hostHoldsAt(io, host.name, host.address)) n.nsm.unmonitor(io, host) catch {};
    }

    /// Unmonitors each host named `key`, or at the address `key`, that
    /// holds no locks.
    fn unmonitorIdleMatching(n: *Nlm, io: Io, key: []const u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(n.gpa);
        defer arena_state.deinit();
        for (try n.nsm.hostsMatching(io, arena_state.allocator(), key)) |h| try n.unmonitorIdle(io, h);
    }

    /// Takes a lock for LOCK, monitoring its host; returns whether it was
    /// taken. As Linux's lockd does, the host is monitored first, durably,
    /// so none holds a lock its restart wouldn't release; storage waits
    /// outside every lock, so others' calls don't wait on it. Fails with
    /// `TooManyHosts` when the host can't be monitored, and `StoreFailed`
    /// when it can't be stored.
    fn lockMonitored(n: *Nlm, io: Io, file: locks_.File, lock: LockArgs, exclusive: bool, address: net.IpAddress) !bool {
        var buf: [64]u8 = undefined;
        // Monitored by name and address, so a caller giving another host's
        // name takes neither its restart notices nor its FREE_ALL.
        const host: nsm_.Host = .{ .name = lock.caller_name, .address = nsm_.addressText(address, &buf) };
        {
            try n.monitoring.lock(io);
            defer n.monitoring.unlock(io);
            try n.nsm.monitor(io, lock.caller_name, address);
        }
        n.nsm.sync(lock.caller_name, address) catch |err| {
            try n.unmonitorIdle(io, host);
            return err;
        };
        const taken = taken: {
            try n.monitoring.lock(io);
            defer n.monitoring.unlock(io);
            // Unmonitored meanwhile, as it held nothing, it's monitored
            // again, and the store had better still have it (below).
            try n.nsm.monitor(io, lock.caller_name, address);
            const taken = n.locks.acquire(io, file, lock.owner(host.address), exclusive, lock.range()) catch |err| {
                try n.unmonitorIdleLocked(io, host);
                return err;
            };
            if (!taken) try n.unmonitorIdleLocked(io, host);
            break :taken taken;
        };
        // Nothing to write unless it was unmonitored meanwhile, and a write
        // since forgot it. If this write fails, the store's next retries.
        if (taken) n.nsm.sync(lock.caller_name, address) catch {};
        return taken;
    }

    fn handle(ptr: *anyopaque, ctx: server.Context, call: rpc.Call, results: *Io.Writer) rpc.Reply {
        const n: *Nlm = @ptrCast(@alignCast(ptr));
        return n.handleCall(ctx, call, results) catch |err| switch (err) {
            error.Truncated, error.TooLong, error.Invalid => .garbage_args,
            error.WriteFailed, error.OutOfMemory, error.Canceled => .system_err,
        };
    }

    fn handleCall(n: *Nlm, ctx: server.Context, call: rpc.Call, results: *Io.Writer) !rpc.Reply {
        const proc: Proc = @fromBackingInt(@intCast(call.proc));
        var d: xdr.Decoder = .init(call.args);
        switch (proc) {
            .null => return .success,
            .@"test", .lock, .cancel, .unlock, .nm_lock => {
                try n.answer(ctx, call.cred, proc, &d, .init(results));
                return .success;
            },
            .test_msg, .lock_msg, .cancel_msg, .unlock_msg => {
                // Answer with the matching `_RES` call; send no reply. Calls
                // from hosts no export covers get nothing, so a spoofed
                // source can't aim our callbacks at others.
                if (!n.nfs.admits(ctx.from)) return .none;
                const sync: Proc = @fromBackingInt(@intCast(call.proc - 5));
                var buf: [max_results]u8 = undefined;
                var w: Io.Writer = .fixed(&buf);
                try n.answer(ctx, call.cred, sync, &d, .init(&w));
                n.sendLater(ctx.io, ctx.from, @fromBackingInt(call.proc + 5), w.buffered());
                return .none;
            },
            .granted_res => {
                const cookie = try d.opaque_(max_netobj);
                const stat = d.enumeration(Stat) catch Stat.failed;
                try n.confirm(ctx.io, cookie, ctx.from, stat);
                return .none;
            },
            // Other results: nothing to do.
            .test_res, .lock_res, .cancel_res, .unlock_res, .granted_msg => return .none,
            .granted => {
                const e: xdr.Encoder = .init(results);
                try e.opaque_(try d.opaque_(max_netobj));
                try e.enumeration(Stat.granted);
                return .success;
            },
            .share, .unshare => {
                // DOS share reservations: granted, and not enforced.
                const e: xdr.Encoder = .init(results);
                try e.opaque_(try d.opaque_(max_netobj));
                try e.enumeration(Stat.granted);
                try e.i32_(0);
                return .success;
            },
            .free_all => {
                const name = try d.string(max_string);
                _ = try d.i32_();
                // A host frees its own locks, from where it holds them,
                // monitored or not: NM_LOCK's never are. Its lock manager
                // may have moved, as after a restart.
                n.caller.forgetHost(ctx.io, ctx.from);
                var buf: [64]u8 = undefined;
                _ = try n.releaseHostAt(ctx.io, name, nsm_.addressText(ctx.from, &buf));
                return .success;
            },
            _ => return .proc_unavail,
        }
    }

    /// Decodes and performs TEST, LOCK, CANCEL, UNLOCK, or NM_LOCK, for a
    /// caller with credentials `cred`, and encodes its result.
    fn answer(n: *Nlm, ctx: server.Context, cred: rpc.OpaqueAuth, proc: Proc, d: *xdr.Decoder, e: xdr.Encoder) !void {
        const cookie = try d.opaque_(max_netobj);
        try e.opaque_(cookie);
        var from_buf: [64]u8 = undefined;
        const from = nsm_.addressText(ctx.from, &from_buf);
        switch (proc) {
            .@"test" => {
                const exclusive = try d.boolean();
                const lock: LockArgs = try .decode(d);
                if (n.inGrace(ctx.io)) return e.enumeration(Stat.denied_grace_period);
                var located: Nfs.Located = undefined;
                switch (n.nfs.locate(ctx.io, lock.fh, ctx.from, cred, .@"test", &located)) {
                    .found => {},
                    .stale => return e.enumeration(Stat.stale_fh),
                    .refused => return e.enumeration(Stat.failed),
                }
                var arena_state: std.heap.ArenaAllocator = .init(n.gpa);
                defer arena_state.deinit();
                const holder = try n.locks.conflict(ctx.io, arena_state.allocator(), located.file, lock.owner(from), exclusive, lock.range()) orelse
                    return e.enumeration(Stat.granted);
                try e.enumeration(Stat.denied);
                try e.boolean(holder.exclusive);
                try e.i32_(holder.owner.svid);
                try e.opaque_(holder.owner.oh);
                try e.u64_(holder.range.start);
                try e.u64_(holder.range.length());
            },
            .lock, .nm_lock => {
                const block = try d.boolean();
                const exclusive = try d.boolean();
                const lock: LockArgs = try .decode(d);
                const reclaim = try d.boolean();
                _ = try d.i32_(); // the client's NSM state
                if (n.inGrace(ctx.io) and !reclaim) return e.enumeration(Stat.denied_grace_period);
                var located: Nfs.Located = undefined;
                // Refused as Linux refuses: NLM4_FAILED.
                switch (n.nfs.locate(ctx.io, lock.fh, ctx.from, cred, if (exclusive) .exclusive else .shared, &located)) {
                    .found => {},
                    .stale => return e.enumeration(Stat.stale_fh),
                    .refused => return e.enumeration(Stat.failed),
                }
                const taken = switch (proc) {
                    .lock => n.lockMonitored(ctx.io, located.file, lock, exclusive, ctx.from),
                    else => n.locks.acquire(ctx.io, located.file, lock.owner(from), exclusive, lock.range()),
                } catch |err| switch (err) {
                    // Refused as Linux refuses a host its statd can't monitor.
                    error.TooManyLocks, error.TooManyHosts, error.StoreFailed => return e.enumeration(Stat.denied_nolocks),
                    else => |other| return other,
                };
                if (taken) {
                    // A client repeating a request it was granted knows now.
                    if (n.takeGrant(ctx.io, located.file, lock.owner(from), lock.range())) |g| n.freeGrant(g);
                    try e.enumeration(Stat.granted);
                    // A downgrade or a shrink may free what others wait for.
                    return n.wake(ctx.io);
                }
                if (!block) return e.enumeration(Stat.denied);
                const monitoring: Monitoring = if (proc == .lock) .monitored else .unmonitored;
                n.wait(ctx.io, located.file, exclusive, monitoring, lock, ctx.from) catch |err| switch (err) {
                    error.TooManyWaiters => return e.enumeration(Stat.denied_nolocks),
                    else => |other| return other,
                };
                try e.enumeration(Stat.blocked);
            },
            .cancel => {
                _ = try d.boolean(); // block
                _ = try d.boolean(); // exclusive
                const lock: LockArgs = try .decode(d);
                if (!n.nfs.admits(ctx.from)) return e.enumeration(Stat.denied);
                const h = fh.Handle.decode(lock.fh) catch return e.enumeration(Stat.stale_fh);
                try n.cancel(ctx.io, .{ .fsid = h.fsid, .inode = h.inode, .generation = h.generation }, lock.owner(from), lock);
                try e.enumeration(Stat.granted);
            },
            .unlock => {
                const lock: LockArgs = try .decode(d);
                if (!n.nfs.admits(ctx.from)) return e.enumeration(Stat.denied);
                const h = fh.Handle.decode(lock.fh) catch return e.enumeration(Stat.stale_fh);
                const file: locks_.File = .{ .fsid = h.fsid, .inode = h.inode, .generation = h.generation };
                n.locks.release(ctx.io, file, lock.owner(from), lock.range()) catch |err| switch (err) {
                    error.TooManyLocks => return e.enumeration(Stat.denied_nolocks),
                    else => |other| return other,
                };
                try n.dropGrants(ctx.io, file, lock.owner(from), lock.range());
                try n.unmonitorIdle(ctx.io, .{ .name = lock.caller_name, .address = from });
                try e.enumeration(Stat.granted);
                try n.wake(ctx.io);
            },
            else => unreachable,
        }
    }

    /// Queues a blocked request, unless the client is just repeating one.
    /// Fails with `TooManyWaiters` past the limits.
    fn wait(n: *Nlm, io: Io, file: locks_.File, exclusive: bool, monitoring: Monitoring, lock: LockArgs, address: net.IpAddress) !void {
        var from_buf: [64]u8 = undefined;
        const from_text = nsm_.addressText(address, &from_buf);
        const peer = quota.peerOf(address);
        const site = quota.siteOf(address);
        try n.mutex.lock(io);
        defer n.mutex.unlock(io);
        var from: quota.Held = .{ .peer = 0 };
        for (n.waiters.items) |*w| {
            var buf: [64]u8 = undefined;
            const owner = w.owner(&buf);
            if (std.meta.eql(w.file, file) and owner.eql(lock.owner(from_text)) and std.meta.eql(w.lock.range(), lock.range())) return;
            count(&from, w.address, peer, site);
        }
        for (n.grants.items) |*g| count(&from, g.waiter.address, peer, site);
        if (!n.limits.admitsHeld(n.waiters.items.len + n.grants.items.len, if (peer != null) from else null)) return error.TooManyWaiters;
        try n.waiters.ensureUnusedCapacity(n.gpa, 1);
        var owned: Waiter = .{
            .file = file,
            .exclusive = exclusive,
            .monitoring = monitoring,
            .lock = lock,
            .address = address,
        };
        owned.lock.caller_name = try n.gpa.dupe(u8, lock.caller_name);
        errdefer n.gpa.free(owned.lock.caller_name);
        owned.lock.fh = try n.gpa.dupe(u8, lock.fh);
        errdefer n.gpa.free(owned.lock.fh);
        owned.lock.oh = try n.gpa.dupe(u8, lock.oh);
        n.waiters.appendAssumeCapacity(owned);
    }

    /// Counts in `held` a request waiting from `address`, if from `peer`
    /// or `site`.
    fn count(held: *quota.Held, address: net.IpAddress, peer: ?quota.Peer, site: ?quota.Site) void {
        if (peer != null and std.meta.eql(quota.peerOf(address), peer)) held.peer += 1;
        if (site != null and std.meta.eql(quota.siteOf(address), site)) held.site += 1;
    }

    /// Stops a request waiting; if it was granted unbeknownst to its
    /// client, releases the lock.
    fn cancel(n: *Nlm, io: Io, file: locks_.File, owner: locks_.Owner, lock: LockArgs) !void {
        {
            try n.mutex.lock(io);
            defer n.mutex.unlock(io);
            for (n.waiters.items, 0..) |*w, i| {
                var buf: [64]u8 = undefined;
                if (std.meta.eql(w.file, file) and w.owner(&buf).eql(owner) and std.meta.eql(w.lock.range(), lock.range())) {
                    n.freeWaiter(n.waiters.orderedRemove(i));
                    return;
                }
            }
        }
        const g = n.takeGrant(io, file, owner, lock.range()) orelse return;
        defer n.freeGrant(g);
        try n.releaseGranted(io, g);
    }

    /// Removes and returns the grant of `range` to `owner`, if pending.
    fn takeGrant(n: *Nlm, io: Io, file: locks_.File, owner: locks_.Owner, range: locks_.Range) ?Grant {
        n.mutex.lockUncancelable(io);
        defer n.mutex.unlock(io);
        for (n.grants.items, 0..) |*g, i| {
            var buf: [64]u8 = undefined;
            if (std.meta.eql(g.waiter.file, file) and g.waiter.owner(&buf).eql(owner) and std.meta.eql(g.waiter.lock.range(), range)) {
                return n.grants.orderedRemove(i);
            }
        }
        return null;
    }

    /// Forgets grants to `owner` overlapping `range`, as it unlocked them.
    fn dropGrants(n: *Nlm, io: Io, file: locks_.File, owner: locks_.Owner, range: locks_.Range) !void {
        try n.mutex.lock(io);
        defer n.mutex.unlock(io);
        var i: usize = 0;
        while (i < n.grants.items.len) {
            const w = &n.grants.items[i].waiter;
            var buf: [64]u8 = undefined;
            const r = w.lock.range();
            if (std.meta.eql(w.file, file) and w.owner(&buf).eql(owner) and r.start < range.end and range.start < r.end) {
                n.freeGrant(n.grants.orderedRemove(i));
            } else i += 1;
        }
    }

    /// Handles GRANTED_RES from `from`: a confirmed grant is done; one
    /// refused in the client's grace period is sent again; one otherwise
    /// refused is released if it was sent once, else kept, as the client
    /// may have taken an earlier send whose confirmation was lost or late
    /// and refuses the resend for finding nothing waiting (as Linux's and
    /// macOS's lock managers do), and a client that doesn't want it asks
    /// again or cancels.
    fn confirm(n: *Nlm, io: Io, cookie: []const u8, from: net.IpAddress, stat: Stat) !void {
        var from_buf: [64]u8 = undefined;
        const text = nsm_.addressText(from, &from_buf);
        const g = found: {
            try n.mutex.lock(io);
            defer n.mutex.unlock(io);
            for (n.grants.items, 0..) |*g, i| {
                var buf: [64]u8 = undefined;
                if (!std.mem.eql(u8, &g.cookie, cookie) or !std.mem.eql(u8, nsm_.addressText(g.waiter.address, &buf), text)) continue;
                if (stat == .denied_grace_period) return;
                break :found n.grants.orderedRemove(i);
            }
            return;
        };
        defer n.freeGrant(g);
        if (stat != .granted and g.sent == 1) try n.releaseGranted(io, g);
    }

    /// Releases a grant's lock, which its client doesn't hold, and grants
    /// what can be.
    fn releaseGranted(n: *Nlm, io: Io, g: Grant) !void {
        var buf: [64]u8 = undefined;
        const owner = g.waiter.owner(&buf);
        try n.locks.revoke(io, g.waiter.file, owner, g.waiter.lock.range());
        try n.unmonitorIdle(io, .{ .name = owner.host, .address = owner.address });
        try n.wake(io);
    }

    /// Grants what waiting requests can now have, in order, and tells
    /// their clients with GRANTED_MSG. A failure leaves the rest waiting.
    fn wake(n: *Nlm, io: Io) !void {
        var granted: std.ArrayList(Waiter) = .empty;
        defer granted.deinit(n.gpa);
        {
            try n.monitoring.lock(io);
            defer n.monitoring.unlock(io);
            {
                try n.mutex.lock(io);
                defer n.mutex.unlock(io);
                var i: usize = 0;
                while (i < n.waiters.items.len) {
                    const w = &n.waiters.items[i];
                    var buf: [64]u8 = undefined;
                    granted.ensureUnusedCapacity(n.gpa, 1) catch break;
                    // At a limit, it waits on for room.
                    const fits = switch (w.monitoring) {
                        .monitored => n.nsm.fits(io, w.lock.caller_name, w.address),
                        .unmonitored => true,
                    };
                    const taken = fits and
                        (n.locks.acquire(io, w.file, w.owner(&buf), w.exclusive, w.lock.range()) catch |err| switch (err) {
                            error.TooManyLocks => false,
                            else => break,
                        });
                    if (taken) {
                        granted.appendAssumeCapacity(n.waiters.orderedRemove(i));
                    } else i += 1;
                }
            }
            for (granted.items) |w| switch (w.monitoring) {
                .monitored => n.nsm.monitor(io, w.lock.caller_name, w.address) catch {},
                .unmonitored => {},
            };
        }
        for (granted.items) |w| {
            // Stored before its client hears; else released, unheard of,
            // and the client asks again.
            if (w.monitoring == .monitored) n.nsm.sync(w.lock.caller_name, w.address) catch {
                n.ungrant(io, w) catch {};
                n.freeWaiter(w);
                continue;
            };
            n.grant(io, w);
        }
    }

    /// Releases a waiter's lock, just taken, whose host couldn't be stored.
    fn ungrant(n: *Nlm, io: Io, w: Waiter) !void {
        var buf: [64]u8 = undefined;
        const owner = w.owner(&buf);
        log.warn("nlm: granting to {f}: its host couldn't be stored; releasing the lock", .{Printable{ .bytes = owner.host }});
        try n.locks.revoke(io, w.file, owner, w.lock.range());
        try n.unmonitorIdle(io, .{ .name = owner.host, .address = owner.address });
    }

    /// Tells a client its blocked request was granted: GRANTED_MSG, with
    /// nlm4_testargs (a cookie of our own, exclusive, and the original
    /// lock), sent again until the client confirms it. Clients match
    /// GRANTED_MSG to their requests by the lock, as Linux's lockd, which
    /// sends cookies of its own too, relies on.
    fn grant(n: *Nlm, io: Io, w: Waiter) void {
        var cookie: [grant_cookie_len]u8 = undefined;
        io.random(&cookie);
        var buf: [max_netobj * 4 + 64]u8 = undefined;
        var bw: Io.Writer = .fixed(&buf);
        const e: xdr.Encoder = .init(&bw);
        e.opaque_(&cookie) catch unreachable;
        e.boolean(w.exclusive) catch unreachable;
        w.lock.encode(e) catch unreachable;
        n.sendLater(io, w.address, .granted_msg, bw.buffered());
        n.track(io, w, cookie, bw.buffered()) catch {
            log.warn("nlm: granting to {f}: out of memory; not resending", .{Printable{ .bytes = w.lock.caller_name }});
            n.freeWaiter(w);
        };
    }

    /// Keeps a grant, owning `w`, for `resend`, which it starts if need be.
    fn track(n: *Nlm, io: Io, w: Waiter, cookie: [grant_cookie_len]u8, args: []const u8) !void {
        const owned = try n.gpa.dupe(u8, args);
        errdefer n.gpa.free(owned);
        n.mutex.lockUncancelable(io);
        defer n.mutex.unlock(io);
        try n.grants.append(n.gpa, .{ .waiter = w, .cookie = cookie, .args = owned, .sent = 1, .due = .fromNow(io, n.grant_interval) });
        if (n.resending) return;
        // Without a task, the grant waits for the next one.
        std.debug.assert(sys.actingAsServer());
        n.callbacks.concurrent(io, resend, .{ n, io }) catch return;
        n.resending = true;
    }

    /// Resends grants as they come due, doubling the wait after each send,
    /// and releases those still unconfirmed after `grant_sends`. Ends when
    /// none are left, or when canceled, only while it sleeps.
    fn resend(n: *Nlm, io: Io) Io.Cancelable!void {
        while (true) {
            try io.sleep(n.grant_interval.raw, n.grant_interval.clock);
            // Blocked, as handlers are: it allocates and frees, lest the
            // allocator swallow a cancelation (see `uncancelable`), and the
            // sleep go on, and it leaves no release half done.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            var expired: std.ArrayList(Grant) = .empty;
            defer expired.deinit(n.gpa);
            const done = done: {
                n.mutex.lockUncancelable(io);
                defer n.mutex.unlock(io);
                var i: usize = 0;
                while (i < n.grants.items.len) {
                    const g = &n.grants.items[i];
                    if (g.due.durationFromNow(io).raw.nanoseconds > 0) {
                        i += 1;
                    } else if (g.sent < grant_sends) {
                        const interval: Io.Clock.Duration = .{
                            .raw = .fromNanoseconds(n.grant_interval.raw.nanoseconds << @intCast(g.sent)),
                            .clock = n.grant_interval.clock,
                        };
                        g.sent += 1;
                        g.due = .fromNow(io, interval);
                        n.sendLater(io, g.waiter.address, .granted_msg, g.args);
                        i += 1;
                    } else if (expired.ensureUnusedCapacity(n.gpa, 1)) {
                        expired.appendAssumeCapacity(n.grants.orderedRemove(i));
                    } else |_| i += 1;
                }
                if (n.grants.items.len == 0) n.resending = false;
                break :done n.grants.items.len == 0;
            };
            for (expired.items) |g| {
                log.warn("nlm: {f} didn't confirm its lock; releasing it", .{Printable{ .bytes = g.waiter.lock.caller_name }});
                n.releaseGranted(io, g) catch {};
            }
            for (expired.items) |g| n.freeGrant(g);
            if (done) return;
        }
    }

    /// Sends a callback in the background, with a copy of `args`, unless
    /// it's past `callback_limits`, or a `_RES` to a host found silent.
    fn sendLater(n: *Nlm, io: Io, host: net.IpAddress, proc: Proc, args: []const u8) void {
        switch (n.flights.take(io, host, proc)) {
            .taken => {},
            .silent => return,
            .full => return server.throttled(.warn, "nlm: {t} to {f}: too many callbacks in flight").log(io, .{ proc, host }),
        }
        const owned = n.gpa.dupe(u8, args) catch {
            n.flights.give(io, host);
            return server.throttled(.warn, "nlm: {t} to {f}: out of memory").log(io, .{ proc, host });
        };
        // The task owns the copy from here.
        std.debug.assert(sys.actingAsServer());
        n.callbacks.concurrent(io, send, .{ n, io, host, proc, owned }) catch |err| {
            n.gpa.free(owned);
            n.flights.give(io, host);
            server.throttled(.warn, "nlm: {t} to {f}: {t}").log(io, .{ proc, host, err });
        };
    }

    fn send(n: *Nlm, io: Io, host: net.IpAddress, proc: Proc, args: []u8) void {
        defer {
            n.gpa.free(args);
            n.flights.give(io, host);
        }
        n.caller.send(io, host, prog, vers, @backingInt(proc), args) catch |err| switch (err) {
            error.Canceled => {},
            error.NoPortmapper => {
                n.flights.silence(io, host);
                server.throttled(.warn, "nlm: {t} to {f}: {t}; dropping replies to it for {d} s").log(io, .{ proc, host, err, @divExact(silent_life.raw.nanoseconds, std.time.ns_per_s) });
            },
            else => server.throttled(.warn, "nlm: {t} to {f}: {t}").log(io, .{ proc, host, err }),
        };
    }

    fn freeGrant(n: *Nlm, g: Grant) void {
        n.gpa.free(g.args);
        n.freeWaiter(g.waiter);
    }

    fn freeWaiter(n: *Nlm, w: Waiter) void {
        n.gpa.free(w.lock.caller_name);
        n.gpa.free(w.lock.fh);
        n.gpa.free(w.lock.oh);
    }
};

/// Callbacks in flight, by peer, within `callback_limits`, and hosts whose
/// portmappers stayed silent, for `silent_life`.
const Flights = struct {
    mutex: Io.Mutex = .init,
    /// Each callback's peer, `len` of them.
    peers: [max_callbacks]?quota.Peer = undefined,
    len: usize = 0,
    silent: [silent_capacity]Silent = undefined,
    silent_len: usize = 0,

    const Silent = struct {
        /// The host's address, its port 0.
        host: net.IpAddress,
        until: Io.Clock.Timestamp,
    };

    const Taken = enum { taken, full, silent };

    /// Takes a slot for `proc` to `host`, unless the limits or its
    /// silence say not to.
    fn take(f: *Flights, io: Io, host: net.IpAddress, proc: Proc) Taken {
        f.mutex.lockUncancelable(io);
        defer f.mutex.unlock(io);
        if (proc != .granted_msg and f.isSilent(io, host)) return .silent;
        const peer = quota.peerOf(host);
        var held: usize = 0;
        for (f.peers[0..f.len]) |p| {
            if (peer != null and std.meta.eql(p, peer)) held += 1;
        }
        if (!callback_limits.admits(f.len, if (peer != null) held else null)) return .full;
        f.peers[f.len] = peer;
        f.len += 1;
        return .taken;
    }

    /// Frees a slot `take` gave for `host`.
    fn give(f: *Flights, io: Io, host: net.IpAddress) void {
        const peer = quota.peerOf(host);
        f.mutex.lockUncancelable(io);
        defer f.mutex.unlock(io);
        for (f.peers[0..f.len], 0..) |p, i| if (std.meta.eql(p, peer)) {
            f.peers[i] = f.peers[f.len - 1];
            f.len -= 1;
            return;
        };
        unreachable;
    }

    fn isSilent(f: *Flights, io: Io, host: net.IpAddress) bool {
        var key = host;
        key.setPort(0);
        for (f.silent[0..f.silent_len]) |*s| {
            if (s.host.eql(&key)) return s.until.durationFromNow(io).raw.nanoseconds > 0;
        }
        return false;
    }

    /// Remembers that `host`'s portmapper didn't answer.
    fn silence(f: *Flights, io: Io, host: net.IpAddress) void {
        var key = host;
        key.setPort(0);
        f.mutex.lockUncancelable(io);
        defer f.mutex.unlock(io);
        const until: Io.Clock.Timestamp = .fromNow(io, silent_life);
        const slot = for (f.silent[0..f.silent_len]) |*s| {
            if (s.host.eql(&key)) break s;
        } else if (f.silent_len < silent_capacity) slot: {
            f.silent_len += 1;
            break :slot &f.silent[f.silent_len - 1];
        } else slot: {
            var soonest = &f.silent[0];
            for (f.silent[1..]) |*s| if (s.until.compare(.lt, soonest.until)) {
                soonest = s;
            };
            break :slot soonest;
        };
        slot.* = .{ .host = key, .until = until };
    }
};

const testing = std.testing;
const exports = @import("exports.zig");
const Files = @import("files.zig").Files;
const uncancelable = @import("uncancelable.zig");

/// A server exporting a directory that holds the file `hal`, for NLM's tests.
const Fixture = struct {
    tmp: testing.TmpDir,
    root: []u8,
    rules: [1]exports.Rule,
    table: exports.Table,
    files: Files,
    nfs: Nfs,
    locks: Locks,
    status: nsm_.Nsm,
    nlm: Nlm,
    programs: [1]server.Program,
    /// `hal`'s handle.
    handle: [fh.size]u8,
    /// The caller's AUTH_SYS IDs; by default, those running the tests.
    uid: u32 = 0,
    gid: u32 = 0,

    fn init(f: *Fixture) !void {
        const io = testing.io;
        f.tmp = testing.tmpDir(.{});
        errdefer f.tmp.cleanup();
        try f.tmp.dir.writeFile(io, .{ .sub_path = "hal", .data = "9000" });
        var buf: [sys.max_path]u8 = undefined;
        f.root = try testing.allocator.dupe(u8, buf[0..try f.tmp.dir.realPath(io, &buf)]);
        errdefer testing.allocator.free(f.root);
        const hal_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/hal", .{f.root}, 0);
        defer testing.allocator.free(hal_path);

        // Root's calls aren't squashed, so they may write what root made.
        f.rules = .{.{ .path = f.root, .client = .any, .options = .{ .squash = if (sys.isRoot()) .none else .root } }};
        f.table = .{ .rules = &f.rules };
        f.files = .init(testing.allocator);
        errdefer f.files.deinit();
        f.nfs = .init(testing.allocator, &f.table, &f.files, @splat(0));
        var attr: sys.Attr = undefined;
        var h: fh.Handle = undefined;
        try testing.expectEqual(sys.E.SUCCESS, try f.files.handleOf(io, exports.exportId(f.root), hal_path, &attr, &h));
        try f.files.remember(io, h, hal_path);
        f.handle = h.encode();
        f.locks = .init(testing.allocator);
        f.status = .init(testing.allocator, 1);
        f.nlm = .init(testing.allocator, &f.nfs, &f.locks, &f.status);
        f.programs = .{f.nlm.program()};
        f.uid = std.c.getuid();
        f.gid = std.c.getgid();
    }

    fn deinit(f: *Fixture) void {
        f.nlm.deinit(testing.io);
        f.status.deinit();
        f.locks.deinit();
        f.files.deinit();
        testing.allocator.free(f.root);
        f.tmp.cleanup();
    }

    /// Dispatches `proc` from `from`; returns the reply, or null for none.
    fn dispatch(f: *Fixture, from: server.Context, proc: Proc, args: []const u8, out: []u8) !?[]const u8 {
        var cred_buf: [64]u8 = undefined;
        var cw: Io.Writer = .fixed(&cred_buf);
        const auth: rpc.AuthSys = .{ .stamp = 0, .machine_name = "art", .uid = f.uid, .gid = f.gid };
        try auth.encode(.init(&cw));
        var b: [max_netobj * 4 + 512]u8 = undefined;
        var w: Io.Writer = .fixed(&b);
        const m: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = @backingInt(proc), .cred = .{ .flavor = .sys, .body = cw.buffered() }, .verf = .none, .args = args };
        try m.encode(.init(&w));
        return server.dispatch(&f.programs, from, w.buffered(), out);
    }

    /// Calls a synchronous procedure from `from`; returns its status.
    fn run(f: *Fixture, from: server.Context, proc: Proc, args: []const u8) !Stat {
        var out: [512]u8 = undefined;
        const reply = (try f.dispatch(from, proc, args, &out)).?;
        var d: xdr.Decoder = .init(reply[24..]);
        _ = try d.opaque_(max_netobj);
        return d.enumeration(Stat);
    }
};

/// A request's lock, as a test sends it.
const Request = struct {
    cookie: []const u8 = "c",
    who: []const u8,
    svid: i32,
    block: bool = false,
    exclusive: bool = true,
    reclaim: bool = false,
    offset: u64 = 0,
    len: u64 = 0,

    fn lockArgs(r: Request, b: []u8, fh_bytes: []const u8) []const u8 {
        var w: Io.Writer = .fixed(b);
        const e: xdr.Encoder = .init(&w);
        e.opaque_(r.cookie) catch unreachable;
        e.boolean(r.block) catch unreachable;
        e.boolean(r.exclusive) catch unreachable;
        r.lock(fh_bytes).encode(e) catch unreachable;
        e.boolean(r.reclaim) catch unreachable;
        e.i32_(1) catch unreachable;
        return w.buffered();
    }

    /// CANCEL's arguments, as LOCK's but for the reclaim and state.
    fn cancelArgs(r: Request, b: []u8, fh_bytes: []const u8) []const u8 {
        var w: Io.Writer = .fixed(b);
        const e: xdr.Encoder = .init(&w);
        e.opaque_(r.cookie) catch unreachable;
        e.boolean(r.block) catch unreachable;
        e.boolean(r.exclusive) catch unreachable;
        r.lock(fh_bytes).encode(e) catch unreachable;
        return w.buffered();
    }

    fn testArgs(r: Request, b: []u8, fh_bytes: []const u8) []const u8 {
        var w: Io.Writer = .fixed(b);
        const e: xdr.Encoder = .init(&w);
        e.opaque_(r.cookie) catch unreachable;
        e.boolean(r.exclusive) catch unreachable;
        r.lock(fh_bytes).encode(e) catch unreachable;
        return w.buffered();
    }

    fn unlockArgs(r: Request, b: []u8, fh_bytes: []const u8) []const u8 {
        var w: Io.Writer = .fixed(b);
        const e: xdr.Encoder = .init(&w);
        e.opaque_(r.cookie) catch unreachable;
        r.lock(fh_bytes).encode(e) catch unreachable;
        return w.buffered();
    }

    fn lock(r: Request, fh_bytes: []const u8) LockArgs {
        return .{ .caller_name = r.who, .fh = fh_bytes, .oh = r.who, .svid = r.svid, .offset = r.offset, .len = r.len };
    }
};

test "replies fit their bound, TEST's longest refusal too" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ctx: server.Context = .{ .io = io, .from = try .parse("127.0.0.1", 9), .protocol = .tcp };
    const long: [max_netobj]u8 = @splat('a');
    var a: [max_netobj * 4]u8 = undefined;
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = &long, .svid = 1 }).lockArgs(&a, &f.handle)));
    const args = (Request{ .who = "hal", .svid = 2, .cookie = &long }).testArgs(&a, &f.handle);
    var out: [server.max_status_reply - 8 + max_results]u8 = undefined;
    const reply = (try f.dispatch(ctx, .@"test", args, &out)).?;
    try testing.expectEqual(0, std.mem.readInt(u32, reply[20..24], .big)); // SUCCESS
    var d: xdr.Decoder = .init(reply[24..]);
    _ = try d.opaque_(max_netobj);
    try testing.expectEqual(Stat.denied, try d.enumeration(Stat));
    // The server gives a call no more room than that.
    var call: [max_netobj * 4 + 128]u8 = undefined;
    var w: Io.Writer = .fixed(&call);
    const c: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = @backingInt(Proc.@"test"), .cred = .none, .verf = .none, .args = args };
    try c.encode(.init(&w));
    try testing.expectEqual(out.len, server.replyRoom(&f.programs, w.buffered(), 1 << 24));
}

test "client names reach logs escaped" {
    try testing.expectFmt("skynet\\x1b]0;hal\\x07 \\x5c\\xc2\\x9b~", "{f}", .{Printable{ .bytes = "skynet\x1b]0;hal\x07 \\\xc2\x9b~" }});
}

test "observers learn NLM refusals, not blocking, from replies' results" {
    var results: [16]u8 = undefined;
    var w: Io.Writer = .fixed(&results);
    const e: xdr.Encoder = .init(&w);
    try e.opaque_("c");
    try e.enumeration(Stat.denied);
    const call: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = @backingInt(Proc.lock), .cred = .none, .verf = .none, .args = &.{} };
    const failure = (Nlm.program(undefined)).failure.?;
    try testing.expectEqualStrings("denied", failure(call, w.buffered()).?);
    std.mem.writeInt(u32, results[8..12], @backingInt(Stat.blocked), .big);
    try testing.expectEqual(null, failure(call, w.buffered()));
    std.mem.writeInt(u32, results[8..12], @backingInt(Stat.granted), .big);
    try testing.expectEqual(null, failure(call, w.buffered()));
}

test "lock, test, block, unlock, and grace" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const h = &f.handle;
    // An address whose portmapper nobody answers, so GRANTED_MSG goes nowhere.
    const ctx: server.Context = .{ .io = io, .from = try .parse("127.0.0.1", 9), .protocol = .tcp };
    var a: [512]u8 = undefined;

    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, h)));
    try testing.expect(f.status.hosts.contains(.{ .name = "art", .address = "127.0.0.1" }));

    // Another address giving art's name and process can't unlock art's
    // lock, nor free art's locks with FREE_ALL.
    const skynet: server.Context = .{ .io = io, .from = try .parse("127.0.0.66", 9), .protocol = .tcp };
    try testing.expectEqual(Stat.granted, try f.run(skynet, .unlock, (Request{ .who = "art", .svid = 1 }).unlockArgs(&a, h)));
    try testing.expectEqual(1, f.locks.count);
    try testing.expectEqual(1, f.status.hosts.count());
    var free_all: [max_string + 16]u8 = undefined;
    var fw: Io.Writer = .fixed(&free_all);
    try xdr.Encoder.init(&fw).string("art");
    try xdr.Encoder.init(&fw).i32_(3);
    var out: [512]u8 = undefined;
    _ = try f.dispatch(skynet, .free_all, fw.buffered(), &out);
    try testing.expectEqual(1, f.locks.count);

    // FREE_ALL names are limited as other calls' are.
    fw = .fixed(&free_all);
    try xdr.Encoder.init(&fw).string(&@as([max_string + 1]u8, @splat('a')));
    try xdr.Encoder.init(&fw).i32_(3);
    try testing.expectEqual(4, std.mem.readInt(u32, (try f.dispatch(ctx, .free_all, fw.buffered(), &out)).?[20..24], .big)); // GARBAGE_ARGS

    try testing.expectEqual(Stat.denied, try f.run(ctx, .lock, (Request{ .who = "hal", .svid = 2 }).lockArgs(&a, h)));
    try testing.expectEqual(Stat.blocked, try f.run(ctx, .lock, (Request{ .who = "hal", .svid = 2, .block = true }).lockArgs(&a, h)));
    try testing.expectEqual(Stat.blocked, try f.run(ctx, .lock, (Request{ .who = "hal", .svid = 2, .block = true }).lockArgs(&a, h)));
    try testing.expectEqual(1, f.nlm.waiters.items.len);

    // Unlocking grants the waiter its lock.
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, (Request{ .who = "art", .svid = 1 }).unlockArgs(&a, h)));
    try testing.expectEqual(0, f.nlm.waiters.items.len);
    try testing.expect(!f.status.hosts.contains(.{ .name = "art", .address = "127.0.0.1" }));
    try testing.expect(f.status.hosts.contains(.{ .name = "hal", .address = "127.0.0.1" }));
    try testing.expectEqual(Stat.denied, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1, .exclusive = false }).lockArgs(&a, h)));

    // A stale handle, and the grace period after a restart.
    // Flipping the inode's top bit, not its low byte: that could make
    // the export root's, one less than hal's, which is always found.
    var stale = f.handle;
    stale[24] ^= 0x80;
    try testing.expectEqual(Stat.stale_fh, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &stale)));
    try testing.expectEqual(1, try f.nlm.releaseHost(io, "hal"));
    f.nlm.startGrace(io);
    try testing.expectEqual(Stat.denied_grace_period, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, h)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1, .reclaim = true }).lockArgs(&a, h)));
}

test "locks need the access Linux's server opens the file with" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const h = &f.handle;
    const ctx: server.Context = .{ .io = io, .from = try .parse("127.0.0.1", 9), .protocol = .tcp };
    var a: [512]u8 = undefined;
    // `hal` is 0644: others may read it, not write it.
    try f.tmp.dir.setFilePermissions(io, "hal", .fromMode(0o644), .{});
    const shared: Request = .{ .who = "art", .svid = 1, .exclusive = false };
    const exclusive: Request = .{ .who = "art", .svid = 2 };

    // Squashed, the caller is nobody: shared and TEST, but not exclusive.
    f.rules[0].options.squash = .all;
    try testing.expectEqual(Stat.failed, try f.run(ctx, .lock, exclusive.lockArgs(&a, h)));
    try testing.expectEqual(Stat.failed, try f.run(ctx, .nm_lock, exclusive.lockArgs(&a, h)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .@"test", exclusive.testArgs(&a, h)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, shared.lockArgs(&a, h)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, shared.unlockArgs(&a, h)));

    // The owner may lock even what its mode denies it.
    f.rules[0].options.squash = .none;
    try f.tmp.dir.setFilePermissions(io, "hal", .fromMode(0o000), .{});
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, exclusive.lockArgs(&a, h)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, exclusive.unlockArgs(&a, h)));

    // Read-only exports take shared locks only.
    f.rules[0].options.read_only = true;
    try testing.expectEqual(Stat.failed, try f.run(ctx, .lock, exclusive.lockArgs(&a, h)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, shared.lockArgs(&a, h)));
}

test "a blocked NM_LOCK's lock, once granted, isn't monitored" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ctx: server.Context = .{ .io = io, .from = try .parse("127.0.0.1", 9), .protocol = .tcp };
    var a: [512]u8 = undefined;
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.blocked, try f.run(ctx, .nm_lock, (Request{ .who = "perihelion", .svid = 2, .block = true }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, (Request{ .who = "art", .svid = 1 }).unlockArgs(&a, &f.handle)));
    try testing.expect(try f.locks.hostHolds(io, "perihelion"));
    try testing.expectEqual(0, f.status.hosts.count());
}

test "a host's restart notice and FREE_ALL forget where its lock manager was" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.status.rebooted = f.nlm.rebooted();
    const client: Client = try .init(&f.nlm);
    defer client.deinit();
    const ctx: server.Context = .{ .io = io, .from = .{ .ip4 = .loopback(800) }, .protocol = .udp };
    var a: [512]u8 = undefined;
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &f.handle)));
    try notifyFrom(&f, ctx, "art");
    try testing.expectEqual(0, f.nlm.caller.len);

    f.nlm.caller.remember(io, ctx.from, prog, vers, 4045);
    var free_all: [64]u8 = undefined;
    var fw: Io.Writer = .fixed(&free_all);
    try xdr.Encoder.init(&fw).string("art");
    try xdr.Encoder.init(&fw).i32_(3);
    var out: [512]u8 = undefined;
    _ = try f.dispatch(ctx, .free_all, fw.buffered(), &out);
    try testing.expectEqual(0, f.nlm.caller.len);
}

test "FREE_ALL frees NM_LOCK's unmonitored locks" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ctx: server.Context = .{ .io = io, .from = try .parse("127.0.0.1", 9), .protocol = .tcp };
    var a: [512]u8 = undefined;
    try testing.expectEqual(Stat.granted, try f.run(ctx, .nm_lock, (Request{ .who = "perihelion", .svid = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(0, f.status.hosts.count());
    var free_all: [64]u8 = undefined;
    var fw: Io.Writer = .fixed(&free_all);
    try xdr.Encoder.init(&fw).string("perihelion");
    try xdr.Encoder.init(&fw).i32_(3);
    var out: [512]u8 = undefined;
    _ = try f.dispatch(ctx, .free_all, fw.buffered(), &out);
    try testing.expectEqual(0, f.locks.count);
}

test "the grace period lasts past the first round of notices, but only so long" {
    const io = testing.io;
    var n: Nlm = .init(testing.allocator, undefined, undefined, undefined);
    // Notices sent before any restart start nothing.
    n.noticesSent(io);
    try testing.expect(!n.inGrace(io));
    n.startGrace(io);
    const most = n.grace_end.load(.monotonic);
    try testing.expect(most - Nlm.awakeIn(io, grace_seconds) > (notice_seconds - 1) * std.time.ns_per_s);
    n.noticesSent(io);
    try testing.expect(n.inGrace(io));
    const end = n.grace_end.load(.monotonic);
    try testing.expect(end < most);
    // Later rounds don't extend it.
    n.noticesSent(io);
    try testing.expectEqual(end, n.grace_end.load(.monotonic));
}

/// A client's lock manager on loopback, whose port NLM remembers.
const Client = struct {
    socket: net.Socket,

    fn init(n: *Nlm) !Client {
        const io = testing.io;
        const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
        const socket = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
        n.caller.remember(io, loopback, prog, vers, socket.address.getPort());
        return .{ .socket = socket };
    }

    fn deinit(c: Client) void {
        c.socket.close(testing.io);
    }

    /// The next callback: its procedure and arguments, in `buf`.
    fn next(c: Client, buf: []u8) !struct { Proc, []const u8 } {
        return c.nextWithin(buf, .fromSeconds(2));
    }

    fn nextWithin(c: Client, buf: []u8, timeout: Io.Duration) !struct { Proc, []const u8 } {
        const in = try c.socket.receiveTimeout(testing.io, buf, .{ .duration = .{ .raw = timeout, .clock = .awake } });
        const call = switch (rpc.decodeCall(in.data)) {
            .call => |c_| c_,
            else => return error.NotACall,
        };
        return .{ @fromBackingInt(call.proc), call.args };
    }
};

test "_MSG results go back in the background" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const client: Client = try .init(&f.nlm);
    defer client.deinit();
    const ctx: server.Context = .{ .io = io, .from = .{ .ip4 = .loopback(800) }, .protocol = .udp };
    var a: [512]u8 = undefined;
    var out: [512]u8 = undefined;

    // An address that answers nothing: its portmapper's silence doesn't
    // hold up the reply.
    const silent: server.Context = .{ .io = io, .from = try .parse("192.0.2.1", 800), .protocol = .udp };
    const started: Io.Clock.Timestamp = .now(io, .awake);
    try testing.expectEqual(null, try f.dispatch(silent, .test_msg, (Request{ .who = "art", .svid = 1 }).testArgs(&a, &f.handle), &out));
    try testing.expect(started.untilNow(io).raw.toMilliseconds() < 1000);

    try testing.expectEqual(null, try f.dispatch(ctx, .lock_msg, (Request{ .who = "art", .svid = 1, .cookie = "art1" }).lockArgs(&a, &f.handle), &out));
    var buf: [512]u8 = undefined;
    const proc, const args = try client.next(&buf);
    try testing.expectEqual(Proc.lock_res, proc);
    var d: xdr.Decoder = .init(args);
    try testing.expectEqualStrings("art1", try d.opaque_(max_netobj));
    try testing.expectEqual(Stat.granted, try d.enumeration(Stat));
}

test "one client's callbacks can't hold every slot" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const client: Client = try .init(&f.nlm);
    defer client.deinit();
    var a: [512]u8 = undefined;
    var out: [512]u8 = undefined;
    // skynet's portmapper is silent; its TEST_MSGs ask for many results.
    const skynet: server.Context = .{ .io = io, .from = try .parse("192.0.2.66", 800), .protocol = .udp };
    for (0..max_callbacks) |_| {
        _ = try f.dispatch(skynet, .test_msg, (Request{ .who = "skynet", .svid = 1 }).testArgs(&a, &f.handle), &out);
    }
    try testing.expect(f.nlm.flights.len <= callback_limits.per_address);
    // art still hears its result.
    const ctx: server.Context = .{ .io = io, .from = .{ .ip4 = .loopback(800) }, .protocol = .udp };
    _ = try f.dispatch(ctx, .lock_msg, (Request{ .who = "art", .svid = 1, .cookie = "art1" }).lockArgs(&a, &f.handle), &out);
    var buf: [512]u8 = undefined;
    const proc, _ = try client.next(&buf);
    try testing.expectEqual(Proc.lock_res, proc);
}

test "results to a silent host are dropped at once, grants still sent" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const client: Client = try .init(&f.nlm);
    defer client.deinit();
    const ctx: server.Context = .{ .io = io, .from = .{ .ip4 = .loopback(800) }, .protocol = .udp };
    f.nlm.flights.silence(io, ctx.from);
    var a: [512]u8 = undefined;
    var out: [512]u8 = undefined;
    var buf: [512]u8 = undefined;
    _ = try f.dispatch(ctx, .lock_msg, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &f.handle), &out);
    try testing.expectEqual(0, f.nlm.flights.len);
    try testing.expectError(error.Timeout, client.nextWithin(&buf, .fromMilliseconds(300)));
    _ = try f.dispatch(ctx, .lock_msg, (Request{ .who = "hal", .svid = 2, .block = true }).lockArgs(&a, &f.handle), &out);
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, (Request{ .who = "art", .svid = 1 }).unlockArgs(&a, &f.handle)));
    _ = try grantCookie(client, &buf);
}

test "a holder's downgrade grants what waits" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ctx: server.Context = .{ .io = io, .from = try .parse("127.0.0.1", 9), .protocol = .tcp };
    var a: [512]u8 = undefined;
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.blocked, try f.run(ctx, .lock, (Request{ .who = "hal", .svid = 2, .block = true, .exclusive = false }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1, .exclusive = false }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(0, f.nlm.waiters.items.len);
    try testing.expectEqual(2, f.locks.count);
}

test "a failure granting leaves waiters waiting" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ctx: server.Context = .{ .io = io, .from = try .parse("127.0.0.1", 9), .protocol = .tcp };
    var a: [512]u8 = undefined;
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.blocked, try f.run(ctx, .lock, (Request{ .who = "hal", .svid = 2, .block = true }).lockArgs(&a, &f.handle)));

    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    f.nlm.gpa = failing.allocator();
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, (Request{ .who = "art", .svid = 1 }).unlockArgs(&a, &f.handle)));
    try testing.expectEqual(1, f.nlm.waiters.items.len);
    try testing.expectEqual(0, f.locks.count);

    f.nlm.gpa = testing.allocator;
    try f.nlm.wake(io);
    try testing.expectEqual(0, f.nlm.waiters.items.len);
    try testing.expectEqual(1, f.locks.count);
}

/// The next GRANTED_MSG's cookie.
fn grantCookie(client: Client, buf: []u8) ![grant_cookie_len]u8 {
    const proc, const args = try client.next(buf);
    try testing.expectEqual(Proc.granted_msg, proc);
    var d: xdr.Decoder = .init(args);
    return (try d.opaque_(max_netobj))[0..grant_cookie_len].*;
}

test "GRANTED_MSG goes again until confirmed, and its lock goes if never" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.nlm.grant_interval = .{ .raw = .fromMilliseconds(10), .clock = .awake };
    const client: Client = try .init(&f.nlm);
    defer client.deinit();
    const ctx: server.Context = .{ .io = io, .from = .{ .ip4 = .loopback(800) }, .protocol = .udp };
    var a: [512]u8 = undefined;
    var buf: [512]u8 = undefined;
    const hal: Request = .{ .who = "hal", .svid = 2, .block = true, .cookie = "hal1" };

    // Unconfirmed, it's sent `grant_sends` times, then released.
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.blocked, try f.run(ctx, .lock, hal.lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, (Request{ .who = "art", .svid = 1 }).unlockArgs(&a, &f.handle)));
    var first: [grant_cookie_len]u8 = undefined;
    for (0..grant_sends) |i| {
        const proc, const args = try client.next(&buf);
        try testing.expectEqual(Proc.granted_msg, proc);
        var d: xdr.Decoder = .init(args);
        // Our own cookie, the same each time, not the request's.
        const cookie = try d.opaque_(max_netobj);
        try testing.expectEqual(grant_cookie_len, cookie.len);
        if (i == 0) @memcpy(&first, cookie) else try testing.expectEqualSlices(u8, &first, cookie);
        _ = try d.boolean();
        try testing.expectEqualStrings("hal", try d.string(max_string));
    }
    for (0..200) |_| {
        if (!try f.locks.hostHolds(io, "hal")) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestUnexpectedResult;
    try testing.expect(!f.status.hosts.contains(.{ .name = "hal", .address = "127.0.0.1" }));

    // Confirmed, it's sent no more, and kept.
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.blocked, try f.run(ctx, .lock, hal.lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, (Request{ .who = "art", .svid = 1 }).unlockArgs(&a, &f.handle)));
    var cookie = try grantCookie(client, &buf);
    var res: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&res);
    var out: [512]u8 = undefined;
    // With the request's cookie, a client sharing the address can't confirm
    // or refuse it.
    try xdr.Encoder.init(&w).opaque_("hal1");
    try xdr.Encoder.init(&w).enumeration(Stat.denied);
    try testing.expectEqual(null, try f.dispatch(ctx, .granted_res, w.buffered(), &out));
    try testing.expectEqual(1, f.nlm.grants.items.len);
    w = .fixed(&res);
    try xdr.Encoder.init(&w).opaque_(&cookie);
    try xdr.Encoder.init(&w).enumeration(Stat.granted);
    // From elsewhere, it doesn't count.
    const skynet: server.Context = .{ .io = io, .from = try .parse("127.0.0.66", 800), .protocol = .udp };
    try testing.expectEqual(null, try f.dispatch(skynet, .granted_res, w.buffered(), &out));
    try testing.expectEqual(1, f.nlm.grants.items.len);
    try testing.expectEqual(null, try f.dispatch(ctx, .granted_res, w.buffered(), &out));
    try testing.expectEqual(0, f.nlm.grants.items.len);
    // At most one resend could have been on its way.
    _ = client.nextWithin(&buf, .fromMilliseconds(100)) catch {};
    try testing.expectError(error.Timeout, client.nextWithin(&buf, .fromMilliseconds(500)));
    try testing.expect(try f.locks.hostHolds(io, "hal"));

    // A refused grant is released, sent once; resends wait long enough.
    f.nlm.grant_interval = .{ .raw = .fromSeconds(10), .clock = .awake };
    try testing.expectEqual(Stat.blocked, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1, .block = true, .cookie = "art1" }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, hal.unlockArgs(&a, &f.handle)));
    cookie = try grantCookie(client, &buf);
    w = .fixed(&res);
    try xdr.Encoder.init(&w).opaque_(&cookie);
    try xdr.Encoder.init(&w).enumeration(Stat.denied);
    try testing.expectEqual(null, try f.dispatch(ctx, .granted_res, w.buffered(), &out));
    try testing.expect(!try f.locks.hostHolds(io, "art"));
}

test "an allocator swallowing a cancelation doesn't keep grants resent" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Resends long enough that five outlast the test's patience.
    f.nlm.grant_interval = .{ .raw = .fromMilliseconds(200), .clock = .awake };
    var swallowing: uncancelable.Swallowing = .{ .io = io, .child = testing.allocator };
    f.nlm.gpa = swallowing.allocator();
    const client: Client = try .init(&f.nlm);
    defer client.deinit();
    const ctx: server.Context = .{ .io = io, .from = .{ .ip4 = .loopback(800) }, .protocol = .udp };
    var a: [512]u8 = undefined;
    var buf: [512]u8 = undefined;
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.blocked, try f.run(ctx, .lock, (Request{ .who = "hal", .svid = 2, .block = true }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, (Request{ .who = "art", .svid = 1 }).unlockArgs(&a, &f.handle)));
    _ = try client.next(&buf);
    // Once the first send's task has freed its copy.
    try io.sleep(.fromMilliseconds(50), .awake);
    const Callbacks = struct {
        nlm: *Nlm,
        pub fn cancel(c: *@This(), io_: Io) void {
            c.nlm.callbacks.cancel(io_);
        }
    };
    var callbacks: Callbacks = .{ .nlm = &f.nlm };
    var canceler = try swallowing.cancelWhenEntered(&callbacks);
    // The resend's copy of its arguments swallows.
    try swallowing.expectEnded(&canceler);
}

test "a resent grant refused is kept, as the client may hold it from an earlier send" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.nlm.grant_interval = .{ .raw = .fromMilliseconds(10), .clock = .awake };
    const client: Client = try .init(&f.nlm);
    defer client.deinit();
    const ctx: server.Context = .{ .io = io, .from = .{ .ip4 = .loopback(800) }, .protocol = .udp };
    var a: [512]u8 = undefined;
    var buf: [512]u8 = undefined;
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.blocked, try f.run(ctx, .lock, (Request{ .who = "hal", .svid = 2, .block = true }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, (Request{ .who = "art", .svid = 1 }).unlockArgs(&a, &f.handle)));
    // hal took the first send, its confirmation lost; it refuses the second.
    const cookie = try grantCookie(client, &buf);
    try testing.expectEqualSlices(u8, &cookie, &try grantCookie(client, &buf));
    var res: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&res);
    try xdr.Encoder.init(&w).opaque_(&cookie);
    try xdr.Encoder.init(&w).enumeration(Stat.denied);
    var out: [512]u8 = undefined;
    try testing.expectEqual(null, try f.dispatch(ctx, .granted_res, w.buffered(), &out));
    try testing.expectEqual(0, f.nlm.grants.items.len);
    try testing.expect(try f.locks.hostHolds(io, "hal"));
    try testing.expect(f.status.hosts.contains(.{ .name = "hal", .address = "127.0.0.1" }));
}

test "a client cancelling a grant it never heard of releases it" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ctx: server.Context = .{ .io = io, .from = try .parse("127.0.0.1", 9), .protocol = .tcp };
    var a: [512]u8 = undefined;
    const hal: Request = .{ .who = "hal", .svid = 2, .block = true };
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.blocked, try f.run(ctx, .lock, hal.lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, (Request{ .who = "art", .svid = 1 }).unlockArgs(&a, &f.handle)));
    try testing.expect(try f.locks.hostHolds(io, "hal"));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .cancel, hal.cancelArgs(&a, &f.handle)));
    try testing.expect(!try f.locks.hostHolds(io, "hal"));
    try testing.expectEqual(0, f.nlm.grants.items.len);

    // Asking again for a lock it was granted confirms it.
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.blocked, try f.run(ctx, .lock, hal.lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, (Request{ .who = "art", .svid = 1 }).unlockArgs(&a, &f.handle)));
    try testing.expectEqual(1, f.nlm.grants.items.len);
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, hal.lockArgs(&a, &f.handle)));
    try testing.expectEqual(0, f.nlm.grants.items.len);
}

/// Sends SM_NOTIFY from `from`, giving `name`, to `f`'s NSM.
fn notifyFrom(f: *Fixture, from: server.Context, name: []const u8) !void {
    var args: [max_string + 16]u8 = undefined;
    var w: Io.Writer = .fixed(&args);
    try xdr.Encoder.init(&w).string(name);
    try xdr.Encoder.init(&w).u32_(5);
    var b: [max_string + 512]u8 = undefined;
    var bw: Io.Writer = .fixed(&b);
    const m: rpc.Call = .{ .xid = 1, .prog = nsm_.prog, .vers = nsm_.vers, .proc = @backingInt(nsm_.Proc.notify), .cred = .none, .verf = .none, .args = w.buffered() };
    try m.encode(.init(&bw));
    const progs = [_]server.Program{f.status.program()};
    var out: [512]u8 = undefined;
    _ = server.dispatch(&progs, from, bw.buffered(), &out);
}

test "a host giving another's name doesn't keep it from being monitored" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.status.rebooted = f.nlm.rebooted();
    const skynet: server.Context = .{ .io = io, .from = try .parse("127.0.0.66", 9), .protocol = .tcp };
    const art: server.Context = .{ .io = io, .from = try .parse("127.0.0.11", 9), .protocol = .tcp };
    var a: [512]u8 = undefined;
    // skynet locks first, as art.
    try testing.expectEqual(Stat.granted, try f.run(skynet, .lock, (Request{ .who = "art", .svid = 99, .offset = 1000, .len = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(art, .lock, (Request{ .who = "art", .svid = 1, .len = 10 }).lockArgs(&a, &f.handle)));
    try testing.expect(f.status.hosts.contains(.{ .name = "art", .address = "127.0.0.11" }));
    try testing.expect(f.status.hosts.contains(.{ .name = "art", .address = "127.0.0.66" }));

    // art's restart frees art's locks, not skynet's, so art locks again.
    try notifyFrom(&f, art, "art");
    try testing.expect(!try f.locks.hostHoldsAt(io, "art", "127.0.0.11"));
    try testing.expect(try f.locks.hostHoldsAt(io, "art", "127.0.0.66"));
    try testing.expect(!f.status.hosts.contains(.{ .name = "art", .address = "127.0.0.11" }));
    try testing.expectEqual(Stat.granted, try f.run(art, .lock, (Request{ .who = "art", .svid = 2, .len = 10 }).lockArgs(&a, &f.handle)));

    // Releasing a name everywhere unmonitors it everywhere.
    try testing.expectEqual(2, try f.nlm.releaseHost(io, "art"));
    try testing.expectEqual(0, f.status.hosts.count());
}

test "a restart notice from a shared address keeps its neighbors' locks" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.status.rebooted = f.nlm.rebooted();
    const nat: server.Context = .{ .io = io, .from = try .parse("127.0.0.1", 9), .protocol = .tcp };
    var a: [512]u8 = undefined;
    try testing.expectEqual(Stat.granted, try f.run(nat, .lock, (Request{ .who = "art", .svid = 1, .len = 10 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(nat, .lock, (Request{ .who = "skynet", .svid = 7, .offset = 100, .len = 1 }).lockArgs(&a, &f.handle)));
    try notifyFrom(&f, nat, "skynet.example.com");
    try testing.expectEqual(1, f.locks.count);
    try testing.expect(try f.locks.hostHolds(io, "art"));
    try testing.expect(f.status.hosts.contains(.{ .name = "art", .address = "127.0.0.1" }));
}

test "a restart notice from an address with one monitored name releases it, whatever name it gives" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.status.rebooted = f.nlm.rebooted();
    const ctx: server.Context = .{ .io = io, .from = try .parse("127.0.0.1", 9), .protocol = .tcp };
    var a: [512]u8 = undefined;
    // art's lock manager and statd name it differently.
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &f.handle)));
    try notifyFrom(&f, ctx, "hal9000.example.com");
    try testing.expect(!try f.locks.hostHolds(io, "art"));
    try testing.expectEqual(0, f.status.hosts.count());
}

/// A store whose `sync` can fail, or wait, for hosts named `name`.
const TestStore = struct {
    name: []const u8 = "",
    fail: bool = false,
    /// Set when `sync` for `name` starts; it then waits for `gate`.
    entered: Io.Event = .unset,
    gate: ?*Io.Event = null,

    fn store(t: *TestStore) nsm_.Store {
        return .{ .ptr = t, .monitor = ignore, .unmonitor = ignore, .forget = forget, .sync = sync };
    }
    fn ignore(_: *anyopaque, _: nsm_.Host) void {}
    fn forget(_: *anyopaque, _: []const u8) void {}
    fn sync(ptr: *anyopaque, host: nsm_.Host) error{Failed}!void {
        const t: *TestStore = @ptrCast(@alignCast(ptr));
        if (!std.mem.eql(u8, host.name, t.name)) return;
        t.entered.set(testing.io);
        if (t.gate) |g| g.waitUncancelable(testing.io);
        if (t.fail) return error.Failed;
    }
};

test "a host that can't be stored is refused its lock, and a waiter its grant" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var ts: TestStore = .{ .name = "hal", .fail = true };
    f.status.store = ts.store();
    const ctx: server.Context = .{ .io = io, .from = try .parse("127.0.0.1", 9), .protocol = .tcp };
    var a: [512]u8 = undefined;
    try testing.expectEqual(Stat.denied_nolocks, try f.run(ctx, .lock, (Request{ .who = "hal", .svid = 2 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(0, f.locks.count);
    try testing.expect(!f.status.hosts.contains(.{ .name = "hal", .address = "127.0.0.1" }));

    ts.fail = false;
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.blocked, try f.run(ctx, .lock, (Request{ .who = "hal", .svid = 2, .block = true }).lockArgs(&a, &f.handle)));
    ts.fail = true;
    try testing.expectEqual(Stat.granted, try f.run(ctx, .unlock, (Request{ .who = "art", .svid = 1 }).unlockArgs(&a, &f.handle)));
    try testing.expectEqual(0, f.locks.count);
    try testing.expectEqual(0, f.nlm.grants.items.len);
    try testing.expectEqual(0, f.status.hosts.count());
}

test "storing one host holds up no other's lock" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var gate: Io.Event = .unset;
    var ts: TestStore = .{ .name = "perihelion", .gate = &gate };
    f.status.store = ts.store();
    const slow: server.Context = .{ .io = io, .from = try .parse("127.0.0.2", 9), .protocol = .tcp };
    const ctx: server.Context = .{ .io = io, .from = try .parse("127.0.0.1", 9), .protocol = .tcp };
    var a: [512]u8 = undefined;
    var b: [512]u8 = undefined;
    var storing = try io.concurrent(Fixture.run, .{ &f, slow, .lock, (Request{ .who = "perihelion", .svid = 1, .len = 1 }).lockArgs(&a, &f.handle) });
    defer _ = storing.cancel(io) catch {};
    try ts.entered.wait(io);
    try testing.expectEqual(Stat.granted, try f.run(ctx, .lock, (Request{ .who = "art", .svid = 1, .offset = 10, .len = 1 }).lockArgs(&b, &f.handle)));
    gate.set(io);
    try testing.expectEqual(Stat.granted, try storing.await(io));
    try testing.expectEqual(2, f.locks.count);
}

test "limits refuse with denied_nolocks" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.locks.limits = .{ .per_address = 2, .total = 3, .reserve = 0, .reserve_each = 0 };
    f.nlm.limits = .{ .per_address = 1, .total = 2, .reserve = 0, .reserve_each = 0 };
    f.status.limits = .{ .per_address = 2, .total = 16, .reserve = 0, .reserve_each = 0 };
    const skynet: server.Context = .{ .io = io, .from = try .parse("127.0.0.66", 9), .protocol = .tcp };
    const hal: server.Context = .{ .io = io, .from = try .parse("127.0.0.12", 9), .protocol = .tcp };
    const art: server.Context = .{ .io = io, .from = try .parse("127.0.0.11", 9), .protocol = .tcp };
    var a: [512]u8 = undefined;

    // Locks, per address and in all.
    try testing.expectEqual(Stat.granted, try f.run(skynet, .lock, (Request{ .who = "skynet", .svid = 1, .len = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(skynet, .lock, (Request{ .who = "skynet", .svid = 1, .offset = 2, .len = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.denied_nolocks, try f.run(skynet, .lock, (Request{ .who = "skynet", .svid = 1, .offset = 4, .len = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(hal, .lock, (Request{ .who = "hal", .svid = 1, .offset = 10, .len = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.denied_nolocks, try f.run(art, .lock, (Request{ .who = "art", .svid = 1, .offset = 20, .len = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(3, f.locks.count);

    // Waiters, per address and in all.
    try testing.expectEqual(Stat.blocked, try f.run(art, .lock, (Request{ .who = "art", .svid = 1, .block = true, .len = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.denied_nolocks, try f.run(art, .lock, (Request{ .who = "art", .svid = 1, .block = true, .offset = 2, .len = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.blocked, try f.run(hal, .lock, (Request{ .who = "hal", .svid = 1, .block = true, .len = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.denied_nolocks, try f.run(skynet, .lock, (Request{ .who = "skynet", .svid = 2, .block = true, .offset = 10, .len = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(2, f.nlm.waiters.items.len);

    // Monitored names, per address.
    f.locks.limits = locks_.default_limits;
    try testing.expectEqual(2, try f.nlm.releaseHost(io, "skynet"));
    try testing.expectEqual(Stat.granted, try f.run(skynet, .lock, (Request{ .who = "skynet1", .svid = 1, .offset = 30, .len = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.granted, try f.run(skynet, .lock, (Request{ .who = "skynet2", .svid = 1, .offset = 40, .len = 1 }).lockArgs(&a, &f.handle)));
    try testing.expectEqual(Stat.denied_nolocks, try f.run(skynet, .lock, (Request{ .who = "skynet3", .svid = 1, .offset = 50, .len = 1 }).lockArgs(&a, &f.handle)));
    try testing.expect(!try f.locks.hostHolds(io, "skynet3"));
}
