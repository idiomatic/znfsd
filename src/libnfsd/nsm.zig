//! NSM, the status monitor (statd), version 1: records which client hosts
//! hold locks, tells them when the server restarts, and hears when they do.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const rpc = @import("rpc.zig");
const xdr = @import("xdr.zig");
const server = @import("server.zig");
const callback = @import("callback.zig");
const quota = @import("quota.zig");
const sys = @import("sys.zig");
const uncancelable = @import("uncancelable.zig");

pub const prog: u32 = 100024;
pub const vers: u32 = 1;
pub const max_name = 1024;

pub const Proc = enum(u32) {
    null = 0,
    stat = 1,
    mon = 2,
    unmon = 3,
    unmon_all = 4,
    simu_crash = 5,
    notify = 6,
    _,
};

const stat_succ: u32 = 0;
const stat_fail: u32 = 1;

/// A host holding locks, as recorded across restarts: the name it gives
/// and the address it calls from. Each pair is monitored on its own, so a
/// caller giving another host's name monitors only itself.
pub const Host = struct {
    name: []const u8,
    address: []const u8,

    fn eql(a: Host, b: Host) bool {
        return std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.address, b.address);
    }

    const Context = struct {
        pub fn hash(_: Context, h: Host) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            hasher.update(h.address);
            // Addresses hold no NUL, so pairs can't run together.
            hasher.update("\x00");
            hasher.update(h.name);
            return hasher.final();
        }
        pub fn eql(_: Context, a: Host, b: Host) bool {
            return a.eql(b);
        }
    };
};

/// Where an embedder keeps the monitored hosts. `monitor` and `unmonitor`
/// are called under NSM's lock, so should be quick, leaving storage to
/// `sync`.
pub const Store = struct {
    ptr: *anyopaque,
    /// Records `host` as monitored.
    monitor: *const fn (ptr: *anyopaque, host: Host) void,
    /// Drops `host`, which holds no locks.
    unmonitor: *const fn (ptr: *anyopaque, host: Host) void,
    /// Drops every host named `key`, or at address `key`.
    forget: *const fn (ptr: *anyopaque, key: []const u8) void,
    /// Makes `host`, as monitored, durable, before a lock is granted it;
    /// called with no lock held, so others needn't wait on storage. A
    /// failure refuses the lock. Without it, `monitor` should be durable.
    sync: ?*const fn (ptr: *anyopaque, host: Host) error{Failed}!void = null,
};

/// Called when a client host reports it restarted, so its locks go; it
/// unmonitors the host once it holds none, as only it knows when.
pub const Rebooted = struct {
    ptr: *anyopaque,
    /// `address`: where it called from, as `addressText` writes it.
    call: *const fn (ptr: *anyopaque, io: Io, name: []const u8, address: []const u8) void,
};

/// How many hosts may be monitored, as each is kept in the store too:
/// names per address and in all, the last 2048 for addresses with none.
pub const default_limits: quota.Limits = .{
    .per_address = 16,
    .total = 16384,
    .reserve = 2048,
    .reserve_each = 1,
};

