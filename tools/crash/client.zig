//! crash-client: the client side of the crash-consistency check. `make`
//! makes each kind of change a reply promises is durable, in a new
//! directory of EXPORT, recording every handle to STATE; the server's VM
//! is crashed right after; `check`, once znfsd serves again, finds each
//! recorded handle, before any lookup, then each change by name. See README.md beside
//! this file.

const std = @import("std");
const Io = std.Io;
const guest = @import("guest");
const Guest = guest.Guest;
const h = @import("harness");
const cl = h.cl;

const usage =
    \\usage: crash-client make SERVER EXPORT STATE [HELD]
    \\       crash-client check SERVER EXPORT STATE [--stale-handles]
    \\
;

/// znfsd's ports in the check: its defaults.
const ports: h.Ports = .{ .nfs = 2049, .mount = 20048 };
/// Files made only to hold their handles across the crash, by default.
const default_held = 700;

const Command = enum { make, check };

pub fn main(init: std.process.Init) !u8 {
    return guest.main(init, usage, run);
}

fn run(g: Guest, args: []const []const u8) !void {
    if (args.len < 4) return error.Usage;
    const command = std.meta.stringToEnum(Command, args[0]) orelse return error.Usage;
    const server = Io.net.IpAddress.parse(args[1], 0) catch return error.Usage;
    var env: h.Env = .{
        .gpa = std.heap.c_allocator,
        .io = g.io,
        .v4 = server,
        .ports = ports,
        .exports = .{ .rw = args[2] },
        .profile = .znfsd,
        .cred = .{ .uid = guest.uid, .gid = guest.gid },
        .timeout_ms = 30_000,
    };
    var t = h.T.init(&env, "crash");
    defer t.deinit();
    const result = switch (command) {
        .make => make(g, &t, args[3], if (args.len == 5) try guest.parseCount(u32, args[4]) else default_held),
        .check => check(g, &t, args[3], stale: {
            if (args.len == 4) break :stale false;
            if (args.len == 5 and std.mem.eql(u8, args[4], "--stale-handles")) break :stale true;
            return error.Usage;
        }),
    };
    result catch |err| switch (err) {
        error.TestFailed => return g.fail("crash-client: {s}", .{t.failure orelse "failed"}),
        else => return err,
    };
}

// ---------------------------------------------------------------- data

/// `len` bytes of a pattern of `seed`'s, so each file's data is its own.
fn pattern(arena: std.mem.Allocator, seed: u64, len: usize) ![]u8 {
    const out = try arena.alloc(u8, len);
    var x = seed *% 0x9e3779b97f4a7c15 | 1;
    for (out) |*b| {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        b.* = @truncate(x);
    }
    return out;
}

fn seedOf(name: []const u8) u64 {
    return std.hash.Wyhash.hash(0, name);
}

/// The changes, each checked by name after the crash.
const sync_len = 64 * 1024;
const commit_len = 1024 * 1024;
const held_len = 16;
const target = "../somewhere/else";
const mode_set = 0o600;
const size_set = 4096;

// ---------------------------------------------------------------- make

/// A recorded handle: its name in the directory (`.` for the directory)
/// and the handle.
const Entry = struct { name: []const u8, fh: cl.Fh };

