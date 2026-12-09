//! RPC serving: dispatch calls to programs, over UDP datagrams and TCP
//! record-marked streams.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const rpc = @import("rpc.zig");
const xdr = @import("xdr.zig");
const quota = @import("quota.zig");
const sys = @import("sys.zig");
const uncancelable = @import("uncancelable.zig");

const log = std.log.scoped(.libnfsd);
/// `log`, for `throttled`'s, whose own `log` hides it.
const scoped_log = log;

/// A message others' connections and datagrams can cause, before any export
/// rule is checked: logged at most once a second, saying how many were
/// left out since, so a flood can't grow the log. Each message has its own
/// throttle, shared process-wide. NLM's callback warnings use it too.
pub fn throttled(comptime level: std.log.Level, comptime format: []const u8) type {
    return struct {
        var throttle: Throttle = .{};

        pub fn log(io: Io, args: anytype) void {
            const left_out = throttle.admit(now(io)) orelse return;
            if (left_out == 0) return write(format, args);
            write(format ++ " (and {d} more like it left out)", args ++ .{left_out});
        }

        fn write(comptime f: []const u8, args: anytype) void {
            switch (level) {
                .err => scoped_log.err(f, args),
                .warn => scoped_log.warn(f, args),
                .info => scoped_log.info(f, args),
                .debug => scoped_log.debug(f, args),
            }
        }
    };
}

/// When a throttled message may next be logged, and how many were left out
/// meanwhile.
const Throttle = struct {
    /// Awake-clock nanoseconds.
    next: std.atomic.Value(i64) = .init(0),
    left_out: std.atomic.Value(u64) = .init(0),

    const interval = std.time.ns_per_s;

    /// At awake-clock time `at`, how many were left out since the last
    /// message logged, if this one may be; else null, counting it left out.
    fn admit(t: *Throttle, at: i64) ?u64 {
        const due = t.next.load(.monotonic);
        if (at < due or t.next.cmpxchgStrong(due, at + interval, .monotonic, .monotonic) != null) {
            _ = t.left_out.fetchAdd(1, .monotonic);
            return null;
        }
        return t.left_out.swap(0, .monotonic);
    }
};

/// The name of a failing status of `S`, else null: a program's
/// `failure`, for observers.
pub fn statusName(comptime S: type, code: u32) ?[]const u8 {
    if (code == 0) return null;
    const s = std.enums.fromInt(S, code) orelse return "unknown status";
    return @tagName(s);
}

/// Largest UDP datagram.
pub const max_datagram = 65535;

/// Where a call came from.
pub const Context = struct {
    io: Io,
    from: net.IpAddress,
    protocol: net.Protocol,
    /// Told of every call answered, as for an activity monitor.
    observer: ?*const Observer = null,
};

/// One answered call, for an observer.
pub const Observed = struct {
    from: net.IpAddress,
    protocol: net.Protocol,
    prog: u32,
    vers: u32,
    proc: u32,
    reply: std.meta.Tag(rpc.Reply),
    /// The program's own failing status, as its `failure` names it in a
    /// successful reply's results (an NFS error, say), else null.
    failure: ?[]const u8,
    /// Bytes of results.
    bytes: usize,
    nanoseconds: u64,
};

/// Told of every call answered (`Observed`), in the call's task, so
/// `observe` should be quick.
pub const Observer = struct {
    ptr: *anyopaque,
    observe: *const fn (ptr: *anyopaque, io: Io, call: Observed) void,
};

/// An RPC program: its number, supported versions, and handler.
pub const Program = struct {
    prog: u32,
    low: u32,
    high: u32,
    ptr: *anyopaque,
    /// Writes the results of a successful call to `results` and returns
    /// `.success`, or returns another status and writes nothing.
    handle: *const fn (ptr: *anyopaque, ctx: Context, call: rpc.Call, results: *Io.Writer) rpc.Reply,
    /// The most bytes of results `handle` writes for `call`, so a TCP
    /// call's reply buffer holds no more; `handle` may take what it's given
    /// as all the room there is. Without it, replies get a record's room.
    reply_bound: ?*const fn (ptr: *anyopaque, call: rpc.Call) usize = null,
    /// The name of the failing status of the program's own that a
    /// successful call's `results` carry (an NFS error, say), else null,
    /// for observers: an RPC success can be a program's failure.
    failure: ?*const fn (call: rpc.Call, results: []const u8) ?[]const u8 = null,
};

/// Size of a success header: xid, REPLY, MSG_ACCEPTED, AUTH_NONE verifier,
/// and SUCCESS. Results are written after it, so they needn't be copied.
const success_header = 24;

/// Size of the largest status reply, PROG_MISMATCH's: a success header
/// whose status is followed by a version range.
pub const max_status_reply = success_header + 8;

/// Answers `message`, writing the reply into `out`, which must hold at
/// least `max_status_reply` bytes. Returns the reply, or null when the
/// message gets none.
///
/// Handlers run with cancelation blocked, so a cancelation arriving
/// meanwhile waits for the caller's next cancelation point: handlers turn
/// `error.Canceled` into a status, and `std.Io` reports a cancelation once,
/// so one they saw would be lost, and the caller would serve on.
pub fn dispatch(programs: []const Program, ctx: Context, message: []const u8, out: []u8) ?[]const u8 {
    std.debug.assert(out.len >= max_status_reply);
    const call, const reply: rpc.Reply = switch (rpc.decodeCall(message)) {
        .ignore => return null,
        .reject => |r| return encodeStatus(out, r.xid, r.reply),
        .call => |call| .{
            call,
            status: {
                const program = for (programs) |*p| {
                    if (p.prog == call.prog) break p;
                } else break :status .prog_unavail;
                if (call.vers < program.low or call.vers > program.high) {
                    break :status .{ .prog_mismatch = .{ .low = program.low, .high = program.high } };
                }
                var results: Io.Writer = .fixed(out[success_header..]);
                log.debug("{f} {t}: prog {d} vers {d} proc {d}: arrived", .{ ctx.from, ctx.protocol, call.prog, call.vers, call.proc });
                const started = if (ctx.observer != null) Io.Clock.awake.now(ctx.io) else undefined;
                // Observers, which return nothing, swallow it likewise.
                const protection = ctx.io.swapCancelProtection(.blocked);
                defer _ = ctx.io.swapCancelProtection(protection);
                const reply = program.handle(program.ptr, ctx, call, &results);
                // Handlers return as the server, so nothing after, nor the
                // thread's next task, runs as a caller.
                std.debug.assert(sys.actingAsServer());
                if (ctx.observer) |o| o.observe(o.ptr, ctx.io, .{
                    .from = ctx.from,
                    .protocol = ctx.protocol,
                    .prog = call.prog,
                    .vers = call.vers,
                    .proc = call.proc,
                    .reply = reply,
                    .failure = if (reply == .success) if (program.failure) |f| f(call, results.buffered()) else null else null,
                    .bytes = results.end,
                    .nanoseconds = @intCast(@max(0, started.durationTo(Io.Clock.awake.now(ctx.io)).nanoseconds)),
                });
                log.debug("{f} {t}: prog {d} vers {d} proc {d}: {t}, {d} bytes", .{
                    ctx.from, ctx.protocol, call.prog, call.vers, call.proc, reply, results.end,
                });
                if (reply == .none) return null;
                if (reply == .success) {
                    var header: Io.Writer = .fixed(out[0..success_header]);
                    rpc.Reply.encode(.success, .init(&header), call.xid) catch unreachable;
                    std.debug.assert(header.end == success_header);
                    return out[0 .. success_header + results.end];
                }
                break :status reply;
            },
        },
    };
    return encodeStatus(out, call.xid, reply);
}

/// The room `dispatch` needs to answer `message`: what its program bounds
/// its results to, else `max_record`, and never more.
pub fn replyRoom(programs: []const Program, message: []const u8, max_record: usize) usize {
    const call = switch (rpc.decodeCall(message)) {
        .call => |call| call,
        .ignore, .reject => return max_status_reply,
    };
    const program = for (programs) |*p| {
        if (p.prog == call.prog) break p;
    } else return max_status_reply;
    if (call.vers < program.low or call.vers > program.high) return max_status_reply;
    const bound = program.reply_bound orelse return @max(max_status_reply, max_record);
    return @max(max_status_reply, @min(max_record, success_header +| bound(program.ptr, call)));
}