/// The NSM program (version 1): the monitored hosts, kept through
/// `store`, and client restarts, passed to `rebooted`.
pub const Nsm = struct {
    gpa: std.mem.Allocator,
    limits: quota.Limits = default_limits,
    /// This server's state number: odd while up, advanced at each start.
    state: u32,
    store: ?Store = null,
    rebooted: ?Rebooted = null,
    mutex: Io.Mutex = .init,
    /// Monitored hosts, owning their strings.
    hosts: std.HashMapUnmanaged(Host, void, Host.Context, std.hash_map.default_max_load_percentage) = .empty,
    /// How many are monitored from each peer and site (`quota.Tally`).
    by_peer: quota.Tally = .{},

    pub fn init(gpa: std.mem.Allocator, state: u32) Nsm {
        return .{ .gpa = gpa, .state = state };
    }

    pub fn deinit(n: *Nsm) void {
        var it = n.hosts.keyIterator();
        while (it.next()) |h| n.free(h.*);
        n.hosts.deinit(n.gpa);
        n.by_peer.deinit(n.gpa);
    }

    fn free(n: *Nsm, h: Host) void {
        n.gpa.free(h.name);
        n.gpa.free(h.address);
    }

    /// Removes the monitored host `key` points at, which it owns.
    fn removeLocked(n: *Nsm, key: *Host) void {
        const owned = key.*;
        n.hosts.removeByPtr(key);
        n.by_peer.remove(owned.address, 1);
        n.free(owned);
    }

    pub fn program(n: *Nsm) server.Program {
        return .{ .prog = prog, .low = vers, .high = vers, .ptr = n, .handle = handle, .reply_bound = replyBound };
    }

    /// The most bytes of results a call has: STAT's and MON's two words.
    fn replyBound(_: *anyopaque, _: rpc.Call) usize {
        return 8;
    }

    /// Records that `name`, at `address`, holds locks. Fails with
    /// `TooManyHosts` past the limits.
    pub fn monitor(n: *Nsm, io: Io, name: []const u8, address: net.IpAddress) (error{TooManyHosts} || std.mem.Allocator.Error || Io.Cancelable)!void {
        var buf: [64]u8 = undefined;
        const host: Host = .{ .name = name, .address = addressText(address, &buf) };
        try n.mutex.lock(io);
        defer n.mutex.unlock(io);
        if (n.hosts.contains(host)) return;
        if (!n.fitsLocked(host)) return error.TooManyHosts;
        try n.hosts.ensureUnusedCapacity(n.gpa, 1);
        try n.by_peer.ensureUnusedCapacity(n.gpa);
        const owned_name = try n.gpa.dupe(u8, name);
        errdefer n.gpa.free(owned_name);
        n.hosts.putAssumeCapacityNoClobber(.{ .name = owned_name, .address = try n.gpa.dupe(u8, host.address) }, {});
        n.by_peer.add(host.address, 1);
        if (n.store) |s| s.monitor(s.ptr, host);
    }

    /// Makes `name` at `address`, if monitored, durable in the store, with
    /// no lock held, before a lock it takes is granted. Fails with
    /// `StoreFailed` if the store can't.
    pub fn sync(n: *Nsm, name: []const u8, address: net.IpAddress) error{StoreFailed}!void {
        const s = n.store orelse return;
        const f = s.sync orelse return;
        var buf: [64]u8 = undefined;
        f(s.ptr, .{ .name = name, .address = addressText(address, &buf) }) catch return error.StoreFailed;
    }

    /// Whether monitoring `name` at `address` stays within the limits.
    pub fn fits(n: *Nsm, io: Io, name: []const u8, address: net.IpAddress) bool {
        var buf: [64]u8 = undefined;
        const host: Host = .{ .name = name, .address = addressText(address, &buf) };
        n.mutex.lock(io) catch return false;
        defer n.mutex.unlock(io);
        return n.fitsLocked(host);
    }

    fn fitsLocked(n: *const Nsm, host: Host) bool {
        if (n.hosts.contains(host)) return true;
        return n.limits.admitsHeld(n.hosts.count(), n.by_peer.held(host.address));
    }

    /// Whether `name` is monitored at `address`, the only place requests
    /// to release its locks are accepted from.
    pub fn monitoredAt(n: *Nsm, io: Io, name: []const u8, address: net.IpAddress) bool {
        var buf: [64]u8 = undefined;
        n.mutex.lock(io) catch return false;
        defer n.mutex.unlock(io);
        return n.hosts.contains(.{ .name = name, .address = addressText(address, &buf) });
    }

    /// The monitored hosts named `key`, or at the address `key`, in
    /// `arena`.
    pub fn hostsMatching(n: *Nsm, io: Io, arena: std.mem.Allocator, key: []const u8) (std.mem.Allocator.Error || Io.Cancelable)![]const Host {
        var out: std.ArrayList(Host) = .empty;
        try n.mutex.lock(io);
        defer n.mutex.unlock(io);
        var it = n.hosts.keyIterator();
        while (it.next()) |h| {
            if (!std.mem.eql(u8, h.name, key) and !std.mem.eql(u8, h.address, key)) continue;
            try out.append(arena, .{ .name = try arena.dupe(u8, h.name), .address = try arena.dupe(u8, h.address) });
        }
        return out.items;
    }

    /// Stops monitoring `host`, which holds no more locks.
    pub fn unmonitor(n: *Nsm, io: Io, host: Host) (std.mem.Allocator.Error || Io.Cancelable)!void {
        try n.mutex.lock(io);
        defer n.mutex.unlock(io);
        if (n.hosts.getKeyPtr(host)) |key| n.removeLocked(key);
        if (n.store) |s| s.unmonitor(s.ptr, host);
    }

    /// Drops `host`, recorded in the store before this start and since told
    /// of it, unless it's been monitored again meanwhile.
    pub fn dropRecorded(n: *Nsm, io: Io, host: Host) (std.mem.Allocator.Error || Io.Cancelable)!void {
        try n.mutex.lock(io);
        defer n.mutex.unlock(io);
        if (n.hosts.contains(host)) return;
        if (n.store) |s| s.unmonitor(s.ptr, host);
    }

    /// Stops monitoring hosts named `key`, or at address `key`, as when an
    /// administrator forgets a client.
    pub fn forget(n: *Nsm, io: Io, key: []const u8) (std.mem.Allocator.Error || Io.Cancelable)!void {
        try n.mutex.lock(io);
        defer n.mutex.unlock(io);
        var it = n.hosts.keyIterator();
        while (it.next()) |h| {
            if (std.mem.eql(u8, h.name, key) or std.mem.eql(u8, h.address, key)) n.removeLocked(h);
        }
        // Stored ones too, recorded before this start or not.
        if (n.store) |s| s.forget(s.ptr, key);
    }

    fn handle(ptr: *anyopaque, ctx: server.Context, call: rpc.Call, results: *Io.Writer) rpc.Reply {
        const n: *Nsm = @ptrCast(@alignCast(ptr));
        return n.handleCall(ctx, call, results) catch |err| switch (err) {
            error.Truncated, error.TooLong, error.Invalid => .garbage_args,
            error.WriteFailed, error.OutOfMemory, error.Canceled => .system_err,
        };
    }

    fn handleCall(n: *Nsm, ctx: server.Context, call: rpc.Call, results: *Io.Writer) !rpc.Reply {
        const e: xdr.Encoder = .init(results);
        var d: xdr.Decoder = .init(call.args);
        switch (@as(Proc, @fromBackingInt(@intCast(call.proc)))) {
            .null, .simu_crash => {},
            .stat => {
                _ = try d.string(max_name);
                try e.u32_(stat_succ);
                try e.u32_(n.state);
            },
            // Lock managers ask their own host's statd to monitor; ours is
            // built in, so others are refused.
            .mon => {
                try e.u32_(stat_fail);
                try e.u32_(n.state);
            },
            .unmon, .unmon_all => try e.u32_(n.state),
            .notify => {
                const mon_name = try d.string(max_name);
                _ = try d.u32_();
                // Only the host's own address can say it restarted, and only
                // for the names it gives: hosts sharing its address, as
                // behind a NAT, keep their locks. An address with one name is
                // taken at its word, whatever name it gives.
                var buf: [64]u8 = undefined;
                const from = addressText(ctx.from, &buf);
                var names: std.ArrayList([]u8) = .empty;
                defer {
                    for (names.items) |x| n.gpa.free(x);
                    names.deinit(n.gpa);
                }
                {
                    try n.mutex.lock(ctx.io);
                    defer n.mutex.unlock(ctx.io);
                    var at_address: usize = 0;
                    var only: ?Host = null;
                    var it = n.hosts.keyIterator();
                    while (it.next()) |h| {
                        if (!std.mem.eql(u8, h.address, from)) continue;
                        at_address += 1;
                        only = h.*;
                        if (sameHost(h.name, mon_name)) try names.append(n.gpa, try n.gpa.dupe(u8, h.name));
                    }
                    if (at_address == 1 and names.items.len == 0) try names.append(n.gpa, try n.gpa.dupe(u8, only.?.name));
                }
                // `rebooted` unmonitors what it releases, as it sees fit: a
                // host locking again since stays monitored.
                for (names.items) |name| {
                    if (n.rebooted) |r| {
                        r.call(r.ptr, ctx.io, name, from);
                    } else try n.unmonitor(ctx.io, .{ .name = name, .address = from });
                }
            },
            _ => return .proc_unavail,
        }
        return .success;
    }
};

