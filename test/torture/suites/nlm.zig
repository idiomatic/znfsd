//! NLM v4 (the Open Group's XNFS, chapter 10) and NSM's notices, as far as
//! one client with two addresses can show them: no callbacks reach it, so
//! a blocked lock's grant is seen by repeating the request, as a client
//! that missed GRANTED_MSG does.

const std = @import("std");
const cl = @import("../client.zig");
const h = @import("../harness.zig");
const T = h.T;

pub const cases = [_]h.Case{
    .{ .name = "nlm.lock-test-unlock", .spec = "XNFS NLM_LOCK, NLM_TEST, NLM_UNLOCK", .run = lockTestUnlock },
    .{ .name = "nlm.shared", .spec = "XNFS NLM_LOCK (shared locks)", .run = shared },
    .{ .name = "nlm.ranges", .spec = "XNFS nlm4_lock (l_offset, l_len; 0 to the end)", .run = ranges },
    .{ .name = "nlm.split", .spec = "AGENTS.md Past a lock limit (locks counted after splitting)", .run = split },
    .{ .name = "nlm.block-grant", .spec = "AGENTS.md NLM callbacks (released after ... the request repeated); XNFS NLM_LOCK block", .run = blockGrant },
    .{ .name = "nlm.cancel", .spec = "XNFS NLM_CANCEL", .run = cancel },
    .{ .name = "nlm.owners-by-address", .spec = "AGENTS.md SM_NOTIFY and FREE_ALL; DEVELOPMENT.md review finding (owners keyed by address)", .run = ownersByAddress },
    .{ .name = "nlm.free-all", .spec = "AGENTS.md SM_NOTIFY and FREE_ALL (only what the names hold from their address)", .run = freeAll },
    .{ .name = "nlm.nm-lock", .spec = "XNFS NLM_NM_LOCK; AGENTS.md SM_NOTIFY and FREE_ALL (NM_LOCK's never monitored)", .run = nmLock },
    .{ .name = "nlm.access-mode", .spec = "AGENTS.md NLM access (exclusive needs write, shared read, owners whatever the mode)", .run = accessMode },
    .{ .name = "nlm.access-ro", .spec = "AGENTS.md NLM access (exclusive locks need a read-write export)", .run = accessRo },
    .{ .name = "nlm.removed-file", .spec = "AGENTS.md Generation (a file removed and remade with its inode number reused is a different file)", .run = removedFile },
    .{ .name = "nlm.stale", .spec = "XNFS nlm4_stats (NLM4_STALE_FH)", .run = stale },
    .{ .name = "nsm.stat", .spec = "XNFS SM_STAT; AGENTS.md Restart (the NSM state number)", .run = nsmStat },
    .{ .name = "nsm.mon-refused", .spec = "SECURITY.md NSM arguments (SM_MON refused, as statd is built in)", .run = nsmMonRefused },
    .{ .name = "nsm.notify", .spec = "AGENTS.md SM_NOTIFY and FREE_ALL (only what the names they give hold from their address)", .run = nsmNotify },
};

/// A scratch file to lock, and a caller name of the case's own.
const Setup = struct { d: h.Dir, file: cl.Fh, fh: []const u8, caller: []const u8 };

fn setup(t: *T) !Setup {
    _ = try t.port(.nlm);
    const d = try t.scratch();
    const f = try d.file("locked", "0123456789");
    return .{ .d = d, .file = f, .fh = try t.a().dupe(u8, f.slice()), .caller = try t.lockCaller() };
}

fn lockOf(s: Setup, svid: i32, offset: u64, len: u64) cl.Lock {
    return .{ .caller = s.caller, .fh = s.fh, .oh = "znfst-owner", .svid = svid, .offset = offset, .len = len };
}

fn lockTestUnlock(t: *T) !void {
    const s = try setup(t);
    const l = try h.nlm(t, .v4);
    const a = lockOf(s, 1, 0, 0);
    const b = lockOf(s, 2, 0, 0);
    try t.expectNlm(.granted, try l.lock(a, .{}));
    const denied = try l.@"test"(b, true);
    try t.expectNlm(.denied, denied.stat);
    const holder = denied.holder.?;
    try t.expectEq(@as(i32, 1), holder.svid, "the holder's svid");
    try t.expect(holder.exclusive, "the holder's lock isn't exclusive", .{});
    try t.expectNlm(.granted, (try l.@"test"(a, true)).stat);
    try t.expectNlm(.denied, try l.lock(b, .{}));
    // Locking again what one holds is granted.
    try t.expectNlm(.granted, try l.lock(a, .{}));
    try t.expectNlm(.granted, try l.unlock(a));
    try t.expectNlm(.granted, (try l.@"test"(b, true)).stat);
    // Unlocking what isn't held is granted too.
    try t.expectNlm(.granted, try l.unlock(a));
}

