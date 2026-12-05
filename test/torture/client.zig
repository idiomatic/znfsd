//! znfst's client: ONC RPC over TCP (record marking) and UDP, AUTH_SYS,
//! and the arguments and results of NFS v3, MOUNT v3, NLM v4, and NSM v1.
//!
//! It shares only XDR and RPC with the server (`wire`, libnfsd's
//! [wire.zig](../../src/libnfsd/wire.zig)); the programs' numbers and
//! layouts below are copied from the RFCs, not from the server, so a
//! wrong constant on either side shows as a failure rather than agreeing
//! with itself.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const wire = @import("wire");
const xdr = wire.xdr;
const rpc = wire.rpc;

pub const Decoder = xdr.Decoder;

// ---------------------------------------------------------------- constants

/// Program numbers and versions (RFC 1813, appendix I; the Open Group's
/// XNFS for NLM v4 and NSM).
pub const Program = enum(u32) {
    nfs = 100003,
    mount = 100005,
    nlm = 100021,
    nsm = 100024,

    pub fn version(p: Program) u32 {
        return switch (p) {
            .nfs => 3,
            .mount => 3,
            .nlm => 4,
            .nsm => 1,
        };
    }
};

/// NFS v3 procedures (RFC 1813, section 3).
pub const NfsProc = enum(u32) {
    null = 0,
    getattr = 1,
    setattr = 2,
    lookup = 3,
    access = 4,
    readlink = 5,
    read = 6,
    write = 7,
    create = 8,
    mkdir = 9,
    symlink = 10,
    mknod = 11,
    remove = 12,
    rmdir = 13,
    rename = 14,
    link = 15,
    readdir = 16,
    readdirplus = 17,
    fsstat = 18,
    fsinfo = 19,
    pathconf = 20,
    commit = 21,
};

/// nfsstat3 (RFC 1813, section 2.6).
pub const Status = enum(u32) {
    ok = 0,
    perm = 1,
    noent = 2,
    io = 5,
    nxio = 6,
    acces = 13,
    exist = 17,
    xdev = 18,
    nodev = 19,
    notdir = 20,
    isdir = 21,
    inval = 22,
    fbig = 27,
    nospc = 28,
    rofs = 30,
    mlink = 31,
    nametoolong = 63,
    notempty = 66,
    dquot = 69,
    stale = 70,
    remote = 71,
    badhandle = 10001,
    not_sync = 10002,
    bad_cookie = 10003,
    notsupp = 10004,
    toosmall = 10005,
    serverfault = 10006,
    badtype = 10007,
    jukebox = 10008,
    _,
};

/// ftype3.
pub const Ftype = enum(u32) { reg = 1, dir = 2, blk = 3, chr = 4, lnk = 5, sock = 6, fifo = 7, _ };

/// stable_how.
pub const Stable = enum(u32) { unstable = 0, data_sync = 1, file_sync = 2, _ };

/// ACCESS3 bits.
pub const access = struct {
    pub const read: u32 = 0x01;
    pub const lookup: u32 = 0x02;
    pub const modify: u32 = 0x04;
    pub const extend: u32 = 0x08;
    pub const delete: u32 = 0x10;
    pub const execute: u32 = 0x20;
};

/// FSINFO properties.
pub const fsf = struct {
    pub const link: u32 = 0x0001;
    pub const symlink: u32 = 0x0002;
    pub const homogeneous: u32 = 0x0008;
    pub const cansettime: u32 = 0x0010;
};

/// MOUNT v3 procedures and mountstat3 (RFC 1813, appendix I).
pub const MountProc = enum(u32) { null = 0, mnt = 1, dump = 2, umnt = 3, umntall = 4, @"export" = 5 };
pub const MountStatus = enum(u32) {
    ok = 0,
    perm = 1,
    noent = 2,
    io = 5,
    acces = 13,
    notdir = 20,
    inval = 22,
    nametoolong = 63,
    notsupp = 10004,
    serverfault = 10006,
    _,
};
/// MNTPATHLEN.
pub const mnt_path_len = 1024;

/// NLM v4 procedures and nlm4_stats.
pub const NlmProc = enum(u32) {
    null = 0,
    @"test" = 1,
    lock = 2,
    cancel = 3,
    unlock = 4,
    granted = 5,
    share = 20,
    unshare = 21,
    nm_lock = 22,
    free_all = 23,
};
pub const NlmStat = enum(u32) {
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
    _,
};