/// Whether NLM's caller name `monitored` and SM_NOTIFY's `notice` name one
/// host: equal ignoring case, or, for host names, with equal first labels,
/// as lockd and statd may give a short name and a qualified one (`art` and
/// `art.example.com`). Looser matching costs no safety, as a notice can
/// give any name, only that of hosts sharing an address and a first label.
/// Address literals must be equal.
fn sameHost(monitored: []const u8, notice: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(monitored, notice)) return true;
    if (isAddress(monitored) or isAddress(notice)) return false;
    const a = monitored[0 .. std.mem.indexOfScalar(u8, monitored, '.') orelse monitored.len];
    const b = notice[0 .. std.mem.indexOfScalar(u8, notice, '.') orelse notice.len];
    return a.len > 0 and std.ascii.eqlIgnoreCase(a, b);
}

fn isAddress(name: []const u8) bool {
    _ = net.IpAddress.parse(name, 0) catch return false;
    return true;
}

/// Restart notices sent at once, so silent hosts delay the rest by about
/// one call's timeout per `max_notices` of them, not each.
pub const max_notices = 64;

/// Tells each host not yet `told` that this server restarted, with
/// SM_NOTIFY to its statd, so it reclaims its locks; up to `max_notices`
/// at once. Marks in `told`, which parallels `hosts`, each that answered,
/// and returns how many did, unless canceled.
pub fn notify(io: Io, caller: *callback.Caller, hosts: []const Host, state: u32, told: []bool) Io.Cancelable!usize {
    std.debug.assert(told.len == hosts.len);
    var name_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const me = std.posix.gethostname(&name_buf) catch "znfsd";
    var args_buf: [max_name + 16]u8 = undefined;
    var w: Io.Writer = .fixed(&args_buf);
    const e: xdr.Encoder = .init(&w);
    e.string(me) catch return 0;
    e.u32_(state) catch return 0;
    var round: Round = .{ .caller = caller, .hosts = hosts, .told = told, .args = w.buffered() };
    var group: Io.Group = .init;
    defer group.cancel(io);
    // This task is one of the senders; without concurrency to spare, it
    // tells the hosts left.
    std.debug.assert(sys.actingAsServer());
    for (0..@min(hosts.len, max_notices) -| 1) |_| {
        uncancelable.groupConcurrent(&group, io, Round.work, .{ &round, io }) catch break;
    }
    // A cancelation is passed on, as `std.Io` reports one only once.
    try round.work(io);
    try group.await(io);
    return round.answered.load(.monotonic);
}

