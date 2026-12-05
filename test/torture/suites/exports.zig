//! Export rules as NFS sees them: nested exports (XDEV, their roots kept
//! in place), read-only exports, squashing, and acting as the caller.

const std = @import("std");
const cl = @import("../client.zig");
const h = @import("../harness.zig");
const T = h.T;
const Fh = cl.Fh;

pub const cases = [_]h.Case{
    .{ .name = "exports.xdev-rename", .spec = "RFC 1813 §3.3.14 (NFS3ERR_XDEV); AGENTS.md Nested exports", .run = xdevRename },
    .{ .name = "exports.xdev-link", .spec = "RFC 1813 §3.3.15 (NFS3ERR_XDEV); AGENTS.md Nested exports", .run = xdevLink },
    .{ .name = "exports.nested-root-handle", .spec = "AGENTS.md Nested exports (a path's export is the longest holding it)", .run = nestedRootHandle },
    .{ .name = "exports.root-rename-rmdir", .spec = "AGENTS.md Export roots (RENAME and RMDIR answer ACCES)", .run = rootRenameRmdir },
    .{ .name = "exports.holder-rename", .spec = "AGENTS.md Export roots (or of a directory holding one)", .run = holderRename },
    .{ .name = "exports.onto-root", .spec = "AGENTS.md Export roots (RENAME or LINK onto one's place)", .run = ontoRoot },
    .{ .name = "exports.ro-refusals", .spec = "RFC 1813 (NFS3ERR_ROFS); AGENTS.md Exports", .run = roRefusals },
    .{ .name = "exports.ro-access", .spec = "RFC 1813 §3.3.4; AGENTS.md Owner override (read-write exports only)", .run = roAccess },
    .{ .name = "exports.acting-as-caller", .spec = "AGENTS.md Acting as callers", .run = actingAsCaller },
    .{ .name = "exports.squash-root", .spec = "AGENTS.md Exports (squash=root by default); AGENTS.md Anon", .run = squashRoot },
    .{ .name = "exports.squash-all", .spec = "AGENTS.md OPTION squash=all", .run = squashAll },
};

/// The nested export's root and the directory holding it, found by
/// LOOKUP from `rw`'s root.
const Nested = struct { n: h.Nfs, root: Fh, holder: Fh, holder_parent: Fh, name: []const u8, holder_name: []const u8 };

fn nested(t: *T) !Nested {
    const path = try t.need(t.env.exports.nested, "no export nested in the read-write one (--nested)");
    const rw = t.env.exports.rw;
    if (!std.mem.startsWith(u8, path, rw) or path.len <= rw.len + 1 or path[rw.len] != '/')
        return t.fail("--nested {s} isn't inside {s}", .{ path, rw });
    const n = try t.nfs();
    var handles: std.ArrayList(Fh) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    try handles.append(t.a(), try t.root(rw));
    var it = std.mem.splitScalar(u8, path[rw.len + 1 ..], '/');
    while (it.next()) |part| {
        try names.append(t.a(), part);
        try handles.append(t.a(), try n.find(handles.getLast(), part));
    }
    const k = names.items.len;
    return .{
        .n = n,
        .root = handles.items[k],
        .holder = handles.items[k - 1],
        .holder_parent = if (k >= 2) handles.items[k - 2] else handles.items[0],
        .name = names.items[k - 1],
        .holder_name = if (k >= 2) names.items[k - 2] else "",
    };
}

fn xdevRename(t: *T) !void {
    const x = try nested(t);
    const d = try t.scratch();
    _ = try d.file("f", "");
    try t.expectStatus(.xdev, (try d.n.rename(d.fh, "f", x.root, try t.str("znfst-{s}", .{try t.unique()}))).status);
    try t.expectStatus(.ok, (try d.n.lookup(d.fh, "f")).status);
}

fn xdevLink(t: *T) !void {
    const x = try nested(t);
    const d = try t.scratch();
    const f = try d.file("f", "");
    try t.expectStatus(.xdev, try d.n.link(f, x.root, try t.str("znfst-{s}", .{try t.unique()})));
}

fn nestedRootHandle(t: *T) !void {
    try t.only(.znfsd);
    const x = try nested(t);
    const mounted = try t.root(t.env.exports.nested.?);
    try t.expect(mounted.eql(x.root), "LOOKUP reached the nested root with another handle than MNT gives", .{});
    // `..` stops at the nested export's root.
    const up = try x.n.lookup(x.root, "..");
    try t.expectStatus(.ok, up.status);
    try t.expectEq((try x.n.attr(x.root)).fileid, up.attr.?.fileid, "`..` of the nested root's fileid");
}

fn rootRenameRmdir(t: *T) !void {
    try t.only(.znfsd);
    const x = try nested(t);
    try t.expectStatus(.acces, (try x.n.rename(x.holder, x.name, x.holder, "znfst-moved")).status);
    try t.expectStatus(.acces, (try x.n.rmdir(x.holder, x.name)).status);
    try t.expectStatus(.ok, (try x.n.getattr(x.root)).status);
}

fn holderRename(t: *T) !void {
    try t.only(.znfsd);
    const x = try nested(t);
    if (x.holder_name.len == 0) return t.skip("the nested export lies directly in the read-write one");
    try t.expectStatus(.acces, (try x.n.rename(x.holder_parent, x.holder_name, x.holder_parent, "znfst-moved")).status);
    try t.expectStatus(.acces, (try x.n.rmdir(x.holder_parent, x.holder_name)).status);
}