fn encodeStatus(out: []u8, xid: u32, reply: rpc.Reply) []const u8 {
    var w: Io.Writer = .fixed(out);
    reply.encode(.init(&w), xid) catch unreachable; // fits in `max_status_reply`
    return w.buffered();
}

/// Serves RPC over UDP on `socket` until canceled.
pub fn serveUdp(io: Io, gpa: std.mem.Allocator, programs: []const Program, socket: net.Socket, observer: ?*const Observer) Io.Cancelable!void {
    const buf = allocUncancelable(io, gpa, u8, 2 * max_datagram) catch {
        log.err("udp: out of memory", .{});
        return;
    };
    defer freeUncancelable(io, gpa, buf);
    const in = buf[0..max_datagram];
    const out = buf[max_datagram..];
    while (true) {
        const message = socket.receive(io, in) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                throttled(.warn, "udp receive: {t}").log(io, .{err});
                continue;
            },
        };
        if (message.flags.trunc) continue;
        const ctx: Context = .{ .io = io, .from = message.from, .protocol = .udp, .observer = observer };
        const reply = dispatch(programs, ctx, message.data, out) orelse continue;
        socket.send(io, &message.from, reply) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => throttled(.warn, "udp send: {t}").log(io, .{err}),
        };
    }
}

/// How TCP connections, accepted or adopted, are served.
pub const ConnectionOptions = struct {
    /// Largest record accepted, and the most room a reply gets.
    max_record: usize = 1024 * 1024 + 4096,
    /// Calls answered at once on one connection; their replies may go out
    /// in any order, matched by XID. Each holds up to two records' worth of
    /// buffers while it runs.
    max_calls: usize = 16,
    /// How long a connection may sit with no call in flight and no bytes
    /// arriving before it's closed; clients reconnect.
    idle_timeout: Io.Duration = .fromSeconds(360),
    /// How long a reply may take to write before the connection is closed,
    /// as when the peer stops reading.
    write_timeout: Io.Duration = .fromSeconds(120),
    /// How long a record part read, or a new connection's first, may wait
    /// for its next bytes before the connection is closed, so that peers
    /// can't hold connections or buffers by announcing records they don't
    /// send.
    record_timeout: Io.Duration = .fromSeconds(30),
    /// What the connection counts in, and its calls take buffers from.
    pool: *Pool = &Pool.process,
    /// Told of every call answered.
    observer: ?*const Observer = null,
};

/// What the connections naming it share, across listeners and adopted
/// connections: caps on those open, and a budget for their calls'
/// buffers, in all and per address.
pub const Pool = struct {
    /// Connections open at once; more are closed unserved. At most half
    /// the soft descriptor limit, leaving the rest for files.
    max_connections: usize = 1024,
    /// Connections open at once from one address.
    max_connections_per_address: usize = 128,
    /// Bytes held at once by calls, beyond the small record buffers slots
    /// keep. A call waits for room while some call not waiting holds
    /// bytes, so calls can't all wait on each other.
    max_bytes: usize = 256 * 1024 * 1024,
    /// Bytes held at once by calls from one address, waited for likewise.
    max_bytes_per_address: usize = 64 * 1024 * 1024,
    mutex: Io.Mutex = .init,
    room: Io.Condition = .init,
    open: usize = 0,
    held: usize = 0,
    /// Of `held`, what calls waiting for room hold.
    waiting: usize = 0,
    /// Each address's connections, by `Peer`.
    peers: std.AutoHashMapUnmanaged(Peer, Share) = .empty,
    /// What allocated `peers`, while it holds any.
    peers_gpa: std.mem.Allocator = undefined,

    /// Shared by connections whose options name no other pool.
    pub var process: Pool = .{};

    /// One address's part of a pool.
    const Share = struct {
        open: usize = 0,
        held: usize = 0,
        waiting: usize = 0,
    };

    const Refusal = error{ TooManyConnections, TooManyFromAddress, OutOfMemory };

    /// Counts in a connection from `peer`, unless as many as allowed are
    /// open, in all or from it.
    fn admit(p: *Pool, io: Io, gpa: std.mem.Allocator, peer: ?Peer) (Refusal || Io.Cancelable)!void {
        try p.mutex.lock(io);
        defer p.mutex.unlock(io);
        if (p.open >= @min(p.max_connections, descriptorCap())) return error.TooManyConnections;
        if (peer) |key| {
            if (p.peers.count() == 0) p.peers_gpa = gpa;
            const entry = entry: {
                // See `Slot` on allocating with cancelation blocked.
                const protection = io.swapCancelProtection(.blocked);
                defer _ = io.swapCancelProtection(protection);
                break :entry try p.peers.getOrPut(p.peers_gpa, key);
            };
            if (!entry.found_existing) entry.value_ptr.* = .{};
            if (entry.value_ptr.open >= p.max_connections_per_address) {
                p.forgetIdle(io, key);
                return error.TooManyFromAddress;
            }
            entry.value_ptr.open += 1;
        }
        p.open += 1;
    }

    /// Counts out a connection `admit` counted in, which holds nothing.
    fn leave(p: *Pool, io: Io, peer: ?Peer) void {
        p.mutex.lockUncancelable(io);
        defer p.mutex.unlock(io);
        p.open -= 1;
        const key = peer orelse return;
        p.peers.getPtr(key).?.open -= 1;
        p.forgetIdle(io, key);
    }

    /// Drops `key`'s share once it has no connections.
    fn forgetIdle(p: *Pool, io: Io, key: Peer) void {
        const s = p.peers.getPtr(key).?;
        if (s.open != 0) return;
        std.debug.assert(s.held == 0);
        _ = p.peers.remove(key);
        if (p.peers.count() == 0) {
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            p.peers.deinit(p.peers_gpa);
            p.peers = .empty;
        }
    }

    fn descriptorCap() usize {
        const limit = std.posix.getrlimit(.NOFILE) catch return std.math.maxInt(usize);
        return std.math.cast(usize, limit.cur / 2) orelse std.math.maxInt(usize);
    }

    fn share(p: *Pool, peer: ?Peer) ?*Share {
        return p.peers.getPtr(peer orelse return null).?;
    }

    /// Waits for room for `bytes`, then holds them, for a call from `peer`
    /// already holding `holding`, which count as waiting meanwhile.
    fn reserve(p: *Pool, io: Io, peer: ?Peer, bytes: usize, holding: usize, timeout: Io.Timeout) (Io.Cancelable || Io.Timeout.Error)!void {
        try p.mutex.lock(io);
        defer p.mutex.unlock(io);
        // `peers` may grow while this waits, so its entries move.
        p.waiting += holding;
        if (p.share(peer)) |s| s.waiting += holding;
        defer {
            p.waiting -= holding;
            if (p.share(peer)) |s| s.waiting -= holding;
        }
        const deadline = timeout.toDeadline(io);
        while (p.blocked(peer, bytes)) try p.room.waitTimeout(io, &p.mutex, deadline);
        p.held += bytes;
        if (p.share(peer)) |s| s.held += bytes;
    }

    /// Whether `bytes` more would exceed a budget that a call not waiting
    /// holds some of, and so may free.
    fn blocked(p: *Pool, peer: ?Peer, bytes: usize) bool {
        if (p.held + bytes > p.max_bytes and p.held > p.waiting) return true;
        const s = p.share(peer) orelse return false;
        return s.held + bytes > p.max_bytes_per_address and s.held > s.waiting;
    }

    fn release(p: *Pool, io: Io, peer: ?Peer, bytes: usize) void {
        if (bytes == 0) return;
        p.mutex.lockUncancelable(io);
        defer p.mutex.unlock(io);
        p.held -= bytes;
        if (p.share(peer)) |s| s.held -= bytes;
        p.room.broadcast(io);
    }
};

const Peer = quota.Peer;
const peerOf = quota.peerOf;

