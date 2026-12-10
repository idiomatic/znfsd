//! ONC RPC (RFC 5531) and its TCP record marking (section 11), and UDP.

const std = @import("std");
const cl = @import("../client.zig");
const h = @import("../harness.zig");
const T = h.T;

pub const cases = [_]h.Case{
    .{ .name = "rpc.null", .spec = "RFC 1813 §3.3.0, §5.2.0", .run = null_ },
    .{ .name = "rpc.no-locking", .spec = "docs/reference.md, Scope, Scope (no NLM or NSM); RFC 5531 §9 (PROG_UNAVAIL)", .run = noLocking },
    .{ .name = "rpc.prog-mismatch", .spec = "RFC 5531 §9 (PROG_MISMATCH); docs/reference.md, Scope, Scope (NFS v3 only)", .run = progMismatch },
    .{ .name = "rpc.prog-unavail", .spec = "RFC 5531 §9 (PROG_UNAVAIL)", .run = progUnavail },
    .{ .name = "rpc.proc-unavail", .spec = "RFC 5531 §9 (PROC_UNAVAIL)", .run = procUnavail },
    .{ .name = "rpc.rpc-mismatch", .spec = "RFC 5531 §9 (RPC_MISMATCH)", .run = rpcMismatch },
    .{ .name = "rpc.auth-none", .spec = "docs/reference.md, Identity and access, AUTH_NONE (UID 65534; a non-empty body AUTH_BADCRED); docs/reference.md, Identity and access, Other flavors (AUTH_TOOWEAK); RFC 5531 §9, §10.1", .run = authNone },
    .{ .name = "rpc.auth-badcred", .spec = "SECURITY.md AUTH_SYS (16 groups, 255-byte names); RFC 5531 appendix A", .run = authBadcred },
    .{ .name = "rpc.garbage-args", .spec = "RFC 5531 §9 (GARBAGE_ARGS)", .run = garbageArgs },
    .{ .name = "record.fragments", .spec = "RFC 5531 §11 (record marking)", .run = fragments },
    .{ .name = "record.empty-fragments", .spec = "RFC 5531 §11", .run = emptyFragments },
    .{ .name = "record.empty-record", .spec = "RFC 5531 §11; rpc.decodeCall ignores what isn't a call", .run = emptyRecord },
    .{ .name = "record.pipelined", .spec = "docs/reference.md, Limits on clients, TCP connections (16 calls at once, replies by XID)", .run = pipelined },
    .{ .name = "record.largest", .spec = "SECURITY.md TCP record marking (1 MiB + 4 KiB); docs/reference.md, NFS procedures, FSINFO (wtmax)", .run = largest },
    .{ .name = "record.oversize-announced", .spec = "SECURITY.md TCP record marking (records past 1 MiB + 4 KiB refused)", .run = oversizeAnnounced },
    .{ .name = "record.oversize-fragments", .spec = "SECURITY.md TCP record marking (fragments add up)", .run = oversizeFragments },
    .{ .name = "record.half-sent", .spec = "docs/reference.md, Limits on clients, TCP timeouts (30 s for a record part's next bytes)", .run = halfSent },
    .{ .name = "udp.null", .spec = "RFC 1813 §3.3.0 over UDP", .run = udpNull },
    .{ .name = "udp.mnt-getattr", .spec = "SECURITY.md UDP datagrams", .run = udpMntGetattr },
};

fn null_(t: *T) !void {
    for ([_]cl.Program{ .nfs, .mount }) |p| {
        const c = try t.conn(p);
        const r = try c.callOf(p, 0, "");
        defer r.deinit();
        try t.expect(r.outcome == .success, "{t} NULL: {any}", .{ p, r.outcome });
        try t.expectEq(@as(usize, 0), r.results.len, "NULL's results");
    }
}

/// NLM and NSM aren't served on znfsd's ports; Linux's kernel serves
/// neither there either, but on ports of their own.
fn noLocking(t: *T) !void {
    try t.only(.znfsd);
    for ([_]cl.Program{ .nfs, .mount }) |p| {
        const c = try t.conn(p);
        for (cl.lock_programs) |lp| {
            const r = try c.callRaw(lp.prog, lp.vers, 0, null, "");
            defer r.deinit();
            try t.expect(r.outcome == .prog_unavail, "{s} NULL on the {t} port: {any}, not PROG_UNAVAIL", .{ lp.name, p, r.outcome });
        }
    }
}

