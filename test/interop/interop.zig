//! interop: the interoperability tests. A real znfsd, run as an
//! unprivileged user with UID lists, in a network namespace of its own
//! with `znfsd portmap`, driven by Linux's own NFS client and znfst. Run as
//! root on Linux (Fedora or Alpine, in a privileged container or a VM);
//! see README.md in this directory.
//!
//! Usage: interop [PATH/TO/znfsd [PATH/TO/znfst]]
//!
//! The workloads (`mount`, `cp`, `rsync`, `git`, `dd`, `ip`, ...) run as
//! commands, each with a timeout; the checks of what they did, waiting,
//! locking, and reporting are this tool's own. The kernel client's groups
//! skip when this host can't mount NFS; INTEROP_REQUIRE_KERNEL=1 makes
//! that a failure instead.

const std = @import("std");
const builtin = @import("builtin");
const guest = @import("guest");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = std.c;

const usage =
    \\usage: interop [PATH/TO/znfsd [PATH/TO/znfst]]
    \\
    \\Interoperability tests, as root on Linux: Linux's NFS client and znfst
    \\against a running znfsd, run as an unprivileged user. Defaults:
    \\./zig-out/bin/znfsd, and znfst beside it. INTEROP_REQUIRE_KERNEL=1
    \\fails, rather than skips, the kernel client's groups where it can't
    \\run; 0 or unset skips them; other values are refused.
    \\
;

/// INTEROP_REQUIRE_KERNEL's value: unset or "0" skips the kernel groups
/// where they can't run, "1" fails them; null for anything else.
fn requireKernel(value: ?[]const u8) ?bool {
    const v = value orelse return false;
    if (std.mem.eql(u8, v, "0")) return false;
    if (std.mem.eql(u8, v, "1")) return true;
    return null;
}

test "INTEROP_REQUIRE_KERNEL takes only 0 and 1" {
    try std.testing.expectEqual(@as(?bool, false), requireKernel(null));
    try std.testing.expectEqual(@as(?bool, false), requireKernel("0"));
    try std.testing.expectEqual(@as(?bool, true), requireKernel("1"));
    try std.testing.expectEqual(@as(?bool, null), requireKernel(""));
    try std.testing.expectEqual(@as(?bool, null), requireKernel("yes"));
}

/// The server's network namespace, and the veth pair joining it to ours.
const netns_name = "znfsd-interop";
const veth_ours = "zi0";
const veth_theirs = "zi1";
const ns_server = "10.99.0.1";
const ns_client = "10.99.0.2";

/// The user `serve` and `znfst --server` run as, numeric (no account
/// needed): the exports' owner, and the kernel client's workloads' user,
/// so `cp -a` and `rsync -a` find owners matching. `other_uid` is in no
/// export's `writers`.
const server_uid: c.uid_t = 4321;
const server_gid: c.gid_t = 4321;
const other_uid: c.uid_t = 4322;
/// The kernel client's export: root (in-process checks) and the server's
/// user write; everyone reads.
const exp_options = std.fmt.comptimePrint("writers=0+{d},readers=*", .{server_uid});

/// Seconds a command may take unless it says otherwise.
const default_timeout = 600;
/// znfst's runs: every case, some of which wait out timeouts.
const znfst_timeout = 3600;
/// `mount`, which retries a server that doesn't answer.
const mount_timeout = 60;
/// Lines of a failed test's output shown, as `tail -n 8`.
const fail_tail = 8;
/// Lines of the server's log shown after any failure.
const log_tail = 30;

/// `touch -d '2020-01-02 03:04:05'` in UTC, in seconds since the epoch.
const touch_stamp = "2020-01-02 03:04:05";
const touch_seconds: i64 = 1577934245;

/// Set by SIGINT and SIGTERM; waits notice it and unwind to the cleanup.
var interrupted: std.atomic.Value(bool) = .init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    interrupted.store(true, .monotonic);
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len >= 2 and std.mem.eql(u8, args[1], fcntl_probe)) return fcntlProbe(io, args[2..]);
    if (args.len >= 2 and std.mem.eql(u8, args[1], as_user)) return asUser(io, init.environ_map, args[2..]);
    if (args.len >= 2 and (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h"))) {
        try Io.File.stdout().writeStreamingAll(io, usage);
        return 0;
    }
    if (args.len > 3 or (args.len >= 2 and std.mem.startsWith(u8, args[1], "-"))) {
        try Io.File.stderr().writeStreamingAll(io, usage);
        return 2;
    }
    const require_kernel = requireKernel(init.environ_map.get("INTEROP_REQUIRE_KERNEL")) orelse {
        try Io.File.stderr().writeStreamingAll(io, "interop: INTEROP_REQUIRE_KERNEL must be 0 or 1\n");
        try Io.File.stderr().writeStreamingAll(io, usage);
        return 2;
    };

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .initStreaming(Io.File.stdout(), io, &stdout_buffer);
    const out = &stdout_writer.interface;

    const cwd = try std.process.currentPathAlloc(io, arena);
    const bin = try absolute(arena, cwd, if (args.len >= 2) args[1] else "./zig-out/bin/znfsd");
    const znfst = if (args.len >= 3)
        try absolute(arena, cwd, args[2])
    else
        try std.fmt.allocPrint(arena, "{s}/znfst", .{std.fs.path.dirname(bin) orelse "."});
    if (c.geteuid() != 0) {
        try Io.File.stderr().writeStreamingAll(io, "interop: run as root\n");
        return 1;
    }
    for ([_][]const u8{ bin, znfst }) |f| {
        Io.Dir.cwd().access(io, f, .{ .execute = true }) catch {
            const msg = try std.fmt.allocPrint(arena, "interop: no {s}; zig build && zig build torture\n", .{f});
            try Io.File.stderr().writeStreamingAll(io, msg);
            return 1;
        };
    }

    var act: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);

    var x: Ctx = .{
        .gpa = init.gpa,
        .arena = arena,
        .io = io,
        .out = out,
        .environ = init.environ_map,
        .bin = bin,
        .znfst = znfst,
        .self = try std.process.executablePathAlloc(io, arena),
        .w = try makeWorkDir(io, arena, init.environ_map),
        .require_kernel = require_kernel,
    };
    x.m = try x.path("mnt");
    x.m2 = try x.path("mnt2");
    defer x.cleanup();
    const failed = x.runAll() catch |err| switch (err) {
        error.Interrupted => {
            x.say("interrupted", .{});
            return 1;
        },
        error.Setup => return 1,
        else => return err,
    };
    return if (failed) 1 else 0;
}

/// `p` made absolute against `cwd`, as the old script's `$PWD/$1`.
fn absolute(arena: Allocator, cwd: []const u8, p: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(p)) return p;
    return std.fs.path.join(arena, &.{ cwd, p });
}

/// A new directory under TMPDIR (else /tmp), canonical, as exports are
/// named, and mode 0755, as the server's user must reach the exports in
/// it, and the binaries, which may lie in it too.
fn makeWorkDir(io: Io, arena: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    const tmp = env.get("TMPDIR") orelse "/tmp";
    var rnd: [6]u8 = undefined;
    io.random(&rnd);
    const p = try std.fmt.allocPrint(arena, "{s}/znfsd-interop.{x}", .{ tmp, &rnd });
    try Io.Dir.cwd().createDir(io, p, .fromMode(0o755));
    const canonical = try Io.Dir.cwd().realPathFileAlloc(io, p, arena);
    try chmod(arena, canonical, 0o755);
    return canonical;
}

fn chmod(arena: Allocator, p: []const u8, mode: c.mode_t) !void {
    if (c.chmod(try arena.dupeSentinel(u8, p, 0), mode) != 0) return error.ChmodFailed;
}

/// A child process this tool started and must stop.
const Proc = struct {
    pid: c.pid_t,
};