/// One round of restart notices, shared by the tasks sending them.
const Round = struct {
    caller: *callback.Caller,
    hosts: []const Host,
    told: []bool,
    args: []const u8,
    /// The next host to tell.
    next: std.atomic.Value(usize) = .init(0),
    answered: std.atomic.Value(usize) = .init(0),

    fn work(r: *Round, io: Io) Io.Cancelable!void {
        while (true) {
            const i = r.next.fetchAdd(1, .monotonic);
            if (i >= r.hosts.len) return;
            if (r.told[i]) continue;
            const address = net.IpAddress.parse(r.hosts[i].address, 0) catch continue;
            var reply: [64]u8 = undefined;
            _ = r.caller.call(io, address, prog, vers, @backingInt(Proc.notify), r.args, &reply) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            r.told[i] = true;
            _ = r.answered.fetchAdd(1, .monotonic);
        }
    }
};

/// The next state number after `previous`: odd, as statd's are while up.
pub fn nextState(previous: u32) u32 {
    return if (previous % 2 == 0) previous +% 1 else previous +% 2;
}

/// An address as text, without its port, IPv4-mapped addresses as IPv4.
pub fn addressText(address: net.IpAddress, buf: []u8) []const u8 {
    const plain = switch (address) {
        .ip4 => address,
        .ip6 => |a| if (net.Ip4Address.fromIp6(a)) |v4| net.IpAddress{ .ip4 = v4 } else address,
    };
    var w: Io.Writer = .fixed(buf);
    switch (plain) {
        .ip4 => |a| w.print("{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }) catch {},
        .ip6 => |a| {
            var tmp: [64]u8 = undefined;
            var tw: Io.Writer = .fixed(&tmp);
            a.format(&tw) catch {};
            const text = tw.buffered();
            const end = std.mem.lastIndexOfScalar(u8, text, ']') orelse text.len;
            w.writeAll(std.mem.trimStart(u8, text[0..end], "[")) catch {};
        },
    }
    return w.buffered();
}

const testing = std.testing;

test "state numbers stay odd" {
    try testing.expectEqual(1, nextState(0));
    try testing.expectEqual(3, nextState(1));
    try testing.expectEqual(5, nextState(4));
}

test "monitor, and release a host that reports a restart" {
    const io = testing.io;
    var n: Nsm = .init(testing.allocator, 3);
    defer n.deinit();
    const Seen = struct {
        nsm: *Nsm,
        last: [32]u8 = undefined,
        last_len: usize = 0,
        count: usize = 0,
        fn call(ptr: *anyopaque, io_: Io, name: []const u8, address: []const u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            @memcpy(s.last[0..name.len], name);
            s.last_len = name.len;
            s.count += 1;
            s.nsm.unmonitor(io_, .{ .name = name, .address = address }) catch {};
        }
    };
    var seen: Seen = .{ .nsm = &n };
    n.rebooted = .{ .ptr = &seen, .call = Seen.call };
    try n.monitor(io, "art", try .parse("192.168.213.11", 0));
    try n.monitor(io, "hal", try .parse("192.168.213.12", 0));

    // SM_NOTIFY naming another name, from art's address.
    var args: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&args);
    try xdr.Encoder.init(&w).string("art.example.com");
    try xdr.Encoder.init(&w).u32_(5);
    var out: [64]u8 = undefined;
    var results: Io.Writer = .fixed(&out);
    const ctx: server.Context = .{ .io = io, .from = try .parse("::ffff:192.168.213.11", 800), .protocol = .udp };
    const c: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = @backingInt(Proc.notify), .cred = .none, .verf = .none, .args = w.buffered() };
    try testing.expectEqual(rpc.Reply.success, n.handleCall(ctx, c, &results));
    try testing.expectEqual(1, seen.count);
    try testing.expectEqualStrings("art", seen.last[0..seen.last_len]);
    try testing.expect(!n.hosts.contains(.{ .name = "art", .address = "192.168.213.11" }));
    try testing.expect(n.hosts.contains(.{ .name = "hal", .address = "192.168.213.12" }));
}