/// Serves RPC over TCP on `listener` until canceled, one task per connection.
pub fn serveTcp(
    io: Io,
    gpa: std.mem.Allocator,
    programs: []const Program,
    listener: *net.Server,
    options: ConnectionOptions,
) Io.Cancelable!void {
    var connections: Io.Group = .init;
    defer connections.cancel(io);
    const pool = options.pool;
    var backoff: Io.Duration = .zero;
    while (true) {
        const stream = listener.accept(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // Until a descriptor or memory frees up, accepting fails at
            // once, so wait first.
            error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => {
                if (backoff.nanoseconds == 0) throttled(.warn, "tcp accept: {t}; backing off").log(io, .{err});
                backoff = .fromNanoseconds(std.math.clamp(backoff.nanoseconds * 2, 10 * std.time.ns_per_ms, std.time.ns_per_s));
                try io.sleep(backoff, .awake);
                continue;
            },
            else => {
                throttled(.warn, "tcp accept: {t}").log(io, .{err});
                continue;
            },
        };
        backoff = .zero;
        // Admitted before its task starts, so a flood starts none.
        const peer = peerOf(stream.socket.address);
        pool.admit(io, gpa, peer) catch |err| {
            stream.close(io);
            switch (err) {
                error.Canceled => return error.Canceled,
                else => |e| throttled(.warn, "tcp: refusing {f}: {t}").log(io, .{ stream.socket.address, e }),
            }
            continue;
        };
        std.debug.assert(sys.actingAsServer());
        uncancelable.groupConcurrent(&connections, io, serveAdmitted, .{ io, gpa, programs, stream, options, peer }) catch |err| {
            pool.leave(io, peer);
            throttled(.warn, "tcp connection: {t}").log(io, .{err});
            stream.close(io);
        };
    }
}

/// Record buffers up to this size outlive their calls, for the next, and
/// aren't counted against the pool.
const kept_record = 4096;

/// A call's buffers: its record, grown and reserved from the pool as its
/// bytes arrive, and room for its reply, reserved once it's read. Both are
/// freed when the call ends, but a small record buffer is kept.
const Slot = struct {
    busy: std.atomic.Value(bool) = .init(false),
    message: std.ArrayList(u8) = .empty,
    out: []u8 = &.{},
    /// Bytes reserved from the pool.
    held: usize = 0,

    // These allocate and free with cancelation blocked, lest the allocator
    // swallow it (see `uncancelable`), as do a connection's slots and UDP's
    // buffer (`allocUncancelable`), the tasks connections and calls run in
    // (`uncancelable.groupConcurrent`), and handlers (`dispatch`).

    /// Grows the record buffer to hold exactly `capacity` bytes, if smaller.
    fn grow(slot: *Slot, io: Io, gpa: std.mem.Allocator, capacity: usize) std.mem.Allocator.Error!void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        try slot.message.ensureTotalCapacityPrecise(gpa, capacity);
    }

    fn allocateReply(slot: *Slot, io: Io, gpa: std.mem.Allocator, size: usize) std.mem.Allocator.Error!void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        slot.out = try gpa.alloc(u8, size);
    }

    /// Frees the call's buffers but a small record buffer, and returns
    /// what they held to the pool.
    fn finish(slot: *Slot, io: Io, gpa: std.mem.Allocator, pool: *Pool, peer: ?Peer) void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        gpa.free(slot.out);
        slot.out = &.{};
        if (slot.message.capacity > kept_record) slot.message.clearAndFree(gpa);
        pool.release(io, peer, slot.held);
        slot.held = 0;
    }

    /// Frees the small record buffer `finish` keeps.
    fn free(slot: *Slot, io: Io, gpa: std.mem.Allocator) void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        slot.message.deinit(gpa);
    }
};

/// `gpa.alloc` with cancelation blocked; see `Slot`.
fn allocUncancelable(io: Io, gpa: std.mem.Allocator, comptime T: type, n: usize) std.mem.Allocator.Error![]T {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    return gpa.alloc(T, n);
}

/// `gpa.free` with cancelation blocked; see `Slot`.
fn freeUncancelable(io: Io, gpa: std.mem.Allocator, memory: anytype) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    gpa.free(memory);
}

/// Pool bytes a record buffer of `capacity` holds.
fn recordHeld(capacity: usize) usize {
    return if (capacity > kept_record) capacity else 0;
}

/// Why a connection is closed while the peer is still there.
const Stale = error{
    /// A reply took longer than `write_timeout` to write.
    ReplyStalled,
    /// No call was in flight, and no bytes came, for `idle_timeout`.
    Idle,
    /// A record due took longer than `record_timeout` to send more bytes.
    RecordStalled,
};

/// What a connection's reader waits for.
const Reading = enum(u8) {
    /// A record's next bytes: one part read, or the connection's first.
    record,
    /// The next record, if any.
    between,
    /// Room in the pool for a record part read.
    room,
};

/// One connection's state, shared by its reader and its calls.
const Connection = struct {
    io: Io,
    gpa: std.mem.Allocator,
    programs: []const Program,
    options: ConnectionOptions,
    peer: ?Peer,
    ctx: Context,
    stream: net.Stream,
    writer: *Io.Writer,
    /// Keeps replies whole.
    write_lock: Io.Mutex = .init,
    /// When the reply being written began, in awake-clock nanoseconds, or
    /// 0 when none is.
    writing_since: std.atomic.Value(i64) = .init(0),
    /// When bytes last arrived, or the reader last went back to waiting
    /// for them, in awake-clock nanoseconds.
    read_at: std.atomic.Value(i64),
    reading: std.atomic.Value(Reading) = .init(.record),
    /// Calls read and not yet answered.
    in_flight: std.atomic.Value(usize) = .init(0),
    /// Slots not busy.
    free: Io.Semaphore,
    slots: []Slot,

    /// Reads a record into `slot`, reserving its buffer as bytes arrive.
    fn readRecord(c: *Connection, r: *Io.Reader, slot: *Slot) (Io.Reader.Error || error{ RecordTooLong, OutOfMemory } || Stale || Io.Cancelable)!void {
        slot.message.clearRetainingCapacity();
        while (true) {
            const header = try r.takeInt(u32, .big);
            c.reading.store(.record, .monotonic);
            const end = slot.message.items.len + (header & ~rpc.record.last_fragment);
            if (end > c.options.max_record) return error.RecordTooLong;
            while (slot.message.items.len < end) {
                if (slot.message.items.len == slot.message.capacity) try c.growRecord(slot, end);
                const more = @min(end, slot.message.capacity) - slot.message.items.len;
                try r.readSliceAll(slot.message.addManyAsSliceAssumeCapacity(more));
            }
            if (header & rpc.record.last_fragment != 0) break;
        }
        c.reading.store(.between, .monotonic);
    }

    /// Grows a full record buffer toward `end` bytes, at most doubling
    /// those that arrived, so the pool holds about what peers send, not
    /// what they announce; doubling keeps tiny fragments from making
    /// reading quadratic.
    fn growRecord(c: *Connection, slot: *Slot, end: usize) (error{OutOfMemory} || Stale || Io.Cancelable)!void {
        const capacity = @min(end, @max(kept_record, slot.message.items.len * 2));
        const held = recordHeld(capacity);
        if (held > slot.held) {
            // The peer can't send while this waits, so the record's
            // deadline starts over once it's done.
            c.reading.store(.room, .monotonic);
            defer {
                c.read_at.store(now(c.io), .monotonic);
                c.reading.store(.record, .monotonic);
            }
            try c.reserve(held - slot.held, slot.held);
            slot.held = held;
        }
        try slot.grow(c.io, c.gpa, capacity);
    }

    /// Answers the call in `slot`, then frees the slot.
    fn answer(c: *Connection, slot: *Slot) Io.Cancelable!void {
        defer {
            slot.finish(c.io, c.gpa, c.options.pool, c.peer);
            _ = c.in_flight.fetchSub(1, .monotonic);
            slot.busy.store(false, .release);
            c.free.post(c.io);
        }
        const room = replyRoom(c.programs, slot.message.items, c.options.max_record);
        c.reserve(room, slot.held) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => |e| {
                throttled(.info, "tcp: {f}: {t}").log(c.io, .{ c.ctx.from, e });
                return c.broken();
            },
        };
        slot.held += room;
        slot.allocateReply(c.io, c.gpa, room) catch {
            throttled(.warn, "tcp: out of memory").log(c.io, .{});
            return c.broken();
        };
        const reply = dispatch(c.programs, c.ctx, slot.message.items, slot.out) orelse return;
        try c.write_lock.lock(c.io);
        defer c.write_lock.unlock(c.io);
        c.writing_since.store(now(c.io), .monotonic);
        defer c.writing_since.store(0, .monotonic);
        rpc.record.write(c.writer, reply) catch return c.broken();
        c.writer.flush() catch return c.broken();
    }

    /// A reply can't be sent, so stop reading calls too.
    fn broken(c: *Connection) void {
        c.stream.shutdown(c.io, .both) catch {};
    }

    /// Fails when the connection should be closed.
    fn watch(c: *Connection) Stale!void {
        const since = c.writing_since.load(.monotonic);
        const at = now(c.io);
        if (since != 0 and at - since > c.options.write_timeout.nanoseconds) return error.ReplyStalled;
        const quiet = at - c.read_at.load(.monotonic);
        switch (c.reading.load(.monotonic)) {
            .record => if (quiet > c.options.record_timeout.nanoseconds) return error.RecordStalled,
            .between, .room => if (c.in_flight.load(.monotonic) == 0 and quiet > c.options.idle_timeout.nanoseconds) return error.Idle,
        }
    }

    /// How often a waiting reader checks the connection.
    fn tick(c: *Connection) Io.Timeout {
        const o = c.options;
        const shortest = @min(o.write_timeout.nanoseconds, o.idle_timeout.nanoseconds, o.record_timeout.nanoseconds);
        const nanoseconds = @max(std.time.ns_per_ms, @divTrunc(shortest, 4));
        return .{ .duration = .{ .raw = .fromNanoseconds(nanoseconds), .clock = .awake } };
    }

    /// Waits for room in the pool for a call holding `holding`, checking
    /// the connection meanwhile, as its own calls may hold the room.
    fn reserve(c: *Connection, bytes: usize, holding: usize) (Stale || Io.Cancelable)!void {
        while (true) {
            c.options.pool.reserve(c.io, c.peer, bytes, holding, c.tick()) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => {
                    try c.watch();
                    continue;
                },
            };
            return;
        }
    }

    /// Waits for a free slot, checking the connection meanwhile.
    fn takeSlot(c: *Connection) (Stale || Io.Cancelable)!*Slot {
        while (true) {
            c.free.waitTimeout(c.io, c.tick()) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => {
                    try c.watch();
                    continue;
                },
            };
            break;
        }
        for (c.slots) |*s| {
            if (s.busy.cmpxchgStrong(false, true, .acquire, .monotonic) == null) return s;
        } else unreachable; // a permit means a free slot
    }
};