/// How a command ended.
const Outcome = union(enum) {
    exited: u8,
    signaled: u32,
    timed_out: u32,
    not_found,

    fn ok(o: Outcome) bool {
        return o == .exited and o.exited == 0;
    }
};

/// What a command left: how it ended, and its output (stdout and stderr
/// together, as `2>&1`, unless asked apart).
const Ran = struct {
    outcome: Outcome,
    output: []const u8,
    stderr: []const u8 = "",

    fn ok(r: Ran) bool {
        return r.outcome.ok();
    }
};

/// Whose credentials a command runs with.
const As = enum {
    root,
    /// The server's user (`server_uid`), HOME in the work directory.
    server,
    /// `other_uid`, in no export's `writers`.
    other,

    fn uid(a: As) ?c.uid_t {
        return switch (a) {
            .root => null,
            .server => server_uid,
            .other => other_uid,
        };
    }
};

const RunOptions = struct {
    timeout: u32 = default_timeout,
    /// In the server's network namespace, if there is one.
    server_side: bool = false,
    as: As = .root,
    cwd: ?[]const u8 = null,
    environ: ?*const std.process.Environ.Map = null,
    /// stderr kept apart in `Ran.stderr`.
    split: bool = false,
    /// Left out of the test's log (setup and cleanup).
    quiet: bool = false,
};

