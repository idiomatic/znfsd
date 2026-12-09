//! perf-client: the Linux client side of the performance baseline, run as
//! root; workloads run as the user perf (UID and GID 501). Each prints
//! `NAME VALUE UNIT` lines. See README.md beside this file.

const std = @import("std");
const Io = std.Io;
const guest = @import("guest");
const Guest = guest.Guest;

const usage =
    \\usage: perf-client prep | user | mount SERVER [OPTIONS] | umount | drop | seqwrite MIB | seqread
    \\       | untar TAR | gitcommit | gitstatus | find | rm | dirops COUNT
    \\       | fio RW DEPTH JOBS [SECONDS] | stat COUNT | lookup COUNT
    \\
;

const mnt = "/mnt/perf";
const work = "/var/tmp/znfsd-perf";
const home = work ++ "/home";

/// Workloads' timeouts: far past any run measured, so only a hang ends one.
const long = 7200;

const Command = enum { prep, user, mount, umount, drop, seqwrite, seqread, untar, gitcommit, gitstatus, find, rm, dirops, fio, stat, lookup };

pub fn main(init: std.process.Init) !u8 {
    return guest.main(init, usage, run);
}

fn run(g: Guest, args: []const []const u8) !void {
    if (args.len == 0) return error.Usage;
    const command = std.meta.stringToEnum(Command, args[0]) orelse return error.Usage;
    const rest = args[1..];
    switch (command) {
        .prep => {
            // As perf-server prep, then SELinux off at the next boot: Fedora
            // 45's kernel (7.2.11) oopsed in selinux_inode_free_security on
            // drop_caches and in sel_write_enforce on setenforce in these
            // VMs. Reboot after.
            if (rest.len != 0) return error.Usage;
            try g.prepNetwork(&.{ "nfs-utils", "rpcbind", "fio", "git" });
            try g.run(120, &.{ "grubby", "--update-kernel=ALL", "--args=selinux=0" });
        },
        .user => {
            if (rest.len != 0) return error.Usage;
            try g.addTestUser(null);
            try g.makePath(home);
            try g.makePath(mnt);
            try g.chownTest(home);
            if (try g.succeeds(10, &.{ "git", "--version" })) {
                try g.run(10, try g.as(home, &.{ "git", "config", "--global", "user.name", "perf" }));
                try g.run(10, try g.as(home, &.{ "git", "config", "--global", "user.email", "perf@example.com" }));
                try g.run(10, try g.as(home, &.{ "git", "config", "--global", "init.defaultBranch", "main" }));
            }
        },
        .mount => {
            if (rest.len < 1 or rest.len > 2) return error.Usage;
            try mount(g, rest[0], if (rest.len == 2) rest[1] else "");
        },
        .umount => {
            if (rest.len != 0) return error.Usage;
            try g.run(120, &.{ "umount", mnt });
        },
        .drop => {
            if (rest.len != 0) return error.Usage;
            try g.dropCaches();
        },
        .seqwrite => {
            // Writes MIB MiB of zeros and waits for COMMIT (or each sync
            // write).
            if (rest.len != 1) return error.Usage;
            const mib = try guest.parseCount(u32, rest[0]);
            try g.run(600, try g.as(home, &.{ "rm", "-f", mnt ++ "/seq" }));
            const count = try std.fmt.allocPrint(g.arena, "count={d}", .{mib});
            const t = g.now();
            try g.run(long, try g.as(home, &.{ "dd", "if=/dev/zero", "of=" ++ mnt ++ "/seq", "bs=1M", count, "conv=fsync", "status=none" }));
            const s = g.since(t);
            try g.print("seqwrite {d:.0} MiB/s ({d:.2} s)\n", .{ @as(f64, @floatFromInt(mib)) / s, s });
        },
        .seqread => {
            if (rest.len != 0) return error.Usage;
            const st = Io.Dir.cwd().statFile(g.io, mnt ++ "/seq", .{}) catch |e| return g.fail("{s}/seq: {t}", .{ mnt, e });
            const mib = st.size / (1 << 20);
            const t = g.now();
            try g.run(long, try g.as(home, &.{ "dd", "if=" ++ mnt ++ "/seq", "of=/dev/null", "bs=1M", "status=none" }));
            const s = g.since(t);
            try g.print("seqread {d:.0} MiB/s ({d:.2} s)\n", .{ @as(f64, @floatFromInt(mib)) / s, s });
            try g.run(600, try g.as(home, &.{ "rm", "-f", mnt ++ "/seq" }));
        },
        .untar => {
            // TAR is uncompressed, on local disk, so decompression isn't
            // timed.
            if (rest.len != 1) return error.Usage;
            try g.run(long, try g.as(home, &.{ "rm", "-rf", mnt ++ "/tree" }));
            try g.run(60, try g.as(home, &.{ "mkdir", mnt ++ "/tree" }));
            const t = g.now();
            try g.run(long, try g.as(home, &.{ "tar", "xf", rest[0], "-C", mnt ++ "/tree" }));
            try g.print("untar {d:.2} s\n", .{g.since(t)});
        },
        .gitcommit => {
            if (rest.len != 0) return error.Usage;
            const dir = try treeRoot(g);
            const t = g.now();
            try g.run(long, try g.as(home, &.{ "git", "-C", dir, "init", "-q" }));
            try g.run(long, try g.as(home, &.{ "git", "-C", dir, "add", "-A" }));
            try g.run(long, try g.as(home, &.{ "git", "-C", dir, "commit", "-q", "-m", "tree" }));
            try g.print("gitcommit {d:.2} s\n", .{g.since(t)});
        },
        .gitstatus => {
            if (rest.len != 0) return error.Usage;
            const dir = try treeRoot(g);
            const t = g.now();
            const changes = lineCount(try g.output(long, try g.as(home, &.{ "git", "-C", dir, "status", "--porcelain" })));
            try g.print("gitstatus {d:.2} s ({d} changes)\n", .{ g.since(t), changes });
        },
        .find => {
            if (rest.len != 0) return error.Usage;
            const t = g.now();
            const n = lineCount(try g.output(long, try g.as(home, &.{ "find", mnt ++ "/tree", "-size", "-1k" })));
            try g.print("find {d:.2} s ({d} small entries)\n", .{ g.since(t), n });
        },
        .rm => {
            if (rest.len != 0) return error.Usage;
            const t = g.now();
            try g.run(long, try g.as(home, &.{ "rm", "-rf", mnt ++ "/tree" }));
            try g.print("rm {d:.2} s\n", .{g.since(t)});
        },
        .dirops => {
            if (rest.len != 1) return error.Usage;
            try dirops(g, try guest.parseCount(u32, rest[0]));
        },
        .fio => {
            if (rest.len < 3 or rest.len > 4) return error.Usage;
            const rw = std.meta.stringToEnum(Rw, rest[0]) orelse return error.Usage;
            const depth = try guest.parseCount(u32, rest[1]);
            const jobs = try guest.parseCount(u32, rest[2]);
            const secs = if (rest.len == 4) try guest.parseCount(u32, rest[3]) else 20;
            try fio(g, rw, depth, jobs, secs);
        },
        .stat => {
            if (rest.len != 1) return error.Usage;
            try stat(g, try guest.parseCount(u32, rest[0]));
        },
        .lookup => {
            if (rest.len != 1) return error.Usage;
            try lookup(g, try guest.parseCount(u32, rest[0]));
        },
    }
}