test "a restart notice from a shared address releases only the names it gives" {
    const io = testing.io;
    var n: Nsm = .init(testing.allocator, 3);
    defer n.deinit();
    const Seen = struct {
        nsm: *Nsm,
        names: [4][16]u8 = undefined,
        lens: [4]usize = undefined,
        count: usize = 0,
        fn call(ptr: *anyopaque, io_: Io, name: []const u8, address: []const u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            @memcpy(s.names[s.count][0..name.len], name);
            s.lens[s.count] = name.len;
            s.count += 1;
            s.nsm.unmonitor(io_, .{ .name = name, .address = address }) catch {};
        }
    };
    var seen: Seen = .{ .nsm = &n };
    n.rebooted = .{ .ptr = &seen, .call = Seen.call };
    const nat: net.IpAddress = try .parse("192.168.213.1", 0);
    try n.monitor(io, "art", nat);
    try n.monitor(io, "hal", nat);
    try n.monitor(io, "10.0.0.1", nat);

    // skynet, unmonitored, behind the same address.
    var args: [64]u8 = undefined;
    var out: [64]u8 = undefined;
    const ctx: server.Context = .{ .io = io, .from = try .parse("192.168.213.1", 800), .protocol = .udp };
    for ([_][]const u8{ "skynet", "10.0.0.2", "ART.example.com" }) |name| {
        var w: Io.Writer = .fixed(&args);
        try xdr.Encoder.init(&w).string(name);
        try xdr.Encoder.init(&w).u32_(5);
        var results: Io.Writer = .fixed(&out);
        const c: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = @backingInt(Proc.notify), .cred = .none, .verf = .none, .args = w.buffered() };
        try testing.expectEqual(rpc.Reply.success, n.handleCall(ctx, c, &results));
    }
    try testing.expectEqual(1, seen.count);
    try testing.expectEqualStrings("art", seen.names[0][0..seen.lens[0]]);
    try testing.expectEqual(2, n.hosts.count());
}