const Ctx = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    out: *Io.Writer,
    environ: *const std.process.Environ.Map,
    bin: []const u8,
    znfst: []const u8,
    self: []const u8,
    /// The work directory: exports, logs, the users' homes.
    w: []const u8,
    m: []const u8 = "",
    m2: []const u8 = "",
    require_kernel: bool,

    srv: []const u8 = ns_server,
    cli: []const u8 = ns_client,
    /// Set once the namespace is up.
    ns: ?[]const u8 = null,
    /// A portmapper on this side, if we started it (the server on
    /// loopback, without a namespace).
    cpm: ?Proc = null,
    /// The server side's `znfsd portmap`.
    pmp: ?Proc = null,
    /// znfsd serve.
    sp: ?Proc = null,
    kernel: bool = false,

    npass: usize = 0,
    nfail: usize = 0,
    nskip: usize = 0,
    nxfail: usize = 0,
    /// The current test's output: its commands' and its checks'.
    log: std.ArrayList(u8) = .empty,

    // ------------------------------------------------------------ helpers

    fn path(x: *Ctx, sub: []const u8) ![]const u8 {
        return std.fmt.allocPrint(x.arena, "{s}/{s}", .{ x.w, sub });
    }

    fn fmt(x: *Ctx, comptime f: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(x.arena, f, args);
    }

    fn say(x: *Ctx, comptime f: []const u8, args: anytype) void {
        x.out.print(f ++ "\n", args) catch {};
        x.out.flush() catch {};
    }

    /// Adds a line to the current test's log.
    fn note(x: *Ctx, comptime f: []const u8, args: anytype) void {
        x.log.print(x.gpa, f ++ "\n", args) catch {};
    }

    /// `cond`, noting `what` in the log when it's false.
    fn check(x: *Ctx, cond: bool, comptime what: []const u8, args: anytype) bool {
        if (!cond) x.note("not so: " ++ what, args);
        return cond;
    }

    fn sleep(x: *Ctx, ms: i64) !void {
        if (interrupted.load(.monotonic)) return error.Interrupted;
        x.io.sleep(.fromMilliseconds(ms), .awake) catch {};
        if (interrupted.load(.monotonic)) return error.Interrupted;
    }

    /// `argv` as it runs: in the server's namespace if `server_side`
    /// (`ip netns exec`, which needs root), then as `as` (this tool's
    /// `as-user`, which drops root and execs it).
    fn wrap(x: *Ctx, argv_in: []const []const u8, server_side: bool, as: As) ![]const []const u8 {
        var argv = argv_in;
        if (as.uid()) |uid| argv = try std.mem.concat(x.arena, []const u8, &.{
            &.{ x.self, as_user, try x.fmt("{d}", .{uid}), try x.fmt("{d}", .{uid}), try x.path("home") },
            argv,
        });
        if (server_side and x.ns != null)
            argv = try std.mem.concat(x.arena, []const u8, &.{ &.{ "ip", "netns", "exec", x.ns.? }, argv });
        return argv;
    }

    /// Runs `argv` to its end or its timeout, its output in a file of the
    /// work directory (not a pipe, which a daemonizing child would hold
    /// open), and logs both unless quiet.
    fn run(x: *Ctx, argv_in: []const []const u8, o: RunOptions) !Ran {
        const argv = try x.wrap(argv_in, o.server_side, o.as);
        if (!o.quiet) x.note("$ {f}", .{fmtArgv(argv_in)});
        const out_path = try x.path(".cmd.out");
        const err_path = try x.path(".cmd.err");
        const cwd = Io.Dir.cwd();
        const out_file = try cwd.createFile(x.io, out_path, .{});
        const err_file = if (o.split) try cwd.createFile(x.io, err_path, .{}) else out_file;
        const child = std.process.spawn(x.io, .{
            .argv = argv,
            .cwd = if (o.cwd) |d| .{ .path = d } else .inherit,
            .environ_map = o.environ,
            .stdin = .ignore,
            .stdout = .{ .file = out_file },
            .stderr = .{ .file = err_file },
            // A group of its own, killed whole past the timeout, as
            // guest.zig's capture does, so helpers (mount.nfs) go too.
            .pgid = 0,
        });
        out_file.close(x.io);
        if (o.split) err_file.close(x.io);
        var ch = child catch |err| switch (err) {
            error.FileNotFound => {
                if (!o.quiet) x.note("{s}: not found", .{argv[0]});
                return .{ .outcome = .not_found, .output = "" };
            },
            else => return err,
        };
        const pid = ch.id.?;
        // Reaped here, by pid, so the timeout can kill it.
        ch.id = null;
        const outcome = try x.waitFor(pid, o.timeout);
        const output = try readTail(x.io, x.arena, out_path);
        const stderr = if (o.split) try readTail(x.io, x.arena, err_path) else "";
        if (!o.quiet) {
            try x.log.appendSlice(x.gpa, output);
            if (output.len > 0 and output[output.len - 1] != '\n') try x.log.append(x.gpa, '\n');
            try x.log.appendSlice(x.gpa, stderr);
            if (stderr.len > 0 and stderr[stderr.len - 1] != '\n') try x.log.append(x.gpa, '\n');
            switch (outcome) {
                .exited => |code| if (code != 0) x.note("(exit {d})", .{code}),
                .signaled => |sig| x.note("(signal {d})", .{sig}),
                .timed_out => |s| x.note("(timed out after {d} s)", .{s}),
                .not_found => {},
            }
        }
        return .{ .outcome = outcome, .output = output, .stderr = stderr };
    }

    /// Whether `argv` ran and exited 0.
    fn ok(x: *Ctx, argv: []const []const u8) !bool {
        return (try x.run(argv, .{})).ok();
    }

    /// Whether `argv` ran as the server's user and exited 0.
    fn okAs(x: *Ctx, argv: []const []const u8) !bool {
        return (try x.run(argv, .{ .as = .server })).ok();
    }

    /// Waits for `pid` up to `timeout` seconds, then kills its group.
    fn waitFor(x: *Ctx, pid: c.pid_t, timeout: u32) !Outcome {
        const start = Io.Clock.awake.now(x.io);
        while (true) {
            if (reap(pid, false)) |o| return o;
            const elapsed = start.durationTo(Io.Clock.awake.now(x.io));
            if (interrupted.load(.monotonic) or elapsed.toSeconds() >= timeout) {
                _ = c.kill(-pid, .KILL);
                _ = reap(pid, true);
                if (interrupted.load(.monotonic)) return error.Interrupted;
                return .{ .timed_out = timeout };
            }
            x.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
    }

    /// Starts `argv` in the background, its output to `log`.
    fn background(x: *Ctx, argv_in: []const []const u8, log: []const u8, server_side: bool, as: As) !?Proc {
        // ip netns exec and as-user exec the command, so the pid is the
        // command's.
        const argv = try x.wrap(argv_in, server_side, as);
        const f = try Io.Dir.cwd().createFile(x.io, log, .{});
        defer f.close(x.io);
        var ch = std.process.spawn(x.io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .{ .file = f },
            .stderr = .{ .file = f },
            .pgid = 0,
        }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        const pid = ch.id.?;
        ch.id = null;
        return .{ .pid = pid };
    }

    /// Whether `p` still runs (reaping it if not).
    fn alive(p: Proc) bool {
        return reap(p.pid, false) == null;
    }

    /// Stops `p`: SIGTERM, then SIGKILL after 10 s.
    fn stopProc(x: *Ctx, p: Proc) void {
        _ = c.kill(p.pid, .TERM);
        for (0..500) |_| {
            if (reap(p.pid, false) != null) return;
            x.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        _ = c.kill(-p.pid, .KILL);
        _ = reap(p.pid, true);
    }

    fn nfsMount(x: *Ctx, export_path: []const u8, mountpoint: []const u8, opts: []const u8) !Ran {
        return x.run(&.{
            "mount",                                      "-t",                                          "nfs",      "-o",
            try x.fmt("vers=3,tcp,retry=0,{s}", .{opts}), try x.fmt("{s}:{s}", .{ x.srv, export_path }), mountpoint,
        }, .{ .timeout = mount_timeout });
    }

    fn readFile(x: *Ctx, p: []const u8) ![]const u8 {
        return guest.readStreaming(x.io, x.arena, p, 64 << 20);
    }

    fn writeFile(x: *Ctx, p: []const u8, data: []const u8) !void {
        try Io.Dir.cwd().writeFile(x.io, .{ .sub_path = p, .data = data });
    }

    fn exists(x: *Ctx, p: []const u8) bool {
        _ = Io.Dir.cwd().statFile(x.io, p, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    /// Whether the file at `p` holds exactly `want`, noting it if not.
    fn holds(x: *Ctx, p: []const u8, want: []const u8) bool {
        const got = x.readFile(p) catch |err| {
            x.note("{s}: {t}", .{ p, err });
            return false;
        };
        return x.check(std.mem.eql(u8, got, want), "{s} holds {f}, not {f}", .{ p, fmtText(got), fmtText(want) });
    }

    fn sizeIs(x: *Ctx, p: []const u8, want: u64) bool {
        const st = Io.Dir.cwd().statFile(x.io, p, .{}) catch |err| {
            x.note("{s}: {t}", .{ p, err });
            return false;
        };
        return x.check(st.size == want, "{s} is {d} bytes, not {d}", .{ p, st.size, want });
    }

    fn mtimeIs(x: *Ctx, p: []const u8, seconds: i64) bool {
        const st = Io.Dir.cwd().statFile(x.io, p, .{}) catch |err| {
            x.note("{s}: {t}", .{ p, err });
            return false;
        };
        const got = @divFloor(st.mtime.nanoseconds, std.time.ns_per_s);
        return x.check(got == seconds, "{s} modified at {d}, not {d}", .{ p, got, seconds });
    }

    /// Gives the tree at `p` to the server's user, as `chown -R`.
    fn giveTree(x: *Ctx, p: []const u8) !void {
        const r = try x.run(&.{ "chown", "-R", std.fmt.comptimePrint("{d}:{d}", .{ server_uid, server_gid }), p }, .{ .quiet = true, .timeout = 60 });
        if (!r.ok()) {
            x.say("chown -R {s} failed: {s}", .{ p, std.mem.trimEnd(u8, r.output, "\n") });
            return error.Setup;
        }
    }

    // ------------------------------------------------------------ tests

    /// Runs `f`, reporting PASS or FAIL with its output's tail.
    fn t(x: *Ctx, name: []const u8, comptime f: fn (*Ctx) anyerror!bool) !void {
        x.log.clearRetainingCapacity();
        const passed = f(x) catch |err| switch (err) {
            error.Interrupted => return err,
            else => blk: {
                x.note("error: {t}", .{err});
                break :blk false;
            },
        };
        if (passed) {
            x.npass += 1;
            x.say("PASS {s}", .{name});
        } else {
            x.nfail += 1;
            x.say("FAIL {s}", .{name});
            var lines = tailLines(x.log.items, fail_tail);
            while (lines.next()) |line| x.say("     | {s}", .{line});
        }
    }

    fn skip(x: *Ctx, name: []const u8, why: []const u8) void {
        x.nskip += 1;
        x.say("SKIP {s}: {s}", .{ name, why });
    }

    /// A skip, or a failure when the kernel tests are required.
    fn skipKernel(x: *Ctx, why: []const u8) void {
        if (x.require_kernel) {
            x.nfail += 1;
            x.say("FAIL kernel client: {s}", .{why});
        } else x.skip("kernel client", why);
    }

    /// The last line of the current test's log, indented (znfst's summary).
    fn sayLastLine(x: *Ctx) void {
        var lines = tailLines(x.log.items, 1);
        while (lines.next()) |line| x.say("     {s}", .{line});
    }

    /// znfst's run: its failures (and expected ones) noted, then its
    /// summary, its expected failures counted.
    fn znfstRun(x: *Ctx, args: []const []const u8, o: RunOptions) !bool {
        var ro = o;
        ro.timeout = znfst_timeout;
        ro.quiet = true;
        const r = try x.run(try std.mem.concat(x.arena, []const u8, &.{ &.{x.znfst}, args }), ro);
        x.note("$ {f}", .{fmtArgv(args)});
        var it = std.mem.splitScalar(u8, r.output, '\n');
        while (it.next()) |line| {
            if (std.mem.startsWith(u8, line, "FAIL ") or std.mem.startsWith(u8, line, "XPASS ") or
                std.mem.startsWith(u8, line, "XFAIL ") or std.mem.startsWith(u8, line, "znfst: ")) x.note("{s}", .{line});
        }
        var last = tailLines(r.output, 1);
        if (last.next()) |line| x.note("{s}", .{line});
        x.nxfail += expectedFailures(r.output);
        switch (r.outcome) {
            .exited => {},
            .signaled => |s| x.note("(znfst: signal {d})", .{s}),
            .timed_out => |s| x.note("(znfst: timed out after {d} s)", .{s}),
            .not_found => x.note("(znfst: not found)", .{}),
        }
        return r.ok();
    }

    /// znfst starts a znfsd of its own, as the user running it, which
    /// mustn't be root.
    fn znfstOwnServer(x: *Ctx) !bool {
        return x.znfstRun(&.{ "--server", x.bin }, .{ .as = .server, .cwd = try x.path("home") });
    }

    fn znfstTarget(x: *Ctx) !bool {
        return x.znfstRun(&.{
            "--target",   x.srv,                  "--profile",    "znfsd",
            "--nfs-port", "2049",                 "--mount-port", "20048",
            "--rw",       try x.path("t/rw"),     "--nested",     try x.path("t/rw/outer/nested"),
            "--ro",       try x.path("t/ro"),     "--lists",      try x.path("t/lists"),
            "--v4only",   try x.path("t/v4only"), "--hidden",     try x.path("t/hidden"),
            "--uid",      "4242",                 "--gid",        "4242",
        }, .{ .cwd = x.w });
    }

    /// The portmapper holds NFS and MOUNT, over TCP alone, and neither NLM
    /// nor NSM.
    fn registersNfsAndMountOnly(x: *Ctx) !bool {
        const r = try x.run(&.{ "rpcinfo", "-p", x.srv }, .{ .timeout = 30 });
        if (r.outcome == .not_found) {
            x.note("no rpcinfo", .{});
            return false;
        }
        if (!r.ok()) return false;
        if (!x.check(registered(r.output, 100003), "NFS isn't registered", .{}) or
            !x.check(registered(r.output, 100005), "MOUNT isn't registered", .{}) or
            !x.check(!registeredOverUdp(r.output, 100003), "NFS is registered over UDP", .{}) or
            !x.check(!registeredOverUdp(r.output, 100005), "MOUNT is registered over UDP", .{})) return false;
        // On loopback, the portmapper is this host's, where its kernel's
        // lockd and statd may be.
        if (x.ns == null) return true;
        return x.check(!registered(r.output, 100021), "NLM is registered", .{}) and
            x.check(!registered(r.output, 100024), "NSM is registered", .{});
    }

    /// The workloads run as the server's user, who owns the source tree,
    /// so `cp -a` sets owners the files already have.
    fn kernelCpA(x: *Ctx) !bool {
        const src = try x.path("src/a");
        try Io.Dir.cwd().createDirPath(x.io, try x.path("src/a/b"));
        for (1..51) |i| try x.writeFile(try x.fmt("{s}/b/f{d}", .{ src, i }), try x.fmt("{d}\n", .{i}));
        const big = try x.arena.alloc(u8, 5_000_000);
        x.io.random(big);
        try x.writeFile(try x.fmt("{s}/big", .{src}), big);
        try x.giveTree(try x.path("src"));
        const dst = try x.fmt("{s}/cp", .{x.m});
        if (!try x.okAs(&.{ "cp", "-a", src, dst })) return false;
        return x.treesEqual(src, dst);
    }

    fn kernelRsync(x: *Ctx) !bool {
        const dst = try x.fmt("{s}/rs", .{x.m});
        if (!try x.okAs(&.{ "rsync", "-a", try x.path("src/a/"), try x.fmt("{s}/", .{dst}) })) return false;
        return x.treesEqual(try x.path("src/a"), dst);
    }

    /// As the server's user, so git finds the repositories its own.
    fn kernelGitClone(x: *Ctx) !bool {
        const r = try x.path("repo");
        const clone = try x.fmt("{s}/gitc", .{x.m});
        if (!try x.okAs(&.{ "git", "init", "-q", r })) return false;
        try x.writeFile(try x.fmt("{s}/f", .{r}), "x\n");
        try x.giveTree(r);
        if (!try x.okAs(&.{ "git", "-C", r, "add", "f" })) return false;
        if (!try x.okAs(&.{ "git", "-C", r, "-c", "user.name=a", "-c", "user.email=a@b", "commit", "-qm", "x" })) return false;
        if (!try x.okAs(&.{ "git", "clone", "-q", r, clone })) return false;
        const status = try x.run(&.{ "git", "-C", clone, "status", "--porcelain" }, .{ .as = .server });
        if (!status.ok() or !x.check(status.output.len == 0, "the clone has changes", .{})) return false;
        return x.okAs(&.{ "git", "-C", clone, "fsck" });
    }

    fn kernelDd(x: *Ctx) !bool {
        const local = try x.path("big");
        try x.writeRandom(local, 200);
        const big = try x.fmt("{s}/big", .{x.m});
        const small = try x.fmt("{s}/small", .{x.m});
        if (!try x.okAs(&.{ "dd", try x.fmt("if={s}", .{local}), try x.fmt("of={s}", .{big}), "bs=1M", "conv=fsync" })) return false;
        if (!try x.okAs(&.{ "dd", "if=/dev/urandom", try x.fmt("of={s}", .{small}), "bs=512", "count=4000" })) return false;
        if (!try x.filesEqual(local, big)) return false;
        if (!try x.filesEqual(big, try x.path("exp/big"))) return false;
        return x.ok(&.{ "dd", try x.fmt("if={s}", .{small}), "of=/dev/null", "bs=100" });
    }

    fn kernelTruncateTouch(x: *Ctx) !bool {
        const tr = try x.fmt("{s}/tr", .{x.m});
        const tt = try x.fmt("{s}/tt", .{x.m});
        if (!try x.okAs(&.{ "truncate", "-s", "10M", tr }) or !x.sizeIs(tr, 10485760)) return false;
        if (!try x.okAs(&.{ "truncate", "-s", "100", tr }) or !x.sizeIs(tr, 100)) return false;
        if (!x.sizeIs(try x.path("exp/tr"), 100)) return false;
        // In UTC, so the stamp is one instant wherever this runs.
        var env = try x.environ.clone(x.arena);
        try env.put("TZ", "UTC0");
        if (!(try x.run(&.{ "touch", "-d", touch_stamp, tt }, .{ .environ = &env, .as = .server })).ok()) return false;
        return x.mtimeIs(tt, touch_seconds) and x.mtimeIs(try x.path("exp/tt"), touch_seconds);
    }

    /// ls reports errors on stderr and may still exit 0.
    fn kernelLsLAndDf(x: *Ctx) !bool {
        const a = try x.run(&.{ "ls", "-l", try x.fmt("{s}/cp", .{x.m}) }, .{ .split = true, .quiet = true });
        const b = try x.run(&.{ "ls", "-ld", try x.fmt("{s}/cp/big", .{x.m}) }, .{ .split = true, .quiet = true });
        x.note("{s}{s}", .{ a.stderr, b.stderr });
        if (!x.check(a.stderr.len == 0 and b.stderr.len == 0, "ls reported errors", .{})) return false;
        const df = try x.run(&.{ "df", x.m }, .{});
        return df.ok() and x.check(std.mem.indexOf(u8, df.output, try x.fmt("{s}:", .{x.srv})) != null, "df doesn't name {s}:", .{x.srv});
    }

    /// As root, a writer of this export: new files are the server's user's.
    fn kernelRename(x: *Ctx) !bool {
        const d1 = try x.fmt("{s}/d1", .{x.m});
        const d2 = try x.fmt("{s}/d2", .{x.m});
        try Io.Dir.cwd().createDir(x.io, d1, .default_dir);
        try x.writeFile(try x.fmt("{s}/f", .{d1}), "");
        if (!try x.ok(&.{ "mv", d1, d2 })) return false;
        if (!x.check(x.exists(try x.fmt("{s}/f", .{d2})), "no d2/f on the mount", .{}) or
            !x.check(x.exists(try x.path("exp/d2/f")), "no d2/f on the server", .{}) or
            !x.check(!x.exists(try x.path("exp/d1")), "d1 still on the server", .{})) return false;
        const r1 = try x.fmt("{s}/r1", .{x.m});
        try x.writeFile(r1, "r\n");
        if (!try x.ok(&.{ "mv", r1, try x.fmt("{s}/r2", .{d2}) })) return false;
        if (!x.holds(try x.path("exp/d2/r2"), "r\n")) return false;
        const owner = try x.run(&.{ "stat", "-c", "%u", try x.path("exp/d2/r2") }, .{ .timeout = 30 });
        const want = std.fmt.comptimePrint("{d}", .{server_uid});
        return owner.ok() and x.check(std.mem.eql(u8, std.mem.trim(u8, owner.output, " \n"), want), "root's new file isn't the server's user's", .{});
    }

    fn kernelRmRf(x: *Ctx) !bool {
        for (1..5) |n| {
            const g = try x.fmt("{s}/g{d}", .{ x.m, n });
            if (!try x.okAs(&.{ "git", "clone", "-q", try x.path("repo"), g })) return false;
            if (!try x.ok(&.{ "rm", "-rf", g })) return false;
        }
        if (!try x.ok(&.{ "rm", "-rf", try x.fmt("{s}/cp", .{x.m}), try x.fmt("{s}/rs", .{x.m}), try x.fmt("{s}/gitc", .{x.m}), try x.fmt("{s}/d2", .{x.m}) })) return false;
        for ([_][]const u8{ "exp/cp", "exp/g1", "exp/g4", "exp/gitc" }) |p| {
            if (!x.check(!x.exists(try x.path(p)), "{s} still on the server", .{p})) return false;
        }
        return true;
    }

    /// A UID in no `writers` reads but can't write: the kernel client
    /// asks ACCESS, or the call answers ACCES.
    fn kernelUidLists(x: *Ctx) !bool {
        const f = try x.fmt("{s}/listed", .{x.m});
        try x.writeFile(f, "listed\n");
        try chmod(x.arena, f, 0o666);
        const read = try x.run(&.{ "dd", try x.fmt("if={s}", .{f}), "of=/dev/null" }, .{ .as = .other });
        const write = try x.run(&.{ "dd", "if=/dev/zero", try x.fmt("of={s}", .{f}), "bs=1", "count=1", "conv=notrunc" }, .{ .as = .other });
        const made = try x.run(&.{ "touch", try x.fmt("{s}/by-other", .{x.m}) }, .{ .as = .other });
        return x.check(read.ok(), "a reader couldn't read", .{}) and
            x.check(!write.ok(), "a UID not in writers wrote a 0666 file", .{}) and
            x.check(!made.ok(), "a UID not in writers created a file", .{}) and
            x.check(!x.exists(try x.path("exp/by-other")), "the file a non-writer made is on the server", .{}) and
            x.holds(try x.path("exp/listed"), "listed\n");
    }

    /// Locks stay on the client (`local_lock=all`): flock and fcntl
    /// work, and a second owner is refused, with no NLM.
    fn kernelLocalLocks(x: *Ctx) !bool {
        {
            const f = try x.create(try x.fmt("{s}/lock", .{x.m}));
            defer f.close(x.io);
            if (!x.check(flock(f, c.LOCK.EX | c.LOCK.NB) == .SUCCESS, "no flock on lock", .{})) return false;
        }
        const p = try x.fmt("{s}/lock2", .{x.m});
        const a = try x.create(p);
        defer a.close(x.io);
        if (!x.check(flock(a, c.LOCK.EX | c.LOCK.NB) == .SUCCESS, "no flock on lock2", .{})) return false;
        const b = try x.create(p);
        defer b.close(x.io);
        if (!x.check(flock(b, c.LOCK.EX | c.LOCK.NB) != .SUCCESS, "a second open file got lock2's flock", .{})) return false;
        // fcntl: this process holds one, and another (this tool, as
        // `fcntl-probe`) is refused it.
        const pl = try x.fmt("{s}/plock", .{x.m});
        const f = try x.create(pl);
        defer f.close(x.io);
        var lock = wholeFileWriteLock();
        if (c.fcntl(f.handle, c.F.SETLK, &lock) != 0) {
            x.note("fcntl F_SETLK: {t}", .{c.errno(@as(c_int, -1))});
            return false;
        }
        const r = try x.run(&.{ x.self, fcntl_probe, pl }, .{ .timeout = 60 });
        return x.check(r.ok(), "another process wasn't refused the lock", .{});
    }

    fn kernelUnexportedRefused(x: *Ctx) !bool {
        return x.check(!(try x.nfsMount(try x.path("late"), x.m2, "local_lock=all")).ok(), "the unexported path mounted", .{});
    }

    /// The mount rides out a restart: a file read and one written by
    /// path once the server is back, as changing exports needs.
    fn kernelRestart(x: *Ctx) !bool {
        const before = try x.fmt("{s}/before", .{x.m});
        try x.writeFile(before, "before\n");
        if (x.sp) |p| x.stopProc(p);
        x.sp = null;
        try x.startServer();
        if (!x.holds(before, "before\n")) return false;
        const after = try x.fmt("{s}/after", .{x.m});
        try x.writeFile(after, "after\n");
        return x.holds(try x.path("exp/after"), "after\n");
    }

    fn create(x: *Ctx, p: []const u8) !Io.File {
        return Io.Dir.cwd().createFile(x.io, p, .{ .truncate = false });
    }

    /// A file of `mib` MiB of pseudo-random bytes.
    fn writeRandom(x: *Ctx, p: []const u8, mib: usize) !void {
        var seed: [8]u8 = undefined;
        x.io.random(&seed);
        var prng: std.Random.DefaultPrng = .init(std.mem.readInt(u64, &seed, .little));
        const f = try Io.Dir.cwd().createFile(x.io, p, .{});
        defer f.close(x.io);
        const chunk = try x.gpa.alloc(u8, 1 << 20);
        defer x.gpa.free(chunk);
        for (0..mib) |i| {
            prng.random().bytes(chunk);
            try f.writePositionalAll(x.io, chunk, i << 20);
        }
    }

    /// Whether files `a` and `b` hold the same bytes, as `cmp`.
    fn filesEqual(x: *Ctx, a: []const u8, b: []const u8) !bool {
        const same = try sameContents(x.io, x.gpa, Io.Dir.cwd(), a, b);
        return x.check(same, "{s} and {s} differ", .{ a, b });
    }

    /// Whether trees `a` and `b` hold the same names, kinds, file
    /// contents, and link targets, as `diff -r`; differences noted.
    fn treesEqual(x: *Ctx, a: []const u8, b: []const u8) !bool {
        var diffs: std.ArrayList(u8) = .empty;
        defer diffs.deinit(x.gpa);
        const same = try compareTrees(x.io, x.gpa, a, b, &diffs);
        try x.log.appendSlice(x.gpa, diffs.items);
        return same;
    }

    // ------------------------------------------------------------ run

    fn runAll(x: *Ctx) !bool {
        const cwd = Io.Dir.cwd();
        for ([_][]const u8{ "mnt", "mnt2", "exp", "late", "home", "src", "repo", "t/rw/outer/nested", "t/ro", "t/lists", "t/v4only", "t/hidden" }) |d|
            try cwd.createDirPath(x.io, try x.path(d));
        try x.writeFile(try x.path("late/f"), "late\n");
        try x.writeFile(try x.path("t/ro/file"), "read-only\n");
        // The server's user owns what it serves, and its home, where
        // znfst --server keeps its run directory.
        for ([_][]const u8{ "exp", "home", "src", "repo", "t" }) |d| try x.giveTree(try x.path(d));

        x.say("== znfst against a znfsd of its own", .{});
        try x.t("znfst-own-server", znfstOwnServer);
        x.sayLastLine();

        try x.startNamespace();
        try x.startServer();

        x.say("== exports on the command line", .{});
        try x.t("registers-nfs-and-mount-only", registersNfsAndMountOnly);

        x.say("== znfst against the running server", .{});
        try x.t("znfst-target", znfstTarget);
        x.sayLastLine();

        x.say("== kernel NFS client, local_lock=all", .{});
        _ = try x.run(&.{ "modprobe", "nfs" }, .{ .quiet = true });
        if (!x.haveNfsClient()) {
            x.skipKernel("no NFS client here (need root, the host's nfs module, a privileged container, and nfs-utils)");
        } else {
            const r = try x.nfsMount(try x.path("exp"), x.m, "local_lock=all");
            if (!r.ok()) {
                x.skipKernel(try x.fmt("mount failed: {s}", .{std.mem.trimEnd(u8, r.output, "\n")}));
            } else {
                x.kernel = true;
                try x.t("kernel-cp-a", kernelCpA);
                try x.t("kernel-rsync", kernelRsync);
                try x.t("kernel-git-clone", kernelGitClone);
                try x.t("kernel-dd", kernelDd);
                try x.t("kernel-truncate-touch", kernelTruncateTouch);
                try x.t("kernel-ls-l-and-df", kernelLsLAndDf);
                try x.t("kernel-rename", kernelRename);
                try x.t("kernel-rm-rf", kernelRmRf);
                try x.t("kernel-uid-lists", kernelUidLists);
                try x.t("kernel-local-locks", kernelLocalLocks);
                try x.t("kernel-unexported-refused", kernelUnexportedRefused);
                try x.t("kernel-restart", kernelRestart);
                _ = try x.run(&.{ "umount", x.m }, .{ .quiet = true, .timeout = 60 });
            }
        }

        x.say("", .{});
        x.say("{d} passed, {d} failed, {d} skipped ({d} of znfst's cases expected failures)", .{ x.npass, x.nfail, x.nskip, x.nxfail });
        if (x.nfail > 0) {
            x.say("--- server log", .{});
            const log = x.readFile(try x.path("server.log")) catch "";
            var lines = tailLines(log, log_tail);
            while (lines.next()) |line| x.say("{s}", .{line});
            return true;
        }
        return false;
    }

    /// A portmapper at 127.0.0.1:111 for a server on loopback: the one
    /// running, else the host's rpcbind, else `znfsd portmap`.
    fn startLoopbackPortmapper(x: *Ctx) !bool {
        if (try x.portmapperAnswers()) {
            x.say("portmapper: the one running", .{});
            return true;
        }
        if (x.which("rpcbind")) {
            x.cpm = try x.background(&.{ "rpcbind", "-f" }, try x.path("rpcbind.log"), false, .root);
            x.say("portmapper: rpcbind", .{});
        } else {
            x.cpm = try x.background(&.{ x.bin, "portmap", "--run-as", "nobody" }, try x.path("portmap.log"), false, .root);
            x.say("portmapper: znfsd portmap", .{});
        }
        for (0..100) |_| {
            if (try x.portmapperAnswers()) return true;
            try x.sleep(100);
        }
        return false;
    }

    fn portmapperAnswers(x: *Ctx) !bool {
        if (!x.which("rpcinfo")) return false;
        return (try x.run(&.{ "rpcinfo", "-p", "127.0.0.1" }, .{ .quiet = true, .timeout = 10 })).ok();
    }

    /// The server gets a network namespace of its own, so its portmapper
    /// and ports are its own, and `znfsd portmap` serves it there.
    fn startNamespace(x: *Ctx) !void {
        // A run that was killed may have left them behind.
        try x.removeNamespace();
        const steps = [_][]const []const u8{
            &.{ "ip", "netns", "add", netns_name },
            &.{ "ip", "link", "add", veth_ours, "type", "veth", "peer", "name", veth_theirs },
            &.{ "ip", "link", "set", veth_theirs, "netns", netns_name },
            &.{ "ip", "addr", "add", ns_client ++ "/24", "dev", veth_ours },
            &.{ "ip", "link", "set", veth_ours, "up" },
            &.{ "ip", "netns", "exec", netns_name, "ip", "addr", "add", ns_server ++ "/24", "dev", veth_theirs },
            &.{ "ip", "netns", "exec", netns_name, "ip", "link", "set", veth_theirs, "up" },
            &.{ "ip", "netns", "exec", netns_name, "ip", "link", "set", "lo", "up" },
        };
        var why: ?[]const u8 = null;
        for (steps, 0..) |argv, i| {
            const r = try x.run(argv, .{ .quiet = true, .timeout = 30 });
            if (!r.ok()) {
                var last = tailLines(r.output, 1);
                why = last.next() orelse switch (r.outcome) {
                    .not_found => "no ip command",
                    else => "ip failed",
                };
                break;
            }
            if (i == 0) x.ns = netns_name;
        }
        if (why == null) {
            const log = try x.path("portmap.log");
            x.pmp = try x.background(&.{ x.bin, "--bind", "0.0.0.0", "portmap", "--run-as", "nobody" }, log, true, .root);
            try x.sleep(1000);
            if (x.pmp == null or !alive(x.pmp.?)) {
                x.pmp = null;
                x.say("znfsd portmap did not start:", .{});
                x.say("{s}", .{std.mem.trimEnd(u8, x.readFile(log) catch "", "\n")});
                return error.Setup;
            }
            x.say("server: in network namespace {s} at {s}, with znfsd portmap", .{ netns_name, x.srv });
            return;
        }
        x.say("server: on loopback (no network namespace: {s})", .{why.?});
        if (x.ns != null) try x.removeNamespace();
        x.ns = null;
        x.srv = "127.0.0.1";
        x.cli = "127.0.0.1";
        if (!try x.startLoopbackPortmapper()) {
            x.say("no portmapper for the server", .{});
            return error.Setup;
        }
    }

    /// Removes the namespace and its veth pair, quietly, there or not.
    fn removeNamespace(x: *Ctx) !void {
        _ = try x.run(&.{ "ip", "link", "del", veth_ours }, .{ .quiet = true, .timeout = 30 });
        _ = try x.run(&.{ "ip", "netns", "del", netns_name }, .{ .quiet = true, .timeout = 30 });
    }

    /// `serve`'s arguments: its exports, as the server's user.
    fn serveArgv(x: *Ctx) ![]const []const u8 {
        // The kernel client's export takes reserved ports alone, as its
        // root calls from them; znfst's, as it doesn't, any (`insecure`).
        const shares = [_][]const u8{
            try x.fmt("{s}:{s}:{s}", .{ try x.path("exp"), exp_options, x.cli }),
            try x.fmt("{s}:insecure,writers=*:{s}", .{ try x.path("t/rw"), x.cli }),
            try x.fmt("{s}:insecure,writers=*:{s}", .{ try x.path("t/rw/outer/nested"), x.cli }),
            try x.fmt("{s}:insecure,writers=,readers=*:{s}", .{ try x.path("t/ro"), x.cli }),
            try x.fmt("{s}:insecure,writers=4242,readers=4243:{s}", .{ try x.path("t/lists"), x.cli }),
            try x.fmt("{s}:insecure,writers=*:{s}", .{ try x.path("t/v4only"), x.cli }),
            try x.fmt("{s}:insecure,writers=*:192.0.2.1", .{try x.path("t/hidden")}),
        };
        return std.mem.concat(x.arena, []const u8, &.{ &.{ x.bin, "--bind", "0.0.0.0", "serve" }, &shares });
    }

    /// Starts `serve` as the server's user, ready once the portmapper
    /// holds its MOUNT, as clients find it there.
    fn startServer(x: *Ctx) !void {
        const log = try x.path("server.log");
        x.sp = try x.background(try x.serveArgv(), log, true, .server);
        for (0..100) |_| {
            if (x.sp == null or !alive(x.sp.?)) break;
            const r = try x.run(&.{ "rpcinfo", "-p", x.srv }, .{ .quiet = true, .timeout = 10 });
            if (r.outcome == .not_found) {
                // No rpcinfo: give it a moment.
                try x.sleep(1000);
                return;
            }
            if (r.ok() and registered(r.output, 100005)) return;
            try x.sleep(100);
        }
        x.say("znfsd did not start:", .{});
        x.say("{s}", .{std.mem.trimEnd(u8, x.readFile(log) catch "", "\n")});
        return error.Setup;
    }

    fn haveNfsClient(x: *Ctx) bool {
        const fs = x.readFile("/proc/filesystems") catch return false;
        return hasWord(fs, "nfs") and x.which("mount.nfs");
    }

    /// Whether `name` is an executable in PATH, as `command -v`.
    fn which(x: *Ctx, name: []const u8) bool {
        const p = x.environ.get("PATH") orelse "/usr/sbin:/usr/bin:/sbin:/bin";
        var it = std.mem.tokenizeScalar(u8, p, ':');
        while (it.next()) |dir| {
            const full = std.fmt.allocPrint(x.arena, "{s}/{s}", .{ dir, name }) catch return false;
            Io.Dir.cwd().access(x.io, full, .{ .execute = true }) catch continue;
            return true;
        }
        return false;
    }

    /// Undoes everything this run started, whatever happened.
    fn cleanup(x: *Ctx) void {
        // An interrupted run cleans up too; a further signal cuts short
        // only the command it arrives during.
        interrupted.store(false, .monotonic);
        for ([_][]const u8{ x.m, x.m2 }) |m| {
            if (m.len > 0) _ = x.run(&.{ "umount", "-f", "-l", m }, .{ .quiet = true, .timeout = 30 }) catch {};
        }
        if (x.sp) |p| x.stopProc(p);
        if (x.pmp) |p| x.stopProc(p);
        if (x.cpm) |p| x.stopProc(p);
        if (x.ns != null) x.removeNamespace() catch {};
        Io.Dir.cwd().deleteTree(x.io, x.w) catch {};
        x.log.deinit(x.gpa);
    }
};

/// Whether `rpcinfo -p` output lists program `prog`: a line whose first
/// word is its number.
fn registered(text: []const u8, prog: u32) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const first = words.next() orelse continue;
        if ((std.fmt.parseUnsigned(u32, first, 10) catch continue) == prog) return true;
    }
    return false;
}

/// Whether `rpcinfo -p` output lists program `prog` over UDP: a line
/// whose first word is its number and third `udp`.
fn registeredOverUdp(text: []const u8, prog: u32) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const first = words.next() orelse continue;
        if ((std.fmt.parseUnsigned(u32, first, 10) catch continue) != prog) continue;
        _ = words.next();
        if (std.mem.eql(u8, words.next() orelse continue, "udp")) return true;
    }
    return false;
}