/// NSM v1 procedures; res_stat is 0 (STAT_SUCC) or 1 (STAT_FAIL).
pub const NsmProc = enum(u32) { null = 0, stat = 1, mon = 2, unmon = 3, unmon_all = 4, simu_crash = 5, notify = 6 };

/// The name of `v` in `E`, or its number.
pub fn name(comptime E: type, v: u32, buf: []u8) []const u8 {
    if (std.enums.fromInt(E, v)) |e| {
        if (std.enums.tagName(E, e)) |n| return n;
    }
    return std.fmt.bufPrint(buf, "{d}", .{v}) catch "?";
}

// ---------------------------------------------------------------- encoding

/// Arguments being encoded, growing as needed.
pub const Args = struct {
    w: Io.Writer.Allocating,

    pub fn init(gpa: Allocator) Args {
        return .{ .w = .init(gpa) };
    }
    pub fn deinit(a: *Args) void {
        a.w.deinit();
    }
    pub fn bytes(a: *Args) []const u8 {
        return a.w.written();
    }
    fn e(a: *Args) xdr.Encoder {
        return .init(&a.w.writer);
    }
    pub fn u32_(a: *Args, v: u32) !void {
        try a.e().u32_(v);
    }
    pub fn i32_(a: *Args, v: i32) !void {
        try a.e().i32_(v);
    }
    pub fn u64_(a: *Args, v: u64) !void {
        try a.e().u64_(v);
    }
    pub fn boolean(a: *Args, v: bool) !void {
        try a.e().boolean(v);
    }
    pub fn opaque_(a: *Args, v: []const u8) !void {
        try a.e().opaque_(v);
    }
    pub fn fixed(a: *Args, v: []const u8) !void {
        try a.e().fixedOpaque(v);
    }
    pub fn string(a: *Args, v: []const u8) !void {
        try a.e().string(v);
    }
    /// sattr3.
    pub fn sattr(a: *Args, s: Sattr) !void {
        inline for (.{ s.mode, s.uid, s.gid }) |f| {
            try a.boolean(f != null);
            if (f) |v| try a.u32_(v);
        }
        try a.boolean(s.size != null);
        if (s.size) |v| try a.u64_(v);
        inline for (.{ s.atime, s.mtime }) |t| switch (t) {
            .dont => try a.u32_(0),
            .server => try a.u32_(1),
            .client => |c| {
                try a.u32_(2);
                try a.u32_(c.sec);
                try a.u32_(c.nsec);
            },
        };
    }
};

pub const Time = struct { sec: u32, nsec: u32 };

pub const SetTime = union(enum) { dont, server, client: Time };

pub const Sattr = struct {
    mode: ?u32 = null,
    uid: ?u32 = null,
    gid: ?u32 = null,
    size: ?u64 = null,
    atime: SetTime = .dont,
    mtime: SetTime = .dont,
};

/// AUTH_SYS credentials; null in a call means AUTH_NONE.
pub const Cred = struct {
    uid: u32,
    gid: u32,
    gids: []const u32 = &.{},
    machine: []const u8 = "znfst",
};

// ---------------------------------------------------------------- replies

/// A reply, owned: its header decoded, its results a slice of `raw`.
pub const Reply = struct {
    gpa: Allocator,
    raw: []u8,
    xid: u32,
    outcome: Outcome,
    /// The procedure's results, after an accepted SUCCESS.
    results: []const u8 = &.{},

    pub const Outcome = union(enum) {
        success,
        prog_unavail,
        prog_mismatch: rpc.Range,
        proc_unavail,
        garbage_args,
        system_err,
        rpc_mismatch: rpc.Range,
        auth_error: u32,
    };

    pub fn deinit(r: Reply) void {
        r.gpa.free(r.raw);
    }

    pub fn decoder(r: Reply) Decoder {
        return .init(r.results);
    }

    /// Decodes a reply message (RFC 5531, section 9).
    pub fn parse(gpa: Allocator, raw: []u8) error{BadReply}!Reply {
        var d: Decoder = .init(raw);
        const xid = d.u32_() catch return error.BadReply;
        if ((d.u32_() catch return error.BadReply) != 1) return error.BadReply;
        var r: Reply = .{ .gpa = gpa, .raw = raw, .xid = xid, .outcome = .success };
        switch (d.u32_() catch return error.BadReply) {
            0 => {
                _ = d.u32_() catch return error.BadReply; // verifier flavor
                _ = d.opaque_(400) catch return error.BadReply;
                r.outcome = switch (d.u32_() catch return error.BadReply) {
                    0 => .success,
                    1 => .prog_unavail,
                    2 => .{ .prog_mismatch = .{ .low = d.u32_() catch return error.BadReply, .high = d.u32_() catch return error.BadReply } },
                    3 => .proc_unavail,
                    4 => .garbage_args,
                    5 => .system_err,
                    else => return error.BadReply,
                };
                r.results = d.rest();
            },
            1 => r.outcome = switch (d.u32_() catch return error.BadReply) {
                0 => .{ .rpc_mismatch = .{ .low = d.u32_() catch return error.BadReply, .high = d.u32_() catch return error.BadReply } },
                1 => .{ .auth_error = d.u32_() catch return error.BadReply },
                else => return error.BadReply,
            },
            else => return error.BadReply,
        }
        return r;
    }
};