/// Sends SM_NOTIFY giving `name` from `from` to `n`.
fn notifyFrom(n: *Nsm, from: net.IpAddress, name: []const u8) !void {
    var args: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&args);
    try xdr.Encoder.init(&w).string(name);
    try xdr.Encoder.init(&w).u32_(5);
    var out: [64]u8 = undefined;
    var results: Io.Writer = .fixed(&out);
    const ctx: server.Context = .{ .io = testing.io, .from = from, .protocol = .udp };
    const c: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = @backingInt(Proc.notify), .cred = .none, .verf = .none, .args = w.buffered() };
    try testing.expectEqual(rpc.Reply.success, n.handleCall(ctx, c, &results));
}

test "a host monitored again while its restart is handled stays monitored" {
    const io = testing.io;
    var n: Nsm = .init(testing.allocator, 3);
    defer n.deinit();
    // art locks again, so is monitored again, as its old locks go.
    const Relocked = struct {
        fn call(ptr: *anyopaque, io_: Io, name: []const u8, address: []const u8) void {
            const s: *Nsm = @ptrCast(@alignCast(ptr));
            s.unmonitor(io_, .{ .name = name, .address = address }) catch {};
            s.monitor(io_, name, net.IpAddress.parse(address, 0) catch unreachable) catch {};
        }
    };
    n.rebooted = .{ .ptr = &n, .call = Relocked.call };
    try n.monitor(io, "art", try .parse("192.168.213.11", 0));
    try notifyFrom(&n, try .parse("192.168.213.11", 800), "art");
    try testing.expect(n.hosts.contains(.{ .name = "art", .address = "192.168.213.11" }));
}

test "replies fit their bound" {
    var n: Nsm = .init(testing.allocator, 3);
    defer n.deinit();
    var args: [max_name + 8]u8 = undefined;
    var w: Io.Writer = .fixed(&args);
    try xdr.Encoder.init(&w).string(&@as([max_name]u8, @splat('a')));
    for ([_]Proc{ .null, .stat, .mon, .unmon, .unmon_all, .simu_crash }) |proc| {
        var out: [8]u8 = undefined;
        var results: Io.Writer = .fixed(&out);
        const c: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = @backingInt(proc), .cred = .none, .verf = .none, .args = w.buffered() };
        try testing.expectEqual(rpc.Reply.success, n.handleCall(.{ .io = testing.io, .from = try .parse("192.168.213.11", 800), .protocol = .tcp }, c, &results));
    }
    var message: [max_name + 128]u8 = undefined;
    var mw: Io.Writer = .fixed(&message);
    const c: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = @backingInt(Proc.stat), .cred = .none, .verf = .none, .args = w.buffered() };
    try c.encode(.init(&mw));
    try testing.expectEqual(server.max_status_reply, server.replyRoom(&.{n.program()}, mw.buffered(), 1 << 24));
}

