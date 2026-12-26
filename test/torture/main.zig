//! znfst: protocol tests for an NFS v3 server and its MOUNT.
//! It starts a znfsd of its own (`--server`) or tests one that is running
//! (`--target`), and prints one line per case.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const h = @import("harness.zig");
const known = @import("known.zig");
const cl = @import("client.zig");

pub const suites = .{
    @import("suites/rpc.zig"),
    @import("suites/mount.zig"),
    @import("suites/handle.zig"),
    @import("suites/nfs.zig"),
    @import("suites/dir.zig"),
    @import("suites/exports.zig"),
};

const usage =
    \\usage: znfst --server PATH [options]
    \\       znfst --target ADDR --profile NAME --nfs-port PORT --mount-port PORT
    \\             --rw PATH [target options] [options]
    \\       znfst --version | --help
    \\
    \\  --server PATH       start this znfsd, as yourself (never root), on
    \\                      loopback ports of its own, exports in var/torture/
    \\  --target ADDR       test a server that is running, at this IPv4 address
    \\  --profile NAME      znfsd or linux: whose behavior is expected
    \\
    \\target options:
    \\  --nfs-port PORT, --mount-port PORT
    \\  --v6 ADDR           the server's IPv6 address, for a second client address
    \\  --rw PATH           an export every caller writes, admitting both
    \\  --nested PATH       an export inside --rw, at least two levels down
    \\  --ro PATH           a read-only export holding a regular file
    \\  --lists PATH        an export with writers=4242,readers=4243 (znfsd)
    \\  --v4only PATH       an export admitting only the IPv4 client address
    \\  --hidden PATH       an export admitting neither client address
    \\  --uid N, --gid N    the credentials to call with (default: our own)
    \\
    \\options:
    \\  -f PATTERN          only cases that match (* and ?; a bare suite name
    \\                      matches all its cases)
    \\  --list              list the cases and exit
    \\  --timeout SECONDS   per reply (default: 5)
    \\  --slow              also wait out the server's 30 s record timeout
    \\  --keep              keep the --server run directory
    \\  -v                  show the calls of passing cases too
    \\
    \\Exit status: 0 if every case passed or was skipped, 1 if any failed,
    \\2 for a usage error.
    \\
;

const Options = struct {
    server: ?[]const u8 = null,
    target: ?[]const u8 = null,
    profile: ?h.Profile = null,
    ports: struct { nfs: ?u16 = null, mount: ?u16 = null } = .{},
    v6: ?[]const u8 = null,
    exports: struct { rw: ?[]const u8 = null, nested: ?[]const u8 = null, ro: ?[]const u8 = null, lists: ?[]const u8 = null, v4only: ?[]const u8 = null, hidden: ?[]const u8 = null } = .{},
    uid: ?u32 = null,
    gid: ?u32 = null,
    filter: ?[]const u8 = null,
    list: bool = false,
    timeout_s: u32 = 5,
    slow: bool = false,
    keep: bool = false,
    verbose: bool = false,
    version: bool = false,
    help: bool = false,
};

fn usageExit(msg: ?[]const u8) noreturn {
    if (msg) |m| std.debug.print("znfst: {s}\n", .{m});
    std.debug.print("{s}", .{usage});
    std.process.exit(2);
}

fn bad(why: *?[]const u8, msg: []const u8) error{Usage} {
    why.* = msg;
    return error.Usage;
}

fn number(comptime N: type, text: []const u8, what: []const u8, why: *?[]const u8) error{Usage}!N {
    return std.fmt.parseInt(N, text, 10) catch bad(why, what);
}