fn progMismatch(t: *T) !void {
    const c = try t.conn(.nfs);
    const r = try c.callAs(.nfs, 2, 0, null, "");
    defer r.deinit();
    switch (r.outcome) {
        .prog_mismatch => |range| {
            try t.expect(range.low <= 3 and range.high >= 3, "range {d}..{d} leaves out 3", .{ range.low, range.high });
            if (t.env.profile == .znfsd) try t.expect(range.low == 3 and range.high == 3, "range {d}..{d}, not 3..3", .{ range.low, range.high });
        },
        else => return t.fail("NFS v2 NULL: {any}, not PROG_MISMATCH", .{r.outcome}),
    }
}

fn progUnavail(t: *T) !void {
    const c = try t.conn(.nfs);
    const r = try c.callRaw(100099, 1, 0, null, "");
    defer r.deinit();
    try t.expect(r.outcome == .prog_unavail, "program 100099: {any}", .{r.outcome});
}

fn procUnavail(t: *T) !void {
    // NFS v3 has procedures 0 through 21; MOUNT 0 through 5.
    const c = try t.conn(.nfs);
    const r = try c.callRaw(100003, 3, 22, t.env.cred, "");
    defer r.deinit();
    try t.expect(r.outcome == .proc_unavail, "NFS procedure 22: {any}, results {x}", .{ r.outcome, r.results });
    const m = try t.conn(.mount);
    const rm = try m.callRaw(100005, 3, 6, t.env.cred, "");
    defer rm.deinit();
    try t.expect(rm.outcome == .proc_unavail, "MOUNT procedure 6: {any}", .{rm.outcome});
}

/// A call's bytes with any RPC version, credential flavor, and body.
fn rawCall(t: *T, xid: u32, rpcvers: u32, prog: u32, proc: u32, flavor: u32, body: []const u8, args: []const u8) ![]const u8 {
    var a: cl.Args = .init(t.a());
    try a.u32_(xid);
    try a.u32_(0);
    try a.u32_(rpcvers);
    try a.u32_(prog);
    try a.u32_(cl.Program.version(@fromBackingInt(@intCast(prog))));
    try a.u32_(proc);
    try a.u32_(flavor);
    try a.opaque_(body);
    try a.u32_(0);
    try a.u32_(0);
    try a.fixed(args);
    return a.bytes();
}

fn rpcMismatch(t: *T) !void {
    const c = try t.conn(.nfs);
    try c.sendRecord(try rawCall(t, 77, 3, 100003, 0, 0, "", ""));
    const r = try c.awaitReply(77);
    defer r.deinit();
    switch (r.outcome) {
        .rpc_mismatch => |range| try t.expect(range.low == 2 and range.high == 2, "range {d}..{d}", .{ range.low, range.high }),
        else => return t.fail("RPC version 3: {any}, not RPC_MISMATCH", .{r.outcome}),
    }
}