fn ontoRoot(t: *T) !void {
    try t.only(.znfsd);
    const x = try nested(t);
    const d = try t.scratch();
    _ = try d.dir("empty");
    const f = try d.file("f", "");
    try t.expectStatus(.acces, (try d.n.rename(d.fh, "empty", x.holder, x.name)).status);
    try t.expectStatus(.acces, try d.n.link(f, x.holder, x.name));
    try t.expectStatus(.ok, (try d.n.lookup(d.fh, "empty")).status);
}

/// The read-only export's root and a regular file in it.
fn readOnly(t: *T) !struct { n: h.Nfs, root: Fh, file: Fh } {
    const path = try t.need(t.env.exports.ro, "no read-only export (--ro)");
    const n = try t.nfs();
    const root = try t.root(path);
    var cookie: u64 = 0;
    var verf: [8]u8 = @splat(0);
    for (0..100) |_| {
        const l = try n.readdirplus(root, cookie, verf, 4096, 32 * 1024);
        try t.expectStatus(.ok, l.status);
        for (l.entries) |e| if (e.attr) |at| if (at.type == .reg) {
            return .{ .n = n, .root = root, .file = e.handle orelse continue };
        };
        if (l.eof or l.entries.len == 0) break;
        cookie = l.entries[l.entries.len - 1].cookie;
        verf = l.verf;
    }
    return t.skip("the read-only export holds no regular file");
}

fn roRefusals(t: *T) !void {
    const ro = try readOnly(t);
    const n = ro.n;
    try t.expectStatus(.rofs, (try n.create(ro.root, "znfst-new", .{ .guarded = .{} })).status);
    try t.expectStatus(.rofs, (try n.mkdir(ro.root, "znfst-new", .{})).status);
    try t.expectStatus(.rofs, (try n.symlink(ro.root, "znfst-new", "x")).status);
    try t.expectStatus(.rofs, (try n.write(ro.file, 0, .file_sync, "x")).status);
    try t.expectStatus(.rofs, (try n.setattr(ro.file, .{ .mode = 0o600 })).status);
    try t.expectStatus(.rofs, (try n.setattr(ro.root, .{ .mtime = .server })).status);
    const r = try n.read(ro.file, 0, 16);
    try t.expectStatus(.ok, r.status);
    try t.expectStatus(.ok, (try n.lookup(ro.root, ".")).status);
}

fn roAccess(t: *T) !void {
    const ro = try readOnly(t);
    const want = cl.access.read | cl.access.modify | cl.access.extend | cl.access.delete;
    const r = try ro.n.access(ro.file, want);
    try t.expectStatus(.ok, r.status);
    try t.expect(r.granted & (cl.access.modify | cl.access.extend | cl.access.delete) == 0, "ACCESS on a read-only export grants {x}", .{r.granted});
    const dr = try ro.n.access(ro.root, want);
    try t.expect(dr.granted & (cl.access.modify | cl.access.extend | cl.access.delete) == 0, "ACCESS on a read-only export's root grants {x}", .{dr.granted});
}

fn actingAsCaller(t: *T) !void {
    try t.needRoot();
    const d = try t.scratch();
    const as: cl.Cred = .{ .uid = 4242, .gid = 4242 };
    const n = try t.nfsAs(as);
    const mine = try n.mkdir(d.fh, "mine", .{ .mode = 0o755 });
    try t.expectStatus(.ok, mine.status);
    try t.expectEq(@as(u32, 4242), mine.attr.?.uid, "a new directory's owner");
    try t.expectEq(@as(u32, 4242), mine.attr.?.gid, "a new directory's group");
    // Another user can't write in it; a member of its group can, once
    // the group may.
    const other = try t.nfsAs(.{ .uid = 4243, .gid = 4243 });
    try t.expectStatus(.acces, (try other.create(mine.fh.?, "f", .{ .guarded = .{} })).status);
    try t.expectStatus(.ok, (try n.setattr(mine.fh.?, .{ .mode = 0o775 })).status);
    const member = try t.nfsAs(.{ .uid = 4243, .gid = 4243, .gids = &.{4242} });
    const f = try member.create(mine.fh.?, "f", .{ .guarded = .{ .mode = 0o600 } });
    try t.expectStatus(.ok, f.status);
    try t.expectEq(@as(u32, 4243), f.attr.?.uid, "the member's file's owner");
    // The member's private file is out of the directory owner's reach.
    try t.expectStatus(.acces, (try n.read(f.fh.?, 0, 1)).status);
}

fn squashRoot(t: *T) !void {
    try t.needRoot();
    const d = try t.scratch();
    const root = try t.nfsAs(.{ .uid = 0, .gid = 0 });
    const f = try root.create(d.fh, "byroot", .{ .guarded = .{ .mode = 0o644 } });
    try t.expectStatus(.ok, f.status);
    try t.expect(f.attr.?.uid != 0, "root's file is owned by root: not squashed", .{});
    if (t.env.nobody) |nobody| try t.expectEq(nobody, f.attr.?.uid, "a squashed root's file's owner");
    // Squashed, root can't reach what only its owner may.
    const mine = try d.file("private", "x");
    try t.expectStatus(.ok, (try d.n.setattr(mine, .{ .mode = 0o600 })).status);
    try t.expectStatus(.acces, (try root.read(mine, 0, 1)).status);
}

fn squashAll(t: *T) !void {
    try t.needRoot();
    const path = try t.need(t.env.exports.all, "no export squashing every caller (--all)");
    const d = try t.scratchIn(path);
    const f = try d.n.create(d.fh, "f", .{ .guarded = .{ .mode = 0o644 } });
    try t.expectStatus(.ok, f.status);
    try t.expect(f.attr.?.uid != t.env.cred.uid, "the file's owner is the caller, {d}: not squashed", .{t.env.cred.uid});
    if (t.env.nobody) |nobody| try t.expectEq(nobody, f.attr.?.uid, "a squashed caller's file's owner");
}
