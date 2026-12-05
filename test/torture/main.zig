//! znfst: protocol tests for an NFS v3 server, with MOUNT, NLM, and NSM.
//! It starts a znfsd of its own (`--server`) or tests one that is running
//! (`--target`), and prints one line per case.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const h = @import("harness.zig");
const known = @import("known.zig");

pub const suites = .{
    @import("suites/rpc.zig"),
    @import("suites/mount.zig"),
    @import("suites/handle.zig"),
    @import("suites/nfs.zig"),
    @import("suites/dir.zig"),
    @import("suites/exports.zig"),
    @import("suites/nlm.zig"),
};

const usage =
    \\usage: znfst --server PATH [--locking] [options]
    \\       znfst --target ADDR --profile NAME --nfs-port PORT --mount-port PORT
    \\             --rw PATH [target options] [options]
    \\       znfst --version | --help
    \\
    \\  --server PATH       start this znfsd, on loopback ports of its own, with
    \\                      exports, config, and state in var/torture/
    \\  --locking           with --server: register with the portmapper at
    \\                      127.0.0.1:111, so NLM and NSM run (else skipped)
    \\  --target ADDR       test a server that is running, at this IPv4 address
    \\  --profile NAME      znfsd or linux: whose behavior is expected
    \\
    \\target options:
    \\  --nfs-port PORT, --mount-port PORT, --nlm-port PORT, --nsm-port PORT
    \\  --v6 ADDR           the server's IPv6 address, for a second client address
    \\  --rw PATH           a read-write export, root squashed, admitting both
    \\  --nested PATH       an export inside --rw, at least two levels down
    \\  --ro PATH           a read-only export holding a regular file
    \\  --all PATH          a read-write export with squash=all
    \\  --v4only PATH       an export admitting only the IPv4 client address
    \\  --hidden PATH       an export admitting neither client address
    \\  --uid N, --gid N    the credentials to call with (default: our own)
    \\  --nobody N          the UID squashed callers become
    \\  --unprivileged      the server doesn't run as root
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
    locking: bool = false,
    target: ?[]const u8 = null,
    profile: ?h.Profile = null,
    ports: struct { nfs: ?u16 = null, mount: ?u16 = null, nlm: ?u16 = null, nsm: ?u16 = null } = .{},
    v6: ?[]const u8 = null,
    exports: struct { rw: ?[]const u8 = null, nested: ?[]const u8 = null, ro: ?[]const u8 = null, all: ?[]const u8 = null, v4only: ?[]const u8 = null, hidden: ?[]const u8 = null } = .{},
    uid: ?u32 = null,
    gid: ?u32 = null,
    nobody: ?u32 = null,
    unprivileged: bool = false,
    filter: ?[]const u8 = null,
    list: bool = false,
    timeout_s: u32 = 5,
    slow: bool = false,
    keep: bool = false,
    verbose: bool = false,
    version: bool = false,
};

fn usageExit(msg: ?[]const u8) noreturn {
    if (msg) |m| std.debug.print("znfst: {s}\n", .{m});
    std.debug.print("{s}", .{usage});
    std.process.exit(2);
}

fn number(comptime N: type, text: []const u8, what: []const u8) N {
    return std.fmt.parseInt(N, text, 10) catch usageExit(what);
}