/// AUTH_NONE is UID 65534, which no export of the harness lists: any
/// admitted caller's procedures answer it, readers' don't.
fn authNone(t: *T) !void {
    try t.only(.znfsd);
    const root = try t.root(t.env.exports.rw);
    const c = try t.conn(.nfs);
    var a: cl.Args = .init(t.a());
    try a.opaque_(root.slice());
    const r = try c.callAs(.nfs, 3, @backingInt(cl.NfsProc.getattr), null, a.bytes());
    defer r.deinit();
    try t.expect(r.outcome == .success, "GETATTR with AUTH_NONE: {any}", .{r.outcome});
    var dec = r.decoder();
    try t.expectStatus(.ok, @fromBackingInt(try dec.u32_()));
    if (t.env.exports.lists) |lists| {
        var l: cl.Args = .init(t.a());
        try l.opaque_((try t.root(lists)).slice());
        try l.string("f");
        const lr = try c.callAs(.nfs, 3, @backingInt(cl.NfsProc.lookup), null, l.bytes());
        defer lr.deinit();
        try t.expect(lr.outcome == .success, "LOOKUP with AUTH_NONE: {any}", .{lr.outcome});
        var ld = lr.decoder();
        try t.expectStatus(.acces, @fromBackingInt(try ld.u32_()));
    }

    // A body AUTH_NONE doesn't have; flavors that can't be checked.
    for ([_]struct { u32, []const u8, u32 }{
        .{ 0, "skynet\x00\x00", 1 }, // AUTH_BADCRED
        .{ 3, "", 5 }, // AUTH_DH: AUTH_TOOWEAK
        .{ 6, "", 5 }, // RPCSEC_GSS
        .{ 4242, "", 5 },
    }, 90..) |x, xid| {
        try c.sendRecord(try rawCall(t, @intCast(xid), 2, 100003, @backingInt(cl.NfsProc.getattr), x[0], x[1], a.bytes()));
        const d = try c.awaitReply(@intCast(xid));
        defer d.deinit();
        try t.expect(std.meta.eql(d.outcome, cl.Reply.Outcome{ .auth_error = x[2] }), "GETATTR with flavor {d}: {any}, not auth error {d}", .{ x[0], d.outcome, x[2] });
    }
}

fn authBadcred(t: *T) !void {
    const root = try t.root(t.env.exports.rw);
    var args: cl.Args = .init(t.a());
    try args.opaque_(root.slice());
    // Seventeen supplementary groups: one past AUTH_SYS's sixteen.
    var cred: cl.Args = .init(t.a());
    try cred.u32_(0);
    try cred.string("znfst");
    try cred.u32_(t.env.cred.uid);
    try cred.u32_(t.env.cred.gid);
    try cred.u32_(17);
    for (0..17) |i| try cred.u32_(@intCast(100 + i));
    const c = try t.conn(.nfs);
    try c.sendRecord(try rawCall(t, 78, 2, 100003, 1, 1, cred.bytes(), args.bytes()));
    const r = try c.awaitReply(78);
    defer r.deinit();
    try t.expect(std.meta.eql(r.outcome, cl.Reply.Outcome{ .auth_error = 1 }), "17 groups: {any}, not AUTH_BADCRED", .{r.outcome});

    // A machine name past 255 bytes.
    var long: cl.Args = .init(t.a());
    try long.u32_(0);
    try long.string(&@as([300]u8, @splat('m')));
    try long.u32_(t.env.cred.uid);
    try long.u32_(t.env.cred.gid);
    try long.u32_(0);
    try c.sendRecord(try rawCall(t, 79, 2, 100003, 1, 1, long.bytes(), args.bytes()));
    const r2 = try c.awaitReply(79);
    defer r2.deinit();
    try t.expect(std.meta.eql(r2.outcome, cl.Reply.Outcome{ .auth_error = 1 }), "a 300-byte machine name: {any}, not AUTH_BADCRED", .{r2.outcome});
}

fn garbageArgs(t: *T) !void {
    const c = try t.conn(.nfs);
    // GETATTR's handle announced as 64 bytes, 3 sent.
    const r = try c.call(@backingInt(cl.NfsProc.getattr), "\x00\x00\x00\x40abc\x00");
    defer r.deinit();
    try t.expect(r.outcome == .garbage_args, "truncated GETATTR: {any}", .{r.outcome});
    // MNT's dirpath past MNTPATHLEN.
    const m = try t.conn(.mount);
    var a: cl.Args = .init(t.a());
    try a.string(&@as([cl.mnt_path_len + 1]u8, @splat('a')));
    const rm = try m.call(@backingInt(cl.MountProc.mnt), a.bytes());
    defer rm.deinit();
    try t.expect(rm.outcome == .garbage_args, "MNT of 1025 bytes: {any}", .{rm.outcome});
}

/// A NULL call to NFS, as bytes.
fn nullCall(t: *T, xid: u32) ![]u8 {
    return cl.encodeCall(t.a(), xid, 100003, 3, 0, null, "");
}