test "names of one host" {
    try testing.expect(sameHost("art", "art"));
    try testing.expect(sameHost("art", "ART.example.com"));
    try testing.expect(sameHost("art.local", "art"));
    try testing.expect(!sameHost("art", "hal"));
    try testing.expect(!sameHost("art", "artemis.example.com"));
    try testing.expect(!sameHost("", ".example.com"));
    try testing.expect(!sameHost("10.0.0.1", "10.0.0.2"));
    try testing.expect(sameHost("fd00::1", "FD00::1"));
}

test "a host recorded before a start stays if monitored again" {
    const io = testing.io;
    var n: Nsm = .init(testing.allocator, 3);
    defer n.deinit();
    const Dropped = struct {
        count: usize = 0,
        fn monitor(_: *anyopaque, _: Host) void {}
        fn unmonitor(ptr: *anyopaque, _: Host) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.count += 1;
        }
        fn forget(_: *anyopaque, _: []const u8) void {}
    };
    var dropped: Dropped = .{};
    n.store = .{ .ptr = &dropped, .monitor = Dropped.monitor, .unmonitor = Dropped.unmonitor, .forget = Dropped.forget };
    try n.monitor(io, "art", try .parse("192.168.213.11", 0));
    try n.dropRecorded(io, .{ .name = "art", .address = "192.168.213.11" });
    try testing.expectEqual(0, dropped.count);
    try n.dropRecorded(io, .{ .name = "art", .address = "192.168.213.66" });
    try n.dropRecorded(io, .{ .name = "hal", .address = "192.168.213.11" });
    try testing.expectEqual(2, dropped.count);
}

test "monitor only so many hosts" {
    const io = testing.io;
    var n: Nsm = .init(testing.allocator, 3);
    defer n.deinit();
    n.limits = .{ .per_address = 2, .total = 3, .reserve = 0, .reserve_each = 0 };
    const skynet: net.IpAddress = try .parse("192.168.213.66", 0);
    try n.monitor(io, "skynet1", skynet);
    try n.monitor(io, "skynet2", skynet);
    try testing.expect(!n.fits(io, "skynet3", skynet));
    try testing.expectError(error.TooManyHosts, n.monitor(io, "skynet3", skynet));
    try n.monitor(io, "skynet2", skynet);
    try n.monitor(io, "hal", try .parse("192.168.213.12", 0));
    try testing.expectError(error.TooManyHosts, n.monitor(io, "art", try .parse("192.168.213.11", 0)));
    try n.unmonitor(io, .{ .name = "skynet1", .address = "192.168.213.66" });
    try n.monitor(io, "art", try .parse("192.168.213.11", 0));
}

test "silent hosts are told of a restart at once, not one after another" {
    const io = testing.io;
    // Every host's statd at one silent socket, whose port is remembered.
    const silent = try net.IpAddress.bind(&.{ .ip4 = .loopback(0) }, io, .{ .mode = .dgram, .protocol = .udp });
    defer silent.close(io);
    var caller: callback.Caller = .{};
    caller.remember(io, .{ .ip4 = .loopback(0) }, prog, vers, silent.address.getPort());
    var hosts: [16]Host = undefined;
    var names: [16][8]u8 = undefined;
    for (&hosts, &names, 0..) |*h, *name, i| {
        h.* = .{ .name = try std.fmt.bufPrint(name, "skynet{d}", .{i}), .address = "127.0.0.1" };
    }
    var told: [16]bool = @splat(false);
    const start = Io.Clock.awake.now(io);
    try testing.expectEqual(0, try notify(io, &caller, &hosts, 3, &told));
    // One call's timeout (3 s) for all, not one for each.
    const took = start.durationTo(Io.Clock.awake.now(io));
    try testing.expect(took.nanoseconds < 10 * std.time.ns_per_s);
    for (told) |t| try testing.expect(!t);
}