/// Encodes a call message: header, credentials, and `args`.
pub fn encodeCall(gpa: Allocator, xid: u32, prog: u32, vers: u32, proc: u32, cred: ?Cred, args: []const u8) ![]u8 {
    var body_buf: [512]u8 = undefined;
    var body_w: Io.Writer = .fixed(&body_buf);
    var auth: rpc.OpaqueAuth = .none;
    if (cred) |c| {
        var a: rpc.AuthSys = .{ .stamp = 0, .machine_name = c.machine, .uid = c.uid, .gid = c.gid };
        try a.setGids(c.gids);
        try a.encode(.init(&body_w));
        auth = .{ .flavor = .sys, .body = body_w.buffered() };
    }
    const call: rpc.Call = .{ .xid = xid, .prog = prog, .vers = vers, .proc = proc, .cred = auth, .verf = .none, .args = args };
    var w: Io.Writer.Allocating = .init(gpa);
    errdefer w.deinit();
    try call.encode(.init(&w.writer));
    return w.toOwnedSlice();
}

// ---------------------------------------------------------------- transport

pub const Error = error{ Timeout, ConnectionClosed, BadReply, OutOfMemory, RecordTooLong } || Io.Writer.Error;

/// The largest reply record read; the server's records are at most 1 MiB
/// and 4 KiB.
pub const max_reply = 2 * 1024 * 1024;

/// One line of a connection's history, shown when a test fails.
const Note = struct { line: [96]u8, len: u8 };
const notes_kept = 24;