fn mount(g: Guest, server: []const u8, options: []const u8) !void {
    if (try g.isMountpoint(mnt)) try g.run(120, &.{ "umount", mnt });
    // Locks stay on the client, as znfsd serves no NLM.
    const opts = try std.fmt.allocPrint(g.arena, "vers=3,proto=tcp,local_lock=all{s}{s}", .{ if (options.len > 0) "," else "", options });
    const source = try std.fmt.allocPrint(g.arena, "{s}:/srv/perf", .{server});
    try g.run(120, &.{ "mount", "-t", "nfs", "-o", opts, source, mnt });
    const flags = mountFlags(try g.output(30, &.{ "nfsstat", "-m" }), mnt) orelse return g.fail("nfsstat: no {s}", .{mnt});
    try g.print("{s}\n", .{flags});
}

/// The `Flags:` line `nfsstat -m` prints for the mount at `path`.
fn mountFlags(text: []const u8, path: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len > path.len and std.mem.startsWith(u8, line, path) and line[path.len] == ' ') {
            const next = std.mem.trimStart(u8, lines.next() orelse return null, " \t");
            const flags = if (std.mem.startsWith(u8, next, "Flags:")) next["Flags:".len..] else next;
            return std.mem.trim(u8, flags, " \t");
        }
    }
    return null;
}

