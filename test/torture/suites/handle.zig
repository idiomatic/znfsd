//! File handles: garbage, wrong lengths, forged fields, other exports,
//! stale ones, and handles that outlive renames.

const std = @import("std");
const cl = @import("../client.zig");
const h = @import("../harness.zig");
const T = h.T;
const Fh = cl.Fh;

pub const cases = [_]h.Case{
    .{ .name = "handle.garbage", .spec = "RFC 1813 §2.6 (NFS3ERR_BADHANDLE); docs/reference.md, File handles, File handles (format version 2)", .run = garbage },
    .{ .name = "handle.wrong-length", .spec = "docs/reference.md, File handles, File handles (64 bytes); SECURITY.md File handles", .run = wrongLength },
    .{ .name = "handle.too-long", .spec = "RFC 1813 §2.5 (fhandle3 at most NFS3_FHSIZE, 64)", .run = tooLong },
    .{ .name = "handle.old-version", .spec = "docs/reference.md, File handles, File handles (format version 2)", .run = oldVersion },
    .{ .name = "handle.forged-inode", .spec = "docs/reference.md, File handles, Resolution (else NFS3ERR_STALE)", .run = forgedInode },
    .{ .name = "handle.wrong-export", .spec = "docs/reference.md, File handles, Resolution (confined to the handle's export)", .run = wrongExport },
    .{ .name = "handle.not-admitted", .spec = "docs/reference.md, Exports, Rule matching; docs/reference.md, Exports, Handles refused (STALE for an export not covering the host)", .run = notAdmitted },
    .{ .name = "handle.stale-after-remove", .spec = "RFC 1813 §2.6 (NFS3ERR_STALE)", .run = staleAfterRemove },
    .{ .name = "handle.stale-after-recreate", .spec = "docs/reference.md, File handles, Generation (a remade file is a different file)", .run = staleAfterRecreate },
    .{ .name = "handle.stale-directory", .spec = "RFC 1813 §2.6 (NFS3ERR_STALE)", .run = staleDirectory },
    .{ .name = "handle.survives-rename", .spec = "docs/reference.md, File handles, Last-known paths (moved by NFS renames)", .run = survivesRename },
    .{ .name = "handle.child-of-renamed", .spec = "docs/reference.md, File handles, Last-known paths (moved by NFS renames)", .run = childOfRenamed },
};

/// Statuses a malformed handle may get: znfsd's BADHANDLE, or under
/// another profile also STALE, which the RFC allows for any handle the
/// server doesn't recognize.
fn malformed(t: *T) []const cl.Status {
    return if (t.env.profile == .znfsd) &.{.badhandle} else &.{ .badhandle, .stale };
}

fn garbage(t: *T) !void {
    const n = try t.nfs();
    var b: [64]u8 = undefined;
    t.env.io.random(&b);
    b[0] = 0xee;
    try t.expectStatusIn(malformed(t), try n.statusOf(.getattr, &b));
    @memset(&b, 0);
    try t.expectStatusIn(malformed(t), try n.statusOf(.getattr, &b));
}

fn wrongLength(t: *T) !void {
    const root = try t.root(t.env.exports.rw);
    const n = try t.nfs();
    for ([_]usize{ 0, 1, 32, 63 }) |len| {
        try t.expectStatusIn(malformed(t), try n.statusOf(.getattr, root.slice()[0..@min(len, root.len)]));
    }
}

fn tooLong(t: *T) !void {
    const c = try t.conn(.nfs);
    var a: cl.Args = .init(t.a());
    try a.opaque_(&@as([65]u8, @splat(2)));
    const r = try c.call(@backingInt(cl.NfsProc.getattr), a.bytes());
    defer r.deinit();
    try t.expect(r.outcome == .garbage_args, "a 65-byte handle: {any}", .{r.outcome});
}

fn oldVersion(t: *T) !void {
    try t.only(.znfsd);
    var root = try t.root(t.env.exports.rw);
    root.bytes[0] = 1;
    const n = try t.nfs();
    try t.expectStatus(.badhandle, try n.statusOf(.getattr, root.slice()));
}