/// The options `args` give; a usage error sets `why` (null for a bare
/// usage, as for an unknown option).
fn parseArgs(args: []const []const u8, why: *?[]const u8) error{Usage}!Options {
    var o: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const flags = .{ .{ "--list", "list" }, .{ "--keep", "keep" }, .{ "-v", "verbose" }, .{ "--slow", "slow" } };
        const flag = inline for (flags) |f| {
            if (std.mem.eql(u8, a, f[0])) {
                @field(o, f[1]) = true;
                break true;
            }
        } else false;
        if (flag) continue;
        if (std.mem.eql(u8, a, "--version")) {
            o.version = true;
            return o;
        }
        if (std.mem.eql(u8, a, "--help")) {
            o.help = true;
            return o;
        }
        if (i + 1 >= args.len) return bad(why, a);
        i += 1;
        const v = args[i];
        const eql = std.mem.eql;
        if (eql(u8, a, "--server")) {
            o.server = v;
        } else if (eql(u8, a, "--target")) {
            o.target = v;
        } else if (eql(u8, a, "--profile")) {
            o.profile = std.meta.stringToEnum(h.Profile, v) orelse return bad(why, "unknown --profile");
        } else if (eql(u8, a, "--nfs-port")) {
            o.ports.nfs = try number(u16, v, "bad --nfs-port", why);
        } else if (eql(u8, a, "--mount-port")) {
            o.ports.mount = try number(u16, v, "bad --mount-port", why);
        } else if (eql(u8, a, "--v6")) {
            o.v6 = v;
        } else if (eql(u8, a, "--rw")) {
            o.exports.rw = v;
        } else if (eql(u8, a, "--nested")) {
            o.exports.nested = v;
        } else if (eql(u8, a, "--ro")) {
            o.exports.ro = v;
        } else if (eql(u8, a, "--lists")) {
            o.exports.lists = v;
        } else if (eql(u8, a, "--v4only")) {
            o.exports.v4only = v;
        } else if (eql(u8, a, "--hidden")) {
            o.exports.hidden = v;
        } else if (eql(u8, a, "--uid")) {
            o.uid = try number(u32, v, "bad --uid", why);
        } else if (eql(u8, a, "--gid")) {
            o.gid = try number(u32, v, "bad --gid", why);
        } else if (eql(u8, a, "-f")) {
            o.filter = v;
        } else if (eql(u8, a, "--timeout")) {
            o.timeout_s = try number(u32, v, "bad --timeout", why);
        } else return bad(why, a);
    }
    if (o.list) return o;
    if ((o.server == null) == (o.target == null)) return bad(why, "give exactly one of --server and --target");
    if (o.target != null) {
        if (o.profile == null) return bad(why, "--target needs --profile, so the results say what they were judged against");
        if (o.ports.nfs == null or o.ports.mount == null) return bad(why, "--target needs --nfs-port and --mount-port");
        if (o.exports.rw == null) return bad(why, "--target needs --rw");
    } else {
        if (o.profile != null and o.profile.? != .znfsd) return bad(why, "--server runs znfsd; --profile is for --target");
        const target_only = .{ o.ports.nfs, o.ports.mount, o.v6, o.exports.rw, o.exports.nested, o.exports.ro, o.exports.lists, o.exports.v4only, o.exports.hidden, o.uid, o.gid };
        inline for (target_only) |x| if (x != null) return bad(why, "ports, addresses, exports, and credentials are for --target; --server makes its own");
    }
    return o;
}