fn now(io: Io) i64 {
    return @intCast(Io.Timestamp.now(io, .awake).nanoseconds);
}

/// Reads a connection's stream, checking the connection whenever no bytes
/// come for a tick.
const StreamReader = struct {
    interface: Io.Reader,
    c: *Connection,
    err: ?Error = null,

    const Error = net.Stream.Reader.Error || Stale;

    fn init(c: *Connection, buffer: []u8) StreamReader {
        return .{
            .interface = .{
                .vtable = &.{ .stream = stream, .readVec = readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
            .c = c,
        };
    }

    fn stream(io_r: *Io.Reader, io_w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const r: *StreamReader = @alignCast(@fieldParentPtr("interface", io_r));
        const c = r.c;
        var iovecs_buffer: [8][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs_buffer, data);
        const operation: Io.Operation = .{ .net_read = .{ .socket_handle = c.stream.socket.handle, .data = iovecs_buffer[0..dest_n] } };
        const result = while (true) {
            break c.io.operateTimeout(operation, c.tick()) catch |err| switch (err) {
                error.Timeout => {
                    c.watch() catch |e| {
                        r.err = e;
                        return error.ReadFailed;
                    };
                    continue;
                },
                // Without timeouts, the connection goes unchecked.
                error.ConcurrencyUnavailable => c.io.operate(operation) catch |e| {
                    r.err = e;
                    return error.ReadFailed;
                },
                error.Canceled => |e| {
                    r.err = e;
                    return error.ReadFailed;
                },
            };
        };
        const n = (result.net_read catch |err| {
            r.err = err;
            return error.ReadFailed;
        }).data_len;
        if (n == 0) return error.EndOfStream;
        c.read_at.store(now(c.io), .monotonic);
        if (n > data_size) {
            io_r.end += n - data_size;
            return data_size;
        }
        return n;
    }
};

/// Serves RPC over one connected stream (TCP, a Unix socket, vsock) until
/// the peer closes it or the task is canceled, then closes it. Calls run
/// concurrently, up to `options.max_calls`. `stream.socket.address` stands
/// for the peer in export rules, logs, and the pool's per-address caps,
/// which an unspecified address escapes; a connection past the pool's
/// caps is closed unserved.
pub fn serveConnection(
    io: Io,
    gpa: std.mem.Allocator,
    programs: []const Program,
    stream: net.Stream,
    options: ConnectionOptions,
) Io.Cancelable!void {
    const peer = peerOf(stream.socket.address);
    options.pool.admit(io, gpa, peer) catch |err| {
        stream.close(io);
        switch (err) {
            error.Canceled => return error.Canceled,
            else => |e| {
                throttled(.warn, "tcp: refusing {f}: {t}").log(io, .{ stream.socket.address, e });
                return;
            },
        }
    };
    return serveAdmitted(io, gpa, programs, stream, options, peer);
}

/// Serves a connection `options.pool` admitted, counted among its open
/// ones until it ends.
fn serveAdmitted(
    io: Io,
    gpa: std.mem.Allocator,
    programs: []const Program,
    stream: net.Stream,
    options: ConnectionOptions,
    peer: ?Peer,
) Io.Cancelable!void {
    defer options.pool.leave(io, peer);
    defer stream.close(io);
    const slots = allocUncancelable(io, gpa, Slot, @max(1, options.max_calls)) catch return;
    @memset(slots, .{});
    defer {
        for (slots) |*s| {
            s.finish(io, gpa, options.pool, peer);
            s.free(io, gpa);
        }
        freeUncancelable(io, gpa, slots);
    }
    var read_buf: [16 * 1024]u8 = undefined;
    var write_buf: [16 * 1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    var c: Connection = .{
        .io = io,
        .gpa = gpa,
        .programs = programs,
        .options = options,
        .peer = peer,
        .ctx = .{ .io = io, .from = stream.socket.address, .protocol = .tcp, .observer = options.observer },
        .stream = stream,
        .writer = &writer.interface,
        .read_at = .init(now(io)),
        .free = .{ .permits = slots.len },
        .slots = slots,
    };
    var reader: StreamReader = .init(&c, &read_buf);
    var calls: Io.Group = .init;
    defer calls.cancel(io);

    while (true) {
        const slot = c.takeSlot() catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Idle, error.RecordStalled => {
                throttled(.info, "tcp: {f}: {t}").log(c.io, .{ c.ctx.from, err });
                break;
            },
            error.ReplyStalled => {
                throttled(.warn, "tcp: {f}: {t}").log(c.io, .{ c.ctx.from, err });
                c.broken();
                break;
            },
        };
        c.readRecord(&reader.interface, slot) catch |err| {
            slot.finish(io, gpa, options.pool, peer);
            slot.busy.store(false, .release);
            c.free.post(io);
            const cause = switch (err) {
                error.ReadFailed => reader.err.?,
                else => |e| e,
            };
            switch (cause) {
                error.Canceled => return error.Canceled,
                error.EndOfStream => {},
                error.Idle, error.RecordStalled => throttled(.info, "tcp: {f}: {t}").log(c.io, .{ c.ctx.from, cause }),
                error.ReplyStalled => {
                    throttled(.warn, "tcp: {f}: {t}").log(c.io, .{ c.ctx.from, cause });
                    c.broken();
                },
                else => throttled(.warn, "tcp read: {f}: {t}").log(c.io, .{ c.ctx.from, cause }),
            }
            break;
        };
        // Without a task to spare, answer before reading on.
        _ = c.in_flight.fetchAdd(1, .monotonic);
        std.debug.assert(sys.actingAsServer());
        uncancelable.groupConcurrent(&calls, io, Connection.answer, .{ &c, slot }) catch try c.answer(slot);
    }
    // The peer is gone or misbehaved; let calls already read finish, unless
    // their replies stall.
    c.reading.store(.between, .monotonic);
    for (slots) |_| _ = c.takeSlot() catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            c.broken();
            break;
        },
    };
    try calls.await(io);
}

const testing = std.testing;

test "throttled messages are logged at most once a second, counting the rest" {
    var t: Throttle = .{};
    const second = std.time.ns_per_s;
    try testing.expectEqual(0, t.admit(5 * second));
    for (0..99) |i| try testing.expectEqual(null, t.admit(5 * second + @as(i64, @intCast(i)) * 1000));
    try testing.expectEqual(99, t.admit(6 * second));
    try testing.expectEqual(null, t.admit(6 * second + 1));
    try testing.expectEqual(1, t.admit(8 * second));
    try testing.expectEqual(0, t.admit(10 * second));
}