test "monitored names count IPv6 by /64" {
    const io = testing.io;
    var n: Nsm = .init(testing.allocator, 3);
    defer n.deinit();
    n.limits = .{ .per_address = 2, .total = 16, .reserve = 0, .reserve_each = 0 };
    try n.monitor(io, "skynet1", try .parse("2001:db8::1", 0));
    try n.monitor(io, "skynet2", try .parse("2001:db8::2", 0));
    try testing.expectError(error.TooManyHosts, n.monitor(io, "skynet3", try .parse("2001:db8::3", 0)));
    try n.monitor(io, "skynet3", try .parse("2001:db8:0:1::3", 0));
    try n.unmonitor(io, .{ .name = "skynet1", .address = "2001:db8::1" });
    try n.monitor(io, "skynet4", try .parse("2001:db8::4", 0));
    try n.forget(io, "skynet4");
    try n.forget(io, "skynet2");
    try n.forget(io, "skynet3");
    try testing.expectEqual(0, n.by_peer.peers.count());
}

test "forget hosts by name or by address" {
    const io = testing.io;
    var n: Nsm = .init(testing.allocator, 3);
    defer n.deinit();
    try n.monitor(io, "art", try .parse("192.168.213.11", 0));
    try n.monitor(io, "art", try .parse("192.168.213.66", 0));
    try n.monitor(io, "hal", try .parse("192.168.213.66", 0));
    try n.monitor(io, "hal", try .parse("192.168.213.12", 0));
    try testing.expectEqual(4, n.hosts.count());
    try n.forget(io, "art");
    try testing.expectEqual(2, n.hosts.count());
    try n.forget(io, "192.168.213.66");
    try testing.expectEqual(1, n.hosts.count());
    try testing.expect(n.monitoredAt(io, "hal", try .parse("192.168.213.12", 0)));
}

test "canceled while telling hosts of a restart, notify returns Canceled" {
    const io = testing.io;
    const silent = try net.IpAddress.bind(&.{ .ip4 = .loopback(0) }, io, .{ .mode = .dgram, .protocol = .udp });
    defer silent.close(io);
    var caller: callback.Caller = .{};
    caller.remember(io, .{ .ip4 = .loopback(0) }, prog, vers, silent.address.getPort());
    var hosts: [2]Host = .{
        .{ .name = "art", .address = "127.0.0.1" },
        .{ .name = "hal", .address = "127.0.0.1" },
    };
    var told: [2]bool = @splat(false);
    var notifying = try io.concurrent(notify, .{ io, &caller, &hosts, 3, &told });
    // Each call waits 3 s for an answer.
    try io.sleep(.fromMilliseconds(100), .awake);
    try testing.expectError(error.Canceled, notifying.cancel(io));
}

/// Tells `hosts` once `gate` is set, so a test can arm its allocator first,
/// then waits, as the daemon's notifier waits for the grace period's end.
fn gatedNotify(gate: *Io.Event, io: Io, caller: *callback.Caller, hosts: []const Host, told: []bool) Io.Cancelable!void {
    try gate.wait(io);
    _ = try notify(io, caller, hosts, 3, told);
    try io.sleep(.fromSeconds(60), .awake);
}

test "an allocator swallowing a cancelation as notices' tasks start doesn't keep the notifier waiting" {
    var swallowing: uncancelable.Swallowing = .{ .child = testing.allocator };
    var threaded: Io.Threaded = .init(swallowing.allocator(), .{});
    defer threaded.deinit();
    const io = threaded.io();
    swallowing.io = io;
    const silent = try net.IpAddress.bind(&.{ .ip4 = .loopback(0) }, io, .{ .mode = .dgram, .protocol = .udp });
    defer silent.close(io);
    var caller: callback.Caller = .{};
    caller.remember(io, .{ .ip4 = .loopback(0) }, prog, vers, silent.address.getPort());
    var hosts: [2]Host = .{
        .{ .name = "art", .address = "127.0.0.1" },
        .{ .name = "hal", .address = "127.0.0.1" },
    };
    var told: [2]bool = @splat(false);
    var gate: Io.Event = .unset;
    var notifier = try io.concurrent(gatedNotify, .{ &gate, io, &caller, &hosts, &told });
    var canceler = try swallowing.cancelWhenEntered(&notifier);
    // `std.Io`'s allocation of a notice's task swallows.
    gate.set(io);
    try swallowing.expectEnded(&canceler);
}
