//! interop: the interoperability tests. A real znfsd, in a network
//! namespace of its own with `znfsd portmap`, driven by Linux's own NFS
//! client, the CLI through the control socket, and znfst. Run as root on
//! Linux (Fedora or Alpine, in a privileged container or a VM); see
//! README.md in this directory.
//!
//! Usage: interop [PATH/TO/znfsd [PATH/TO/znfst]]
//!
//! The workloads (`mount`, `cp`, `rsync`, `git`, `dd`, `ip`, ...) run as
//! commands, each with a timeout; the checks of what they did, waiting,
//! locking, and reporting are this tool's own. The kernel client's groups
//! skip when this host can't mount NFS; INTEROP_REQUIRE_KERNEL=1 makes
//! that a failure instead.

const std = @import("std");
const guest = @import("guest");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = std.c;

const usage =
    \\usage: interop [PATH/TO/znfsd [PATH/TO/znfst]]
    \\
    \\Interoperability tests, as root on Linux: Linux's NFS client, the CLI,
    \\and znfst against a running znfsd. Defaults: ./zig-out/bin/znfsd, and
    \\znfst beside it. INTEROP_REQUIRE_KERNEL=1 fails, rather than skips,
    \\the kernel client's groups where it can't run; 0 or unset skips them;
    \\other values are refused.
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
/// named, and mode 0755, as callers other than root (znfst's 4242) must
/// reach the exports in it.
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