/// `*` and `?` match; a pattern without them also matches a suite prefix.
pub fn globMatch(pattern: []const u8, name: []const u8) bool {
    if (std.mem.indexOfAny(u8, pattern, "*?") == null) {
        return std.mem.eql(u8, pattern, name) or
            (name.len > pattern.len and std.mem.startsWith(u8, name, pattern) and name[pattern.len] == '.');
    }
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and (pattern[p] == '?' or pattern[p] == name[n])) {
            p += 1;
            n += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            mark = n;
            p += 1;
        } else if (star) |s| {
            p = s + 1;
            mark += 1;
            n = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

// ---------------------------------------------------------------- fixture

/// A znfsd started for the run, as the user running znfst: its exports and
/// log in a directory of its own, on loopback ports of its own.
const Fixture = struct {
    child: std.process.Child,
    dir: []const u8,
    log: []const u8,
    env: h.Env,

    const Paths = struct { rw: []const u8, nested: []const u8, ro: []const u8, lists: []const u8, v4only: []const u8, hidden: []const u8 };

    fn start(arena: Allocator, gpa: Allocator, io: Io, exe: []const u8) !Fixture {
        // znfsd refuses to serve as root.
        if (std.c.geteuid() == 0) return error.RunAsRoot;
        var rnd: [4]u8 = undefined;
        io.random(&rnd);
        const rel = try std.fmt.allocPrint(arena, "var/torture/{x}", .{&rnd});
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(io, rel);
        // Exports are named by canonical paths.
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try cwd.realPathFile(io, rel, &buf);
        const dir = try arena.dupe(u8, buf[0..n]);

        const p: Paths = .{
            .rw = try std.fmt.allocPrint(arena, "{s}/rw", .{dir}),
            .nested = try std.fmt.allocPrint(arena, "{s}/rw/outer/nested", .{dir}),
            .ro = try std.fmt.allocPrint(arena, "{s}/ro", .{dir}),
            .lists = try std.fmt.allocPrint(arena, "{s}/lists", .{dir}),
            .v4only = try std.fmt.allocPrint(arena, "{s}/v4only", .{dir}),
            .hidden = try std.fmt.allocPrint(arena, "{s}/hidden", .{dir}),
        };
        inline for (.{ p.nested, p.ro, p.lists, p.v4only, p.hidden }) |path| try cwd.createDirPath(io, path);
        try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/file", .{p.ro}), .data = "read-only\n" });

        const has_v6 = hasV6(io);
        const log = try std.fmt.allocPrint(arena, "{s}/server.log", .{dir});
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            var prnd: [2]u8 = undefined;
            io.random(&prnd);
            const base: u16 = 20000 + @as(u16, @intCast(std.mem.readInt(u16, &prnd, .little) % 30000));
            const ports: h.Ports = .{ .nfs = base, .mount = base + 1 };
            var child = try spawn(arena, io, exe, log, p, ports, has_v6);
            if (try ready(gpa, io, ports, p.rw)) {
                return .{ .child = child, .dir = dir, .log = log, .env = .{
                    .gpa = gpa,
                    .io = io,
                    .v4 = .{ .ip4 = .loopback(0) },
                    .v6 = if (has_v6) .{ .ip6 = .loopback(0) } else null,
                    .ports = ports,
                    .exports = .{ .rw = p.rw, .nested = p.nested, .ro = p.ro, .lists = p.lists, .v4only = p.v4only, .hidden = p.hidden },
                    .profile = .znfsd,
                    .cred = .{ .uid = std.c.getuid(), .gid = std.c.getgid() },
                } };
            }
            child.kill(io);
            const text = cwd.readFileAlloc(io, log, arena, .limited(1 << 16)) catch "";
            const collided = std.mem.indexOf(u8, text, "in use") != null or std.mem.indexOf(u8, text, "InUse") != null;
            if (!collided or attempt >= 4) {
                std.debug.print("znfst: {s} didn't start; its log:\n{s}\n", .{ exe, text });
                return error.ServerDidNotStart;
            }
        }
    }

    fn hasV6(io: Io) bool {
        const any: net.IpAddress = .{ .ip6 = .loopback(0) };
        const s = any.bind(io, .{ .mode = .dgram, .protocol = .udp }) catch return false;
        s.close(io);
        return true;
    }

    fn spawn(arena: Allocator, io: Io, exe: []const u8, log: []const u8, p: Paths, ports: h.Ports, v6: bool) !std.process.Child {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ exe, "--bind", "127.0.0.1" });
        if (v6) try argv.appendSlice(arena, &.{ "--bind", "::1" });
        try argv.append(arena, "serve");
        inline for (.{ .{ "--nfs-port", ports.nfs }, .{ "--mount-port", ports.mount } }) |x| {
            try argv.appendSlice(arena, &.{ x[0], try std.fmt.allocPrint(arena, "{d}", .{x[1]}) });
        }
        try argv.append(arena, "--no-portmap");
        const both = if (v6) "127.0.0.1,::1" else "127.0.0.1";
        try argv.appendSlice(arena, &.{
            try std.fmt.allocPrint(arena, "{s}:insecure,writers=*:{s}", .{ p.rw, both }),
            try std.fmt.allocPrint(arena, "{s}:insecure,writers=*:{s}", .{ p.nested, both }),
            try std.fmt.allocPrint(arena, "{s}:insecure,writers=,readers=*:{s}", .{ p.ro, both }),
            try std.fmt.allocPrint(arena, "{s}:insecure,writers={d},readers={d}:{s}", .{ p.lists, h.lists.writer.uid, h.lists.reader.uid, both }),
            try std.fmt.allocPrint(arena, "{s}:insecure,writers=*:127.0.0.1", .{p.v4only}),
            try std.fmt.allocPrint(arena, "{s}:insecure,writers=*:192.0.2.1", .{p.hidden}),
        });
        const log_file = try Io.Dir.cwd().createFile(io, log, .{});
        defer log_file.close(io);
        return std.process.spawn(io, .{
            .argv = argv.items,
            .stdin = .ignore,
            .stdout = .{ .file = log_file },
            .stderr = .{ .file = log_file },
        });
    }

    /// Whether the server answers NULL on its NFS and MOUNT ports and
    /// mounts `rw`, a directory only ours exports, so it's ours that
    /// answers.
    fn ready(gpa: Allocator, io: Io, ports: h.Ports, rw: []const u8) !bool {
        for (0..100) |_| {
            if (answers(gpa, io, ports.nfs, .nfs) and answers(gpa, io, ports.mount, .mount))
                return mounts(gpa, io, ports.mount, rw);
            try io.sleep(.fromMilliseconds(50), .awake);
        }
        return false;
    }

    fn answers(gpa: Allocator, io: Io, port: u16, program: cl.Program) bool {
        const c = cl.Conn.connect(gpa, io, .{ .ip4 = .loopback(port) }, program, null, 1000, "probe") catch return false;
        defer c.deinit();
        const r = c.call(0, "") catch return false;
        defer r.deinit();
        return r.outcome == .success;
    }

    fn mounts(gpa: Allocator, io: Io, port: u16, path: []const u8) bool {
        const c = cl.Conn.connect(gpa, io, .{ .ip4 = .loopback(port) }, .mount, .{ .uid = 0, .gid = 0 }, 1000, "probe") catch return false;
        defer c.deinit();
        var a: cl.Args = .init(gpa);
        defer a.deinit();
        a.string(path) catch return false;
        const r = c.callOf(.mount, @backingInt(cl.MountProc.mnt), a.bytes()) catch return false;
        defer r.deinit();
        return r.outcome == .success and r.results.len >= 4 and std.mem.readInt(u32, r.results[0..4], .big) == 0;
    }

    fn stop(f: *Fixture, io: Io, keep: bool) void {
        f.child.kill(io);
        if (!keep) Io.Dir.cwd().deleteTree(io, f.dir) catch {};
    }
};