/// A TCP connection carrying records (RFC 5531, section 11).
pub const Conn = struct {
    gpa: Allocator,
    io: Io,
    stream: net.Stream,
    reader: net.Stream.Reader,
    rbuf: [64 * 1024]u8 = undefined,
    timeout_ms: i32,
    /// The program calls go to unless named.
    program: Program,
    cred: ?Cred,
    next_xid: u32,
    notes: [notes_kept]Note = undefined,
    note_count: usize = 0,
    label: []const u8,

    pub fn connect(gpa: Allocator, io: Io, addr: net.IpAddress, program: Program, cred: ?Cred, timeout_ms: u32, label: []const u8) !*Conn {
        const c = try gpa.create(Conn);
        errdefer gpa.destroy(c);
        const stream = try addr.connect(io, .{ .mode = .stream });
        errdefer stream.close(io);
        var seed: [4]u8 = undefined;
        io.random(&seed);
        c.* = .{
            .gpa = gpa,
            .io = io,
            .stream = stream,
            .reader = undefined,
            .timeout_ms = @intCast(@min(timeout_ms, std.math.maxInt(i31))),
            .program = program,
            .cred = cred,
            .next_xid = std.mem.readInt(u32, &seed, .little),
            .label = label,
        };
        c.reader = stream.reader(io, &c.rbuf);
        return c;
    }

    pub fn deinit(c: *Conn) void {
        c.stream.close(c.io);
        c.gpa.destroy(c);
    }

    pub fn note(c: *Conn, comptime f: []const u8, args: anytype) void {
        var n: Note = undefined;
        const s = std.fmt.bufPrint(&n.line, f, args) catch n.line[0..n.line.len];
        n.len = @intCast(s.len);
        if (c.note_count == notes_kept) {
            std.mem.copyForwards(Note, c.notes[0 .. notes_kept - 1], c.notes[1..]);
            c.note_count -= 1;
        }
        c.notes[c.note_count] = n;
        c.note_count += 1;
    }

    pub fn writeTrace(c: *const Conn, w: *Io.Writer) !void {
        for (c.notes[0..c.note_count]) |n| try w.print("    {s}\n", .{n.line[0..n.len]});
    }

    /// Sends bytes as they are, with no record marking.
    pub fn sendBytes(c: *Conn, data: []const u8) !void {
        var wbuf: [4096]u8 = undefined;
        var w = c.stream.writer(c.io, &wbuf);
        try w.interface.writeAll(data);
        try w.interface.flush();
    }

    /// Sends `payload` as one record of a single fragment.
    pub fn sendRecord(c: *Conn, payload: []const u8) !void {
        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u32, &hdr, 0x8000_0000 | @as(u32, @intCast(payload.len)), .big);
        var wbuf: [4096]u8 = undefined;
        var w = c.stream.writer(c.io, &wbuf);
        try w.interface.writeAll(&hdr);
        try w.interface.writeAll(payload);
        try w.interface.flush();
    }

    /// Waits for bytes; false on timeout.
    fn waitReadable(c: *Conn, timeout_ms: i32) error{ConnectionClosed}!bool {
        var fds = [_]std.posix.pollfd{.{ .fd = c.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, timeout_ms) catch return error.ConnectionClosed;
        return ready != 0;
    }

    /// Reads `buf` in full, waiting at most `timeout_ms` for each part.
    /// (A socket timeout would make reads fail with EAGAIN, which the
    /// standard library treats as a bug.)
    fn readAll(c: *Conn, buf: []u8, timeout_ms: i32) Error!void {
        var got: usize = 0;
        const r = &c.reader.interface;
        while (got < buf.len) {
            if (r.bufferedLen() == 0) {
                if (!try c.waitReadable(timeout_ms)) return error.Timeout;
                r.fillMore() catch return error.ConnectionClosed;
                continue;
            }
            const avail = r.buffered();
            const n = @min(avail.len, buf.len - got);
            @memcpy(buf[got..][0..n], avail[0..n]);
            r.toss(n);
            got += n;
        }
    }

    /// The next record, owned, joining its fragments.
    pub fn recvRecord(c: *Conn) Error![]u8 {
        return c.recvRecordWithin(c.timeout_ms);
    }

    pub fn recvRecordWithin(c: *Conn, timeout_ms: i32) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(c.gpa);
        while (true) {
            var hdr: [4]u8 = undefined;
            try c.readAll(&hdr, timeout_ms);
            const word = std.mem.readInt(u32, &hdr, .big);
            const len = word & 0x7fff_ffff;
            if (out.items.len + len > max_reply) return error.RecordTooLong;
            try c.readAll(try out.addManyAsSlice(c.gpa, len), timeout_ms);
            if (word & 0x8000_0000 != 0) return out.toOwnedSlice(c.gpa);
        }
    }

    /// Whether the server closed the connection (or reset it) within
    /// `timeout_ms`, discarding anything it sent first.
    pub fn closedWithin(c: *Conn, timeout_ms: i32) bool {
        const r = &c.reader.interface;
        var waited: i32 = 0;
        while (waited < timeout_ms) : (waited += 50) {
            r.tossBuffered();
            const ready = c.waitReadable(50) catch return true;
            if (!ready) continue;
            r.fillMore() catch return true;
        }
        return false;
    }

    pub fn xid(c: *Conn) u32 {
        c.next_xid +%= 1;
        return c.next_xid;
    }

    /// Calls `proc` of `prog` and waits for the reply with its XID.
    pub fn callOf(c: *Conn, prog: Program, proc: u32, args: []const u8) Error!Reply {
        return c.callAs(prog, prog.version(), proc, c.cred, args);
    }

    pub fn call(c: *Conn, proc: u32, args: []const u8) Error!Reply {
        return c.callOf(c.program, proc, args);
    }

    /// Calls with any program number, version, and credentials.
    pub fn callAs(c: *Conn, prog: Program, vers: u32, proc: u32, cred: ?Cred, args: []const u8) Error!Reply {
        return c.callRaw(@backingInt(prog), vers, proc, cred, args);
    }

    pub fn callRaw(c: *Conn, prog: u32, vers: u32, proc: u32, cred: ?Cred, args: []const u8) Error!Reply {
        const x = c.xid();
        const msg = encodeCall(c.gpa, x, prog, vers, proc, cred, args) catch |e| switch (e) {
            error.TooLong => return error.BadReply,
            else => |er| return er,
        };
        defer c.gpa.free(msg);
        c.note("> xid {x:0>8} prog {d} v{d} proc {d}, {d} bytes of args", .{ x, prog, vers, proc, args.len });
        c.sendRecord(msg) catch return error.ConnectionClosed;
        return c.awaitReply(x);
    }

    /// The reply to `x`, skipping others'.
    pub fn awaitReply(c: *Conn, x: u32) Error!Reply {
        while (true) {
            const raw = c.recvRecord() catch |e| {
                c.note("< {t}", .{e});
                return e;
            };
            const r = Reply.parse(c.gpa, raw) catch {
                c.note("< unparsable reply, {d} bytes", .{raw.len});
                c.gpa.free(raw);
                return error.BadReply;
            };
            if (r.xid != x) {
                c.note("< xid {x:0>8}, not awaited", .{r.xid});
                r.deinit();
                continue;
            }
            const first: u32 = if (r.results.len >= 4) std.mem.readInt(u32, r.results[0..4], .big) else 0;
            c.note("< xid {x:0>8} {t}, {d} bytes of results, first word {d}", .{ x, r.outcome, r.results.len, first });
            return r;
        }
    }
};