// ---------------------------------------------------------------- users

/// The hidden subcommand by which this tool runs a command as another
/// user: `interop as-user UID GID HOME ARGV...` drops root (groups, GID,
/// then UID) and execs ARGV with HOME set, after `ip netns exec`, which
/// needs root, has entered the namespace.
const as_user = "as-user";

fn asUser(io: Io, environ: *std.process.Environ.Map, args: []const [:0]const u8) u8 {
    if (args.len < 4) return 2;
    const uid = std.fmt.parseUnsigned(c.uid_t, args[0], 10) catch return 2;
    const gid = std.fmt.parseUnsigned(c.gid_t, args[1], 10) catch return 2;
    if (builtin.os.tag != .linux) return 2;
    // Per thread, as raw system calls are; exec keeps this thread's.
    const linux = std.os.linux;
    const groups = [_]linux.gid_t{gid};
    if (linux.errno(linux.setgroups(1, &groups)) != .SUCCESS or
        linux.errno(linux.setgid(gid)) != .SUCCESS or
        linux.errno(linux.setuid(uid)) != .SUCCESS) return 126;
    environ.put("HOME", args[2]) catch return 126;
    const argv = std.heap.page_allocator.alloc([]const u8, args.len - 3) catch return 126;
    for (args[3..], argv) |a, *b| b.* = a;
    const err = std.process.replace(io, .{ .argv = argv, .environ_map = environ });
    std.debug.print("interop as-user: {s}: {t}\n", .{ argv[0], err });
    return 127;
}

