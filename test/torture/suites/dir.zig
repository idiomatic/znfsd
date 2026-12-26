//! READDIR and READDIRPLUS (RFC 1813, sections 3.3.16 and 3.3.17): whole
//! listings in small replies, TOOSMALL, cookies and their verifiers.

const std = @import("std");
const cl = @import("../client.zig");
const h = @import("../harness.zig");
const T = h.T;

pub const cases = [_]h.Case{
    .{ .name = "dir.readdir-all", .spec = "RFC 1813 §3.3.16 (cookies resume a listing)", .run = readdirAll },
    .{ .name = "dir.readdirplus-all", .spec = "RFC 1813 §3.3.17", .run = readdirplusAll },
    .{ .name = "dir.toosmall", .spec = "docs/reference.md, Protocol, READDIR and READDIRPLUS (NFS3ERR_TOOSMALL when no entry fits)", .run = toosmall },
    .{ .name = "dir.toosmall-long-name", .spec = "docs/reference.md, Protocol, READDIR and READDIRPLUS (NFS3ERR_TOOSMALL when no entry fits)", .run = toosmallLongName },
    .{ .name = "dir.dircount-hint", .spec = "docs/reference.md, Protocol, READDIR and READDIRPLUS (`dircount` a hint the first entry may exceed)", .run = dircountHint },
    .{ .name = "dir.bad-cookie", .spec = "RFC 1813 §3.3.16 (NFS3ERR_BAD_COOKIE)", .run = badCookie },
    .{ .name = "dir.verifier-changes", .spec = "RFC 1813 §3.3.16 (cookieverf)", .run = verifierChanges },
    .{ .name = "dir.reversed-verifier", .spec = "docs/reference.md, Protocol, READDIR and READDIRPLUS (a verifier byte-reversed, as Windows returns it)", .run = reversedVerifier },
    .{ .name = "dir.cookie-zero", .spec = "RFC 1813 §3.3.16 (cookieverf ignored with cookie 0)", .run = cookieZero },
    .{ .name = "dir.not-directory", .spec = "RFC 1813 §3.3.16 (NFS3ERR_NOTDIR)", .run = notDirectory },
};

const count = 300;

/// A scratch directory holding `count` files, `f000` up.
fn filled(t: *T) !h.Dir {
    const d = try t.scratch();
    for (0..count) |i| {
        const r = try d.n.create(d.fh, try t.str("f{d:0>3}", .{i}), .{ .guarded = .{ .mode = 0o644 } });
        try t.expectStatus(.ok, r.status);
    }
    return d;
}

/// Every file and `.` and `..` exactly once.
fn expectAll(t: *T, names: []const []const u8) !void {
    var seen: [count]bool = @splat(false);
    var dots: u8 = 0;
    for (names) |n| {
        if (std.mem.eql(u8, n, ".") or std.mem.eql(u8, n, "..")) {
            dots += 1;
            continue;
        }
        const i = std.fmt.parseInt(usize, n[1..], 10) catch return t.fail("an unexpected name: {s}", .{n});
        try t.expect(i < count and !seen[i], "{s} listed twice, or unexpected", .{n});
        seen[i] = true;
    }
    try t.expectEq(@as(u8, 2), dots, "`.` and `..` listed");
    for (seen, 0..) |s, i| try t.expect(s, "f{d:0>3} missing from the listing", .{i});
}

fn readdirAll(t: *T) !void {
    const d = try filled(t);
    try expectAll(t, try d.n.names(d.fh, 1024));
    try expectAll(t, try d.n.names(d.fh, 64 * 1024));
}