const Echo = struct {
    calls: usize = 0,

    fn handle(ptr: *anyopaque, ctx: Context, call: rpc.Call, results: *Io.Writer) rpc.Reply {
        _ = ctx;
        const echo: *Echo = @ptrCast(@alignCast(ptr));
        echo.calls += 1;
        return switch (call.proc) {
            0 => .success,
            1 => {
                results.writeAll(call.args) catch return .system_err;
                return .success;
            },
            else => .proc_unavail,
        };
    }

    fn program(echo: *Echo) Program {
        return .{ .prog = 400000, .low = 1, .high = 2, .ptr = echo, .handle = handle };
    }
};

fn encodeCall(buf: []u8, prog: u32, vers: u32, proc: u32, args: []const u8) []const u8 {
    var w: Io.Writer = .fixed(buf);
    const call: rpc.Call = .{
        .xid = 9,
        .prog = prog,
        .vers = vers,
        .proc = proc,
        .cred = .none,
        .verf = .none,
        .args = args,
    };
    call.encode(.init(&w)) catch unreachable;
    return w.buffered();
}

fn acceptStat(reply: []const u8) u32 {
    return std.mem.readInt(u32, reply[20..24], .big);
}

test "replies get the room their program bounds them to" {
    var echo: Echo = .{};
    var bounded = echo.program();
    bounded.prog = 400001;
    bounded.reply_bound = struct {
        fn bound(ptr: *anyopaque, call: rpc.Call) usize {
            _ = ptr;
            return call.args.len;
        }
    }.bound;
    const programs = [_]Program{ echo.program(), bounded };
    var call_buf: [64]u8 = undefined;
    // Unbounded programs get a record's room; bounded ones what they say,
    // up to that; status replies their own.
    try testing.expectEqual(4096, replyRoom(&programs, encodeCall(&call_buf, 400000, 1, 1, "hal\x00"), 4096));
    try testing.expectEqual(24 + 16, replyRoom(&programs, encodeCall(&call_buf, 400001, 1, 1, "perihelion\x00\x00hal\x00"), 4096));
    try testing.expectEqual(36, replyRoom(&programs, encodeCall(&call_buf, 400001, 1, 1, "perihelion\x00\x00hal\x00"), 36));
    try testing.expectEqual(max_status_reply, replyRoom(&programs, encodeCall(&call_buf, 400001, 1, 1, "hal\x00"), 4096));
    try testing.expectEqual(max_status_reply, replyRoom(&programs, encodeCall(&call_buf, 400002, 1, 1, ""), 4096));
    try testing.expectEqual(max_status_reply, replyRoom(&programs, encodeCall(&call_buf, 400000, 3, 1, ""), 4096));
    try testing.expectEqual(max_status_reply, replyRoom(&programs, "skynet", 4096));
}

test "dispatch to programs, versions, and procedures" {
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};
    const ctx: Context = .{ .io = testing.io, .from = .{ .ip4 = .loopback(0) }, .protocol = .udp };
    var call_buf: [64]u8 = undefined;
    var out: [64]u8 = undefined;

    var reply = dispatch(&programs, ctx, encodeCall(&call_buf, 400000, 1, 1, "hal\x00"), &out).?;
    try testing.expectEqual(0, acceptStat(reply));
    try testing.expectEqualStrings("hal\x00", reply[24..]);

    reply = dispatch(&programs, ctx, encodeCall(&call_buf, 400001, 1, 0, ""), &out).?;
    try testing.expectEqual(@backingInt(rpc.AcceptStat.prog_unavail), acceptStat(reply));

    reply = dispatch(&programs, ctx, encodeCall(&call_buf, 400000, 3, 0, ""), &out).?;
    try testing.expectEqual(@backingInt(rpc.AcceptStat.prog_mismatch), acceptStat(reply));
    try testing.expectEqualSlices(u8, "\x00\x00\x00\x01\x00\x00\x00\x02", reply[24..32]);

    reply = dispatch(&programs, ctx, encodeCall(&call_buf, 400000, 2, 7, ""), &out).?;
    try testing.expectEqual(@backingInt(rpc.AcceptStat.proc_unavail), acceptStat(reply));

    // The smallest `out` holds every status reply, but not these results.
    var too_small: [max_status_reply]u8 = undefined;
    reply = dispatch(&programs, ctx, encodeCall(&call_buf, 400000, 3, 0, ""), &too_small).?;
    try testing.expectEqual(@backingInt(rpc.AcceptStat.prog_mismatch), acceptStat(reply));
    try testing.expectEqual(max_status_reply, reply.len);
    reply = dispatch(&programs, ctx, encodeCall(&call_buf, 400000, 1, 1, "perihelion\x00\x00"), &too_small).?;
    try testing.expectEqual(@backingInt(rpc.AcceptStat.system_err), acceptStat(reply));
    try testing.expectEqual(3, echo.calls);
}

test "an observer sees each answered call" {
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};
    const Seen = struct {
        calls: usize = 0,
        last: Observed = undefined,
        fn observe(ptr: *anyopaque, _: Io, call: Observed) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.calls += 1;
            s.last = call;
        }
    };
    var seen: Seen = .{};
    const observer: Observer = .{ .ptr = &seen, .observe = Seen.observe };
    const ctx: Context = .{ .io = testing.io, .from = .{ .ip4 = .loopback(0) }, .protocol = .udp, .observer = &observer };
    var call_buf: [64]u8 = undefined;
    var out: [64]u8 = undefined;
    _ = dispatch(&programs, ctx, encodeCall(&call_buf, 400000, 1, 1, "art\x00"), &out).?;
    _ = dispatch(&programs, ctx, encodeCall(&call_buf, 400000, 1, 7, ""), &out).?;
    try testing.expectEqual(2, seen.calls);
    try testing.expectEqual(.proc_unavail, seen.last.reply);
    try testing.expectEqual(7, seen.last.proc);
    // Programs that don't exist never reach a handler, so aren't observed.
    _ = dispatch(&programs, ctx, encodeCall(&call_buf, 400001, 1, 0, ""), &out).?;
    try testing.expectEqual(2, seen.calls);
}

test "serve over UDP and TCP on loopback" {
    const io = testing.io;
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};

    const any: net.IpAddress = .{ .ip4 = .loopback(0) };
    const udp = try any.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer udp.close(io);
    var tcp = try any.listen(io, .{ .reuse_address = true });
    defer tcp.deinit(io);

    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, serveUdp, .{ io, testing.allocator, &programs, udp, null });
    try group.concurrent(io, serveTcp, .{ io, testing.allocator, &programs, &tcp, .{ .max_record = 4096 } });

    var call_buf: [64]u8 = undefined;
    const call = encodeCall(&call_buf, 400000, 1, 1, "art\x00");

    const client = try any.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer client.close(io);
    try client.send(io, &udp.address, call);
    var in: [128]u8 = undefined;
    const message = try client.receiveTimeout(io, &in, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try testing.expectEqualStrings("art\x00", message.data[24..]);

    const stream = try tcp.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var write_buf: [128]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try rpc.record.write(&writer.interface, call);
    try writer.interface.flush();
    var read_buf: [128]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(testing.allocator);
    try rpc.record.read(&reader.interface, testing.allocator, &reply, 4096);
    try testing.expectEqualStrings("art\x00", reply.items[24..]);
}

/// A program whose one procedure waits a while, turning a cancelation into
/// a status, as NFS's, MOUNT's, NLM's, and NSM's handlers do.
const Sleeper = struct {
    started: Io.Event = .unset,

    fn handle(ptr: *anyopaque, ctx: Context, _: rpc.Call, _: *Io.Writer) rpc.Reply {
        const s: *Sleeper = @ptrCast(@alignCast(ptr));
        s.started.set(ctx.io);
        ctx.io.sleep(.fromMilliseconds(200), .awake) catch return .system_err;
        return .success;
    }

    fn program(s: *Sleeper) Program {
        return .{ .prog = 400000, .low = 1, .high = 1, .ptr = s, .handle = handle };
    }

    /// Cancels `serving` once a call has started, and fails unless it ends
    /// soon after the call would, rather than serving on.
    fn cancelMidCall(s: *Sleeper, io: Io, serving: *Io.Future(Io.Cancelable!void)) !void {
        try s.started.wait(io);
        const Canceler = struct {
            fn run(io_: Io, f: *Io.Future(Io.Cancelable!void), done: *Io.Event) void {
                f.cancel(io_) catch {};
                done.set(io_);
            }
        };
        var done: Io.Event = .unset;
        var canceler = try io.concurrent(Canceler.run, .{ io, serving, &done });
        done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch |err| switch (err) {
            // Unrecoverable: the server would never end, nor the test.
            error.Timeout => @panic("serving went on after its cancelation"),
            error.Canceled => return error.Canceled,
        };
        canceler.await(io);
    }
};