test "registered finds a program by its number" {
    const text =
        \\   program vers proto   port  service
        \\    100000    2   tcp    111  portmapper
        \\    100003    3   tcp   2049  nfs
        \\    100005    3   udp  20048  mountd
        \\
    ;
    try std.testing.expect(registered(text, 100003));
    try std.testing.expect(registered(text, 100005));
    try std.testing.expect(!registered(text, 100021));
    try std.testing.expect(!registered(text, 2049));
    try std.testing.expect(registeredOverUdp(text, 100005));
    try std.testing.expect(!registeredOverUdp(text, 100003));
}

// ---------------------------------------------------------------- processes

/// Reaps `pid` if it has ended (or, when `block`, once it does).
fn reap(pid: c.pid_t, block: bool) ?Outcome {
    while (true) {
        var status: c_int = 0;
        const r = c.waitpid(pid, &status, if (block) 0 else c.W.NOHANG);
        if (r == 0) return null;
        if (r < 0) {
            if (c.errno(r) == .INTR) continue;
            // Already reaped, or not ours: gone either way.
            return .{ .signaled = 0 };
        }
        const s: u32 = @bitCast(status);
        if (c.W.IFEXITED(s)) return .{ .exited = c.W.EXITSTATUS(s) };
        return .{ .signaled = @backingInt(c.W.TERMSIG(s)) };
    }
}