fn make(g: Guest, t: *h.T, state: []const u8, held: u32) !void {
    const a = t.arena.allocator();
    const n = try t.nfs();
    const root = try t.root(t.env.exports.rw);
    var entries: std.ArrayList(Entry) = .empty;

    // The directory: MKDIR, a change of its own.
    var stamp: [8]u8 = undefined;
    g.io.random(&stamp);
    const dir_name = try std.fmt.allocPrint(a, "crash-{x}", .{&stamp});
    const dir = try made(t, try n.mkdir(root, dir_name, .{ .mode = 0o755 }), "MKDIR");
    try entries.append(a, .{ .name = ".", .fh = dir });

    // CREATE in each mode.
    try entries.append(a, .{ .name = "c-unchecked", .fh = try made(t, try n.create(dir, "c-unchecked", .{ .unchecked = .{ .mode = 0o640 } }), "CREATE UNCHECKED") });
    try entries.append(a, .{ .name = "c-guarded", .fh = try made(t, try n.create(dir, "c-guarded", .{ .guarded = .{ .mode = 0o640 } }), "CREATE GUARDED") });
    try entries.append(a, .{ .name = "c-exclusive", .fh = try made(t, try n.create(dir, "c-exclusive", .{ .exclusive = stamp }), "CREATE EXCLUSIVE") });
    // MKDIR and SYMLINK.
    try entries.append(a, .{ .name = "d", .fh = try made(t, try n.mkdir(dir, "d", .{ .mode = 0o750 }), "MKDIR") });
    try entries.append(a, .{ .name = "s", .fh = try made(t, try n.symlink(dir, "s", target), "SYMLINK") });
    // RENAME, REMOVE, and LINK, each of a file made for it.
    const renamed = try made(t, try n.create(dir, "r-old", .{ .guarded = .{ .mode = 0o644 } }), "CREATE");
    try t.expectStatus(.ok, (try n.rename(dir, "r-old", dir, "r-new")).status);
    try entries.append(a, .{ .name = "r-new", .fh = renamed });
    _ = try made(t, try n.create(dir, "gone", .{ .guarded = .{ .mode = 0o644 } }), "CREATE");
    try t.expectStatus(.ok, (try n.remove(dir, "gone")).status);
    const linked = try made(t, try n.create(dir, "l1", .{ .guarded = .{ .mode = 0o644 } }), "CREATE");
    try t.expectStatus(.ok, try n.link(linked, dir, "l2"));
    try entries.append(a, .{ .name = "l1", .fh = linked });
    // SETATTR of mode and size.
    const set = try made(t, try n.create(dir, "sa", .{ .guarded = .{ .mode = 0o644 } }), "CREATE");
    try t.expectStatus(.ok, (try n.setattr(set, .{ .mode = mode_set, .size = size_set })).status);
    try entries.append(a, .{ .name = "sa", .fh = set });
    // A FILE_SYNC WRITE, which must say it's FILE_SYNC.
    const synced = try made(t, try n.create(dir, "w-sync", .{ .guarded = .{ .mode = 0o644 } }), "CREATE");
    const w = try n.write(synced, 0, .file_sync, try pattern(a, seedOf("w-sync"), sync_len));
    try t.expectStatus(.ok, w.status);
    try t.expectEq(cl.Stable.file_sync, w.committed, "FILE_SYNC WRITE's committed");
    try t.expectEq(@as(u32, sync_len), w.count, "FILE_SYNC WRITE's count");
    try entries.append(a, .{ .name = "w-sync", .fh = synced });
    // UNSTABLE WRITEs, then COMMIT with the writes' verifier.
    const committed = try made(t, try n.create(dir, "w-commit", .{ .guarded = .{ .mode = 0o644 } }), "CREATE");
    const data = try pattern(a, seedOf("w-commit"), commit_len);
    var verf: ?[8]u8 = null;
    var off: usize = 0;
    while (off < data.len) : (off += 64 * 1024) {
        const u = try n.write(committed, off, .unstable, data[off..][0 .. 64 * 1024]);
        try t.expectStatus(.ok, u.status);
        if (verf) |v| try t.expect(std.mem.eql(u8, &v, &u.verf), "UNSTABLE WRITEs' verifier changed", .{});
        verf = u.verf;
    }
    const c = try n.commit(committed, 0, 0);
    try t.expectStatus(.ok, c.status);
    try t.expect(std.mem.eql(u8, &verf.?, &c.verf), "COMMIT's verifier isn't the WRITEs'", .{});
    try entries.append(a, .{ .name = "w-commit", .fh = committed });
    // Held files, each with its name as its data.
    for (0..held) |i| {
        const name = try std.fmt.allocPrint(a, "h-{d}", .{i});
        const fh = try made(t, try n.create(dir, name, .{ .guarded = .{ .mode = 0o644 } }), "CREATE");
        const hw = try n.write(fh, 0, .file_sync, try pattern(a, seedOf(name), held_len));
        try t.expectStatus(.ok, hw.status);
        try entries.append(a, .{ .name = name, .fh = fh });
    }

    // The state: the directory's name, then each entry's name and handle.
    var text: std.ArrayList(u8) = .empty;
    try text.print(a, "{s}\n", .{dir_name});
    for (entries.items) |e| try text.print(a, "{s} {x}\n", .{ e.name, e.fh.slice() });
    try Io.Dir.cwd().writeFile(g.io, .{ .sub_path = state, .data = text.items });
    try g.print("made {s}: {d} handles recorded, {d} of them held files\n", .{ dir_name, entries.items.len, held });
}

