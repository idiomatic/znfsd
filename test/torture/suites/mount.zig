//! MOUNT v3 (RFC 1813, appendix I): MNT inside and outside exports and
//! through links, EXPORT and DUMP visibility, and UMNT.

const std = @import("std");
const cl = @import("../client.zig");
const h = @import("../harness.zig");
const T = h.T;

pub const cases = [_]h.Case{
    .{ .name = "mount.export-root", .spec = "RFC 1813 §5.2.1 (MNT); AGENTS.md Exports (AUTH_SYS)", .run = exportRoot },
    .{ .name = "mount.subdirectory", .spec = "AGENTS.md MNT (a path inside an export)", .run = subdirectory },
    .{ .name = "mount.missing-inside", .spec = "AGENTS.md MNT", .run = missingInside },
    .{ .name = "mount.outside", .spec = "AGENTS.md MNT (ACCES unless inside an export)", .run = outside },
    .{ .name = "mount.missing-outside", .spec = "AGENTS.md MNT (tells nothing of other paths)", .run = missingOutside },
    .{ .name = "mount.dotdot", .spec = "AGENTS.md MNT; AGENTS.md Paths from clients", .run = dotdot },
    .{ .name = "mount.link-out", .spec = "AGENTS.md MNT (reached without links)", .run = linkOut },
    .{ .name = "mount.link-in", .spec = "AGENTS.md MNT; mount.zig canonical paths", .run = linkIn },
    .{ .name = "mount.dangling-link", .spec = "AGENTS.md MNT (tells nothing of other paths)", .run = danglingLink },
    .{ .name = "mount.file", .spec = "RFC 1813 §5.2.1 (MNT3ERR_NOTDIR)", .run = file },
    .{ .name = "mount.hidden", .spec = "AGENTS.md Strangers; AGENTS.md MNT", .run = hidden },
    .{ .name = "mount.by-address", .spec = "AGENTS.md Rule matching (by address)", .run = byAddress },
    .{ .name = "mount.export-list", .spec = "AGENTS.md MOUNT EXPORT and DUMP (only the caller's)", .run = exportList },
    .{ .name = "mount.dump-own", .spec = "AGENTS.md MOUNT EXPORT and DUMP (its own mount records)", .run = dumpOwn },
    .{ .name = "mount.umnt", .spec = "AGENTS.md Mount records (UMNT canonicalizes, else trims trailing slashes)", .run = umnt },
    .{ .name = "mount.version-1", .spec = "mount.zig (versions 1 and 2 list but don't mount); RFC 1813 appendix I", .run = version1 },
};

fn exportRoot(t: *T) !void {
    const m = try t.mount();
    const r = try m.mnt(t.env.exports.rw);
    try t.expectMount(.ok, r.status);
    try t.expect(std.mem.indexOfScalar(u32, r.flavors, 1) != null, "flavors {any} lack AUTH_SYS", .{r.flavors});
    const n = try t.nfs();
    try t.expectEq(cl.Ftype.dir, (try n.attr(r.fh.?)).type, "the root's type");
}

fn subdirectory(t: *T) !void {
    const d = try t.scratch();
    const m = try t.mount();
    const r = try m.mnt(try t.str("{s}/{s}", .{ t.env.exports.rw, d.name }));
    try t.expectMount(.ok, r.status);
    try t.expectEq((try d.n.attr(d.fh)).fileid, (try d.n.attr(r.fh.?)).fileid, "the mounted directory's fileid");
}

fn missingInside(t: *T) !void {
    const m = try t.mount();
    const r = try m.mnt(try t.str("{s}/znfst-missing-{s}", .{ t.env.exports.rw, try t.unique() }));
    try t.expectMount(.noent, r.status);
}

fn outside(t: *T) !void {
    const m = try t.mount();
    try t.expectMount(.acces, (try m.mnt("/")).status);
    const parent = std.fs.path.dirname(t.env.exports.rw) orelse "/";
    try t.expectMount(.acces, (try m.mnt(parent)).status);
}

fn missingOutside(t: *T) !void {
    try t.only(.znfsd);
    const m = try t.mount();
    try t.expectMount(.acces, (try m.mnt(try t.str("/znfst-missing-{s}", .{try t.unique()}))).status);
}

fn dotdot(t: *T) !void {
    const d = try t.scratch();
    _ = try d.dir("sub");
    const m = try t.mount();
    // Up and back down stays inside; up past the root leaves.
    try t.expectMount(.ok, (try m.mnt(try t.str("{s}/{s}/sub/..", .{ t.env.exports.rw, d.name }))).status);
    try t.expectMount(.acces, (try m.mnt(try t.str("{s}/..", .{t.env.exports.rw}))).status);
}

fn linkOut(t: *T) !void {
    const d = try t.scratch();
    try t.expectStatus(.ok, (try d.n.symlink(d.fh, "out", "/")).status);
    const m = try t.mount();
    try t.expectMount(.acces, (try m.mnt(try t.str("{s}/{s}/out", .{ t.env.exports.rw, d.name }))).status);
}

fn linkIn(t: *T) !void {
    const d = try t.scratch();
    const sub = try d.dir("sub");
    try t.expectStatus(.ok, (try d.n.symlink(d.fh, "in", "sub")).status);
    const m = try t.mount();
    const r = try m.mnt(try t.str("{s}/{s}/in", .{ t.env.exports.rw, d.name }));
    try t.expectMount(.ok, r.status);
    try t.expectEq((try d.n.attr(sub)).fileid, (try d.n.attr(r.fh.?)).fileid, "the link's target's fileid");
}