/// A UDP socket for calls to one address.
pub const Udp = struct {
    io: Io,
    socket: net.Socket,
    to: net.IpAddress,
    timeout_ms: u32,

    pub fn open(io: Io, to: net.IpAddress, timeout_ms: u32) !Udp {
        const any: net.IpAddress = switch (to) {
            .ip4 => .{ .ip4 = .unspecified(0) },
            .ip6 => .{ .ip6 = .unspecified(0) },
        };
        const socket = try any.bind(io, .{ .mode = .dgram, .protocol = .udp });
        return .{ .io = io, .socket = socket, .to = to, .timeout_ms = timeout_ms };
    }

    pub fn close(u: *Udp) void {
        u.socket.close(u.io);
    }

    /// Calls and waits for the reply with its XID, from the address called.
    pub fn call(u: *Udp, gpa: Allocator, prog: Program, proc: u32, cred: ?Cred, args: []const u8) !Reply {
        var seed: [4]u8 = undefined;
        u.io.random(&seed);
        const x = std.mem.readInt(u32, &seed, .little);
        const msg = try encodeCall(gpa, x, @backingInt(prog), prog.version(), proc, cred, args);
        defer gpa.free(msg);
        try u.socket.send(u.io, &u.to, msg);
        const buf = try gpa.alloc(u8, 65536);
        defer gpa.free(buf);
        while (true) {
            const in = u.socket.receiveTimeout(u.io, buf, .{ .duration = .{ .raw = .fromMilliseconds(u.timeout_ms), .clock = .awake } }) catch |e| switch (e) {
                error.Timeout => return error.Timeout,
                else => return e,
            };
            if (!in.from.eql(&u.to)) continue;
            const raw = try gpa.dupe(u8, in.data);
            const r = Reply.parse(gpa, raw) catch {
                gpa.free(raw);
                return error.BadReply;
            };
            if (r.xid == x) return r;
            r.deinit();
        }
    }
};

// ---------------------------------------------------------------- NFS results

pub const Fattr = struct {
    type: Ftype,
    mode: u32,
    nlink: u32,
    uid: u32,
    gid: u32,
    size: u64,
    used: u64,
    rdev: [2]u32,
    fsid: u64,
    fileid: u64,
    atime: Time,
    mtime: Time,
    ctime: Time,

    pub fn decode(d: *Decoder) !Fattr {
        return .{
            .type = @fromBackingInt(@intCast(try d.u32_())),
            .mode = try d.u32_(),
            .nlink = try d.u32_(),
            .uid = try d.u32_(),
            .gid = try d.u32_(),
            .size = try d.u64_(),
            .used = try d.u64_(),
            .rdev = .{ try d.u32_(), try d.u32_() },
            .fsid = try d.u64_(),
            .fileid = try d.u64_(),
            .atime = try time(d),
            .mtime = try time(d),
            .ctime = try time(d),
        };
    }
};