// ---------------------------------------------------------------- locks

/// The hidden subcommand by which this tool, as a second process, asks
/// for an fcntl lock another holds.
const fcntl_probe = "fcntl-probe";

/// `interop fcntl-probe PATH`: exit 0 if PATH's whole-file write lock is
/// refused (another process holds it), 1 if granted, 2 on an error.
fn fcntlProbe(io: Io, args: []const [:0]const u8) u8 {
    if (args.len != 1) return 2;
    const f = Io.Dir.cwd().openFile(io, args[0], .{ .mode = .read_write }) catch return 2;
    defer f.close(io);
    var lock = wholeFileWriteLock();
    if (c.fcntl(f.handle, c.F.SETLK, &lock) == 0) return 1;
    return switch (c.errno(@as(c_int, -1))) {
        .AGAIN, .ACCES => 0,
        else => 2,
    };
}

/// An fcntl write lock of the whole file: from SEEK_SET's start 0, for
/// length 0, the rest of it.
fn wholeFileWriteLock() c.Flock {
    var lock = std.mem.zeroes(c.Flock);
    lock.type = c.F.WRLCK;
    lock.whence = 0;
    return lock;
}

fn flock(f: Io.File, op: c_int) c.E {
    while (true) {
        const r = c.flock(f.handle, op);
        if (r == 0) return .SUCCESS;
        const e = c.errno(r);
        if (e != .INTR) return e;
    }
}