// ---------------------------------------------------------------- run

pub const Counts = struct { passed: usize = 0, failed: usize = 0, skipped: usize = 0, expected: usize = 0 };

/// Runs every case `filter` matches against `env`, one line each.
/// Judged as `znfsd`, a case `failures` lists must fail (XFAIL); its
/// passing (XPASS) counts as a failure.
pub fn runCases(env: *const h.Env, filter: ?[]const u8, out: *Io.Writer, verbose: bool, failures: []const known.Failure) !Counts {
    var counts: Counts = .{};
    inline for (suites) |s| for (s.cases) |c| {
        if (filter == null or globMatch(filter.?, c.name)) {
            var t = h.T.init(env, c.name);
            defer t.deinit();
            // Open findings' cases, judged as znfsd: see known.zig.
            const expected = if (env.profile == .znfsd) known.why(failures, c.name) else null;
            if (c.run(&t)) |_| {
                if (expected != null) {
                    counts.failed += 1;
                    try out.print("XPASS {s}: expected to fail ({s}); if fixed, drop it from known.zig\n", .{ c.name, expected.? });
                } else {
                    counts.passed += 1;
                    try out.print("PASS {s}\n", .{c.name});
                }
                if (verbose) try t.writeTrace(out);
            } else |err| switch (err) {
                error.SkipTest => {
                    counts.skipped += 1;
                    try out.print("SKIP {s}: {s}\n", .{ c.name, t.skip_reason });
                },
                else => if (expected) |why| {
                    counts.expected += 1;
                    try out.print("XFAIL {s}: {s} ({s}); an open finding\n", .{ c.name, t.failure orelse @errorName(err), why });
                } else {
                    counts.failed += 1;
                    try out.print("FAIL {s}: {s} ({s})\n", .{ c.name, t.failure orelse @errorName(err), c.spec });
                    try t.writeTrace(out);
                },
            }
            try out.flush();
        }
    };
    return counts;
}

pub fn main(init: std.process.Init) !void {
    // Exit only after `run` has stopped the server and removed its directory.
    const code = try run(init);
    if (code != 0) std.process.exit(code);
}