fn shared(t: *T) !void {
    const s = try setup(t);
    const l = try h.nlm(t, .v4);
    try t.expectNlm(.granted, try l.lock(lockOf(s, 1, 0, 0), .{ .exclusive = false }));
    try t.expectNlm(.granted, try l.lock(lockOf(s, 2, 0, 0), .{ .exclusive = false }));
    try t.expectNlm(.granted, (try l.@"test"(lockOf(s, 3, 0, 0), false)).stat);
    try t.expectNlm(.denied, (try l.@"test"(lockOf(s, 3, 0, 0), true)).stat);
    try t.expectNlm(.denied, try l.lock(lockOf(s, 3, 0, 0), .{}));
    _ = try l.unlock(lockOf(s, 1, 0, 0));
    _ = try l.unlock(lockOf(s, 2, 0, 0));
    try t.expectNlm(.granted, try l.lock(lockOf(s, 3, 0, 0), .{}));
}

fn ranges(t: *T) !void {
    const s = try setup(t);
    const l = try h.nlm(t, .v4);
    try t.expectNlm(.granted, try l.lock(lockOf(s, 1, 0, 10), .{}));
    try t.expectNlm(.granted, try l.lock(lockOf(s, 2, 10, 10), .{}));
    try t.expectNlm(.denied, try l.lock(lockOf(s, 3, 5, 10), .{}));
    const r = try l.@"test"(lockOf(s, 3, 15, 1), true);
    try t.expectNlm(.denied, r.stat);
    try t.expectEq(@as(i32, 2), r.holder.?.svid, "the holder of byte 15");
    try t.expectEq(@as(u64, 10), r.holder.?.offset, "its offset");
    try t.expectEq(@as(u64, 10), r.holder.?.len, "its length");
    // Length 0 runs to the end, past any size.
    try t.expectNlm(.granted, try l.lock(lockOf(s, 4, 1 << 40, 0), .{}));
    try t.expectNlm(.denied, (try l.@"test"(lockOf(s, 5, std.math.maxInt(u64) - 10, 1), true)).stat);
    try t.expectNlm(.granted, (try l.@"test"(lockOf(s, 5, 20, 100), true)).stat);
}

fn split(t: *T) !void {
    const s = try setup(t);
    const l = try h.nlm(t, .v4);
    try t.expectNlm(.granted, try l.lock(lockOf(s, 1, 0, 100), .{}));
    // Unlocking the middle leaves two locks around it.
    try t.expectNlm(.granted, try l.unlock(lockOf(s, 1, 40, 20)));
    try t.expectNlm(.granted, (try l.@"test"(lockOf(s, 2, 40, 20), true)).stat);
    try t.expectNlm(.denied, (try l.@"test"(lockOf(s, 2, 39, 1), true)).stat);
    try t.expectNlm(.denied, (try l.@"test"(lockOf(s, 2, 60, 1), true)).stat);
}

fn blockGrant(t: *T) !void {
    const s = try setup(t);
    const l = try h.nlm(t, .v4);
    const holder = lockOf(s, 1, 0, 0);
    const waiter = lockOf(s, 2, 0, 0);
    try t.expectNlm(.granted, try l.lock(holder, .{}));
    try t.expectNlm(.blocked, try l.lock(waiter, .{ .block = true }));
    // Asking again while blocked is still blocked.
    try t.expectNlm(.blocked, try l.lock(waiter, .{ .block = true }));
    try t.expectNlm(.granted, try l.unlock(holder));
    // The waiter now holds it, whether or not its GRANTED_MSG arrived.
    try t.expectNlm(.granted, try l.lock(waiter, .{ .block = true }));
    const r = try l.@"test"(lockOf(s, 3, 0, 0), true);
    try t.expectNlm(.denied, r.stat);
    try t.expectEq(@as(i32, 2), r.holder.?.svid, "the holder after the grant");
    try t.expectNlm(.granted, try l.unlock(waiter));
}