// ---------------------------------------------------------------- pure helpers

/// The last `n` lines of `text` (a final newline ending, not starting, one).
fn tailLines(text: []const u8, n: usize) std.mem.SplitIterator(u8, .scalar) {
    const body = std.mem.trimEnd(u8, text, "\n");
    var start = body.len;
    var count: usize = 0;
    while (start > 0 and count < n) {
        const nl = std.mem.lastIndexOfScalar(u8, body[0..start], '\n');
        count += 1;
        if (nl) |i| {
            if (count == n) {
                start = i + 1;
                break;
            }
            start = i;
        } else start = 0;
    }
    if (body.len == 0) {
        var none = std.mem.splitScalar(u8, "", '\n');
        none.index = null;
        return none;
    }
    return std.mem.splitScalar(u8, body[start..], '\n');
}

/// znfst's count of expected failures, from its summary line
/// ("... N expected failures"); 0 without one.
fn expectedFailures(output: []const u8) usize {
    var it = std.mem.splitScalar(u8, output, '\n');
    var n: usize = 0;
    while (it.next()) |line| {
        const suffix = " expected failures";
        if (!std.mem.endsWith(u8, line, suffix)) continue;
        const head = line[0 .. line.len - suffix.len];
        const sp = std.mem.lastIndexOfScalar(u8, head, ' ') orelse continue;
        n = std.fmt.parseUnsigned(usize, head[sp + 1 ..], 10) catch continue;
    }
    return n;
}

/// Whether `word` is one of `text`'s whitespace-separated words.
fn hasWord(text: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text, " \t\n");
    while (it.next()) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

/// The last 1 MiB of a command's output file.
fn readTail(io: Io, arena: Allocator, p: []const u8) ![]const u8 {
    const f = try Io.Dir.cwd().openFile(io, p, .{});
    defer f.close(io);
    const size = (try f.stat(io)).size;
    const keep: u64 = @min(size, 1 << 20);
    const buf = try arena.alloc(u8, @intCast(keep));
    const n = try f.readPositionalAll(io, buf, size - keep);
    return buf[0..n];
}