fn forgedInode(t: *T) !void {
    try t.only(.znfsd);
    const d = try t.scratch();
    var f = try d.file("f", "x");
    // The inode, past the format, kernel handle, export, and file system:
    // one no file has; the kernel's handle dropped, so only the path cache
    // could find it.
    std.mem.writeInt(u64, f.bytes[16..24], 0x7fff_ffff_ffff_fff1, .big);
    @memset(f.bytes[1..4], 0);
    @memset(f.bytes[28..64], 0);
    try t.expectStatus(.stale, try d.n.statusOf(.getattr, f.slice()));
}

fn wrongExport(t: *T) !void {
    try t.only(.znfsd);
    const d = try t.scratch();
    var f = try d.file("f", "x");
    // The handle's export ID (FNV-1a of the export's path) made another's.
    const other = t.env.exports.ro orelse t.env.exports.v4only orelse "/znfst/nowhere";
    std.mem.writeInt(u32, f.bytes[4..8], std.hash.Fnv1a_32.hash(other), .big);
    try t.expectStatus(.stale, try d.n.statusOf(.getattr, f.slice()));
    std.mem.writeInt(u32, f.bytes[4..8], 0x5eed_0000, .big);
    try t.expectStatus(.stale, try d.n.statusOf(.getattr, f.slice()));
}

fn notAdmitted(t: *T) !void {
    const path = try t.need(t.env.exports.v4only, "no export admitting only the IPv4 address (--v4only)");
    const root = try t.root(path);
    const n6: h.Nfs = .{ .t = t, .c = try t.connAs(.nfs, .v6, t.env.cred) };
    // znfsd answers as for no export, so the IPv6 address, which other
    // exports admit, learns nothing of this one; other servers may refuse.
    const want: []const cl.Status = if (t.env.profile == .znfsd) &.{.stale} else &.{ .acces, .stale };
    try t.expectStatusIn(want, try n6.statusOf(.getattr, root.slice()));
}

fn staleAfterRemove(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "x");
    try t.expectStatus(.ok, (try d.n.remove(d.fh, "f")).status);
    try t.expectStatus(.stale, try d.n.statusOf(.getattr, f.slice()));
    try t.expectStatus(.stale, (try d.n.read(f, 0, 10)).status);
}

fn staleAfterRecreate(t: *T) !void {
    const d = try t.scratch();
    const first = try d.file("f", "first");
    const inode = (try d.n.attr(first)).fileid;
    // Over several tries, as a file system only sometimes reuses an inode.
    for (0..8) |_| {
        try t.expectStatus(.ok, (try d.n.remove(d.fh, "f")).status);
        const again = try d.file("f", "again");
        try t.expect(!again.eql(first), "the new file got the removed one's handle", .{});
        try t.expectStatus(.stale, try d.n.statusOf(.getattr, first.slice()));
        if ((try d.n.attr(again)).fileid == inode) return;
    }
}

fn staleDirectory(t: *T) !void {
    const d = try t.scratch();
    const sub = try d.dir("sub");
    try t.expectStatus(.ok, (try d.n.rmdir(d.fh, "sub")).status);
    try t.expectStatus(.stale, (try d.n.lookup(sub, "x")).status);
    try t.expectStatus(.stale, (try d.n.create(sub, "x", .{ .guarded = .{} })).status);
}

fn survivesRename(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("before", "data");
    const id = (try d.n.attr(f)).fileid;
    try t.expectStatus(.ok, (try d.n.rename(d.fh, "before", d.fh, "after")).status);
    try t.expectEq(id, (try d.n.attr(f)).fileid, "fileid after the rename");
    const r = try d.n.read(f, 0, 4);
    try t.expectStatus(.ok, r.status);
    try t.expect(std.mem.eql(u8, r.data, "data"), "READ after the rename: {s}", .{r.data});
}

fn childOfRenamed(t: *T) !void {
    const d = try t.scratch();
    const sub = try d.dir("a");
    const f = try d.n.create(sub, "child", .{ .guarded = .{ .mode = 0o644 } });
    try t.expectStatus(.ok, f.status);
    try t.expectStatus(.ok, (try d.n.rename(d.fh, "a", d.fh, "b")).status);
    try t.expectStatus(.ok, (try d.n.getattr(f.fh.?)).status);
    try t.expectStatus(.ok, (try d.n.write(f.fh.?, 0, .file_sync, "moved")).status);
    const again = try d.n.find(try d.n.find(d.fh, "b"), "child");
    try t.expect(again.eql(f.fh.?), "the child's handle changed with its directory's name", .{});
}