fn run(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var why: ?[]const u8 = null;
    const o = parseArgs(args, &why) catch usageExit(why);
    if (o.help) {
        std.debug.print("{s}", .{usage});
        return 0;
    }

    var out_buf: [4096]u8 = undefined;
    var out_w = Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};

    if (o.version) {
        try out.print("znfst {s}\n", .{@import("build_options").version});
        return 0;
    }
    if (o.list) {
        inline for (suites) |s| for (s.cases) |c| try out.print("{s}\t{s}\n", .{ c.name, c.spec });
        return 0;
    }
    if (o.filter) |f| {
        var any = false;
        inline for (suites) |s| for (s.cases) |c| {
            if (globMatch(f, c.name)) any = true;
        };
        if (!any) usageExit("no case matches -f");
    }

    var fixture: ?Fixture = null;
    defer if (fixture) |*f| f.stop(io, o.keep);
    var env: h.Env = undefined;
    if (o.server) |exe| {
        fixture = Fixture.start(arena, gpa, io, exe) catch |e| {
            if (e == error.RunAsRoot) {
                std.debug.print("znfst: --server runs znfsd as yourself, and znfsd won't serve as root; run znfst as another user\n", .{});
            } else std.debug.print("znfst: could not start {s}: {t}\n", .{ exe, e });
            return 1;
        };
        env = fixture.?.env;
    } else {
        const v4 = net.IpAddress.parse(o.target.?, 0) catch usageExit("--target is an IPv4 address");
        if (v4 != .ip4) usageExit("--target is an IPv4 address");
        env = .{
            .gpa = gpa,
            .io = io,
            .v4 = v4,
            .v6 = if (o.v6) |a| net.IpAddress.parse(a, 0) catch usageExit("bad --v6") else null,
            .ports = .{ .nfs = o.ports.nfs.?, .mount = o.ports.mount.? },
            .exports = .{ .rw = o.exports.rw.?, .nested = o.exports.nested, .ro = o.exports.ro, .lists = o.exports.lists, .v4only = o.exports.v4only, .hidden = o.exports.hidden },
            .profile = o.profile.?,
            .cred = .{ .uid = o.uid orelse std.c.getuid(), .gid = o.gid orelse std.c.getgid() },
        };
    }
    env.timeout_ms = o.timeout_s * 1000;
    if (o.slow) env.record_timeout_s = 30;
    try out.print("profile {t}, calling as {d}:{d}\n", .{ env.profile, env.cred.uid, env.cred.gid });

    const counts = try runCases(&env, o.filter, out, o.verbose, &known.failures);
    try out.print("\n{d} passed, {d} failed, {d} skipped, {d} expected failures\n", .{ counts.passed, counts.failed, counts.skipped, counts.expected });
    if (counts.failed == 0) return 0;
    if (fixture) |f| {
        const text = Io.Dir.cwd().readFileAlloc(io, f.log, gpa, .limited(1 << 20)) catch null;
        if (text) |l| {
            defer gpa.free(l);
            const tail = if (l.len > 4000) l[l.len - 4000 ..] else l;
            try out.print("server log (tail):\n{s}\n", .{tail});
        }
    }
    return 1;
}

// test/torture/README.md, `--target ADDR`: "requiring `--profile`, both
// ports, and `--rw`".
test "--target without --profile is a usage error, saying why" {
    const target = [_][]const u8{ "znfst", "--target", "127.0.0.1", "--nfs-port", "2049", "--mount-port", "20048", "--rw", "/srv" };
    var why: ?[]const u8 = null;
    try std.testing.expectError(error.Usage, parseArgs(&target, &why));
    try std.testing.expectEqualStrings("--target needs --profile, so the results say what they were judged against", why.?);
    const judged = target ++ [_][]const u8{ "--profile", "linux" };
    why = null;
    const o = try parseArgs(&judged, &why);
    try std.testing.expectEqual(h.Profile.linux, o.profile.?);
    try std.testing.expectEqual(null, why);
    // --server takes no --profile but znfsd.
    const server = [_][]const u8{ "znfst", "--server", "zig-out/bin/znfsd", "--profile", "linux" };
    try std.testing.expectError(error.Usage, parseArgs(&server, &why));
    try std.testing.expectEqualStrings("--server runs znfsd; --profile is for --target", why.?);
}

test "glob" {
    try std.testing.expect(globMatch("nfs", "nfs.read"));
    try std.testing.expect(!globMatch("nfs", "nfsx.read"));
    try std.testing.expect(globMatch("*.read", "nfs.read"));
    try std.testing.expect(globMatch("n?s.r*", "nfs.read"));
    try std.testing.expect(!globMatch("n?s.x*", "nfs.read"));
}

test "every case has a unique name in its suite's namespace and a spec" {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(std.testing.allocator);
    inline for (suites) |s| for (s.cases) |c| {
        try std.testing.expect(c.spec.len > 0);
        try std.testing.expect(std.mem.indexOfScalar(u8, c.name, '.') != null);
        const gop = try names.getOrPut(std.testing.allocator, c.name);
        try std.testing.expect(!gop.found_existing);
    };
}

test {
    _ = @import("client.zig");
}