fn cancel(t: *T) !void {
    const s = try setup(t);
    const l = try h.nlm(t, .v4);
    const holder = lockOf(s, 1, 0, 0);
    const waiter = lockOf(s, 2, 0, 0);
    try t.expectNlm(.granted, try l.lock(holder, .{}));
    try t.expectNlm(.blocked, try l.lock(waiter, .{ .block = true }));
    try t.expectNlm(.granted, try l.cancel(waiter, true));
    try t.expectNlm(.granted, try l.unlock(holder));
    // The canceled waiter didn't get it.
    try t.expectNlm(.granted, (try l.@"test"(lockOf(s, 3, 0, 0), true)).stat);
}

fn ownersByAddress(t: *T) !void {
    try t.only(.znfsd);
    const s = try setup(t);
    const l4 = try h.nlm(t, .v4);
    const l6 = try h.nlm(t, .v6);
    const a = lockOf(s, 1, 0, 0);
    try t.expectNlm(.granted, try l4.lock(a, .{}));
    // The same name, svid, and owner handle from another address is
    // another owner: it can't take, test as its own, or release the lock.
    try t.expectNlm(.denied, try l6.lock(a, .{}));
    try t.expectNlm(.denied, (try l6.@"test"(a, true)).stat);
    _ = try l6.unlock(a);
    try t.expectNlm(.denied, (try l4.@"test"(lockOf(s, 2, 0, 0), true)).stat);
    try t.expectNlm(.granted, try l4.unlock(a));
    try t.expectNlm(.granted, try l6.lock(a, .{}));
}

fn freeAll(t: *T) !void {
    try t.only(.znfsd);
    const s = try setup(t);
    const l4 = try h.nlm(t, .v4);
    const l6 = try h.nlm(t, .v6);
    try t.expectNlm(.granted, try l4.lock(lockOf(s, 1, 0, 0), .{}));
    try l6.freeAll(s.caller);
    try t.expectNlm(.denied, (try l4.@"test"(lockOf(s, 2, 0, 0), true)).stat);
    try l4.freeAll("znfst-someone-else");
    try t.expectNlm(.denied, (try l4.@"test"(lockOf(s, 2, 0, 0), true)).stat);
    try l4.freeAll(s.caller);
    try t.expectNlm(.granted, (try l4.@"test"(lockOf(s, 2, 0, 0), true)).stat);
}

fn nmLock(t: *T) !void {
    const s = try setup(t);
    const l = try h.nlm(t, .v4);
    try t.expectNlm(.granted, try l.lock(lockOf(s, 1, 0, 0), .{ .proc = .nm_lock }));
    try t.expectNlm(.denied, (try l.@"test"(lockOf(s, 2, 0, 0), true)).stat);
    try l.freeAll(s.caller);
    try t.expectNlm(.granted, (try l.@"test"(lockOf(s, 2, 0, 0), true)).stat);
}

fn accessMode(t: *T) !void {
    try t.only(.znfsd);
    const s = try setup(t);
    try t.expectStatus(.ok, (try s.d.n.setattr(s.file, .{ .mode = 0o444 })).status);
    const other: cl.Cred = .{ .uid = t.env.cred.uid +% 1000, .gid = t.env.cred.gid +% 1000 };
    const lo: h.Nlm = .{ .t = t, .c = try t.connAs(.nlm, .v4, other) };
    try t.expectNlm(.failed, try lo.lock(lockOf(s, 1, 0, 0), .{}));
    try t.expectNlm(.granted, try lo.lock(lockOf(s, 1, 0, 0), .{ .exclusive = false }));
    try t.expectNlm(.granted, try lo.unlock(lockOf(s, 1, 0, 0)));
    // The owner may, whatever the mode.
    try t.expectStatus(.ok, (try s.d.n.setattr(s.file, .{ .mode = 0o000 })).status);
    const l = try h.nlm(t, .v4);
    try t.expectNlm(.granted, try l.lock(lockOf(s, 2, 0, 0), .{}));
    // Others can't even test a file they can't read or write.
    try t.expectNlm(.failed, (try lo.@"test"(lockOf(s, 3, 0, 0), true)).stat);
}