fn fragmentHeader(len: usize, last: bool) [4]u8 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, @as(u32, @intCast(len)) | if (last) @as(u32, 0x8000_0000) else 0, .big);
    return b;
}

fn expectNullReply(t: *T, c: *cl.Conn, xid: u32) !void {
    const r = try c.awaitReply(xid);
    defer r.deinit();
    try t.expect(r.outcome == .success, "NULL: {any}", .{r.outcome});
}

fn fragments(t: *T) !void {
    const c = try t.conn(.nfs);
    const msg = try nullCall(t, 501);
    // Three fragments of 1, 10, and the rest, each sent on its own.
    const cuts = [_]usize{ 0, 1, 11, msg.len };
    for (cuts[0 .. cuts.len - 1], cuts[1..], 0..) |from, to, i| {
        try c.sendBytes(&fragmentHeader(to - from, i == cuts.len - 2));
        try c.sendBytes(msg[from..to]);
    }
    try expectNullReply(t, c, 501);
}

fn emptyFragments(t: *T) !void {
    const c = try t.conn(.nfs);
    const msg = try nullCall(t, 502);
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(t.a(), &fragmentHeader(0, false));
    try buf.appendSlice(t.a(), &fragmentHeader(8, false));
    try buf.appendSlice(t.a(), msg[0..8]);
    try buf.appendSlice(t.a(), &fragmentHeader(0, false));
    try buf.appendSlice(t.a(), &fragmentHeader(msg.len - 8, true));
    try buf.appendSlice(t.a(), msg[8..]);
    try c.sendBytes(buf.items);
    try expectNullReply(t, c, 502);
}

fn emptyRecord(t: *T) !void {
    const c = try t.conn(.nfs);
    try c.sendBytes(&fragmentHeader(0, true));
    // Nothing comes back for it, and the connection carries on.
    const got = c.recvRecordWithin(300);
    if (got) |raw| {
        t.gpa.free(raw);
        return t.fail("an empty record got a reply", .{});
    } else |e| switch (e) {
        error.Timeout => {},
        else => return t.fail("after an empty record: {t}", .{e}),
    }
    try c.sendRecord(try nullCall(t, 503));
    try expectNullReply(t, c, 503);
}

fn pipelined(t: *T) !void {
    const root = try t.root(t.env.exports.rw);
    const c = try t.conn(.nfs);
    var a: cl.Args = .init(t.a());
    try a.opaque_(root.slice());
    // Twenty calls in one write, more than the 16 answered at once.
    var buf: std.ArrayList(u8) = .empty;
    const n = 20;
    for (0..n) |i| {
        const msg = try cl.encodeCall(t.a(), @intCast(600 + i), 100003, 3, if (i % 2 == 0) 0 else 1, t.env.cred, if (i % 2 == 0) "" else a.bytes());
        try buf.appendSlice(t.a(), &fragmentHeader(msg.len, true));
        try buf.appendSlice(t.a(), msg);
    }
    try c.sendBytes(buf.items);
    var seen: [n]bool = @splat(false);
    for (0..n) |_| {
        const raw = try c.recvRecord();
        const r = cl.Reply.parse(t.gpa, raw) catch {
            t.gpa.free(raw);
            return t.fail("an unparsable reply", .{});
        };
        defer r.deinit();
        try t.expect(r.xid >= 600 and r.xid < 600 + n, "a reply to XID {d}, never sent", .{r.xid});
        const i = r.xid - 600;
        try t.expect(!seen[i], "two replies to XID {d}", .{r.xid});
        seen[i] = true;
        try t.expect(r.outcome == .success, "XID {d}: {any}", .{ r.xid, r.outcome });
        if (i % 2 == 1) try t.expect(r.results.len >= 4 and std.mem.readInt(u32, r.results[0..4], .big) == 0, "GETATTR {d} failed", .{i});
    }
}