test "UDP serving ends when canceled mid-call" {
    const io = testing.io;
    var sleeper: Sleeper = .{};
    const programs = [_]Program{sleeper.program()};
    const lo: net.IpAddress = .{ .ip4 = .loopback(0) };
    const udp = try lo.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer udp.close(io);
    var serving = try io.concurrent(serveUdp, .{ io, testing.allocator, &programs, udp, null });
    var call_buf: [64]u8 = undefined;
    const client = try lo.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer client.close(io);
    try client.send(io, &udp.address, encodeCall(&call_buf, 400000, 1, 1, ""));
    try sleeper.cancelMidCall(io, &serving);
}

test "a call answered without a task to spare ends when canceled mid-call" {
    // One task at most: the connection's, so its calls are answered inline.
    var threaded: Io.Threaded = .init(testing.allocator, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    const io = threaded.io();
    var sleeper: Sleeper = .{};
    const programs = [_]Program{sleeper.program()};
    const pair = try testPair();
    defer pair[1].close(io);
    var pool: Pool = .{};
    var serving = try io.concurrent(serveConnection, .{ io, testing.allocator, &programs, pair[0], .{ .max_record = 4096, .pool = &pool } });
    var write_buf: [128]u8 = undefined;
    var writer = pair[1].writer(io, &write_buf);
    var call_buf: [64]u8 = undefined;
    try rpc.record.write(&writer.interface, encodeCall(&call_buf, 400000, 1, 1, ""));
    try writer.interface.flush();
    // The canceler needs a task of its own, so the limit rises once the
    // call is being answered, inline, and nothing else asks for a task.
    try sleeper.started.wait(io);
    threaded.concurrent_limit = .unlimited;
    try sleeper.cancelMidCall(io, &serving);
}

/// Serves UDP once `gate` is set, so a test can arm its allocator first.
fn gatedUdp(gate: *Io.Event, io: Io, gpa: std.mem.Allocator, programs: []const Program, socket: net.Socket) Io.Cancelable!void {
    try gate.wait(io);
    return serveUdp(io, gpa, programs, socket, null);
}

test "an allocator swallowing a cancelation doesn't keep UDP serving" {
    const io = testing.io;
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};
    const lo: net.IpAddress = .{ .ip4 = .loopback(0) };
    const udp = try lo.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer udp.close(io);
    var swallowing: uncancelable.Swallowing = .{ .io = io, .child = testing.allocator };
    var gate: Io.Event = .unset;
    var serving = try io.concurrent(gatedUdp, .{ &gate, io, swallowing.allocator(), &programs, udp });
    var canceler = try swallowing.cancelWhenEntered(&serving);
    // Its buffer's allocation swallows.
    gate.set(io);
    try swallowing.expectEnded(&canceler);
}

/// Serves a connection once `gate` is set, so a test can arm its allocator
/// first.
fn gatedConnection(gate: *Io.Event, io: Io, gpa: std.mem.Allocator, programs: []const Program, stream: net.Stream, options: ConnectionOptions) Io.Cancelable!void {
    gate.wait(io) catch |err| {
        stream.close(io);
        return err;
    };
    return serveConnection(io, gpa, programs, stream, options);
}

test "an allocator swallowing a cancelation doesn't keep a connection served" {
    const io = testing.io;
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};
    const pair = try testPair();
    defer pair[1].close(io);
    var pool: Pool = .{};
    var swallowing: uncancelable.Swallowing = .{ .io = io, .child = testing.allocator };
    var gate: Io.Event = .unset;
    var serving = try io.concurrent(gatedConnection, .{ &gate, io, swallowing.allocator(), &programs, pair[0], .{ .max_record = 4096, .pool = &pool } });
    var canceler = try swallowing.cancelWhenEntered(&serving);
    // Its slots' allocation swallows.
    gate.set(io);
    try swallowing.expectEnded(&canceler);
}

test "an allocator swallowing a cancelation as a connection's task starts doesn't keep TCP accepting" {
    var swallowing: uncancelable.Swallowing = .{ .child = testing.allocator };
    var threaded: Io.Threaded = .init(swallowing.allocator(), .{});
    defer threaded.deinit();
    const io = threaded.io();
    swallowing.io = io;
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};
    const lo: net.IpAddress = .{ .ip4 = .loopback(0) };
    var tcp = try lo.listen(io, .{ .reuse_address = true });
    defer tcp.deinit(io);
    var pool: Pool = .{};
    var serving = try io.concurrent(serveTcp, .{ io, testing.allocator, &programs, &tcp, .{ .max_record = 4096, .pool = &pool } });
    var canceler = try swallowing.cancelWhenEntered(&serving);
    // `std.Io`'s allocation of the connection's task swallows.
    const stream = try tcp.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    try swallowing.expectEnded(&canceler);
}

test "an allocator swallowing a cancelation as a call's task starts doesn't keep a connection reading" {
    var swallowing: uncancelable.Swallowing = .{ .child = testing.allocator };
    var threaded: Io.Threaded = .init(swallowing.allocator(), .{});
    defer threaded.deinit();
    const io = threaded.io();
    swallowing.io = io;
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};
    const pair = try testPair();
    defer pair[1].close(io);
    var pool: Pool = .{};
    var serving = try io.concurrent(serveConnection, .{ io, testing.allocator, &programs, pair[0], .{ .max_record = 4096, .pool = &pool } });
    var canceler = try swallowing.cancelWhenEntered(&serving);
    // `std.Io`'s allocation of the call's task swallows.
    var write_buf: [128]u8 = undefined;
    var writer = pair[1].writer(io, &write_buf);
    var call_buf: [64]u8 = undefined;
    try rpc.record.write(&writer.interface, encodeCall(&call_buf, 400000, 1, 0, ""));
    try writer.interface.flush();
    try swallowing.expectEnded(&canceler);
}

/// A connected pair of Unix stream sockets, as `Stream`s.
fn testPair() ![2]net.Stream {
    return testPairFrom(.{ .ip4 = .unspecified(0) });
}

/// A connected pair of Unix stream sockets, as `Stream`s whose peer is
/// `address`.
fn testPairFrom(address: net.IpAddress) ![2]net.Stream {
    var fds: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPair;
    var pair: [2]net.Stream = undefined;
    for (&pair, fds) |*s, fd| s.* = .{ .socket = .{ .handle = fd, .address = address } };
    return pair;
}

fn testAddress(text: []const u8) net.IpAddress {
    return net.IpAddress.parse(text, 0) catch unreachable;
}

/// Waits up to 5 s for the server to close `stream`'s other end, failing
/// on any byte.
fn expectClosed(stream: net.Stream) !void {
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
    var byte: [1]u8 = undefined;
    var data: [1][]u8 = .{&byte};
    const closed = try testing.io.operateTimeout(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &data } }, timeout);
    try testing.expectEqual(0, (try closed.net_read).data_len);
}

/// Sends `call` on `stream` and reads its reply into `reply`.
fn roundTrip(stream: net.Stream, call: []const u8, reply: *std.ArrayList(u8)) !void {
    const io = testing.io;
    var write_buf: [128]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try rpc.record.write(&writer.interface, call);
    try writer.interface.flush();
    var read_buf: [128]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    try rpc.record.read(&reader.interface, testing.allocator, reply, 4096);
}

