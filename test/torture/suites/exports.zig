//! Export rules as NFS sees them: nested exports (XDEV, their roots kept
//! in place), read-only exports, and `writers` and `readers` by UID.

const std = @import("std");
const cl = @import("../client.zig");
const h = @import("../harness.zig");
const T = h.T;
const Fh = cl.Fh;

pub const cases = [_]h.Case{
    .{ .name = "exports.xdev-rename", .spec = "RFC 1813 §3.3.14 (NFS3ERR_XDEV); docs/reference.md, Exports, Nested exports", .run = xdevRename },
    .{ .name = "exports.xdev-link", .spec = "RFC 1813 §3.3.15 (NFS3ERR_XDEV); docs/reference.md, Exports, Nested exports", .run = xdevLink },
    .{ .name = "exports.nested-root-handle", .spec = "docs/reference.md, Exports, Nested exports (a path's export is the longest holding it)", .run = nestedRootHandle },
    .{ .name = "exports.root-rename-rmdir", .spec = "docs/reference.md, Exports, Export roots (RENAME and RMDIR answer ACCES)", .run = rootRenameRmdir },
    .{ .name = "exports.holder-rename", .spec = "docs/reference.md, Exports, Export roots (or of a directory holding one)", .run = holderRename },
    .{ .name = "exports.onto-root", .spec = "docs/reference.md, Exports, Export roots (RENAME or LINK onto one's place)", .run = ontoRoot },
    .{ .name = "exports.ro-refusals", .spec = "docs/reference.md, Identity and access, UID lists (nothing for none); docs/reference.md, Identity and access, Procedures (else ACCES); Linux: NFS3ERR_ROFS", .run = roRefusals },
    .{ .name = "exports.ro-access", .spec = "RFC 1813 §3.3.4; docs/reference.md, Identity and access, ACCESS", .run = roAccess },
    .{ .name = "exports.writer", .spec = "docs/reference.md, Identity and access, UID lists; docs/reference.md, Identity and access, Procedures (changes need a writer)", .run = writer },
    .{ .name = "exports.reader", .spec = "docs/reference.md, Identity and access, Procedures (reads need a reader, changes a writer)", .run = reader },
    .{ .name = "exports.other-uid", .spec = "docs/reference.md, Identity and access, Procedures (attributes for any caller, else ACCES)", .run = otherUid },
    .{ .name = "exports.uid-zero", .spec = "docs/reference.md, Identity and access, UID lists (UID 0 is an ordinary UID)", .run = uidZero },
    .{ .name = "exports.access-by-list", .spec = "docs/reference.md, Identity and access, ACCESS (by the lists, within the daemon's own access)", .run = accessByList },
    .{ .name = "exports.new-files-daemons", .spec = "docs/reference.md, Identity and access, Owners (new files belong to the daemon's user); docs/reference.md, Identity and access, One user", .run = newFilesDaemons },
    .{ .name = "exports.mnt-any-uid", .spec = "docs/reference.md, Exports, MNT (UID lists don't apply)", .run = mntAnyUid },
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
    // znfsd refuses a caller who isn't a writer; Linux, a read-only export.
    const want: cl.Status = switch (t.env.profile) {
        .znfsd => .acces,
        .linux => .rofs,
    };
    try t.expectStatus(want, (try n.create(ro.root, "znfst-new", .{ .guarded = .{} })).status);
    try t.expectStatus(want, (try n.mkdir(ro.root, "znfst-new", .{})).status);
    try t.expectStatus(want, (try n.symlink(ro.root, "znfst-new", "x")).status);
    try t.expectStatus(want, (try n.write(ro.file, 0, .file_sync, "x")).status);
    try t.expectStatus(want, (try n.setattr(ro.file, .{ .mode = 0o600 })).status);
    try t.expectStatus(want, (try n.setattr(ro.root, .{ .mtime = .server })).status);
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

/// The UID-lists export's root, and a file and a directory in it that its
/// writer made, removed when the case ends.
const Lists = struct { root: Fh, file: Fh, dir: Fh, name: []const u8, w: h.Nfs };

fn lists(t: *T) !Lists {
    try t.only(.znfsd);
    const path = try t.need(t.env.exports.lists, "no export with UID lists (--lists)");
    const w = try t.nfsAs(h.lists.writer);
    const root = try t.root(path);
    const name = try t.str("znfst-{s}", .{try t.unique()});
    const made = try w.mkdir(root, name, .{ .mode = 0o755 });
    try t.expectStatus(.ok, made.status);
    try t.scratches.append(t.gpa, .{ .parent = root, .name = name, .cred = h.lists.writer });
    const f = try w.create(made.fh.?, "f", .{ .guarded = .{ .mode = 0o644 } });
    try t.expectStatus(.ok, f.status);
    try t.expectStatus(.ok, (try w.write(f.fh.?, 0, .file_sync, "listed")).status);
    return .{ .root = root, .file = f.fh.?, .dir = made.fh.?, .name = name, .w = w };
}

fn writer(t: *T) !void {
    const l = try lists(t);
    const w = l.w;
    try t.expectStatus(.ok, (try w.read(l.file, 0, 6)).status);
    try t.expectStatus(.ok, (try w.setattr(l.file, .{ .mode = 0o600 })).status);
    try t.expectStatus(.ok, (try w.symlink(l.dir, "l", "f")).status);
    try t.expectStatus(.ok, (try w.rename(l.dir, "l", l.dir, "l2")).status);
    try t.expectStatus(.ok, try w.link(l.file, l.dir, "hard"));
    try t.expectStatus(.ok, (try w.commit(l.file, 0, 0)).status);
    try t.expectStatus(.ok, (try w.remove(l.dir, "hard")).status);
    try t.expectStatus(.ok, (try w.remove(l.dir, "l2")).status);
}

fn reader(t: *T) !void {
    const l = try lists(t);
    const r = try t.nfsAs(h.lists.reader);
    // Reads.
    try t.expectStatus(.ok, (try r.lookup(l.dir, "f")).status);
    const rd = try r.read(l.file, 0, 6);
    try t.expectStatus(.ok, rd.status);
    try t.expect(std.mem.eql(u8, rd.data, "listed"), "the reader read {s}", .{rd.data});
    try t.expectStatus(.ok, (try r.readdir(l.dir, 0, @splat(0), 4096)).status);
    try t.expectStatus(.ok, (try r.readdirplus(l.dir, 0, @splat(0), 4096, 8192)).status);
    // Changes, and COMMIT.
    try t.expectStatus(.acces, (try r.create(l.dir, "new", .{ .guarded = .{} })).status);
    try t.expectStatus(.acces, (try r.mkdir(l.dir, "new", .{})).status);
    try t.expectStatus(.acces, (try r.symlink(l.dir, "new", "f")).status);
    try t.expectStatus(.acces, (try r.mkfifo(l.dir, "new")).status);
    try t.expectStatus(.acces, (try r.write(l.file, 0, .file_sync, "x")).status);
    try t.expectStatus(.acces, (try r.setattr(l.file, .{ .mode = 0o600 })).status);
    try t.expectStatus(.acces, (try r.rename(l.dir, "f", l.dir, "g")).status);
    try t.expectStatus(.acces, try r.link(l.file, l.dir, "hard"));
    try t.expectStatus(.acces, (try r.remove(l.dir, "f")).status);
    try t.expectStatus(.acces, (try r.rmdir(l.root, l.name)).status);
    try t.expectStatus(.acces, (try r.commit(l.file, 0, 0)).status);
    try t.expectStatus(.ok, (try l.w.lookup(l.dir, "f")).status);
}

/// A UID in neither list: attributes, and nothing else.
fn otherUid(t: *T) !void {
    const l = try lists(t);
    try expectOther(t, l, try t.nfsAs(h.lists.other));
}

fn expectOther(t: *T, l: Lists, o: h.Nfs) !void {
    try t.expectStatus(.ok, (try o.getattr(l.file)).status);
    try t.expectStatus(.ok, (try o.getattr(l.root)).status);
    inline for (.{ .fsinfo, .fsstat, .pathconf }) |p| try t.expectStatus(.ok, try o.statusOf(p, l.root.slice()));
    const a = try o.access(l.file, cl.access.read | cl.access.modify | cl.access.extend | cl.access.execute);
    try t.expectStatus(.ok, a.status);
    try t.expectEq(@as(u32, 0), a.granted, "ACCESS granted to a UID in neither list");
    try t.expectStatus(.acces, (try o.lookup(l.dir, "f")).status);
    try t.expectStatus(.acces, (try o.read(l.file, 0, 6)).status);
    try t.expectStatus(.acces, (try o.readdir(l.dir, 0, @splat(0), 4096)).status);
    try t.expectStatus(.acces, (try o.create(l.dir, "new", .{ .guarded = .{} })).status);
    try t.expectStatus(.acces, (try o.write(l.file, 0, .file_sync, "x")).status);
}

/// Root's UID gets no more than any other unlisted UID.
fn uidZero(t: *T) !void {
    const l = try lists(t);
    try expectOther(t, l, try t.nfsAs(.{ .uid = 0, .gid = 0 }));
}

fn accessByList(t: *T) !void {
    const l = try lists(t);
    const all = cl.access.read | cl.access.lookup | cl.access.modify | cl.access.extend | cl.access.delete | cl.access.execute;
    const changes = cl.access.modify | cl.access.extend | cl.access.delete;
    // A writer: modes permitting, everything (0644: no execute).
    const wf = try l.w.access(l.file, all);
    try t.expectStatus(.ok, wf.status);
    try t.expect(wf.granted & cl.access.read != 0 and wf.granted & (cl.access.modify | cl.access.extend) == cl.access.modify | cl.access.extend, "ACCESS on a 0644 file granted its writer {x}", .{wf.granted});
    try t.expect(wf.granted & cl.access.execute == 0, "ACCESS granted EXECUTE of a 0644 file: {x}", .{wf.granted});
    const wd = try l.w.access(l.dir, all);
    try t.expect(wd.granted & (cl.access.lookup | cl.access.modify | cl.access.delete) == cl.access.lookup | cl.access.modify | cl.access.delete, "ACCESS on a directory granted its writer {x}", .{wd.granted});
    // A reader: reading and looking up only.
    const r = try t.nfsAs(h.lists.reader);
    const rf = try r.access(l.file, all);
    try t.expectStatus(.ok, rf.status);
    try t.expect(rf.granted & cl.access.read != 0, "ACCESS didn't grant a reader READ: {x}", .{rf.granted});
    try t.expectEq(@as(u32, 0), rf.granted & changes, "changes ACCESS granted a reader");
    const rd = try r.access(l.dir, all);
    try t.expect(rd.granted & cl.access.lookup != 0, "ACCESS didn't grant a reader LOOKUP: {x}", .{rd.granted});
    try t.expectEq(@as(u32, 0), rd.granted & changes, "changes ACCESS granted a reader on a directory");
}

/// Whoever writes, the file is the daemon's, as the export's root is.
fn newFilesDaemons(t: *T) !void {
    const l = try lists(t);
    const root = try l.w.attr(l.root);
    const f = try l.w.attr(l.file);
    try t.expectEq(root.uid, f.uid, "a writer's new file's owner (the export root's)");
    try t.expectEq(@as(u32, 0o644), f.mode & 0o7777, "a new file's mode, as sent");
}

fn mntAnyUid(t: *T) !void {
    try t.only(.znfsd);
    const path = try t.need(t.env.exports.lists, "no export with UID lists (--lists)");
    for ([_]cl.Cred{ h.lists.other, .{ .uid = 0, .gid = 0 } }) |cred| {
        const m = try t.mountAs(cred);
        try t.expectMount(.ok, (try m.mnt(path)).status);
    }
}