fn sameContents(io: Io, gpa: Allocator, dir: Io.Dir, a: []const u8, b: []const u8) !bool {
    const fa = try dir.openFile(io, a, .{});
    defer fa.close(io);
    const fb = try dir.openFile(io, b, .{});
    defer fb.close(io);
    const bufs = try gpa.alloc(u8, 2 << 20);
    defer gpa.free(bufs);
    const ba = bufs[0 .. 1 << 20];
    const bb = bufs[1 << 20 ..];
    var offset: u64 = 0;
    while (true) {
        const na = try fa.readPositionalAll(io, ba, offset);
        const nb = try fb.readPositionalAll(io, bb, offset);
        if (na != nb or !std.mem.eql(u8, ba[0..na], bb[0..nb])) return false;
        if (na < ba.len) return true;
        offset += na;
    }
}

fn sortedNames(io: Io, gpa: Allocator, d: Io.Dir) !std.ArrayList([]u8) {
    var names: std.ArrayList([]u8) = .empty;
    errdefer freeNames(gpa, &names);
    var it = d.iterate();
    while (try it.next(io)) |e| try names.append(gpa, try gpa.dupe(u8, e.name));
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, l: []u8, r: []u8) bool {
            return std.mem.order(u8, l, r) == .lt;
        }
    }.lt);
    return names;
}

fn freeNames(gpa: Allocator, names: *std.ArrayList([]u8)) void {
    for (names.items) |n| gpa.free(n);
    names.deinit(gpa);
}

/// Whether trees `a` and `b` match, as `diff -r` (names, kinds, file
/// contents, link targets; not modes or times), each difference a line
/// of `diffs`.
fn compareTrees(io: Io, gpa: Allocator, a: []const u8, b: []const u8, diffs: *std.ArrayList(u8)) !bool {
    var da = try Io.Dir.cwd().openDir(io, a, .{ .iterate = true });
    defer da.close(io);
    var db = try Io.Dir.cwd().openDir(io, b, .{ .iterate = true });
    defer db.close(io);
    var na = try sortedNames(io, gpa, da);
    defer freeNames(gpa, &na);
    var nb = try sortedNames(io, gpa, db);
    defer freeNames(gpa, &nb);
    var same = true;
    var i: usize = 0;
    var j: usize = 0;
    while (i < na.items.len or j < nb.items.len) {
        const order: std.math.Order = if (i == na.items.len) .gt else if (j == nb.items.len) .lt else std.mem.order(u8, na.items[i], nb.items[j]);
        switch (order) {
            .lt => {
                try diffs.print(gpa, "Only in {s}: {s}\n", .{ a, na.items[i] });
                same = false;
                i += 1;
            },
            .gt => {
                try diffs.print(gpa, "Only in {s}: {s}\n", .{ b, nb.items[j] });
                same = false;
                j += 1;
            },
            .eq => {
                const name = na.items[i];
                i += 1;
                j += 1;
                const pa = try std.fs.path.join(gpa, &.{ a, name });
                defer gpa.free(pa);
                const pb = try std.fs.path.join(gpa, &.{ b, name });
                defer gpa.free(pb);
                const sa = try da.statFile(io, name, .{ .follow_symlinks = false });
                const sb = try db.statFile(io, name, .{ .follow_symlinks = false });
                if (sa.kind != sb.kind) {
                    try diffs.print(gpa, "{s} is a {t} while {s} is a {t}\n", .{ pa, sa.kind, pb, sb.kind });
                    same = false;
                    continue;
                }
                switch (sa.kind) {
                    .directory => if (!try compareTrees(io, gpa, pa, pb, diffs)) {
                        same = false;
                    },
                    .sym_link => {
                        var la: [std.fs.max_path_bytes]u8 = undefined;
                        var lb: [std.fs.max_path_bytes]u8 = undefined;
                        const ta = la[0..try da.readLink(io, name, &la)];
                        const tb = lb[0..try db.readLink(io, name, &lb)];
                        if (!std.mem.eql(u8, ta, tb)) {
                            try diffs.print(gpa, "Symbolic links {s} and {s} differ\n", .{ pa, pb });
                            same = false;
                        }
                    },
                    .file => if (!try sameContents(io, gpa, Io.Dir.cwd(), pa, pb)) {
                        try diffs.print(gpa, "Files {s} and {s} differ\n", .{ pa, pb });
                        same = false;
                    },
                    else => {},
                }
            },
        }
    }
    return same;
}

/// An argv shown as one line.
fn fmtArgv(argv: []const []const u8) std.fmt.Alt([]const []const u8, formatArgv) {
    return .{ .data = argv };
}

fn formatArgv(argv: []const []const u8, w: *Io.Writer) Io.Writer.Error!void {
    for (argv, 0..) |a, i| {
        if (i > 0) try w.writeByte(' ');
        try w.writeAll(a);
    }
}

/// Text quoted, at most 64 bytes of it, control characters escaped.
fn fmtText(s: []const u8) std.fmt.Alt([]const u8, formatText) {
    return .{ .data = s };
}

fn formatText(s: []const u8, w: *Io.Writer) Io.Writer.Error!void {
    try w.writeByte('"');
    for (s[0..@min(s.len, 64)]) |b| {
        if (b == '\n') try w.writeAll("\\n") else if (b < 0x20 or b >= 0x7f or b == '"' or b == '\\') try w.print("\\x{x:0>2}", .{b}) else try w.writeByte(b);
    }
    if (s.len > 64) try w.writeAll("...");
    try w.writeByte('"');
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "tailLines keeps the last lines" {
    var it = tailLines("a\nb\nc\n", 2);
    try testing.expectEqualStrings("b", it.next().?);
    try testing.expectEqualStrings("c", it.next().?);
    try testing.expectEqual(null, it.next());
    var all = tailLines("a\nb", 8);
    try testing.expectEqualStrings("a", all.next().?);
    try testing.expectEqualStrings("b", all.next().?);
    try testing.expectEqual(null, all.next());
    var one = tailLines("only", 1);
    try testing.expectEqualStrings("only", one.next().?);
    var none = tailLines("", 3);
    try testing.expectEqual(null, none.next());
}

test "expectedFailures reads znfst's summary" {
    try testing.expectEqual(3, expectedFailures("PASS x\n\n10 passed, 0 failed, 2 skipped, 3 expected failures\n"));
    try testing.expectEqual(0, expectedFailures("10 passed, 0 failed\n"));
    try testing.expectEqual(0, expectedFailures(""));
}

test "hasWord" {
    try testing.expect(hasWord("nodev\tnfs\nnodev\tnfs4\n", "nfs"));
    try testing.expect(!hasWord("nodev\tnfs4\n", "nfs"));
}

test "the touch stamp is 2020-01-02 03:04:05 UTC" {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(touch_seconds) };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    try testing.expectEqual(2020, day.year);
    try testing.expectEqual(.jan, md.month);
    try testing.expectEqual(2, md.day_index + 1);
    try testing.expectEqual(3, ds.getHoursIntoDay());
    try testing.expectEqual(4, ds.getMinutesIntoHour());
    try testing.expectEqual(5, ds.getSecondsIntoMinute());
}

test "compareTrees finds what diff -r would" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a/d", "b/d" }) |d| try tmp.dir.createDirPath(io, d);
    for ([_][]const u8{ "a/f", "b/f", "a/d/g", "b/d/g" }) |f| try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "same\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const a = try std.fs.path.join(testing.allocator, &.{ root, "a" });
    defer testing.allocator.free(a);
    const b = try std.fs.path.join(testing.allocator, &.{ root, "b" });
    defer testing.allocator.free(b);
    var diffs: std.ArrayList(u8) = .empty;
    defer diffs.deinit(testing.allocator);
    try testing.expect(try compareTrees(io, testing.allocator, a, b, &diffs));
    try tmp.dir.writeFile(io, .{ .sub_path = "b/d/g", .data = "other\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/extra", .data = "" });
    try testing.expect(!try compareTrees(io, testing.allocator, a, b, &diffs));
    try testing.expect(std.mem.indexOf(u8, diffs.items, "Only in") != null);
    try testing.expect(std.mem.indexOf(u8, diffs.items, "differ") != null);
}