const RunOptions = struct {
    timeout: u32 = default_timeout,
    /// In the server's network namespace, if there is one.
    server_side: bool = false,
    cwd: ?[]const u8 = null,
    environ: ?*const std.process.Environ.Map = null,
    /// stderr kept apart in `Ran.stderr`.
    split: bool = false,
    /// Left out of the test's log (setup and cleanup).
    quiet: bool = false,
    /// Logged as a command only, its output left out (`activity`'s JSON).
    log_output: bool = true,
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
    /// The work directory: config, state, socket, exports, logs.
    w: []const u8,
    m: []const u8 = "",
    m2: []const u8 = "",
    require_kernel: bool,

    srv: []const u8 = ns_server,
    cli: []const u8 = ns_client,
    /// Set once the namespace is up.
    ns: ?[]const u8 = null,
    /// This side's portmapper, if we started it.
    cpm: ?Proc = null,
    cpm_up: bool = false,
    /// The server side's `znfsd portmap`.
    pmp: ?Proc = null,
    /// znfsd serve.
    sp: ?Proc = null,
    /// Whether we started rpc.statd.
    statd: bool = false,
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

    /// Runs `argv` to its end or its timeout, its output in a file of the
    /// work directory (not a pipe, which a daemonizing child would hold
    /// open), and logs both unless quiet.
    fn run(x: *Ctx, argv_in: []const []const u8, o: RunOptions) !Ran {
        const argv = if (o.server_side and x.ns != null)
            try std.mem.concat(x.arena, []const u8, &.{ &.{ "ip", "netns", "exec", x.ns.? }, argv_in })
        else
            argv_in;
        if (!o.quiet) x.note("$ {f}", .{fmtArgv(argv)});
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
        if (!o.quiet and o.log_output) {
            try x.log.appendSlice(x.gpa, output);
            if (output.len > 0 and output[output.len - 1] != '\n') try x.log.append(x.gpa, '\n');
            try x.log.appendSlice(x.gpa, stderr);
            if (stderr.len > 0 and stderr[stderr.len - 1] != '\n') try x.log.append(x.gpa, '\n');
        }
        if (!o.quiet) {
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
    fn background(x: *Ctx, argv_in: []const []const u8, log: []const u8, server_side: bool) !?Proc {
        // ip netns exec execs the command, so the pid is the command's.
        const argv = if (server_side and x.ns != null)
            try std.mem.concat(x.arena, []const u8, &.{ &.{ "ip", "netns", "exec", x.ns.? }, argv_in })
        else
            argv_in;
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

    /// `znfsd --config W/znfsd.conf --state W/state ARGS...`.
    fn z(x: *Ctx, args: []const []const u8) !Ran {
        return x.zWith(args, .{ .timeout = 30 });
    }

    fn zWith(x: *Ctx, args: []const []const u8, o: RunOptions) !Ran {
        const head: []const []const u8 = &.{ x.bin, "--config", try x.path("znfsd.conf"), "--state", try x.path("state") };
        return x.run(try std.mem.concat(x.arena, []const u8, &.{ head, args }), o);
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

    /// Appends `data` to the file at `p`, as `>>`.
    fn appendFile(x: *Ctx, p: []const u8, data: []const u8) !void {
        const f = try Io.Dir.cwd().openFile(x.io, p, .{ .mode = .write_only });
        defer f.close(x.io);
        try f.writePositionalAll(x.io, data, (try f.stat(x.io)).size);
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
    fn znfstRun(x: *Ctx, args: []const []const u8) !bool {
        const r = try x.run(try std.mem.concat(x.arena, []const u8, &.{ &.{x.znfst}, args }), .{ .cwd = x.w, .timeout = znfst_timeout, .quiet = true });
        x.note("$ {f}", .{fmtArgv(args)});
        var it = std.mem.splitScalar(u8, r.output, '\n');
        while (it.next()) |line| {
            if (std.mem.startsWith(u8, line, "FAIL ") or std.mem.startsWith(u8, line, "XPASS ") or
                std.mem.startsWith(u8, line, "XFAIL ")) x.note("{s}", .{line});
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

    fn znfstOwnServer(x: *Ctx) !bool {
        if (x.cpm_up) return x.znfstRun(&.{ "--server", x.bin, "--locking" });
        return x.znfstRun(&.{ "--server", x.bin });
    }

    fn znfstTarget(x: *Ctx) !bool {
        const nobody = if (c.getpwnam("nobody")) |pw| pw.uid else 65534;
        return x.znfstRun(&.{
            "--target",   x.srv,                       "--profile",    "znfsd",
            "--nfs-port", "2049",                      "--mount-port", "20048",
            "--nlm-port", "32803",                     "--nsm-port",   "32765",
            "--rw",       try x.path("t/rw"),          "--nested",     try x.path("t/rw/outer/nested"),
            "--ro",       try x.path("t/ro"),          "--all",        try x.path("t/all"),
            "--v4only",   try x.path("t/v4only"),      "--hidden",     try x.path("t/hidden"),
            "--uid",      "4242",                      "--gid",        "4242",
            "--nobody",   try x.fmt("{d}", .{nobody}),
        });
    }

    fn kernelCpA(x: *Ctx) !bool {
        const src = try x.path("src/a");
        try Io.Dir.cwd().createDirPath(x.io, try x.path("src/a/b"));
        for (1..51) |i| try x.writeFile(try x.fmt("{s}/b/f{d}", .{ src, i }), try x.fmt("{d}\n", .{i}));
        const big = try x.arena.alloc(u8, 5_000_000);
        x.io.random(big);
        try x.writeFile(try x.fmt("{s}/big", .{src}), big);
        const dst = try x.fmt("{s}/cp", .{x.m});
        if (!try x.ok(&.{ "cp", "-a", src, dst })) return false;
        return x.treesEqual(src, dst);
    }

    fn kernelRsync(x: *Ctx) !bool {
        const dst = try x.fmt("{s}/rs", .{x.m});
        if (!try x.ok(&.{ "rsync", "-a", try x.path("src/a/"), try x.fmt("{s}/", .{dst}) })) return false;
        return x.treesEqual(try x.path("src/a"), dst);
    }

    fn kernelGitClone(x: *Ctx) !bool {
        const r = try x.path("repo");
        const clone = try x.fmt("{s}/gitc", .{x.m});
        if (!try x.ok(&.{ "git", "init", "-q", r })) return false;
        try x.writeFile(try x.fmt("{s}/f", .{r}), "x\n");
        if (!try x.ok(&.{ "git", "-C", r, "add", "f" })) return false;
        if (!try x.ok(&.{ "git", "-C", r, "-c", "user.name=a", "-c", "user.email=a@b", "commit", "-qm", "x" })) return false;
        if (!try x.ok(&.{ "git", "clone", "-q", r, clone })) return false;
        const status = try x.run(&.{ "git", "-C", clone, "status", "--porcelain" }, .{});
        if (!status.ok() or !x.check(status.output.len == 0, "the clone has changes", .{})) return false;
        return x.ok(&.{ "git", "-C", clone, "fsck" });
    }

    fn kernelDd(x: *Ctx) !bool {
        const local = try x.path("big");
        try x.writeRandom(local, 200);
        const big = try x.fmt("{s}/big", .{x.m});
        const small = try x.fmt("{s}/small", .{x.m});
        if (!try x.ok(&.{ "dd", try x.fmt("if={s}", .{local}), try x.fmt("of={s}", .{big}), "bs=1M", "conv=fsync" })) return false;
        if (!try x.ok(&.{ "dd", "if=/dev/urandom", try x.fmt("of={s}", .{small}), "bs=512", "count=4000" })) return false;
        if (!try x.filesEqual(local, big)) return false;
        if (!try x.filesEqual(big, try x.path("exp/big"))) return false;
        return x.ok(&.{ "dd", try x.fmt("if={s}", .{small}), "of=/dev/null", "bs=100" });
    }

    fn kernelTruncateTouch(x: *Ctx) !bool {
        const tr = try x.fmt("{s}/tr", .{x.m});
        const tt = try x.fmt("{s}/tt", .{x.m});
        if (!try x.ok(&.{ "truncate", "-s", "10M", tr }) or !x.sizeIs(tr, 10485760)) return false;
        if (!try x.ok(&.{ "truncate", "-s", "100", tr }) or !x.sizeIs(tr, 100)) return false;
        if (!x.sizeIs(try x.path("exp/tr"), 100)) return false;
        // In UTC, so the stamp is one instant wherever this runs.
        var env = try x.environ.clone(x.arena);
        try env.put("TZ", "UTC0");
        if (!(try x.run(&.{ "touch", "-d", touch_stamp, tt }, .{ .environ = &env })).ok()) return false;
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
        return x.holds(try x.path("exp/d2/r2"), "r\n");
    }

    fn kernelRmRf(x: *Ctx) !bool {
        for (1..5) |n| {
            const g = try x.fmt("{s}/g{d}", .{ x.m, n });
            if (!try x.ok(&.{ "git", "clone", "-q", try x.path("repo"), g })) return false;
            if (!try x.ok(&.{ "rm", "-rf", g })) return false;
        }
        if (!try x.ok(&.{ "rm", "-rf", try x.fmt("{s}/cp", .{x.m}), try x.fmt("{s}/rs", .{x.m}), try x.fmt("{s}/gitc", .{x.m}), try x.fmt("{s}/d2", .{x.m}) })) return false;
        for ([_][]const u8{ "exp/cp", "exp/g1", "exp/g4", "exp/gitc" }) |p| {
            if (!x.check(!x.exists(try x.path(p)), "{s} still on the server", .{p})) return false;
        }
        return true;
    }

    fn kernelUnexportedRefused(x: *Ctx) !bool {
        return x.check(!(try x.nfsMount(try x.path("late"), x.m2, "nolock")).ok(), "the unexported path mounted", .{});
    }

    /// The daemon's own: `export add` through its control socket, at once.
    fn exportAddThroughDaemon(x: *Ctx) !bool {
        const late = try x.path("late");
        if (!(try x.z(&.{ "export", "add", late, x.cli, "rw", "squash=none" })).ok()) return false;
        const conf = try x.readFile(try x.path("znfsd.conf"));
        if (!x.check(hasLineStarting(conf, try x.fmt("export {s} ", .{late})), "no export line in the config file", .{})) return false;
        return x.inForce(late);
    }

    /// Whether `activity` names `export_path` (quoted, as JSON).
    fn inForce(x: *Ctx, export_path: []const u8) !bool {
        const r = try x.zWith(&.{"activity"}, .{ .timeout = 30, .log_output = false });
        return x.check(std.mem.indexOf(u8, r.output, try x.fmt("\"{s}\"", .{export_path})) != null, "activity doesn't show {s}", .{export_path});
    }

    /// A hand edit applies without a restart: `activity` rereads a changed file.
    fn handEditApplies(x: *Ctx) !bool {
        const hand = try x.path("hand");
        try x.appendFile(try x.path("znfsd.conf"), try x.fmt("export {s} {s} rw squash=none # by hand\n", .{ hand, x.cli }));
        return x.inForce(hand);
    }

    /// A bad edit is reported with its line, by commands and in the
    /// daemon's log, and the rules in force stay.
    fn badEditKeepsRules(x: *Ctx) !bool {
        const conf = try x.path("znfsd.conf");
        try x.appendFile(conf, "skynet everything\n");
        const list = try x.z(&.{ "export", "list" });
        const kept = try x.inForce(try x.path("hand"));
        try x.writeFile(conf, try withoutLinesStarting(x.arena, try x.readFile(conf), "skynet"));
        const log = try x.readFile(try x.path("server.log"));
        return x.check(list.outcome == .exited and list.outcome.exited == 1, "export list didn't exit 1", .{}) and kept and
            x.check(namesBadLine(list.output), "export list doesn't name the line", .{}) and
            x.check(namesBadLine(log), "the server log doesn't name the line", .{}) and
            x.check(std.mem.indexOf(u8, log, "not put in force; the rules in force stay") != null, "the server log doesn't say the rules stay", .{});
    }

    fn kernelMountSeesAddedExport(x: *Ctx) !bool {
        if (!(try x.nfsMount(try x.path("late"), x.m2, "nolock")).ok()) return false;
        if (!x.holds(try x.fmt("{s}/f", .{x.m2}), "late\n")) return false;
        try x.writeFile(try x.fmt("{s}/w", .{x.m2}), "w\n");
        if (!x.holds(try x.path("late/w"), "w\n")) return false;
        return x.ok(&.{ "umount", x.m2 });
    }

    fn kernelMountSeesHandEdit(x: *Ctx) !bool {
        if (!(try x.nfsMount(try x.path("hand"), x.m2, "nolock")).ok()) return false;
        if (!x.holds(try x.fmt("{s}/f", .{x.m2}), "hand\n")) return false;
        return x.ok(&.{ "umount", x.m2 });
    }

    /// Requests reread a changed file too, once a second has passed since
    /// the last check: the mount's own calls put this export in force.
    fn kernelMountRereadsHandEdit(x: *Ctx) !bool {
        const hand2 = try x.path("hand2");
        try x.appendFile(try x.path("znfsd.conf"), try x.fmt("export {s} {s} rw squash=none\n", .{ hand2, x.cli }));
        try x.sleep(2000);
        if (!(try x.nfsMount(hand2, x.m2, "nolock")).ok()) return false;
        if (!x.holds(try x.fmt("{s}/f", .{x.m2}), "hand2\n")) return false;
        return x.ok(&.{ "umount", x.m2 });
    }

    /// flock(2) through NLM: one takes a lock; a second open file of
    /// this process is refused one the first holds.
    fn kernelFlock(x: *Ctx) !bool {
        {
            const f = try x.create(try x.fmt("{s}/lock", .{x.m}));
            defer f.close(x.io);
            if (!x.check(flock(f, c.LOCK.EX | c.LOCK.NB) == .SUCCESS, "no lock on lock", .{})) return false;
        }
        const p = try x.fmt("{s}/lock2", .{x.m});
        const a = try x.create(p);
        defer a.close(x.io);
        if (!x.check(flock(a, c.LOCK.EX | c.LOCK.NB) == .SUCCESS, "no lock on lock2", .{})) return false;
        const b = try x.create(p);
        defer b.close(x.io);
        const second = flock(b, c.LOCK.EX | c.LOCK.NB);
        return x.check(second != .SUCCESS, "a second open file got lock2's lock", .{});
    }

    /// fcntl(2) locks through NLM: this process holds one, and another
    /// (this tool, as `fcntl-probe`) is refused it.
    fn kernelFcntlLock(x: *Ctx) !bool {
        const p = try x.fmt("{s}/plock", .{x.m});
        const f = try x.create(p);
        defer f.close(x.io);
        var lock = std.mem.zeroes(c.Flock);
        lock.type = c.F.WRLCK;
        lock.whence = 0; // SEEK_SET; start 0 and len 0 cover the whole file.
        if (c.fcntl(f.handle, c.F.SETLK, &lock) != 0) {
            x.note("fcntl F_SETLK: {t}", .{c.errno(@as(c_int, -1))});
            return false;
        }
        const r = try x.run(&.{ x.self, fcntl_probe, p }, .{ .timeout = 60 });
        return x.check(r.ok(), "another process wasn't refused the lock", .{});
    }

    /// A lock held from the mount shows in `lock list`, and goes when
    /// released.
    fn kernelLockListed(x: *Ctx) !bool {
        const f = try x.create(try x.fmt("{s}/held", .{x.m}));
        const got = flock(f, c.LOCK.EX);
        const held = try x.z(&.{ "lock", "list" });
        f.close(x.io);
        const after = try x.z(&.{ "lock", "list" });
        x.note("while held:\n{s}after:\n{s}", .{ held.output, after.output });
        return x.check(got == .SUCCESS, "no lock on held", .{}) and
            x.check(std.mem.indexOf(u8, held.output, "held") != null, "lock list doesn't show it held", .{}) and
            x.check(std.mem.indexOf(u8, after.output, "held") == null, "lock list shows it after release", .{});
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
        for ([_][]const u8{ "mnt", "mnt2", "exp", "late", "hand", "hand2", "t/rw/outer/nested", "t/ro", "t/all", "t/v4only", "t/hidden" }) |d|
            try cwd.createDirPath(x.io, try x.path(d));
        try x.writeFile(try x.path("late/f"), "late\n");
        try x.writeFile(try x.path("hand/f"), "hand\n");
        try x.writeFile(try x.path("hand2/f"), "hand2\n");
        try x.writeFile(try x.path("t/ro/file"), "read-only\n");
        // znfst calls as 4242, who must be able to write in the exports.
        for ([_][]const u8{ "t/rw", "t/rw/outer", "t/rw/outer/nested", "t/all", "t/v4only", "t/hidden" }) |d|
            try chmod(x.arena, try x.path(d), 0o777);

        try x.startClientPortmapper();

        x.say("== znfst against a znfsd of its own", .{});
        try x.t("znfst-own-server", znfstOwnServer);
        x.sayLastLine();

        try x.startNamespace();

        const exports = [_][]const []const u8{
            &.{ try x.path("exp"), x.cli, "rw", "squash=none" },
            &.{ try x.path("t/rw"), "*", "rw" },
            &.{ try x.path("t/rw/outer/nested"), "*", "rw" },
            &.{ try x.path("t/ro"), "*", "ro" },
            &.{ try x.path("t/all"), "*", "rw", "squash=all" },
            &.{ try x.path("t/v4only"), x.cli, "rw" },
            &.{ try x.path("t/hidden"), "192.0.2.1", "rw" },
        };
        for (exports) |e| {
            const r = try x.z(try std.mem.concat(x.arena, []const u8, &.{ &.{ "export", "add" }, e }));
            if (!r.ok()) {
                x.say("export add failed: {s}", .{std.mem.trimEnd(u8, r.output, "\n")});
                return error.Setup;
            }
        }
        try x.startServer();

        x.say("== znfst against the running server", .{});
        try x.t("znfst-target", znfstTarget);
        x.sayLastLine();

        x.say("== kernel NFS client, nolock", .{});
        _ = try x.run(&.{ "modprobe", "nfs" }, .{ .quiet = true });
        if (!x.haveNfsClient()) {
            x.skipKernel("no NFS client here (need root, the host's nfs module, a privileged container, and nfs-utils)");
        } else {
            const r = try x.nfsMount(try x.path("exp"), x.m, "nolock");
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
                try x.t("kernel-unexported-refused", kernelUnexportedRefused);
                _ = try x.run(&.{ "umount", x.m }, .{ .quiet = true, .timeout = 60 });
            }
        }

        x.say("== control socket", .{});
        try x.t("export-add-through-daemon", exportAddThroughDaemon);
        try x.t("hand-edit-applies", handEditApplies);
        try x.t("bad-edit-keeps-rules", badEditKeepsRules);
        if (x.kernel) {
            try x.t("kernel-mount-sees-added-export", kernelMountSeesAddedExport);
            try x.t("kernel-mount-sees-hand-edit", kernelMountSeesHandEdit);
            try x.t("kernel-mount-rereads-hand-edit", kernelMountRereadsHandEdit);
        }

        x.say("== kernel NFS client, lock (NLM)", .{});
        if (!x.kernel) {
            x.skip("kernel locks", "no kernel client");
        } else if (x.ns == null) {
            x.skipKernel("locks need the server in a network namespace of its own");
        } else if (!x.cpm_up) {
            x.skipKernel("locks need a portmapper on the client's side");
        } else {
            if (try findProcesses(x.io, x.arena, "rpc.statd") == 0) {
                const st = try x.run(&.{ "rpc.statd", "--no-notify" }, .{ .quiet = true, .timeout = 30 });
                x.statd = st.ok();
            }
            const r = try x.nfsMount(try x.path("exp"), x.m, "lock");
            if (!r.ok()) {
                x.nfail += 1;
                x.say("FAIL kernel-mount-lock: {s}", .{std.mem.trimEnd(u8, r.output, "\n")});
            } else {
                try x.t("kernel-flock", kernelFlock);
                try x.t("kernel-fcntl-lock", kernelFcntlLock);
                try x.t("kernel-lock-listed", kernelLockListed);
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

    /// This side's portmapper, for the kernel client's lockd and statd,
    /// and for znfst --server --locking: the one running, else the host's
    /// rpcbind, else `znfsd portmap`.
    fn startClientPortmapper(x: *Ctx) !void {
        if (try x.portmapperAnswers()) {
            x.cpm_up = true;
            x.say("portmapper: the one running", .{});
        } else if (x.which("rpcbind")) {
            x.cpm = try x.background(&.{ "rpcbind", "-f" }, try x.path("rpcbind.log"), false);
            for (0..100) |_| {
                if (try x.portmapperAnswers()) {
                    x.cpm_up = true;
                    break;
                }
                try x.sleep(100);
            } else x.say("rpcbind did not start", .{});
            x.say("portmapper: rpcbind", .{});
        } else {
            x.cpm = try x.background(&.{ x.bin, "portmap" }, try x.path("portmap-client.log"), false);
            try x.sleep(1000);
            x.cpm_up = if (x.cpm) |p| alive(p) else false;
            x.say("portmapper: znfsd portmap", .{});
        }
    }

    fn portmapperAnswers(x: *Ctx) !bool {
        if (!x.which("rpcinfo")) return false;
        return (try x.run(&.{ "rpcinfo", "-p", "127.0.0.1" }, .{ .quiet = true, .timeout = 10 })).ok();
    }

    /// The server gets a network namespace of its own, so its NLM and NSM
    /// don't collide with the kernel client's lockd and statd at this
    /// side's portmapper, and `znfsd portmap` serves it there.
    fn startNamespace(x: *Ctx) !void {
        // A run that was killed may have left them behind.
        _ = try x.run(&.{ "ip", "link", "del", veth_ours }, .{ .quiet = true, .timeout = 30 });
        _ = try x.run(&.{ "ip", "netns", "del", netns_name }, .{ .quiet = true, .timeout = 30 });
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
            x.pmp = try x.background(&.{ x.bin, "--bind", "0.0.0.0", "portmap" }, log, true);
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
        if (x.ns != null) {
            _ = try x.run(&.{ "ip", "link", "del", veth_ours }, .{ .quiet = true, .timeout = 30 });
            _ = try x.run(&.{ "ip", "netns", "del", netns_name }, .{ .quiet = true, .timeout = 30 });
        }
        x.ns = null;
        x.srv = "127.0.0.1";
        x.cli = "127.0.0.1";
        if (!x.cpm_up) {
            x.say("no portmapper for the server", .{});
            return error.Setup;
        }
    }

    fn startServer(x: *Ctx) !void {
        const log = try x.path("server.log");
        x.sp = try x.background(&.{ x.bin, "--config", try x.path("znfsd.conf"), "--state", try x.path("state"), "--bind", "0.0.0.0", "serve" }, log, true);
        for (0..100) |_| {
            if (x.sp == null or !alive(x.sp.?)) break;
            if ((try x.zWith(&.{"activity"}, .{ .timeout = 30, .quiet = true })).ok()) return;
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
        if (x.sp) |p| {
            _ = x.z(&.{"stop"}) catch {};
            x.stopProc(p);
        }
        if (x.pmp) |p| x.stopProc(p);
        if (x.cpm) |p| x.stopProc(p);
        if (x.statd) _ = killProcesses(x.io, x.arena, "rpc.statd") catch {};
        if (x.ns != null) {
            _ = x.run(&.{ "ip", "link", "del", veth_ours }, .{ .quiet = true, .timeout = 30 }) catch {};
            _ = x.run(&.{ "ip", "netns", "del", netns_name }, .{ .quiet = true, .timeout = 30 }) catch {};
        }
        Io.Dir.cwd().deleteTree(x.io, x.w) catch {};
        x.log.deinit(x.gpa);
    }
};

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

/// Processes whose name (`/proc/PID/comm`) is `name`, as `pidof`; with
/// `kill`, each sent SIGTERM, as `pkill -x`.
fn scanProcesses(io: Io, arena: Allocator, name: []const u8, kill: bool) !usize {
    var proc = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return 0;
    defer proc.close(io);
    var it = proc.iterate();
    var n: usize = 0;
    while (try it.next(io)) |e| {
        const pid = std.fmt.parseUnsigned(c.pid_t, e.name, 10) catch continue;
        const comm = guest.readStreaming(io, arena, try std.fmt.allocPrint(arena, "/proc/{s}/comm", .{e.name}), 256) catch continue;
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, comm, "\n"), name)) continue;
        n += 1;
        if (kill) _ = c.kill(pid, .TERM);
    }
    return n;
}

fn findProcesses(io: Io, arena: Allocator, name: []const u8) !usize {
    return scanProcesses(io, arena, name, false);
}

fn killProcesses(io: Io, arena: Allocator, name: []const u8) !usize {
    return scanProcesses(io, arena, name, true);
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
    var lock = std.mem.zeroes(c.Flock);
    lock.type = c.F.WRLCK;
    lock.whence = 0;
    if (c.fcntl(f.handle, c.F.SETLK, &lock) == 0) return 1;
    return switch (c.errno(@as(c_int, -1))) {
        .AGAIN, .ACCES => 0,
        else => 2,
    };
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

/// Whether some line of `text` starts with `prefix`.
fn hasLineStarting(text: []const u8, prefix: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| if (std.mem.startsWith(u8, line, prefix)) return true;
    return false;
}

/// `text` without its lines starting with `prefix`, as `sed '/^P/d'`.
fn withoutLinesStarting(arena: Allocator, text: []const u8, prefix: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix)) continue;
        if (!first) try out.append(arena, '\n');
        try out.appendSlice(arena, line);
        first = false;
    }
    return out.items;
}

/// Whether `text` holds `znfsd.conf:LINE: skynet`, the bad edit's report.
fn namesBadLine(text: []const u8) bool {
    const head = "znfsd.conf:";
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, head)) |at| {
        var j = at + head.len;
        while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
        if (std.mem.startsWith(u8, text[j..], ": skynet")) return true;
        i = at + 1;
    }
    return false;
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

test "namesBadLine finds the bad edit's line" {
    try testing.expect(namesBadLine("/tmp/w/znfsd.conf:12: skynet: unknown keyword"));
    try testing.expect(!namesBadLine("/tmp/w/znfsd.conf:12: export: bad"));
    try testing.expect(!namesBadLine("skynet everything"));
}

test "withoutLinesStarting drops only those lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("a\nc\n", try withoutLinesStarting(arena.allocator(), "a\nskynet b\nc\n", "skynet"));
}

test "hasWord and hasLineStarting" {
    try testing.expect(hasWord("nodev\tnfs\nnodev\tnfs4\n", "nfs"));
    try testing.expect(!hasWord("nodev\tnfs4\n", "nfs"));
    try testing.expect(hasLineStarting("# x\nexport /a * rw\n", "export /a "));
    try testing.expect(!hasLineStarting("export /ab * rw\n", "export /a "));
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