/// The handle a CREATE, MKDIR, or SYMLINK made, which must answer OK.
fn made(t: *h.T, m: h.Made, what: []const u8) !cl.Fh {
    if (m.status != .ok) return t.fail("{s}: {t}", .{ what, m.status });
    return m.fh orelse t.fail("{s} returned no handle", .{what});
}

// ---------------------------------------------------------------- check

fn check(g: Guest, t: *h.T, state: []const u8, stale_handles: bool) !void {
    const a = t.arena.allocator();
    const text = try Io.Dir.cwd().readFileAlloc(g.io, state, a, .limited(1 << 20));
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    const dir_name = lines.next() orelse return g.fail("crash-client: {s} is empty", .{state});
    var entries: std.ArrayList(Entry) = .empty;
    while (lines.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse return g.fail("crash-client: bad line in {s}", .{state});
        var fh: cl.Fh = .{ .len = @intCast((line.len - space - 1) / 2) };
        _ = std.fmt.hexToBytes(fh.bytes[0..fh.len], line[space + 1 ..]) catch return g.fail("crash-client: bad handle in {s}", .{state});
        try entries.append(a, .{ .name = line[0..space], .fh = fh });
    }

    const n = try t.nfs();
    // Each recorded handle first, before any lookup teaches znfsd paths.
    const by_handle = try a.alloc(?cl.Fattr, entries.items.len);
    for (entries.items, by_handle) |e, *got| {
        const r = try n.getattr(e.fh);
        got.* = if (r.status == .ok) r.attr else null;
    }
    const root = try t.root(t.env.exports.rw);
    var failures: usize = 0;
    const dir = (try n.lookup(root, dir_name)).fh orelse {
        return g.fail("FAIL MKDIR: {s} is gone", .{dir_name});
    };

    // By name: each change as its reply promised.
    const checks = [_]struct { name: []const u8, ftype: cl.Ftype, mode: ?u32 = null, size: ?u64 = null, nlink: ?u32 = null, data: ?struct { seed: []const u8, len: usize } = null }{
        .{ .name = "c-unchecked", .ftype = .reg, .mode = 0o640 },
        .{ .name = "c-guarded", .ftype = .reg, .mode = 0o640 },
        .{ .name = "c-exclusive", .ftype = .reg },
        .{ .name = "d", .ftype = .dir, .mode = 0o750 },
        .{ .name = "s", .ftype = .lnk },
        .{ .name = "r-new", .ftype = .reg },
        .{ .name = "l1", .ftype = .reg, .nlink = 2 },
        .{ .name = "l2", .ftype = .reg, .nlink = 2 },
        .{ .name = "sa", .ftype = .reg, .mode = mode_set, .size = size_set },
        .{ .name = "w-sync", .ftype = .reg, .size = sync_len, .data = .{ .seed = "w-sync", .len = sync_len } },
        .{ .name = "w-commit", .ftype = .reg, .size = commit_len, .data = .{ .seed = "w-commit", .len = commit_len } },
    };
    for (checks) |want| {
        const why = try checkOne(n, dir, want.name, want.ftype, want.mode, want.size, want.nlink);
        const bad = why orelse if (want.data) |d| try checkData(n, (try n.lookup(dir, want.name)).fh.?, try pattern(a, seedOf(d.seed), d.len)) else null;
        if (bad) |reason| {
            failures += 1;
            try g.print("FAIL {s}: {s}\n", .{ want.name, reason });
        } else try g.print("PASS {s}\n", .{want.name});
    }
    // The symbolic link's target, and the names RENAME and REMOVE took.
    if ((try n.lookup(dir, "s")).fh) |s| {
        const r = try n.readlink(s);
        if (r.status != .ok or !std.mem.eql(u8, r.path, target)) {
            failures += 1;
            try g.print("FAIL s: target {s}\n", .{r.path});
        }
    }
    for ([_][]const u8{ "r-old", "gone" }) |name| {
        if ((try n.lookup(dir, name)).status != .noent) {
            failures += 1;
            try g.print("FAIL {s}: still there\n", .{name});
        } else try g.print("PASS {s} gone\n", .{name});
    }
    // l1 and l2 one file.
    {
        const l1 = (try n.lookup(dir, "l1")).attr;
        const l2 = (try n.lookup(dir, "l2")).attr;
        if (l1 == null or l2 == null or l1.?.fileid != l2.?.fileid) {
            failures += 1;
            try g.print("FAIL l2: not l1's file\n", .{});
        }
    }

    // Held files by name, their data, then every recorded handle.
    var held: usize = 0;
    var held_bad: usize = 0;
    for (entries.items) |e| {
        if (!std.mem.startsWith(u8, e.name, "h-")) continue;
        held += 1;
        const fh = (try n.lookup(dir, e.name)).fh orelse {
            held_bad += 1;
            continue;
        };
        if (try checkData(n, fh, try pattern(a, seedOf(e.name), held_len)) != null) held_bad += 1;
    }
    failures += held_bad;
    try g.print("{s} held files by name: {d} of {d} intact\n", .{ if (held_bad == 0) "PASS" else "FAIL", held - held_bad, held });

    // Each handle resolved to the file its name now holds.
    var resolved: usize = 0;
    for (entries.items, by_handle) |e, got| {
        const attr = got orelse continue;
        const by_name = if (std.mem.eql(u8, e.name, ".")) (try n.getattr(dir)).attr else (try n.lookup(dir, e.name)).attr;
        if (by_name != null and by_name.?.fileid == attr.fileid) resolved += 1;
    }
    if (stale_handles) {
        // Without CAP_DAC_READ_SEARCH, docs/reference.md's Limit: all but
        // export roots go stale after a restart, until looked up again.
        const ok = resolved == 0;
        if (!ok) failures += 1;
        try g.print("{s} handles: {d} of {d} resolved, as a restart without CAP_DAC_READ_SEARCH stales them\n", .{ if (ok) "PASS" else "FAIL", resolved, entries.items.len });
    } else {
        const ok = resolved == entries.items.len;
        if (!ok) failures += 1;
        try g.print("{s} handles: {d} of {d} resolved\n", .{ if (ok) "PASS" else "FAIL", resolved, entries.items.len });
    }
    if (failures > 0) return g.fail("crash-client: {d} checks failed", .{failures});
}