fn parseArgs(args: []const []const u8) Options {
    var o: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const flags = .{ .{ "--list", "list" }, .{ "--keep", "keep" }, .{ "-v", "verbose" }, .{ "--slow", "slow" }, .{ "--locking", "locking" }, .{ "--unprivileged", "unprivileged" } };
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
            std.debug.print("{s}", .{usage});
            std.process.exit(0);
        }
        if (i + 1 >= args.len) usageExit(a);
        i += 1;
        const v = args[i];
        const eql = std.mem.eql;
        if (eql(u8, a, "--server")) {
            o.server = v;
        } else if (eql(u8, a, "--target")) {
            o.target = v;
        } else if (eql(u8, a, "--profile")) {
            o.profile = std.meta.stringToEnum(h.Profile, v) orelse usageExit("unknown --profile");
        } else if (eql(u8, a, "--nfs-port")) {
            o.ports.nfs = number(u16, v, "bad --nfs-port");
        } else if (eql(u8, a, "--mount-port")) {
            o.ports.mount = number(u16, v, "bad --mount-port");
        } else if (eql(u8, a, "--nlm-port")) {
            o.ports.nlm = number(u16, v, "bad --nlm-port");
        } else if (eql(u8, a, "--nsm-port")) {
            o.ports.nsm = number(u16, v, "bad --nsm-port");
        } else if (eql(u8, a, "--v6")) {
            o.v6 = v;
        } else if (eql(u8, a, "--rw")) {
            o.exports.rw = v;
        } else if (eql(u8, a, "--nested")) {
            o.exports.nested = v;
        } else if (eql(u8, a, "--ro")) {
            o.exports.ro = v;
        } else if (eql(u8, a, "--all")) {
            o.exports.all = v;
        } else if (eql(u8, a, "--v4only")) {
            o.exports.v4only = v;
        } else if (eql(u8, a, "--hidden")) {
            o.exports.hidden = v;
        } else if (eql(u8, a, "--uid")) {
            o.uid = number(u32, v, "bad --uid");
        } else if (eql(u8, a, "--gid")) {
            o.gid = number(u32, v, "bad --gid");
        } else if (eql(u8, a, "--nobody")) {
            o.nobody = number(u32, v, "bad --nobody");
        } else if (eql(u8, a, "-f")) {
            o.filter = v;
        } else if (eql(u8, a, "--timeout")) {
            o.timeout_s = number(u32, v, "bad --timeout");
        } else usageExit(a);
    }
    if (o.list) return o;
    if ((o.server == null) == (o.target == null)) usageExit("give exactly one of --server and --target");
    if (o.target != null) {
        if (o.profile == null) usageExit("--target needs --profile, so the results say what they were judged against");
        if (o.ports.nfs == null or o.ports.mount == null) usageExit("--target needs --nfs-port and --mount-port");
        if (o.exports.rw == null) usageExit("--target needs --rw");
        if (o.locking) usageExit("--locking is for --server");
    } else {
        if (o.profile != null and o.profile.? != .znfsd) usageExit("--server runs znfsd; --profile is for --target");
        const target_only = .{ o.ports.nfs, o.ports.mount, o.ports.nlm, o.ports.nsm, o.v6, o.exports.rw, o.exports.nested, o.exports.ro, o.exports.all, o.exports.v4only, o.exports.hidden };
        inline for (target_only) |x| if (x != null) usageExit("ports, addresses, and exports are for --target; --server makes its own");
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

/// A znfsd started for the run: its exports, config, state, control
/// socket, and log in a directory of its own, on loopback ports of its own.
const Fixture = struct {
    child: std.process.Child,
    exe: []const u8,
    dir: []const u8,
    socket: []const u8,
    log: []const u8,
    env: h.Env,

    const Paths = struct { rw: []const u8, nested: []const u8, ro: []const u8, all: []const u8, v4only: []const u8, hidden: []const u8 };

    fn start(arena: Allocator, gpa: Allocator, io: Io, exe: []const u8, locking: bool) !Fixture {
        var rnd: [4]u8 = undefined;
        io.random(&rnd);
        const rel = try std.fmt.allocPrint(arena, "var/torture/{x}", .{&rnd});
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(io, rel);
        // Exports are named by canonical paths.
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try cwd.realPathFile(io, rel, &buf);
        const dir = try arena.dupe(u8, buf[0..n]);
        const root = std.c.geteuid() == 0;

        const p: Paths = .{
            .rw = try std.fmt.allocPrint(arena, "{s}/rw", .{dir}),
            .nested = try std.fmt.allocPrint(arena, "{s}/rw/outer/nested", .{dir}),
            .ro = try std.fmt.allocPrint(arena, "{s}/ro", .{dir}),
            .all = try std.fmt.allocPrint(arena, "{s}/all", .{dir}),
            .v4only = try std.fmt.allocPrint(arena, "{s}/v4only", .{dir}),
            .hidden = try std.fmt.allocPrint(arena, "{s}/hidden", .{dir}),
        };
        inline for (.{ p.nested, p.ro, p.all, p.v4only, p.hidden }) |path| try cwd.createDirPath(io, path);
        try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/file", .{p.ro}), .data = "read-only\n" });
        // As root, cases call as an ordinary user, who must be able to
        // write in the exports.
        if (root) inline for (.{ p.rw, try std.fmt.allocPrint(arena, "{s}/rw/outer", .{dir}), p.nested, p.all, p.v4only, p.hidden }) |path| {
            const z = try arena.dupeSentinel(u8, path, 0);
            if (std.c.chmod(z, 0o777) != 0) return error.ChmodFailed;
        };

        const has_v6 = hasV6(io);
        const socket = try std.fmt.allocPrint(arena, "{s}/control.sock", .{dir});
        const log = try std.fmt.allocPrint(arena, "{s}/server.log", .{dir});
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            var prnd: [2]u8 = undefined;
            io.random(&prnd);
            const base: u16 = 20000 + @as(u16, @intCast(std.mem.readInt(u16, &prnd, .little) % 30000));
            const ports: h.Ports = .{ .nfs = base, .mount = base + 1, .nsm = if (locking) base + 2 else null, .nlm = if (locking) base + 3 else null };
            var child = try spawn(arena, io, exe, dir, socket, log, p, ports, has_v6, locking);
            if (try ready(gpa, io, exe, socket, log, ports)) {
                var nobody: ?u32 = null;
                if (root) if (std.c.getpwnam("nobody")) |pw| {
                    nobody = pw.uid;
                };
                return .{ .child = child, .exe = exe, .dir = dir, .socket = socket, .log = log, .env = .{
                    .gpa = gpa,
                    .io = io,
                    .v4 = .{ .ip4 = .loopback(0) },
                    .v6 = if (has_v6) .{ .ip6 = .loopback(0) } else null,
                    .ports = ports,
                    .exports = .{ .rw = p.rw, .nested = p.nested, .ro = p.ro, .all = p.all, .v4only = p.v4only, .hidden = p.hidden },
                    .profile = .znfsd,
                    .root = root,
                    .cred = if (root) .{ .uid = 4242, .gid = 4242 } else .{ .uid = std.c.getuid(), .gid = std.c.getgid() },
                    .nobody = nobody,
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

    fn spawn(arena: Allocator, io: Io, exe: []const u8, dir: []const u8, socket: []const u8, log: []const u8, p: Paths, ports: h.Ports, v6: bool, locking: bool) !std.process.Child {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{
            exe,
            "--socket",
            socket,
            "--config",
            try std.fmt.allocPrint(arena, "{s}/znfsd.conf", .{dir}),
            "--state",
            try std.fmt.allocPrint(arena, "{s}/state", .{dir}),
            "--bind",
            "127.0.0.1",
        });
        if (v6) try argv.appendSlice(arena, &.{ "--bind", "::1" });
        try argv.append(arena, "serve");
        inline for (.{ .{ "--nfs-port", ports.nfs }, .{ "--mount-port", ports.mount }, .{ "--stat-port", ports.mount + 1 }, .{ "--lock-port", ports.mount + 2 } }) |x| {
            try argv.appendSlice(arena, &.{ x[0], try std.fmt.allocPrint(arena, "{d}", .{x[1]}) });
        }
        if (!locking) try argv.append(arena, "--no-portmap");
        const both = if (v6) "127.0.0.1,::1" else "127.0.0.1";
        try argv.appendSlice(arena, &.{
            try std.fmt.allocPrint(arena, "{s}:rw:{s}", .{ p.rw, both }),
            try std.fmt.allocPrint(arena, "{s}:rw:{s}", .{ p.nested, both }),
            try std.fmt.allocPrint(arena, "{s}:ro:{s}", .{ p.ro, both }),
            try std.fmt.allocPrint(arena, "{s}:rw,squash=all:{s}", .{ p.all, both }),
            try std.fmt.allocPrint(arena, "{s}:rw:127.0.0.1", .{p.v4only}),
            try std.fmt.allocPrint(arena, "{s}:rw:192.0.2.1", .{p.hidden}),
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
    /// `activity` through its control socket, so it's ours that answers.
    fn ready(gpa: Allocator, io: Io, exe: []const u8, socket: []const u8, log: []const u8, ports: h.Ports) !bool {
        _ = log;
        for (0..100) |_| {
            if (answers(gpa, io, ports.nfs, 100003) and answers(gpa, io, ports.mount, 100005)) {
                const r = std.process.run(gpa, io, .{ .argv = &.{ exe, "--socket", socket, "activity" } }) catch return false;
                gpa.free(r.stdout);
                gpa.free(r.stderr);
                return r.term == .exited and r.term.exited == 0;
            }
            try io.sleep(.fromMilliseconds(50), .awake);
        }
        return false;
    }

    fn answers(gpa: Allocator, io: Io, port: u16, prog: u32) bool {
        const cl = @import("client.zig");
        const c = cl.Conn.connect(gpa, io, .{ .ip4 = .loopback(port) }, @fromBackingInt(@intCast(prog)), null, 1000, "probe") catch return false;
        defer c.deinit();
        const r = c.call(0, "") catch return false;
        defer r.deinit();
        return r.outcome == .success;
    }

    fn stop(f: *Fixture, gpa: Allocator, io: Io, keep: bool) void {
        // `stop` lets it unregister from the portmapper; kill if it won't.
        if (std.process.run(gpa, io, .{ .argv = &.{ f.exe, "--socket", f.socket, "stop" } })) |r| {
            gpa.free(r.stdout);
            gpa.free(r.stderr);
        } else |_| {}
        f.child.kill(io);
        if (!keep) Io.Dir.cwd().deleteTree(io, f.dir) catch {};
    }
};

// ---------------------------------------------------------------- run

pub const Counts = struct { passed: usize = 0, failed: usize = 0, skipped: usize = 0, expected: usize = 0 };

/// Runs every case `filter` matches against `env`, one line each.
pub fn runCases(env: *const h.Env, filter: ?[]const u8, out: *Io.Writer, verbose: bool) !Counts {
    var counts: Counts = .{};
    inline for (suites) |s| for (s.cases) |c| {
        if (filter == null or globMatch(filter.?, c.name)) {
            var t = h.T.init(env, c.name);
            defer t.deinit();
            // Open findings' cases, judged as znfsd: see known.zig.
            const expected = if (env.profile == .znfsd) known.why(c.name) else null;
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
    const o = parseArgs(args);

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
    defer if (fixture) |*f| f.stop(gpa, io, o.keep);
    var env: h.Env = undefined;
    if (o.server) |exe| {
        fixture = Fixture.start(arena, gpa, io, exe, o.locking) catch |e| {
            std.debug.print("znfst: could not start {s}: {t}\n", .{ exe, e });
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
            .ports = .{ .nfs = o.ports.nfs.?, .mount = o.ports.mount.?, .nlm = o.ports.nlm, .nsm = o.ports.nsm },
            .exports = .{ .rw = o.exports.rw.?, .nested = o.exports.nested, .ro = o.exports.ro, .all = o.exports.all, .v4only = o.exports.v4only, .hidden = o.exports.hidden },
            .profile = o.profile.?,
            .root = !o.unprivileged,
            .cred = .{ .uid = o.uid orelse std.c.getuid(), .gid = o.gid orelse std.c.getgid() },
            .nobody = o.nobody,
        };
    }
    env.timeout_ms = o.timeout_s * 1000;
    if (o.slow) env.record_timeout_s = 30;
    try out.print("profile {t}, {s}, calling as {d}:{d}\n", .{ env.profile, if (env.root) "server as root" else "server unprivileged", env.cred.uid, env.cred.gid });

    const counts = try runCases(&env, o.filter, out, o.verbose);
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