fn readdirplusAll(t: *T) !void {
    const d = try filled(t);
    var names: std.ArrayList([]const u8) = .empty;
    var cookie: u64 = 0;
    var verf: [8]u8 = @splat(0);
    var calls: usize = 0;
    while (true) : (calls += 1) {
        try t.expect(calls < 1000, "READDIRPLUS never reached the end", .{});
        const l = try d.n.readdirplus(d.fh, cookie, verf, 1024, 4096);
        try t.expectStatus(.ok, l.status);
        for (l.entries) |e| {
            try names.append(t.a(), e.name);
            if (std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
            const fh = e.handle orelse return t.fail("{s} has no handle", .{e.name});
            const at = e.attr orelse return t.fail("{s} has no attributes", .{e.name});
            try t.expectEq(at.fileid, e.fileid, "an entry's fileid against its attributes'");
            if (std.mem.eql(u8, e.name, "f123")) try t.expectEq(at.fileid, (try d.n.attr(fh)).fileid, "f123's handle's fileid");
        }
        if (l.eof) break;
        try t.expect(l.entries.len > 0, "an empty reply short of the end", .{});
        cookie = l.entries[l.entries.len - 1].cookie;
        verf = l.verf;
    }
    try t.expect(calls > 1, "{d} entries in one 4 KiB reply", .{names.items.len});
    try expectAll(t, names.items);
}

fn toosmall(t: *T) !void {
    const d = try t.scratch();
    const zero: [8]u8 = @splat(0);
    try t.expectStatus(.toosmall, (try d.n.readdir(d.fh, 0, zero, 100)).status);
    // READDIRPLUS's entries, with their attributes and handles, are larger.
    try t.expectStatus(.toosmall, (try d.n.readdirplus(d.fh, 0, zero, 256, 256)).status);
}

fn toosmallLongName(t: *T) !void {
    try t.only(.znfsd);
    const d = try t.scratch();
    _ = try d.file(&@as([255]u8, @splat('n')), "");
    const zero: [8]u8 = @splat(0);
    // Resumed just before the long entry, wherever the file system puts
    // it among `.` and `..`, the next entry can't fit 300 bytes.
    const first = try d.n.readdir(d.fh, 0, zero, 4096);
    try t.expectStatus(.ok, first.status);
    var after: u64 = 0;
    for (first.entries) |e| {
        if (e.name.len == 255) break;
        after = e.cookie;
    } else return t.fail("READDIR didn't list the long name", .{});
    try t.expectStatus(.toosmall, (try d.n.readdir(d.fh, after, first.verf, 300)).status);
}

fn dircountHint(t: *T) !void {
    const d = try t.scratch();
    _ = try d.file("f", "");
    const l = try d.n.readdirplus(d.fh, 0, @splat(0), 1, 64 * 1024);
    try t.expectStatus(.ok, l.status);
    try t.expect(l.entries.len >= 1, "dircount 1 gave no entries", .{});
}

fn badCookie(t: *T) !void {
    try t.only(.znfsd);
    const d = try filled(t);
    const first = try d.n.readdir(d.fh, 0, @splat(0), 1024);
    try t.expectStatus(.ok, first.status);
    try t.expect(!first.eof, "300 entries fit 1 KiB", .{});
    const cookie = first.entries[first.entries.len - 1].cookie;
    var wrong = first.verf;
    wrong[3] ^= 0x55;
    try t.expectStatus(.bad_cookie, (try d.n.readdir(d.fh, cookie, wrong, 1024)).status);
    try t.expectStatus(.bad_cookie, (try d.n.readdirplus(d.fh, cookie, wrong, 1024, 4096)).status);
    try t.expectStatus(.ok, (try d.n.readdir(d.fh, cookie, first.verf, 1024)).status);
}

fn verifierChanges(t: *T) !void {
    try t.only(.znfsd);
    const d = try filled(t);
    const first = try d.n.readdir(d.fh, 0, @splat(0), 1024);
    const cookie = first.entries[first.entries.len - 1].cookie;
    // A change to the directory makes old cookies meaningless.
    for (0..20) |i| {
        _ = try d.file(try t.str("new{d}", .{i}), "");
        const again = try d.n.readdir(d.fh, 0, @splat(0), 1024);
        if (!std.mem.eql(u8, &again.verf, &first.verf)) {
            try t.expectStatus(.bad_cookie, (try d.n.readdir(d.fh, cookie, first.verf, 1024)).status);
            return;
        }
    }
    return t.fail("the verifier didn't change as the directory did", .{});
}

fn reversedVerifier(t: *T) !void {
    try t.only(.znfsd);
    const d = try filled(t);
    const first = try d.n.readdir(d.fh, 0, @splat(0), 1024);
    const cookie = first.entries[first.entries.len - 1].cookie;
    var reversed = first.verf;
    std.mem.reverse(u8, &reversed);
    const next = try d.n.readdir(d.fh, cookie, reversed, 1024);
    try t.expectStatus(.ok, next.status);
    try t.expect(next.entries.len > 0, "no entries after a reversed verifier", .{});
}

fn cookieZero(t: *T) !void {
    const d = try t.scratch();
    _ = try d.file("f", "");
    const l = try d.n.readdir(d.fh, 0, "garbage!".*, 4096);
    try t.expectStatus(.ok, l.status);
    try t.expect(l.eof, "three entries didn't fit 4 KiB", .{});
    try t.expectEq(@as(usize, 3), l.entries.len, "entries");
}

fn notDirectory(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "");
    try t.expectStatus(.notdir, (try d.n.readdir(f, 0, @splat(0), 4096)).status);
    try t.expectStatus(.notdir, (try d.n.readdirplus(f, 0, @splat(0), 4096, 4096)).status);
}