/// Why `name` in `dir` isn't as wanted, or null.
fn checkOne(n: h.Nfs, dir: cl.Fh, name: []const u8, ftype: cl.Ftype, mode: ?u32, size: ?u64, nlink: ?u32) !?[]const u8 {
    const a = n.t.arena.allocator();
    const l = try n.lookup(dir, name);
    if (l.status != .ok) return try std.fmt.allocPrint(a, "LOOKUP: {t}", .{l.status});
    const at = l.attr orelse return "no attributes";
    if (at.type != ftype) return try std.fmt.allocPrint(a, "type {t}", .{at.type});
    if (mode) |m| if (at.mode & 0o7777 != m) return try std.fmt.allocPrint(a, "mode {o}", .{at.mode & 0o7777});
    if (size) |s| if (at.size != s) return try std.fmt.allocPrint(a, "size {d}", .{at.size});
    if (nlink) |k| if (at.nlink != k) return try std.fmt.allocPrint(a, "nlink {d}", .{at.nlink});
    return null;
}

/// Why the file `fh` doesn't hold `want`, or null.
fn checkData(n: h.Nfs, fh: cl.Fh, want: []const u8) !?[]const u8 {
    var off: usize = 0;
    while (off < want.len) {
        const r = try n.read(fh, off, @intCast(@min(want.len - off, 64 * 1024)));
        if (r.status != .ok) return "READ failed";
        if (r.data.len == 0) return "short";
        if (!std.mem.eql(u8, r.data, want[off..][0..r.data.len])) return "data differs";
        off += r.data.len;
    }
    return null;
}