fn time(d: *Decoder) !Time {
    return .{ .sec = try d.u32_(), .nsec = try d.u32_() };
}

pub fn postOp(d: *Decoder) !?Fattr {
    return if (try d.boolean()) try Fattr.decode(d) else null;
}

pub const PreOp = struct { size: u64, mtime: Time, ctime: Time };

pub const Wcc = struct { before: ?PreOp, after: ?Fattr };

pub fn wcc(d: *Decoder) !Wcc {
    const before: ?PreOp = if (try d.boolean()) .{ .size = try d.u64_(), .mtime = try time(d), .ctime = try time(d) } else null;
    return .{ .before = before, .after = try postOp(d) };
}

/// A file handle, up to 64 bytes.
pub const Fh = struct {
    len: u8 = 0,
    bytes: [64]u8 = @splat(0),

    pub fn of(b: []const u8) Fh {
        var h: Fh = .{ .len = @intCast(@min(b.len, 64)) };
        @memcpy(h.bytes[0..h.len], b[0..h.len]);
        return h;
    }
    pub fn slice(h: *const Fh) []const u8 {
        return h.bytes[0..h.len];
    }
    pub fn eql(a: Fh, b: Fh) bool {
        return std.mem.eql(u8, a.slice(), b.slice());
    }
};

pub fn fh(d: *Decoder) !Fh {
    return .of(try d.opaque_(64));
}

/// post_op_fh3.
pub fn postOpFh(d: *Decoder) !?Fh {
    return if (try d.boolean()) try fh(d) else null;
}

pub const DirEntry = struct {
    fileid: u64,
    name: []const u8,
    cookie: u64,
    attr: ?Fattr = null,
    handle: ?Fh = null,
};

pub const Listing = struct {
    status: Status,
    dir_attr: ?Fattr = null,
    verf: [8]u8 = @splat(0),
    entries: []DirEntry = &.{},
    eof: bool = false,
};

/// READDIR's or READDIRPLUS's results; names point into `results`,
/// entries are allocated with `arena`.
pub fn listing(arena: Allocator, results: []const u8, plus: bool) !Listing {
    var d: Decoder = .init(results);
    var l: Listing = .{ .status = @fromBackingInt(@intCast(try d.u32_())) };
    l.dir_attr = try postOp(&d);
    if (l.status != .ok) return l;
    l.verf = (try d.fixedOpaque(8))[0..8].*;
    var list: std.ArrayList(DirEntry) = .empty;
    while (try d.boolean()) {
        var e: DirEntry = .{ .fileid = try d.u64_(), .name = try d.string(std.math.maxInt(u32)), .cookie = try d.u64_() };
        if (plus) {
            e.attr = try postOp(&d);
            e.handle = try postOpFh(&d);
        }
        try list.append(arena, e);
    }
    l.eof = try d.boolean();
    if (d.rest().len != 0) return error.TrailingBytes;
    l.entries = list.items;
    return l;
}

pub const FsInfo = struct {
    rtmax: u32,
    rtpref: u32,
    rtmult: u32,
    wtmax: u32,
    wtpref: u32,
    wtmult: u32,
    dtpref: u32,
    maxfilesize: u64,
    time_delta: Time,
    properties: u32,

    pub fn decode(d: *Decoder) !FsInfo {
        return .{
            .rtmax = try d.u32_(),
            .rtpref = try d.u32_(),
            .rtmult = try d.u32_(),
            .wtmax = try d.u32_(),
            .wtpref = try d.u32_(),
            .wtmult = try d.u32_(),
            .dtpref = try d.u32_(),
            .maxfilesize = try d.u64_(),
            .time_delta = try time(d),
            .properties = try d.u32_(),
        };
    }
};

/// NFS's `diropargs3`: a directory and a name.
pub fn dirop(a: *Args, dir: Fh, n: []const u8) !void {
    try a.opaque_(dir.slice());
    try a.string(n);
}

// ---------------------------------------------------------------- NLM

pub const Lock = struct {
    caller: []const u8,
    fh: []const u8,
    oh: []const u8,
    svid: i32,
    offset: u64 = 0,
    len: u64 = 0,

    pub fn encode(l: Lock, a: *Args) !void {
        try a.string(l.caller);
        try a.opaque_(l.fh);
        try a.opaque_(l.oh);
        try a.i32_(l.svid);
        try a.u64_(l.offset);
        try a.u64_(l.len);
    }
};