test "records announced but not sent hold no pool bytes" {
    const io = testing.io;
    testing.log_level = .err; // the closings are logged
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};
    // Scaled down: room for 16 records, as 256 MiB is for 1 MiB ones.
    const max_record: usize = 64 * 1024;
    var pool: Pool = .{ .max_bytes = 16 * max_record };
    const options: ConnectionOptions = .{ .max_record = max_record, .pool = &pool };
    var group: Io.Group = .init;
    defer group.cancel(io);
    // Strangers, each announcing a large fragment and sending no more.
    var strangers: [17]net.Stream = undefined;
    for (&strangers, 0..) |*s, i| {
        var text_buf: [16]u8 = undefined;
        const pair = try testPairFrom(testAddress(try std.fmt.bufPrint(&text_buf, "10.0.0.{d}", .{i + 1})));
        s.* = pair[1];
        try group.concurrent(io, serveConnection, .{ io, testing.allocator, &programs, pair[0], options });
        var header: [4]u8 = undefined;
        std.mem.writeInt(u32, &header, @intCast(max_record - 8), .big);
        var write_buf: [16]u8 = undefined;
        var writer = s.writer(io, &write_buf);
        try writer.interface.writeAll(&header);
        try writer.interface.flush();
    }
    defer for (strangers) |s| s.close(io);
    try io.sleep(.fromMilliseconds(100), .awake);
    try testing.expectEqual(0, @atomicLoad(usize, &pool.held, .monotonic));

    // So a client's call is answered.
    const client = try testPairFrom(testAddress("10.0.1.1"));
    defer client[1].close(io);
    try group.concurrent(io, serveConnection, .{ io, testing.allocator, &programs, client[0], options });
    var call_buf: [64]u8 = undefined;
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(testing.allocator);
    try roundTrip(client[1], encodeCall(&call_buf, 400000, 1, 1, "art\x00"), &reply);
    try testing.expectEqualStrings("art\x00", reply.items[24..]);
}

test "a record whose next bytes don't come is closed, as is a silent connection" {
    const io = testing.io;
    testing.log_level = .err; // the closings are logged
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};
    var pool: Pool = .{};
    const options: ConnectionOptions = .{ .max_record = 64 * 1024, .record_timeout = .fromMilliseconds(100), .pool = &pool };
    var group: Io.Group = .init;
    defer group.cancel(io);

    const silent = try testPair();
    defer silent[1].close(io);
    try group.concurrent(io, serveConnection, .{ io, testing.allocator, &programs, silent[0], options });

    // A call answered, then part of a record.
    const partial = try testPair();
    defer partial[1].close(io);
    try group.concurrent(io, serveConnection, .{ io, testing.allocator, &programs, partial[0], options });
    var call_buf: [64]u8 = undefined;
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(testing.allocator);
    // Between records, the deadline doesn't apply.
    try roundTrip(partial[1], encodeCall(&call_buf, 400000, 1, 1, "art\x00"), &reply);
    try io.sleep(.fromMilliseconds(200), .awake);
    try roundTrip(partial[1], encodeCall(&call_buf, 400000, 1, 1, "art\x00"), &reply);
    var write_buf: [64]u8 = undefined;
    var writer = partial[1].writer(io, &write_buf);
    try writer.interface.writeInt(u32, rpc.record.last_fragment | 32 * 1024, .big);
    try writer.interface.splatByteAll('x', 8 * 1024);
    try writer.interface.flush();

    try expectClosed(silent[1]);
    try expectClosed(partial[1]);
    group.await(io) catch {};
    try testing.expectEqual(0, pool.held);
    try testing.expectEqual(0, pool.open);
}

test "connections from one address are capped, IPv6 by /64" {
    const io = testing.io;
    testing.log_level = .err; // the refusals are logged
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};
    var pool: Pool = .{ .max_connections_per_address = 1 };
    const options: ConnectionOptions = .{ .max_record = 4096, .pool = &pool };
    var group: Io.Group = .init;
    defer group.cancel(io);
    var call_buf: [64]u8 = undefined;
    const call = encodeCall(&call_buf, 400000, 1, 1, "art\x00");
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(testing.allocator);

    // Each first connection is served, and stays open.
    var firsts: [2]net.Stream = undefined;
    defer for (firsts) |s| s.close(io);
    for (&firsts, [_][]const u8{ "10.0.0.1", "2001:db8::1" }) |*s, text| {
        const pair = try testPairFrom(testAddress(text));
        s.* = pair[1];
        try group.concurrent(io, serveConnection, .{ io, testing.allocator, &programs, pair[0], options });
        try roundTrip(s.*, call, &reply);
    }
    // Others from the same addresses are closed unserved; another isn't.
    for ([_][]const u8{ "::ffff:10.0.0.1", "2001:db8::2", "10.0.0.2" }, [_]bool{ false, false, true }) |text, served| {
        const pair = try testPairFrom(testAddress(text));
        defer pair[1].close(io);
        try group.concurrent(io, serveConnection, .{ io, testing.allocator, &programs, pair[0], options });
        if (served) try roundTrip(pair[1], call, &reply) else try expectClosed(pair[1]);
    }
}

test "calls from one address wait for its room, not others'" {
    const io = testing.io;
    // Procedure 1 waits briefly for procedure 2, which, from the same
    // address, can't run until 1 returns its buffers.
    const Gate = struct {
        open: Io.Event = .unset,

        fn handle(ptr: *anyopaque, ctx: Context, call: rpc.Call, results: *Io.Writer) rpc.Reply {
            _ = results;
            const gate: *@This() = @ptrCast(@alignCast(ptr));
            switch (call.proc) {
                1 => gate.open.waitTimeout(ctx.io, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }) catch return .system_err,
                2 => gate.open.set(ctx.io),
                else => return .proc_unavail,
            }
            return .success;
        }
    };
    for ([_][]const u8{ "10.0.0.1", "10.0.0.2" }, [_]rpc.AcceptStat{ .system_err, .success }) |second, stat| {
        var gate: Gate = .{};
        const programs = [_]Program{.{ .prog = 400000, .low = 1, .high = 1, .ptr = &gate, .handle = Gate.handle }};
        var pool: Pool = .{ .max_bytes_per_address = 4096 };
        const options: ConnectionOptions = .{ .max_record = 4096, .pool = &pool };
        var group: Io.Group = .init;
        defer group.cancel(io);
        var streams: [2]net.Stream = undefined;
        defer for (streams) |s| s.close(io);
        for (&streams, [_][]const u8{ "10.0.0.1", second }) |*s, text| {
            const pair = try testPairFrom(testAddress(text));
            s.* = pair[1];
            try group.concurrent(io, serveConnection, .{ io, testing.allocator, &programs, pair[0], options });
        }
        var call_buf: [64]u8 = undefined;
        var write_buf: [128]u8 = undefined;
        var writer = streams[0].writer(io, &write_buf);
        try rpc.record.write(&writer.interface, encodeCall(&call_buf, 400000, 1, 1, ""));
        try writer.interface.flush();
        try io.sleep(.fromMilliseconds(20), .awake);
        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(testing.allocator);
        try roundTrip(streams[1], encodeCall(&call_buf, 400000, 1, 2, ""), &reply);
        var read_buf: [128]u8 = undefined;
        var reader = streams[0].reader(io, &read_buf);
        try rpc.record.read(&reader.interface, testing.allocator, &reply, 4096);
        try testing.expectEqual(@backingInt(stat), acceptStat(reply.items));
    }
}

test "a connection answers calls concurrently, replies matched by XID" {
    const io = testing.io;
    // Procedure 1 waits for procedure 2, so answering one call at a time
    // would time out.
    const Gate = struct {
        open: Io.Event = .unset,

        fn handle(ptr: *anyopaque, ctx: Context, call: rpc.Call, results: *Io.Writer) rpc.Reply {
            _ = results;
            const gate: *@This() = @ptrCast(@alignCast(ptr));
            switch (call.proc) {
                1 => gate.open.waitTimeout(ctx.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch return .system_err,
                2 => gate.open.set(ctx.io),
                else => return .proc_unavail,
            }
            return .success;
        }
    };
    var gate: Gate = .{};
    const programs = [_]Program{.{ .prog = 400000, .low = 1, .high = 1, .ptr = &gate, .handle = Gate.handle }};
    const pair = try testPair();
    defer pair[1].close(io);
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, serveConnection, .{ io, testing.allocator, &programs, pair[0], .{ .max_record = 4096 } });

    var write_buf: [128]u8 = undefined;
    var writer = pair[1].writer(io, &write_buf);
    for ([_]u32{ 1, 2 }) |proc| {
        var call_buf: [64]u8 = undefined;
        var w: Io.Writer = .fixed(&call_buf);
        const call: rpc.Call = .{ .xid = 10 + proc, .prog = 400000, .vers = 1, .proc = proc, .cred = .none, .verf = .none, .args = &.{} };
        try call.encode(.init(&w));
        try rpc.record.write(&writer.interface, w.buffered());
        try writer.interface.flush();
    }
    var read_buf: [128]u8 = undefined;
    var reader = pair[1].reader(io, &read_buf);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(testing.allocator);
    // Both succeed, in whichever order they finish.
    var seen: [2]bool = @splat(false);
    for (0..2) |_| {
        try rpc.record.read(&reader.interface, testing.allocator, &reply, 4096);
        const xid = std.mem.readInt(u32, reply.items[0..4], .big);
        try testing.expect(xid == 11 or xid == 12);
        try testing.expect(!seen[xid - 11]);
        seen[xid - 11] = true;
        try testing.expectEqual(0, acceptStat(reply.items));
    }
}