/// The tree's top directory, as `cd $M/tree/*/` finds it: the first by
/// name.
fn treeRoot(g: Guest) ![]const u8 {
    var dir = Io.Dir.cwd().openDir(g.io, mnt ++ "/tree", .{ .iterate = true }) catch |e| return g.fail("{s}/tree: {t}", .{ mnt, e });
    defer dir.close(g.io);
    var first: ?[]const u8 = null;
    var it = dir.iterate();
    while (it.next(g.io) catch |e| return g.fail("{s}/tree: {t}", .{ mnt, e })) |entry| {
        if (entry.kind != .directory) continue;
        if (first == null or std.mem.order(u8, entry.name, first.?) == .lt) first = try g.arena.dupe(u8, entry.name);
    }
    const name = first orelse return g.fail("{s}/tree: no directory", .{mnt});
    return std.fmt.allocPrint(g.arena, "{s}/tree/{s}", .{ mnt, name });
}

fn lineCount(text: []const u8) usize {
    return std.mem.count(u8, text, "\n");
}

/// CREATE, WRITE, MKDIR, and RENAME, `count` each, as the test user, left
/// in place for perf-server syncs to classify; rm -rf /mnt/perf/dirops
/// afterward.
fn dirops(g: Guest, count: u32) !void {
    const base = mnt ++ "/dirops";
    try g.run(long, try g.as(home, &.{ "rm", "-rf", base }));
    try g.becomeTestUser();
    const cwd = Io.Dir.cwd();
    cwd.createDir(g.io, base, .default_dir) catch |e| return g.fail("{s}: {t}", .{ base, e });
    var dir = cwd.openDir(g.io, base, .{}) catch |e| return g.fail("{s}: {t}", .{ base, e });
    defer dir.close(g.io);
    var buf: [3][32]u8 = undefined;
    const t = g.now();
    for (1..count + 1) |i| {
        const f = try std.fmt.bufPrint(&buf[0], "f{d}", .{i});
        const d = try std.fmt.bufPrint(&buf[1], "d{d}", .{i});
        const to = try std.fmt.bufPrint(&buf[2], "g{d}", .{i});
        dir.writeFile(g.io, .{ .sub_path = f, .data = "x\n" }) catch |e| return g.fail("{s}/{s}: {t}", .{ base, f, e });
        dir.createDir(g.io, d, .default_dir) catch |e| return g.fail("{s}/{s}: {t}", .{ base, d, e });
        dir.rename(f, dir, to, g.io) catch |e| return g.fail("{s}/{s}: {t}", .{ base, f, e });
    }
    try g.print("dirops {d:.2} s\n", .{g.since(t)});
}

const Rw = enum { randread, randwrite };

/// 4 KiB direct I/O on a 256 MiB file.
fn fio(g: Guest, rw: Rw, depth: u32, jobs: u32, secs: u32) !void {
    const json = try g.output(secs + 600, try g.as(home, &.{
        "fio",                                                      "--name=perf",                                             "--directory=" ++ mnt,
        "--filename=fio.dat",                                       "--size=256m",                                             try std.fmt.allocPrint(g.arena, "--rw={t}", .{rw}),
        "--bs=4k",                                                  "--direct=1",                                              "--ioengine=libaio",
        try std.fmt.allocPrint(g.arena, "--iodepth={d}", .{depth}), try std.fmt.allocPrint(g.arena, "--numjobs={d}", .{jobs}), "--time_based",
        try std.fmt.allocPrint(g.arena, "--runtime={d}", .{secs}),  "--group_reporting",                                       "--output-format=json",
    }));
    try g.writeFile(work ++ "/fio.json", json);
    const r = fioResult(g.arena, json, rw) catch |e| return g.fail("fio: {t} in {s}/fio.json", .{ e, work });
    try g.print("fio-{t}-qd{d}-j{d} {d:.0} IOPS (mean {d:.0} us, p99 {d:.0} us)\n", .{ rw, depth, jobs, r.iops, r.mean_ns / 1000, r.p99_ns / 1000 });
}