fn largest(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("big", "");
    const data = try t.a().alloc(u8, 1024 * 1024);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 7);
    const w = try d.n.write(f, 0, .file_sync, data);
    try t.expectStatus(.ok, w.status);
    try t.expectEq(@as(u32, 1024 * 1024), w.count, "WRITE count");
    const r = try d.n.read(f, 0, 1024 * 1024);
    try t.expectStatus(.ok, r.status);
    try t.expect(std.mem.eql(u8, r.data, data), "READ returned other bytes ({d} of them)", .{r.data.len});
    try t.expect(r.eof, "a READ of the whole file isn't at its end", .{});
}

fn oversizeAnnounced(t: *T) !void {
    try t.only(.znfsd);
    const c = try t.conn(.nfs);
    // A record announced one byte past the limit, and nothing more.
    try c.sendBytes(&fragmentHeader(t.env.max_record + 1, true));
    try t.expect(c.closedWithin(3000), "still open 3 s after announcing {d} bytes", .{t.env.max_record + 1});
    const again = try t.conn(.nfs);
    try again.sendRecord(try nullCall(t, 504));
    try expectNullReply(t, again, 504);
}

fn oversizeFragments(t: *T) !void {
    try t.only(.znfsd);
    const c = try t.conn(.nfs);
    // Two fragments of 600 KiB each: neither too long alone.
    const part = try t.a().alloc(u8, 600 * 1024);
    @memset(part, 0);
    try c.sendBytes(&fragmentHeader(part.len, false));
    try c.sendBytes(part);
    c.sendBytes(&fragmentHeader(part.len, true)) catch {};
    c.sendBytes(part) catch {};
    try t.expect(c.closedWithin(3000), "still open after a record of {d} bytes in two fragments", .{2 * part.len});
}

fn halfSent(t: *T) !void {
    const limit = t.env.record_timeout_s orelse return t.skip("waits out the 30 s record timeout; run with --slow");
    const c = try t.conn(.nfs);
    try c.sendBytes(&fragmentHeader(100, true));
    try c.sendBytes("0123456789");
    const started = std.Io.Clock.Timestamp.now(t.env.io, .awake);
    try t.expect(c.closedWithin(@intCast((limit + 5) * 1000)), "still open {d} s after a record stopped arriving", .{limit + 5});
    const took = started.untilNow(t.env.io).raw.toMilliseconds();
    try t.expect(took >= (limit -| 1) * 1000, "closed after {d} ms, before the {d} s timeout", .{ took, limit });
}

fn udpNull(t: *T) !void {
    inline for (.{ cl.Program.nfs, cl.Program.mount }) |p| {
        var u = try cl.Udp.open(t.env.io, try t.addr(.v4, try t.port(p)), t.env.timeout_ms);
        defer u.close();
        const r = try u.call(t.gpa, p, 0, null, "");
        defer r.deinit();
        try t.expect(r.outcome == .success, "{t} NULL over UDP: {any}", .{ p, r.outcome });
    }
}

fn udpMntGetattr(t: *T) !void {
    var mu = try cl.Udp.open(t.env.io, try t.addr(.v4, t.env.ports.mount), t.env.timeout_ms);
    defer mu.close();
    var a: cl.Args = .init(t.a());
    try a.string(t.env.exports.rw);
    const r = try mu.call(t.gpa, .mount, 1, t.env.cred, a.bytes());
    defer r.deinit();
    try t.expect(r.outcome == .success, "MNT over UDP: {any}", .{r.outcome});
    var d = r.decoder();
    try t.expectEq(@as(u32, 0), try d.u32_(), "MNT status");
    const root = try cl.fh(&d);

    var nu = try cl.Udp.open(t.env.io, try t.addr(.v4, t.env.ports.nfs), t.env.timeout_ms);
    defer nu.close();
    var g: cl.Args = .init(t.a());
    try g.opaque_(root.slice());
    const rg = try nu.call(t.gpa, .nfs, 1, t.env.cred, g.bytes());
    defer rg.deinit();
    try t.expect(rg.outcome == .success, "GETATTR over UDP: {any}", .{rg.outcome});
    var dg = rg.decoder();
    try t.expectEq(@as(u32, 0), try dg.u32_(), "GETATTR status");
    const attr = try cl.Fattr.decode(&dg);
    try t.expectEq(cl.Ftype.dir, attr.type, "root's type");
}