fn danglingLink(t: *T) !void {
    try t.only(.znfsd);
    const d = try t.scratch();
    try t.expectStatus(.ok, (try d.n.symlink(d.fh, "dangling", "nowhere")).status);
    const m = try t.mount();
    try t.expectMount(.acces, (try m.mnt(try t.str("{s}/{s}/dangling", .{ t.env.exports.rw, d.name }))).status);
}

fn file(t: *T) !void {
    try t.only(.znfsd);
    const d = try t.scratch();
    _ = try d.file("f", "x");
    const m = try t.mount();
    try t.expectMount(.notdir, (try m.mnt(try t.str("{s}/{s}/f", .{ t.env.exports.rw, d.name }))).status);
}

fn hidden(t: *T) !void {
    const path = try t.need(t.env.exports.hidden, "no export admitting neither address (--hidden)");
    const m = try t.mount();
    try t.expectMount(.acces, (try m.mnt(path)).status);
    try t.expectMount(.acces, (try m.mnt(try t.str("{s}/znfst-missing", .{path}))).status);
}

fn byAddress(t: *T) !void {
    const path = try t.need(t.env.exports.v4only, "no export admitting only the IPv4 address (--v4only)");
    const m4 = try t.mount();
    try t.expectMount(.ok, (try m4.mnt(path)).status);
    const m6: h.Mount = .{ .t = t, .c = try t.connAs(.mount, .v6, t.env.cred) };
    try t.expectMount(.acces, (try m6.mnt(path)).status);
}

fn contains(list: []const h.Mount.Export, path: []const u8) ?h.Mount.Export {
    for (list) |e| if (std.mem.eql(u8, e.dir, path)) return e;
    return null;
}

fn exportList(t: *T) !void {
    try t.only(.znfsd);
    const m = try t.mount();
    const list = try m.exportList();
    const rw = contains(list, t.env.exports.rw) orelse return t.fail("EXPORT lacks {s}", .{t.env.exports.rw});
    try t.expect(rw.groups.len == 1, "{s} has {d} groups, not the one rule's client", .{ rw.dir, rw.groups.len });
    if (t.env.exports.hidden) |p| try t.expect(contains(list, p) == null, "EXPORT shows {s}, which doesn't admit us", .{p});
    if (t.env.exports.v4only) |p| {
        try t.expect(contains(list, p) != null, "EXPORT lacks {s} for IPv4", .{p});
        const m6: h.Mount = .{ .t = t, .c = try t.connAs(.mount, .v6, t.env.cred) };
        const list6 = try m6.exportList();
        try t.expect(contains(list6, p) == null, "EXPORT shows {s} to IPv6, which it doesn't admit", .{p});
        try t.expect(contains(list6, t.env.exports.rw) != null, "EXPORT lacks {s} for IPv6", .{t.env.exports.rw});
    }
}

fn dumpOwn(t: *T) !void {
    try t.only(.znfsd);
    const m = try t.mount();
    try t.expectMount(.ok, (try m.mnt(t.env.exports.rw)).status);
    const mine = try m.dump();
    var host: ?[]const u8 = null;
    for (mine) |e| if (std.mem.eql(u8, e.dir, t.env.exports.rw)) {
        host = e.host;
    };
    const v4_host = host orelse return t.fail("DUMP lacks {s} after MNT", .{t.env.exports.rw});
    for (mine) |e| try t.expect(std.mem.eql(u8, e.host, v4_host), "DUMP shows another host's record: {s} {s}", .{ e.host, e.dir });
    const m6: h.Mount = .{ .t = t, .c = try t.connAs(.mount, .v6, t.env.cred) };
    for (try m6.dump()) |e| try t.expect(!std.mem.eql(u8, e.host, v4_host), "DUMP from IPv6 shows {s}'s record of {s}", .{ e.host, e.dir });
}

fn umnt(t: *T) !void {
    const m = try t.mount();
    try t.expectMount(.ok, (try m.mnt(t.env.exports.rw)).status);
    try m.umnt(try t.str("{s}/", .{t.env.exports.rw}));
    if (t.env.profile != .znfsd) return;
    for (try m.dump()) |e| try t.expect(!std.mem.eql(u8, e.dir, t.env.exports.rw), "DUMP still shows {s} after UMNT of it with a trailing slash", .{e.dir});
}

fn version1(t: *T) !void {
    try t.only(.znfsd);
    const c = try t.conn(.mount);
    var a: cl.Args = .init(t.a());
    try a.string(t.env.exports.rw);
    const r = try c.callAs(.mount, 1, @backingInt(cl.MountProc.mnt), t.env.cred, a.bytes());
    defer r.deinit();
    try t.expect(r.outcome == .success, "MNT v1: {any}", .{r.outcome});
    var d = r.decoder();
    try t.expectEq(@as(u32, @backingInt(cl.MountStatus.notsupp)), try d.u32_(), "MNT v1's status");
    // Listing still works in version 1.
    const e = try c.callAs(.mount, 1, @backingInt(cl.MountProc.@"export"), t.env.cred, "");
    defer e.deinit();
    try t.expect(e.outcome == .success and e.results.len >= 4, "EXPORT v1: {any}", .{e.outcome});
}