const FioResult = struct { iops: f64, mean_ns: f64, p99_ns: f64 };

/// The first job's IOPS and completion latencies from fio's JSON, its
/// read or write side by `rw`.
fn fioResult(arena: std.mem.Allocator, json: []const u8, rw: Rw) !FioResult {
    // fio may print notes before the JSON.
    const start = std.mem.indexOfScalar(u8, json, '{') orelse return error.NoJson;
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, json[start..], .{});
    const jobs = try field(root, "jobs");
    if (jobs != .array or jobs.array.items.len == 0) return error.NoJobs;
    const side = try field(jobs.array.items[0], switch (rw) {
        .randread => "read",
        .randwrite => "write",
    });
    const clat = try field(side, "clat_ns");
    return .{
        .iops = try number(try field(side, "iops")),
        .mean_ns = try number(try field(clat, "mean")),
        .p99_ns = try number(try field(try field(clat, "percentile"), "99.000000")),
    };
}

fn field(v: std.json.Value, name: []const u8) !std.json.Value {
    if (v != .object) return error.BadJson;
    return v.object.get(name) orelse error.BadJson;
}

fn number(v: std.json.Value) !f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => error.BadJson,
    };
}

/// GETATTR round trips: mount with actimeo=0 so each stat asks the server.
fn stat(g: Guest, count: u32) !void {
    if (count == 0) return error.Usage;
    try g.becomeTestUser();
    const path = mnt ++ "/statfile";
    const cwd = Io.Dir.cwd();
    const file = cwd.createFile(g.io, path, .{ .truncate = false }) catch |e| return g.fail("{s}: {t}", .{ path, e });
    file.close(g.io);
    const t = g.now();
    for (0..count) |_| _ = cwd.statFile(g.io, path, .{}) catch |e| return g.fail("{s}: {t}", .{ path, e });
    try g.print("stat {d:.0} us per call\n", .{g.since(t) / @as(f64, @floatFromInt(count)) * 1e6});
}

/// LOOKUP round trips: names that don't exist, with lookupcache=none.
fn lookup(g: Guest, count: u32) !void {
    if (count == 0) return error.Usage;
    try g.becomeTestUser();
    var buf: [64]u8 = undefined;
    const t = g.now();
    for (0..count) |i| {
        const path = try std.fmt.bufPrint(&buf, mnt ++ "/missing{d}", .{i});
        if (Io.Dir.cwd().statFile(g.io, path, .{})) |_| {} else |e| switch (e) {
            error.FileNotFound => {},
            else => return g.fail("{s}: {t}", .{ path, e }),
        }
    }
    try g.print("lookup {d:.0} us per call\n", .{g.since(t) / @as(f64, @floatFromInt(count)) * 1e6});
}

test mountFlags {
    const text = "/mnt/perf from 192.168.213.10:/srv/perf\n Flags:\trw,relatime,vers=3,rsize=1048576\n\n/mnt/perf2 from x:/y\n Flags:\tro\n";
    try std.testing.expectEqualStrings("rw,relatime,vers=3,rsize=1048576", mountFlags(text, "/mnt/perf").?);
    try std.testing.expectEqualStrings("ro", mountFlags(text, "/mnt/perf2").?);
    try std.testing.expect(mountFlags(text, "/mnt/other") == null);
}

test fioResult {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\note: both iodepth >= 1 and synchronous I/O engine are selected
        \\{"fio version":"fio-3.42","jobs":[{"jobname":"perf",
        \\"read":{"iops":12263.5,"clat_ns":{"mean":128000.0,"percentile":{"99.000000":2703360}}},
        \\"write":{"iops":0,"clat_ns":{"mean":0,"percentile":{"99.000000":0}}}}]}
    ;
    const r = try fioResult(arena.allocator(), json, .randread);
    try std.testing.expectEqual(12263.5, r.iops);
    try std.testing.expectEqual(128000.0, r.mean_ns);
    try std.testing.expectEqual(2703360.0, r.p99_ns);
    try std.testing.expectError(error.BadJson, fioResult(arena.allocator(), "{\"jobs\":[{}]}", .randwrite));
}