fn accessRo(t: *T) !void {
    try t.only(.znfsd);
    _ = try t.port(.nlm);
    const path = try t.need(t.env.exports.ro, "no read-only export (--ro)");
    const n = try t.nfs();
    const root = try t.root(path);
    const l = try n.readdirplus(root, 0, @splat(0), 4096, 32 * 1024);
    var file: ?cl.Fh = null;
    for (l.entries) |e| if (e.attr) |at| if (at.type == .reg) {
        file = e.handle;
    };
    const f = file orelse return t.skip("the read-only export holds no regular file");
    const s: Setup = .{ .d = undefined, .file = f, .fh = try t.a().dupe(u8, f.slice()), .caller = try t.lockCaller() };
    const lk = try h.nlm(t, .v4);
    try t.expectNlm(.failed, try lk.lock(lockOf(s, 1, 0, 0), .{}));
    try t.expectNlm(.granted, try lk.lock(lockOf(s, 1, 0, 0), .{ .exclusive = false }));
    try t.expectNlm(.granted, try lk.unlock(lockOf(s, 1, 0, 0)));
}

fn removedFile(t: *T) !void {
    const s = try setup(t);
    const l = try h.nlm(t, .v4);
    try t.expectNlm(.granted, try l.lock(lockOf(s, 1, 0, 0), .{}));
    const inode = (try s.d.n.attr(s.file)).fileid;
    try t.expectStatus(.ok, (try s.d.n.remove(s.d.fh, "locked")).status);
    // A new file that got the removed one's inode isn't locked.
    for (0..16) |i| {
        const name = try t.str("new{d}", .{i});
        const f = try s.d.file(name, "");
        if ((try s.d.n.attr(f)).fileid == inode) {
            const fresh: Setup = .{ .d = s.d, .file = f, .fh = try t.a().dupe(u8, f.slice()), .caller = s.caller };
            const r = try l.@"test"(lockOf(fresh, 2, 0, 0), true);
            if (r.stat == .denied) return t.fail("a new file with a removed file's inode is locked by svid {d}", .{r.holder.?.svid});
            try t.expectNlm(.granted, r.stat);
            try t.expectNlm(.granted, try l.lock(lockOf(fresh, 2, 0, 0), .{}));
            return;
        }
    }
    return t.skip("the file system didn't reuse the removed file's inode");
}

fn stale(t: *T) !void {
    const s = try setup(t);
    try t.expectStatus(.ok, (try s.d.n.remove(s.d.fh, "locked")).status);
    const l = try h.nlm(t, .v4);
    try t.expectNlm(.stale_fh, try l.lock(lockOf(s, 1, 0, 0), .{}));
    try t.expectNlm(.stale_fh, (try l.@"test"(lockOf(s, 1, 0, 0), true)).stat);
}

fn nsmCall(t: *T, family: h.Family, proc: cl.NsmProc, args: []const u8) ![]const u8 {
    const c = try t.connAs(.nsm, family, null);
    const r = try c.call(@backingInt(proc), args);
    defer r.deinit();
    if (r.outcome != .success) return t.fail("NSM {t}: {any}", .{ proc, r.outcome });
    return t.a().dupe(u8, r.results);
}

fn nsmStat(t: *T) !void {
    var a: cl.Args = .init(t.a());
    try a.string("znfst");
    var d: cl.Decoder = .init(try nsmCall(t, .v4, .stat, a.bytes()));
    try t.expectEq(@as(u32, 0), try d.u32_(), "SM_STAT's res_stat");
    const state = try d.u32_();
    try t.expect(state % 2 == 1, "the state number {d} is even, which means down", .{state});
}

fn nsmMonRefused(t: *T) !void {
    try t.only(.znfsd);
    var a: cl.Args = .init(t.a());
    try a.string("znfst");
    try a.string("localhost");
    try a.u32_(100021);
    try a.u32_(4);
    try a.u32_(16);
    try a.fixed(&@as([16]u8, @splat(0)));
    var d: cl.Decoder = .init(try nsmCall(t, .v4, .mon, a.bytes()));
    try t.expectEq(@as(u32, 1), try d.u32_(), "SM_MON's res_stat (STAT_FAIL)");
}

fn nsmNotify(t: *T) !void {
    try t.only(.znfsd);
    const s = try setup(t);
    const l = try h.nlm(t, .v4);
    try t.expectNlm(.granted, try l.lock(lockOf(s, 1, 0, 0), .{}));
    var a: cl.Args = .init(t.a());
    try a.string(s.caller);
    try a.u32_(3);
    // From another address, the notice frees nothing.
    _ = try nsmCall(t, .v6, .notify, a.bytes());
    try t.expectNlm(.denied, (try l.@"test"(lockOf(s, 2, 0, 0), true)).stat);
    _ = try nsmCall(t, .v4, .notify, a.bytes());
    try t.expectNlm(.granted, (try l.@"test"(lockOf(s, 2, 0, 0), true)).stat);
}