test "an idle connection holds no call buffers" {
    const io = testing.io;
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};
    var counting: testing.FailingAllocator = .init(testing.allocator, .{});
    const pair = try testPair();
    defer pair[1].close(io);
    var pool: Pool = .{};
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, serveConnection, .{ io, counting.allocator(), &programs, pair[0], .{ .pool = &pool } });

    try io.sleep(.fromMilliseconds(50), .awake);
    try testing.expect(counting.allocated_bytes - counting.freed_bytes < 64 * 1024);

    // A call takes buffers for its time only, but a small record buffer.
    var write_buf: [128]u8 = undefined;
    var writer = pair[1].writer(io, &write_buf);
    var call_buf: [64]u8 = undefined;
    try rpc.record.write(&writer.interface, encodeCall(&call_buf, 400000, 1, 1, "art\x00"));
    try writer.interface.flush();
    var read_buf: [128]u8 = undefined;
    var reader = pair[1].reader(io, &read_buf);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(testing.allocator);
    try rpc.record.read(&reader.interface, testing.allocator, &reply, 4096);
    try testing.expectEqualStrings("art\x00", reply.items[24..]);
    for (0..100) |_| {
        if (@atomicLoad(usize, &pool.held, .monotonic) == 0) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.StillHeld;
    try testing.expect(counting.allocated_bytes - counting.freed_bytes < 64 * 1024);
}

test "calls wait for room in their pool" {
    const io = testing.io;
    // Procedure 1 waits briefly for procedure 2, which can't run until 1
    // returns its buffers.
    const Gate = struct {
        open: Io.Event = .unset,

        fn handle(ptr: *anyopaque, ctx: Context, call: rpc.Call, results: *Io.Writer) rpc.Reply {
            _ = results;
            const gate: *@This() = @ptrCast(@alignCast(ptr));
            switch (call.proc) {
                1 => gate.open.waitTimeout(ctx.io, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch return .system_err,
                2 => gate.open.set(ctx.io),
                else => return .proc_unavail,
            }
            return .success;
        }
    };
    var gate: Gate = .{};
    const programs = [_]Program{.{ .prog = 400000, .low = 1, .high = 1, .ptr = &gate, .handle = Gate.handle }};
    const pair = try testPair();
    defer pair[1].close(io);
    var pool: Pool = .{ .max_bytes = 4096 };
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, serveConnection, .{ io, testing.allocator, &programs, pair[0], .{ .max_record = 4096, .pool = &pool } });

    var write_buf: [128]u8 = undefined;
    var writer = pair[1].writer(io, &write_buf);
    for ([_]u32{ 1, 2 }) |proc| {
        var call_buf: [64]u8 = undefined;
        var w: Io.Writer = .fixed(&call_buf);
        const call: rpc.Call = .{ .xid = 10 + proc, .prog = 400000, .vers = 1, .proc = proc, .cred = .none, .verf = .none, .args = &.{} };
        try call.encode(.init(&w));
        try rpc.record.write(&writer.interface, w.buffered());
        try writer.interface.flush();
        // Procedure 2 goes only once 1 holds its reply buffer, so 2 is the
        // one that waits, whichever call's task would run first.
        if (proc == 1) for (0..1000) |_| {
            try pool.mutex.lock(io);
            const held = pool.held;
            pool.mutex.unlock(io);
            if (held >= 4096) break;
            try io.sleep(.fromMilliseconds(1), .awake);
        } else return error.TestUnexpectedResult;
    }
    var read_buf: [128]u8 = undefined;
    var reader = pair[1].reader(io, &read_buf);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(testing.allocator);
    try rpc.record.read(&reader.interface, testing.allocator, &reply, 4096);
    try testing.expectEqual(11, std.mem.readInt(u32, reply.items[0..4], .big));
    try testing.expectEqual(@backingInt(rpc.AcceptStat.system_err), acceptStat(reply.items));
    try rpc.record.read(&reader.interface, testing.allocator, &reply, 4096);
    try testing.expectEqual(12, std.mem.readInt(u32, reply.items[0..4], .big));
}

test "a peer that stops reading replies is closed" {
    const io = testing.io;
    testing.log_level = .err; // the closing is logged
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};
    const pair = try testPair();
    defer pair[1].close(io);
    var pool: Pool = .{};
    const options: ConnectionOptions = .{ .max_record = 64 * 1024, .write_timeout = .fromMilliseconds(200), .pool = &pool };
    var served = try io.concurrent(serveConnection, .{ io, testing.allocator, &programs, pair[0], options });
    defer served.cancel(io) catch {};

    // Large echoes, never read, until the connection is closed.
    const args = try testing.allocator.alloc(u8, 60 * 1024);
    defer testing.allocator.free(args);
    @memset(args, 'x');
    const call_buf = try testing.allocator.alloc(u8, 61 * 1024);
    defer testing.allocator.free(call_buf);
    const call = encodeCall(call_buf, 400000, 1, 1, args);
    var write_buf: [1024]u8 = undefined;
    var writer = pair[1].writer(io, &write_buf);
    while (true) {
        rpc.record.write(&writer.interface, call) catch break;
        writer.interface.flush() catch break;
    }
    try served.await(io);
    try testing.expectEqual(0, pool.held);
}

test "an idle connection is closed" {
    const io = testing.io;
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};
    const pair = try testPair();
    defer pair[1].close(io);
    var pool: Pool = .{};
    const options: ConnectionOptions = .{ .max_record = 4096, .idle_timeout = .fromMilliseconds(100), .pool = &pool };
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, serveConnection, .{ io, testing.allocator, &programs, pair[0], options });

    // A call answered, then nothing: the server closes its end.
    var write_buf: [128]u8 = undefined;
    var writer = pair[1].writer(io, &write_buf);
    var call_buf: [64]u8 = undefined;
    try rpc.record.write(&writer.interface, encodeCall(&call_buf, 400000, 1, 1, "art\x00"));
    try writer.interface.flush();
    var read_buf: [128]u8 = undefined;
    var reader = pair[1].reader(io, &read_buf);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(testing.allocator);
    try rpc.record.read(&reader.interface, testing.allocator, &reply, 4096);
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
    var byte: [1]u8 = undefined;
    var data: [1][]u8 = .{&byte};
    const closed = try io.operateTimeout(.{ .net_read = .{ .socket_handle = pair[1].socket.handle, .data = &data } }, timeout);
    try testing.expectEqual(0, (try closed.net_read).data_len);
}

test "listeners sharing a pool share its connection cap" {
    const io = testing.io;
    testing.log_level = .err; // the refusal is logged
    var echo: Echo = .{};
    const programs = [_]Program{echo.program()};
    const any: net.IpAddress = .{ .ip4 = .loopback(0) };
    var first = try any.listen(io, .{ .reuse_address = true });
    defer first.deinit(io);
    var second = try any.listen(io, .{ .reuse_address = true });
    defer second.deinit(io);
    var pool: Pool = .{ .max_connections = 1 };
    var group: Io.Group = .init;
    defer group.cancel(io);
    for ([_]*net.Server{ &first, &second }) |l| {
        try group.concurrent(io, serveTcp, .{ io, testing.allocator, &programs, l, .{ .max_record = 4096, .pool = &pool } });
    }

    var call_buf: [64]u8 = undefined;
    const call = encodeCall(&call_buf, 400000, 1, 1, "art\x00");
    // The first is answered, and stays open, so the second is refused.
    var replies: [2]?usize = undefined;
    var streams: [2]net.Stream = undefined;
    defer for (streams) |s| s.close(io);
    for ([_]*net.Server{ &first, &second }, &streams, &replies) |l, *stream, *r| {
        stream.* = try l.socket.address.connect(io, .{ .mode = .stream });
        const s = stream.*;
        var write_buf: [128]u8 = undefined;
        var writer = s.writer(io, &write_buf);
        try rpc.record.write(&writer.interface, call);
        try writer.interface.flush();
        var read_buf: [128]u8 = undefined;
        var reader = s.reader(io, &read_buf);
        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(testing.allocator);
        r.* = if (rpc.record.read(&reader.interface, testing.allocator, &reply, 4096)) reply.items.len else |_| null;
    }
    try testing.expectEqual(28, replies[0]);
    try testing.expectEqual(null, replies[1]);
}