/// nlm4_holder, from a TEST that was denied.
pub const Holder = struct { exclusive: bool, svid: i32, oh: []const u8, offset: u64, len: u64 };

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "calls encode the RPC header and AUTH_SYS" {
    const msg = try encodeCall(testing.allocator, 7, 100003, 3, 1, .{ .uid = 501, .gid = 20, .gids = &.{12}, .machine = "hal" }, "\x00\x00\x00\x00");
    defer testing.allocator.free(msg);
    try testing.expectEqualSlices(u8, &.{
        0, 0, 0, 7, 0, 0, 0, 0, 0, 0, 0, 2, // xid, CALL, RPC 2
        0, 1, 0x86, 0xa3, 0, 0, 0, 3, 0, 0, 0, 1, // NFS 3 GETATTR
        0, 0, 0, 1, 0, 0, 0, 28, // AUTH_SYS, 28 bytes
        0, 0, 0, 0, 0, 0, 0, 3, 'h', 'a', 'l', 0, // stamp, machine
        0, 0, 1, 0xf5, 0, 0, 0, 20, 0, 0, 0, 1, 0, 0, 0, 12, // uid, gid, gids
        0, 0, 0, 0, 0, 0, 0, 0, // AUTH_NONE verifier
        0, 0, 0, 0, // args
    }, msg);
}

test "replies decode each outcome" {
    const ok = [_]u8{ 0, 0, 0, 7, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 42 };
    var r = try Reply.parse(testing.allocator, try testing.allocator.dupe(u8, &ok));
    try testing.expectEqual(7, r.xid);
    try testing.expectEqual(.success, std.meta.activeTag(r.outcome));
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 42 }, r.results);
    r.deinit();

    const mismatch = [_]u8{ 0, 0, 0, 7, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 3 };
    r = try Reply.parse(testing.allocator, try testing.allocator.dupe(u8, &mismatch));
    try testing.expectEqual(rpc.Range{ .low = 3, .high = 3 }, r.outcome.prog_mismatch);
    r.deinit();

    const denied = [_]u8{ 0, 0, 0, 7, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 5 };
    r = try Reply.parse(testing.allocator, try testing.allocator.dupe(u8, &denied));
    try testing.expectEqual(5, r.outcome.auth_error);
    r.deinit();

    const raw = try testing.allocator.dupe(u8, denied[0..10]);
    defer testing.allocator.free(raw);
    try testing.expectError(error.BadReply, Reply.parse(testing.allocator, raw));
}

test "sattr3 encodes what is set and how times are" {
    var a: Args = .init(testing.allocator);
    defer a.deinit();
    try a.sattr(.{ .mode = 0o644, .size = 5, .mtime = .server, .atime = .{ .client = .{ .sec = 1, .nsec = 2 } } });
    try testing.expectEqualSlices(u8, &.{
        0, 0, 0, 1, 0, 0, 0o644 >> 8, 0o644 & 0xff, // mode
        0, 0, 0, 0, 0, 0, 0, 0, // uid, gid unset
        0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 5, // size
        0, 0, 0, 2, 0, 0, 0, 1, 0, 0, 0, 2, // atime from the client
        0, 0, 0, 1, // mtime from the server
    }, a.bytes());
}

test "READDIRPLUS results decode entries with attributes and handles" {
    var a: Args = .init(testing.allocator);
    defer a.deinit();
    try a.u32_(0); // NFS3_OK
    try a.boolean(false); // no directory attributes
    try a.fixed("verifier");
    try a.boolean(true);
    try a.u64_(9);
    try a.string("art");
    try a.u64_(1);
    try a.boolean(false);
    try a.boolean(true);
    try a.opaque_("handle");
    try a.boolean(false);
    try a.boolean(true);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const l = try listing(arena.allocator(), a.bytes(), true);
    try testing.expectEqual(Status.ok, l.status);
    try testing.expectEqualStrings("verifier", &l.verf);
    try testing.expectEqual(1, l.entries.len);
    try testing.expectEqualStrings("art", l.entries[0].name);
    try testing.expectEqualStrings("handle", l.entries[0].handle.?.slice());
    try testing.expect(l.eof);
}
