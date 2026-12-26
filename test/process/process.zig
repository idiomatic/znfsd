//! Process tests: the built `znfsd`, run unprivileged as a process of its
//! own, checked for what only a real `serve` shows: its signals, its
//! starts and stops, its UID lists as a client sees them, and its
//! descriptor limit. Each daemon serves on loopback ports the OS reports
//! free, with `--no-portmap` (never the fixed NFS ports, nor any
//! portmapper of the host's), exporting a directory of its own under
//! `/tmp`, so test binaries can run at once. Every daemon started is
//! stopped and reaped before its test returns; on Linux, one whose test
//! process dies is killed with it. As root (only on Linux, in a throwaway
//! container), `serve` is started as `nobody`, so it runs unprivileged as
//! elsewhere.
//!
//! Root cases (named `root: ...`, below) run only on Linux as root with
//! ZNFSD_PROCESS_ROOT=1 and nothing at 127.0.0.1:111, as in a throwaway
//! container: `serve` refusing root (without `--run-as`, and with a UID 0
//! user), `serve --run-as`, and `znfsd portmap` on port 111, with
//! `--run-as` and with `serve` registering. Elsewhere they skip.
//!
//! Each test names the docs/reference.md line it checks.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const h = @import("harness");
const cl = h.cl;

/// The znfsd under test: build.zig's, unless `ZNFSD` names another (as
/// when the test binary runs in a container).
fn znfsdPath() []const u8 {
    return testing.environ.getPosix("ZNFSD") orelse @import("process_options").znfsd;
}

/// The README, whose walkthrough a test runs, built in so the test binary
/// runs anywhere (as in a container).
const readme = @embedFile("readme");

/// The daemon's fixed ports, and the portmapper's, which no test may take.
const fixed_ports = [_]u16{ 111, 2049, 20048 };

const reply_timeout_ms = 5000;

fn isRoot() bool {
    return std.c.geteuid() == 0;
}

/// Client UIDs, as AUTH_SYS claims them; none needs to exist.
const writer: cl.Cred = .{ .uid = 1001, .gid = 1001 };
const reader: cl.Cred = .{ .uid = 1002, .gid = 1002 };
const stranger: cl.Cred = .{ .uid = 1003, .gid = 1003 };

/// The UID `serve` runs as, unless given `--run-as`: the tests', or as
/// root, `nobody`'s.
fn daemonUid() !u32 {
    return if (isRoot()) (try serveUser()).uid else std.c.geteuid();
}

/// A client claiming the daemon's own UID.
fn daemonCred() !cl.Cred {
    const uid = try daemonUid();
    return .{ .uid = uid, .gid = uid };
}

// ---------------------------------------------------------------- run directory

/// A directory of the test's own, holding a share to export and logs.
const Run = struct {
    io: Io,
    arena: std.heap.ArenaAllocator,
    dir: []const u8,
    share: []const u8,
    /// Processes started, numbering their logs.
    starts: u32 = 0,

    fn init() !*Run {
        const io = testing.io;
        const r = try testing.allocator.create(Run);
        errdefer testing.allocator.destroy(r);
        r.* = .{ .io = io, .arena = .init(testing.allocator), .dir = "", .share = "" };
        errdefer r.arena.deinit();
        const a = r.arena.allocator();
        var rnd: [6]u8 = undefined;
        io.random(&rnd);
        const made = try std.fmt.allocPrint(a, "/tmp/znfsd-{x}", .{&rnd});
        try Io.Dir.cwd().createDir(io, made, .default_dir);
        errdefer Io.Dir.cwd().deleteTree(io, made) catch {};
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try Io.Dir.cwd().realPathFile(io, made, &buf);
        r.dir = try a.dupe(u8, buf[0..n]);
        r.share = try r.path("share");
        try Io.Dir.cwd().createDir(io, r.share, .default_dir);
        // As root, `serve` runs as `nobody`, who must write here.
        if (isRoot()) {
            if (std.c.chmod(try a.dupeSentinel(u8, r.share, 0), 0o777) != 0) return error.ChmodFailed;
        }
        return r;
    }

    fn deinit(r: *Run) void {
        Io.Dir.cwd().deleteTree(r.io, r.dir) catch {};
        r.arena.deinit();
        testing.allocator.destroy(r);
    }

    fn path(r: *Run, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(r.arena.allocator(), "{s}/{s}", .{ r.dir, name });
    }

    fn write(r: *Run, name: []const u8, data: []const u8) !void {
        try Io.Dir.cwd().writeFile(r.io, .{ .sub_path = try r.path(name), .data = data });
    }

    fn read(r: *Run, name: []const u8) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(r.io, try r.path(name), r.arena.allocator(), .limited(1 << 20));
    }

    /// The share, exported to 127.0.0.1 with `options`.
    fn exportWith(r: *Run, options: []const u8) ![]const u8 {
        return std.fmt.allocPrint(r.arena.allocator(), "{s}:insecure,{s}:127.0.0.1", .{ r.share, options });
    }
};

// ---------------------------------------------------------------- ports

/// A port free for TCP and UDP on 127.0.0.1, as the OS reports, none of
/// the fixed ones nor any in `taken`. Another process may take it before
/// the daemon binds it, which `Daemon.start` retries.
fn sparePort(io: Io, taken: []const u16) !u16 {
    for (0..100) |_| {
        const any: net.IpAddress = .{ .ip4 = .loopback(0) };
        var tcp = try any.listen(io, .{});
        defer tcp.deinit(io);
        const port = tcp.socket.address.getPort();
        if (std.mem.indexOfScalar(u16, &fixed_ports, port) != null) continue;
        if (std.mem.indexOfScalar(u16, taken, port) != null) continue;
        const at: net.IpAddress = .{ .ip4 = .loopback(port) };
        const udp = at.bind(io, .{ .mode = .dgram, .protocol = .udp }) catch continue;
        udp.close(io);
        return port;
    }
    return error.NoSparePort;
}

fn sparePorts(io: Io) !h.Ports {
    const nfs = try sparePort(io, &.{});
    return .{ .nfs = nfs, .mount = try sparePort(io, &.{nfs}) };
}

// ---------------------------------------------------------------- daemon

const Exit = struct {
    /// Null if a signal ended it.
    code: ?u8,
    signal: ?std.posix.SIG = null,
    /// User and system time, in microseconds.
    cpu_us: u64,
};

const StartOptions = struct {
    /// Never false where a portmapper may answer at 127.0.0.1:111.
    no_portmap: bool = true,
    /// Arguments after `serve`'s ports and `--no-portmap`: exports.
    args: []const []const u8 = &.{},
    /// Lowers RLIMIT_NOFILE, soft and hard, so znfsd can't raise it.
    nofile: ?u64 = null,
    /// Starts it as root, for `--run-as` or to be refused; else as root,
    /// it runs as `nobody`.
    as_root: bool = false,
    /// Starts it with SIGINT ignored, as a non-interactive shell starts a
    /// `&` job.
    ignore_sigint: bool = false,
    /// Its NFS port, else a spare one.
    nfs_port: ?u16 = null,
    /// As root, run as `nobody` keeping these, as `Child` says.
    keep: Keep = .{},
    /// The address it binds (`--bind`), which the tests call; else
    /// 127.0.0.1.
    bind: ?net.Ip4Address = null,
    /// As `Child` says.
    home: ?[]const u8 = null,
};

/// A `znfsd serve` started by `start` (or a `znfsd portmap`) and ended by
/// `deinit`, which kills and reaps it if it's still running.
const Daemon = struct {
    run: *Run,
    pid: std.c.pid_t,
    /// What `case` calls: a `serve`'s ports and share, as `stranger`;
    /// null for a `portmap`.
    env: ?h.Env = null,
    log: []const u8,
    exit: ?Exit = null,

    /// Starts serve and waits until it answers NULL on its NFS and MOUNT
    /// ports, retrying with other ports if one was taken meanwhile.
    fn start(r: *Run, o: StartOptions) !Daemon {
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            var d = try spawnOnly(r, o);
            errdefer d.deinit();
            if (try d.ready()) return d;
            d.deinit();
            const text = r.read(std.fs.path.basename(d.log)) catch "";
            // Another process took a port the daemon was to bind.
            if (std.mem.indexOf(u8, text, "is in use") == null or attempt >= 4) {
                std.debug.print("znfsd didn't start; its log:\n{s}\n", .{text});
                return error.ServerDidNotStart;
            }
        }
    }

    /// Starts serve on spare ports, not waiting for it.
    fn spawnOnly(r: *Run, o: StartOptions) !Daemon {
        const a = r.arena.allocator();
        r.starts += 1;
        const log = try r.path(try std.fmt.allocPrint(a, "serve-{d}.log", .{r.starts}));
        var d: Daemon = .{ .run = r, .pid = undefined, .log = log, .env = .{
            .gpa = testing.allocator,
            .io = r.io,
            .v4 = .{ .ip4 = o.bind orelse .loopback(0) },
            .ports = if (o.nfs_port) |nfs| .{ .nfs = nfs, .mount = try sparePort(r.io, &.{nfs}) } else try sparePorts(r.io),
            .exports = .{ .rw = r.share },
            .profile = .znfsd,
            .cred = stranger,
            .timeout_ms = reply_timeout_ms,
        } };
        var argv: std.ArrayList([]const u8) = .empty;
        const bind = if (o.bind) |b| try std.fmt.allocPrint(a, "{f}", .{bareAddress(b)}) else "127.0.0.1";
        try argv.appendSlice(a, &.{ znfsdPath(), "--bind", bind, "serve" });
        if (o.no_portmap) try argv.append(a, "--no-portmap");
        try argv.appendSlice(a, &.{
            "--nfs-port",   try std.fmt.allocPrint(a, "{d}", .{d.env.?.ports.nfs}),
            "--mount-port", try std.fmt.allocPrint(a, "{d}", .{d.env.?.ports.mount}),
        });
        try argv.appendSlice(a, o.args);
        const user: ?User = if (isRoot() and !o.as_root) try serveUser() else null;
        d.pid = try forkExec(a, r.io, argv.items, log, .{ .nofile = o.nofile, .user = user, .keep = o.keep, .ignore_sigint = o.ignore_sigint, .home = o.home });
        return d;
    }

    fn ready(d: *Daemon) !bool {
        for (0..200) |_| {
            if (try d.poll()) return false;
            if (d.answers(.nfs) and d.answers(.mount)) return true;
            try d.run.io.sleep(.fromMilliseconds(50), .awake);
        }
        return false;
    }

    /// Whether `program` answers NULL over a new TCP connection.
    fn answers(d: *Daemon, program: cl.Program) bool {
        const c = d.connect(program, null, 1000) catch return false;
        defer c.deinit();
        const reply = c.call(0, "") catch return false;
        defer reply.deinit();
        return reply.outcome == .success;
    }

    /// Whether NFS answers NULL again within 5 s, once connections close.
    fn answersAgain(d: *Daemon) !bool {
        for (0..50) |_| {
            if (d.answers(.nfs)) return true;
            try d.run.io.sleep(.fromMilliseconds(100), .awake);
        }
        return false;
    }

    /// Whether it accepts TCP connections at 127.0.0.1:`port` within 10 s,
    /// before exiting.
    fn listensWithin(d: *Daemon, port: u16) !bool {
        for (0..200) |_| {
            if (try d.poll()) return false;
            if (listening(d.run.io, port)) return true;
            try d.run.io.sleep(.fromMilliseconds(50), .awake);
        }
        return false;
    }

    fn connect(d: *Daemon, program: cl.Program, cred: ?cl.Cred, timeout_ms: u32) !*cl.Conn {
        const port = switch (program) {
            .nfs => d.env.?.ports.nfs,
            .mount => d.env.?.ports.mount,
        };
        var at = d.env.?.v4;
        at.setPort(port);
        return cl.Conn.connect(testing.allocator, d.run.io, at, program, cred, timeout_ms, "process test");
    }

    /// A harness case calling the daemon; `end` it.
    fn case(d: *Daemon) h.T {
        return .init(&d.env.?, "process test");
    }

    /// Reaps the daemon if it has exited; true if it has.
    fn poll(d: *Daemon) !bool {
        if (d.exit != null) return true;
        var status: c_int = 0;
        var usage: std.c.rusage = undefined;
        const got = std.c.wait4(d.pid, &status, std.c.W.NOHANG, &usage);
        if (got == 0) return false;
        if (got != d.pid) return error.WaitFailed;
        const s: u32 = @bitCast(status);
        const cpu = timeUs(usage.utime) + timeUs(usage.stime);
        d.exit = if (std.c.W.IFEXITED(s)) .{ .code = std.c.W.EXITSTATUS(s), .cpu_us = cpu } else .{ .code = null, .signal = std.c.W.TERMSIG(s), .cpu_us = cpu };
        return true;
    }

    fn timeUs(t: std.c.timeval) u64 {
        return @as(u64, @intCast(t.sec)) * std.time.us_per_s + @as(u64, @intCast(t.usec));
    }

    /// Waits up to `ms` for the daemon to exit.
    fn wait(d: *Daemon, ms: u32) !Exit {
        var waited: u32 = 0;
        while (!try d.poll()) : (waited += 20) {
            if (waited >= ms) {
                d.showLog();
                return error.DaemonDidNotExit;
            }
            try d.run.io.sleep(.fromMilliseconds(20), .awake);
        }
        return d.exit.?;
    }

    fn signal(d: *Daemon, sig: std.posix.SIG) !void {
        if (std.c.kill(d.pid, sig) != 0) return error.KillFailed;
    }

    fn running(d: *Daemon) !bool {
        return !try d.poll();
    }

    fn logText(d: *Daemon) ![]const u8 {
        return d.run.read(std.fs.path.basename(d.log));
    }

    fn showLog(d: *Daemon) void {
        const text = d.logText() catch return;
        std.debug.print("znfsd's log ({s}):\n{s}\n", .{ d.log, text });
    }

    fn deinit(d: *Daemon) void {
        if (d.exit != null) return;
        _ = std.c.kill(d.pid, .KILL);
        var status: c_int = 0;
        _ = std.c.waitpid(d.pid, &status, 0);
        d.exit = .{ .code = null, .signal = .KILL, .cpu_us = 0 };
    }

    /// Stops it with SIGTERM; it must exit 0.
    fn stop(d: *Daemon) !void {
        try d.signal(.TERM);
        const e = try d.wait(10_000);
        try testing.expectEqual(@as(?u8, 0), e.code);
    }
};

/// Starts `znfsd portmap` on 127.0.0.1:`port`, with `args` after its
/// port, started as `child` says, not waiting for it.
fn spawnPortmap(r: *Run, port: u16, args: []const []const u8, child: Child) !Daemon {
    const a = r.arena.allocator();
    r.starts += 1;
    const log = try r.path(try std.fmt.allocPrint(a, "portmap-{d}.log", .{r.starts}));
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ znfsdPath(), "--bind", "127.0.0.1", "portmap", "--port", try std.fmt.allocPrint(a, "{d}", .{port}) });
    try argv.appendSlice(a, args);
    var d: Daemon = .{ .run = r, .pid = undefined, .log = log };
    d.pid = try forkExec(a, r.io, argv.items, log, child);
    return d;
}

const User = struct { uid: u32, gid: u32 };

fn nobody() !User {
    const pw = std.c.getpwnam("nobody") orelse return error.NoUserNobody;
    if (pw.uid == 0) return error.NobodyIsRoot;
    return .{ .uid = pw.uid, .gid = pw.gid };
}

/// Whom `serve` runs as, when the tests run as root, so it's unprivileged
/// as elsewhere: `nobody`, on Linux; elsewhere, as root, the test skips.
fn serveUser() !User {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    return nobody();
}

/// How `forkExec` starts a child.
const Child = struct {
    /// Lowers RLIMIT_NOFILE, soft and hard, so the program can't raise it.
    nofile: ?u64 = null,
    /// Runs it as this user, with only their group (Linux, as root).
    user: ?User = null,
    /// What of root `user` keeps.
    keep: Keep = .{},
    /// Starts it with SIGINT ignored, as a non-interactive shell starts a
    /// `&` job; else SIGINT is reset to its default.
    ignore_sigint: bool = false,
    /// Starts it in this directory, also its HOME, TMPDIR, and
    /// XDG_RUNTIME_DIR, so a test sees any file it makes where programs
    /// keep theirs.
    home: ?[]const u8 = null,
};

/// What of root a child run as a `user` keeps, as a service manager or
/// a set-UID wrapper might leave it.
const Keep = struct {
    /// Its real UID stays 0 (`setresuid(0, uid, uid)`), so the exec gives
    /// it every permitted capability too.
    real_root: bool = false,
    /// Ambient capabilities, a bit for each, permitted after the exec.
    ambient: u64 = 0,
};

/// Starts `argv` with its output to `log`, as `Child` says, which
/// `std.process.spawn` can't do. On Linux the child dies with the thread
/// that started it, so a crashed test leaves no daemon behind.
fn forkExec(a: Allocator, io: Io, argv: []const []const u8, log: []const u8, o: Child) !std.c.pid_t {
    const nofile = o.nofile;
    const argv_z = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, argv_z) |arg, *z| z.* = (try a.dupeSentinel(u8, arg, 0)).ptr;
    const log_file = try Io.Dir.cwd().createFile(io, log, .{});
    defer log_file.close(io);
    const null_file = try Io.Dir.cwd().openFile(io, "/dev/null", .{});
    defer null_file.close(io);
    const limit: std.c.rlimit = .{ .cur = nofile orelse 0, .max = nofile orelse 0 };
    const default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    const none = std.posix.sigemptyset();
    // The environment, with `home`'s variables in place of the tests'.
    var envp: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    var home_z: ?[*:0]const u8 = null;
    if (o.home) |home| {
        home_z = (try a.dupeSentinel(u8, home, 0)).ptr;
        // The program by its absolute path, as it starts elsewhere.
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try Io.Dir.cwd().realPathFile(io, argv[0], &buf);
        argv_z[0] = (try a.dupeSentinel(u8, buf[0..n], 0)).ptr;
        const vars = [_][]const u8{ "HOME", "TMPDIR", "XDG_RUNTIME_DIR" };
        var list: std.ArrayList(?[*:0]const u8) = .empty;
        var i: usize = 0;
        while (std.c.environ[i]) |entry| : (i += 1) {
            const text = std.mem.span(entry);
            const replaced = for (vars) |name| {
                if (std.mem.startsWith(u8, text, name) and text.len > name.len and text[name.len] == '=') break true;
            } else false;
            if (!replaced) try list.append(a, entry);
        }
        for (vars) |name| try list.append(a, (try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ name, home }, 0)).ptr);
        envp = (try list.toOwnedSliceSentinel(a, null)).ptr;
    }
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        // Only async-signal-safe calls between fork and exec. The signals
        // tests send are reset to their defaults, unblocked, as a shell
        // running the tests in the background ignores SIGINT, which
        // znfsd would inherit, and `nohup` SIGHUP; SIGINT is ignored
        // instead where `Child` asks.
        for ([_]std.posix.SIG{ .INT, .TERM, .HUP }) |sig| std.posix.sigaction(sig, &default, null);
        if (o.ignore_sigint) std.posix.sigaction(.INT, &ignore, null);
        std.posix.sigprocmask(std.posix.SIG.SETMASK, &none, null);
        if (nofile != null and std.c.setrlimit(.NOFILE, &limit) != 0) std.c._exit(126);
        if (o.user) |u| {
            if (builtin.os.tag != .linux) std.c._exit(126);
            const linux = std.os.linux;
            const groups = [_]std.os.linux.gid_t{u.gid};
            if (o.keep.ambient != 0 and linux.errno(linux.prctl(@backingInt(linux.PR.SET_KEEPCAPS), 1, 0, 0, 0)) != .SUCCESS) std.c._exit(126);
            if (linux.errno(linux.setgroups(1, &groups)) != .SUCCESS or
                linux.errno(linux.setgid(u.gid)) != .SUCCESS or
                linux.errno(linux.setresuid(if (o.keep.real_root) 0 else u.uid, u.uid, u.uid)) != .SUCCESS) std.c._exit(126);
            if (o.keep.ambient != 0) {
                // An ambient capability must be permitted and inheritable.
                const Header = extern struct { version: u32, pid: c_int };
                const Data = extern struct { effective: u32, permitted: u32, inheritable: u32 };
                var header: Header = .{ .version = 0x20080522, .pid = 0 };
                const lo: u32 = @truncate(o.keep.ambient);
                const hi: u32 = @truncate(o.keep.ambient >> 32);
                const data = [2]Data{ .{ .effective = 0, .permitted = lo, .inheritable = lo }, .{ .effective = 0, .permitted = hi, .inheritable = hi } };
                if (linux.errno(linux.syscall2(.capset, @intFromPtr(&header), @intFromPtr(&data))) != .SUCCESS) std.c._exit(126);
                for (0..64) |bit| {
                    if (o.keep.ambient >> @intCast(bit) & 1 == 0) continue;
                    if (linux.errno(linux.prctl(@backingInt(linux.PR.CAP_AMBIENT), linux.PR.CAP_AMBIENT_RAISE, bit, 0, 0)) != .SUCCESS) std.c._exit(126);
                }
            }
        }
        if (home_z) |home| if (std.c.chdir(home) != 0) std.c._exit(126);
        if (builtin.os.tag == .linux) _ = std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_PDEATHSIG), @backingInt(std.os.linux.SIG.KILL), 0, 0, 0);
        if (std.c.dup2(null_file.handle, 0) < 0 or std.c.dup2(log_file.handle, 1) < 0 or std.c.dup2(log_file.handle, 2) < 0) std.c._exit(126);
        _ = std.c.execve(argv_z[0].?, argv_z.ptr, envp);
        std.c._exit(127);
    }
    return pid;
}

// ---------------------------------------------------------------- calls

/// Ends `t`, printing why it failed, as the harness keeps the reason.
fn end(t: *h.T) void {
    if (t.failure) |why| std.debug.print("{s}\n", .{why});
    t.deinit();
}

/// CREATE UNCHECKED of `name` in `dir`, mode 0644.
fn create(n: h.Nfs, dir: cl.Fh, name: []const u8) !h.Made {
    return n.create(dir, name, .{ .unchecked = .{ .mode = 0o644 } });
}

/// The handle of the file `create` makes, which must be made.
fn make(n: h.Nfs, dir: cl.Fh, name: []const u8) !cl.Fh {
    const m = try create(n, dir, name);
    try n.t.expectStatus(.ok, m.status);
    return m.fh orelse n.t.fail("CREATE returned no handle", .{});
}

/// The ACCESS bits granted of `bits`; the call must answer OK.
fn granted(n: h.Nfs, file: cl.Fh, bits: u32) !u32 {
    const a = try n.access(file, bits);
    try n.t.expectStatus(.ok, a.status);
    return a.granted;
}

/// MNT's status for `path`.
fn mntStatus(t: *h.T, path: []const u8) !cl.MountStatus {
    return (try (try t.mount()).mnt(path)).status;
}

/// Whether anything accepts TCP connections at 127.0.0.1:`port`.
fn listening(io: Io, port: u16) bool {
    const at: net.IpAddress = .{ .ip4 = .loopback(port) };
    const s = at.connect(io, .{ .mode = .stream }) catch return false;
    s.close(io);
    return true;
}

// ---------------------------------------------------------------- tests

// docs/reference.md, CLI, Stopping: "SIGHUP is ignored, rather than ending the
// daemon as by default".
test "SIGHUP is ignored" {
    const r = try Run.init();
    defer r.deinit();
    var d = try Daemon.start(r, .{ .args = &.{try r.exportWith("readers=*")} });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    for (0..3) |_| try d.signal(.HUP);
    try r.io.sleep(.fromMilliseconds(300), .awake);
    try testing.expect(try d.running());
    try testing.expect(d.answers(.nfs));
    try testing.expectEqual(cl.MountStatus.ok, try mntStatus(&t, r.share));
    try d.stop();
}

// docs/reference.md, CLI, Stopping: "SIGINT or SIGTERM ends `serve` and
// `portmap`, exiting 0".
test "SIGINT and SIGTERM each end serve with exit 0, start after start" {
    const r = try Run.init();
    defer r.deinit();
    for (0..3) |_| for ([_]std.posix.SIG{ .INT, .TERM }) |sig| {
        var d = try Daemon.start(r, .{ .args = &.{try r.exportWith("readers=*")} });
        defer d.deinit();
        errdefer d.showLog();
        try d.signal(sig);
        const e = try d.wait(10_000);
        try testing.expectEqual(@as(?u8, 0), e.code);
    };
}

// docs/reference.md, CLI, Limit: "`serve` and `portmap` started with SIGINT
// ignored ... keep it ignored ..., so SIGINT doesn't stop them; SIGTERM
// does".
test "serve started with SIGINT ignored keeps serving on SIGINT, and SIGTERM ends it with exit 0" {
    const r = try Run.init();
    defer r.deinit();
    var d = try Daemon.start(r, .{ .args = &.{try r.exportWith("readers=*")}, .ignore_sigint = true });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    for (0..3) |_| try d.signal(.INT);
    try r.io.sleep(.fromMilliseconds(300), .awake);
    try testing.expect(try d.running());
    try testing.expect(d.answers(.nfs));
    try testing.expectEqual(cl.MountStatus.ok, try mntStatus(&t, r.share));
    try d.stop();
}

// docs/reference.md, Identity and access, UID lists: "each rule's `writers` and
// `readers` list client UIDs (AUTH_SYS) ..., `*` for all, or nothing
// (`readers=`) for none; ... a writer is a reader too"; Procedures;
// ACCESS; and Exports, MNT: "UID lists don't apply".
test "UID lists: a writer writes, a reader reads but can't write, and others can't look up" {
    const r = try Run.init();
    defer r.deinit();
    try r.write("share/seed", "seed\n");
    const open_dir = try r.path("open");
    try Io.Dir.cwd().createDir(r.io, open_dir, .default_dir);
    try r.write("open/seed", "seed\n");
    const uids = try std.fmt.allocPrint(r.arena.allocator(), "writers={d},readers={d}", .{ writer.uid, reader.uid });
    // `open`: read-only, to every UID.
    const open_export = try std.fmt.allocPrint(r.arena.allocator(), "{s}:insecure,writers=,readers=*:127.0.0.1", .{open_dir});
    var d = try Daemon.start(r, .{ .args = &.{ try r.exportWith(uids), open_export } });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);

    // MNT needs only the host rule, so anyone mounts.
    const root = try t.root(r.share);
    const open_root = try t.root(open_dir);
    const asked = cl.access.read | cl.access.lookup | cl.access.modify | cl.access.extend | cl.access.delete;

    // The writer: everything.
    {
        const n = try t.nfsAs(writer);
        try testing.expectEqual(asked, try granted(n, root, asked));
        const made = try make(n, root, "made");
        const w = try n.write(made, 0, .unstable, "made\n");
        try testing.expectEqual(cl.Status.ok, w.status);
        try testing.expectEqual(cl.Status.ok, (try n.commit(made, 0, 0)).status);
        const seed = try n.find(root, "seed");
        try testing.expectEqual(cl.Status.ok, (try n.read(seed, 0, 5)).status);
        // With no writers, no one writes, not even this export's writer.
        try testing.expectEqual(cl.Status.acces, (try create(n, open_root, "made")).status);
        try testing.expectEqual(cl.Status.ok, (try n.lookup(open_root, "seed")).status);
    }
    // The reader: reads, but nothing changes.
    {
        const n = try t.nfsAs(reader);
        try testing.expectEqual(cl.access.read | cl.access.lookup, try granted(n, root, asked));
        const seed = try n.find(root, "seed");
        try testing.expectEqual(cl.Status.ok, (try n.read(seed, 0, 5)).status);
        const made = try n.find(root, "made");
        try testing.expectEqual(cl.Status.acces, (try n.write(made, 0, .unstable, "skynet")).status);
        try testing.expectEqual(cl.Status.acces, (try n.commit(made, 0, 0)).status);
        try testing.expectEqual(cl.Status.acces, (try create(n, root, "skynet")).status);
    }
    // Anyone else: attributes, as clients mount as root, and nothing more.
    {
        const n = try t.nfsAs(stranger);
        try testing.expectEqual(cl.Status.ok, (try n.getattr(root)).status);
        try testing.expectEqual(@as(u32, 0), try granted(n, root, asked));
        try testing.expectEqual(cl.Status.acces, (try n.lookup(root, "seed")).status);
        try testing.expectEqual(cl.Status.acces, (try create(n, root, "skynet")).status);
        // Where readers are `*`, it reads.
        const seed = try n.find(open_root, "seed");
        try testing.expectEqual(cl.Status.ok, (try n.read(seed, 0, 5)).status);
    }
    // Nothing the refused calls asked for happened.
    try testing.expectEqualStrings("made\n", try r.read("share/made"));
    try testing.expectError(error.FileNotFound, r.read("share/skynet"));
    try testing.expectError(error.FileNotFound, r.read("open/made"));
    try d.stop();
}

// docs/reference.md, Exports, Reserved ports: "NFS (but NULL) and
// MOUNT's MNT take calls only from a reserved source port ... unless its
// rule is `insecure`"; and Exports, `*`: "every address but the host's
// own".
test "an export takes calls from unreserved ports only if insecure, and * leaves out loopback" {
    const r = try Run.init();
    defer r.deinit();
    const open_dir = try r.path("open");
    try Io.Dir.cwd().createDir(r.io, open_dir, .default_dir);
    const any_dir = try r.path("any");
    try Io.Dir.cwd().createDir(r.io, any_dir, .default_dir);
    const a = r.arena.allocator();
    var d = try Daemon.start(r, .{ .args = &.{
        try std.fmt.allocPrint(a, "{s}:readers=*:127.0.0.1", .{r.share}),
        try std.fmt.allocPrint(a, "{s}:insecure,readers=*:127.0.0.1", .{open_dir}),
        try std.fmt.allocPrint(a, "{s}:insecure,readers=*:*", .{any_dir}),
    } });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    // The tests' own ports are unreserved, unless run as root, which
    // binds none.
    try testing.expectEqual(cl.MountStatus.acces, try mntStatus(&t, r.share));
    try testing.expectEqual(cl.MountStatus.ok, try mntStatus(&t, open_dir));
    try testing.expectEqual(cl.MountStatus.acces, try mntStatus(&t, any_dir));
    try d.stop();
}

// docs/reference.md, Exports, `*`: "every address but the host's own".
test "* leaves out the host's own addresses: a rule must name them" {
    // On macOS, `--bind` takes no link-local scope, and a LAN address
    // would have the firewall ask the user; libnfsd's test covers it.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const r = try Run.init();
    defer r.deinit();
    const own = routeSource(r.io) orelse return error.SkipZigTest;
    const any_dir = try r.path("any");
    try Io.Dir.cwd().createDir(r.io, any_dir, .default_dir);
    const a = r.arena.allocator();
    // The lists share nothing, as MNT checks no UIDs, while the address
    // may face a network.
    var d = try Daemon.start(r, .{ .bind = own, .args = &.{
        try std.fmt.allocPrint(a, "{s}:insecure,writers=,readers=:{f}", .{ r.share, bareAddress(own) }),
        try std.fmt.allocPrint(a, "{s}:insecure,writers=,readers=:*", .{any_dir}),
    } });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    try testing.expectEqual(cl.MountStatus.ok, try mntStatus(&t, r.share));
    try testing.expectEqual(cl.MountStatus.acces, try mntStatus(&t, any_dir));
    try d.stop();
}

/// The address the host would send from toward a documentation address,
/// learned by connecting a UDP socket, which sends nothing; null without
/// a route, or where it's loopback.
fn routeSource(io: Io) ?net.Ip4Address {
    const far: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 9 } };
    const s = far.connect(io, .{ .mode = .dgram, .protocol = .udp }) catch return null;
    defer s.close(io);
    const address = switch (s.socket.address) {
        .ip4 => |a| a,
        .ip6 => return null,
    };
    return if (address.bytes[0] == 127 or address.bytes[0] == 0) null else address;
}

/// Writes `address` without its port, as `--bind` and CLIENT take it.
fn bareAddress(address: net.Ip4Address) struct {
    a: net.Ip4Address,
    pub fn format(b: @This(), w: *Io.Writer) Io.Writer.Error!void {
        const x = b.a.bytes;
        try w.print("{d}.{d}.{d}.{d}", .{ x[0], x[1], x[2], x[3] });
    }
} {
    return .{ .a = address };
}

// docs/reference.md, Identity and access, UID lists: "`*` for all"; and "UID 0 is
// an ordinary UID".
test "UID lists: writers=* admits every UID, and UID 0 only as listed" {
    const r = try Run.init();
    defer r.deinit();
    var d = try Daemon.start(r, .{ .args = &.{try r.exportWith("writers=*")} });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    const root = try t.root(r.share);
    for ([_]cl.Cred{ stranger, .{ .uid = 0, .gid = 0 } }, [_][]const u8{ "stranger", "zero" }) |cred, name| {
        const n = try t.nfsAs(cred);
        _ = try make(n, root, name);
    }
    try d.stop();

    // UID 0 listed as a reader alone reads, and can't write.
    var again = try Daemon.start(r, .{ .args = &.{try r.exportWith("readers=0")} });
    defer again.deinit();
    errdefer again.showLog();
    var t2 = again.case();
    defer end(&t2);
    const root2 = try t2.root(r.share);
    const n = try t2.nfsAs(.{ .uid = 0, .gid = 0 });
    _ = try n.find(root2, "zero");
    try testing.expectEqual(cl.Status.acces, (try create(n, root2, "root")).status);
    const other = try t2.nfsAs(stranger);
    try testing.expectEqual(cl.Status.acces, (try other.lookup(root2, "zero")).status);
    try again.stop();
}

// docs/reference.md, Identity and access, Owner override: "the daemon opens a
// file it owns whatever its mode, ... for writers only, so a writer keeps
// writing a file it made read-only"; and Owner changes: "SETATTR of an owner or
// group other than the file's goes to the OS ..., answering what it
// returns (`EPERM` as PERM)", here a user's.
test "a writer writes a file made read-only, a reader can't, and a user's daemon can't give it away" {
    const r = try Run.init();
    defer r.deinit();
    const uids = try std.fmt.allocPrint(r.arena.allocator(), "writers={d},readers={d}", .{ writer.uid, reader.uid });
    var d = try Daemon.start(r, .{ .args = &.{try r.exportWith(uids)} });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    const root = try t.root(r.share);
    const n = try t.nfsAs(writer);
    const file = try make(n, root, "locked");
    try testing.expectEqual(cl.Status.ok, (try n.setattr(file, .{ .mode = 0o444 })).status);
    try testing.expectEqual(cl.Status.ok, (try n.write(file, 0, .unstable, "still")).status);
    try testing.expectEqual(cl.Status.ok, (try n.commit(file, 0, 0)).status);
    try testing.expectEqual(cl.Status.ok, (try n.read(file, 0, 5)).status);
    // The owner and group stay the daemon's: it's in no group 3999999999.
    try testing.expectEqual(cl.Status.perm, (try n.setattr(file, .{ .uid = writer.uid })).status);
    try testing.expectEqual(cl.Status.perm, (try n.setattr(file, .{ .gid = 3999999999 })).status);
    const other = try t.nfsAs(reader);
    try testing.expectEqual(cl.Status.acces, (try other.write(file, 0, .unstable, "skynet")).status);
    try testing.expectEqual(cl.Status.acces, (try other.setattr(file, .{ .mode = 0o666 })).status);
    try d.stop();
    try testing.expectEqualStrings("still", try r.read("share/locked"));
}

// docs/reference.md, Protocol, Write verifier: "the start time, so it
// changes at each start and clients resend UNSTABLE writes a restart may
// have lost"; and File handles: "they name a file without its path, so
// survive renames and restarts" (an export root's, everywhere).
test "the write verifier is constant within a run and changes at each start, and the root handle survives" {
    const r = try Run.init();
    defer r.deinit();
    const exported = try r.exportWith(try std.fmt.allocPrint(r.arena.allocator(), "writers={d}", .{writer.uid}));

    var first: [8]u8 = undefined;
    var root: cl.Fh = undefined;
    {
        var d = try Daemon.start(r, .{ .args = &.{exported} });
        defer d.deinit();
        errdefer d.showLog();
        var t = d.case();
        defer end(&t);
        root = try t.root(r.share);
        const n = try t.nfsAs(writer);
        const file = try make(n, root, "f");
        const w1 = try n.write(file, 0, .unstable, "one");
        try testing.expectEqual(cl.Status.ok, w1.status);
        const c1 = try n.commit(file, 0, 0);
        const w2 = try n.write(file, 3, .unstable, "two");
        try testing.expectEqual(cl.Status.ok, c1.status);
        try testing.expectEqualSlices(u8, &w1.verf, &c1.verf);
        try testing.expectEqualSlices(u8, &w1.verf, &w2.verf);
        first = w1.verf;
        try d.stop();
    }
    var d = try Daemon.start(r, .{ .args = &.{exported} });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    const n = try t.nfsAs(writer);
    // Not mounted again: the earlier run's handle.
    const file = try n.find(root, "f");
    const w = try n.write(file, 6, .unstable, "three");
    try testing.expectEqual(cl.Status.ok, w.status);
    const c = try n.commit(file, 0, 0);
    try testing.expectEqualSlices(u8, &w.verf, &c.verf);
    try testing.expect(!std.mem.eql(u8, &first, &w.verf));
    try d.stop();
    try testing.expectEqualStrings("onetwothree", try r.read("share/f"));
}

// docs/reference.md, CLI, Bad values: "... an export that doesn't parse or
// whose path doesn't resolve ... exits 2 naming it, without the
// synopsis"; and Exports, Checks.
test "a bad export exits 2, naming it, without the synopsis or binding a port" {
    const r = try Run.init();
    defer r.deinit();
    const missing = try r.path("missing");
    const cases = [_][]const u8{ missing, try r.exportWith("rw"), try r.exportWith("writers=1+znfsd-no-such-user") };
    for (cases) |arg| {
        var d = try Daemon.spawnOnly(r, .{ .args = &.{arg} });
        defer d.deinit();
        const e = try d.wait(10_000);
        const text = try d.logText();
        try testing.expectEqual(@as(?u8, 2), e.code);
        try testing.expect(std.mem.indexOf(u8, text, arg) != null);
        try testing.expect(std.mem.indexOf(u8, text, "usage") == null);
    }
    // A name no user has is named.
    const text = try std.fmt.allocPrint(r.arena.allocator(), "znfsd: {s}: no user is named znfsd-no-such-user\n", .{cases[2]});
    var d = try Daemon.spawnOnly(r, .{ .args = &.{cases[2]} });
    defer d.deinit();
    _ = try d.wait(10_000);
    try testing.expectEqualStrings(text, try d.logText());
}

// docs/reference.md, Identity and access, Default lists: "`writers` the
// daemon's user's UID (after `--run-as`) and `readers` empty, so an
// export is its user's alone"; and serve, Start: "`serve` logs each
// rule as resolved".
test "by default, an export is the daemon's own UID's alone, as its log says" {
    const r = try Run.init();
    defer r.deinit();
    try r.write("share/seed", "seed\n");
    const own = try daemonCred();
    var d = try Daemon.start(r, .{ .args = &.{try std.fmt.allocPrint(r.arena.allocator(), "{s}:insecure:127.0.0.1", .{r.share})} });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    const root = try t.root(r.share);
    const asked = cl.access.read | cl.access.lookup | cl.access.modify | cl.access.extend | cl.access.delete;
    {
        const n = try t.nfsAs(own);
        try testing.expectEqual(asked, try granted(n, root, asked));
        const seed = try n.find(root, "seed");
        try testing.expectEqual(cl.Status.ok, (try n.read(seed, 0, 5)).status);
        const made = try make(n, root, "made");
        try testing.expectEqual(cl.Status.ok, (try n.write(made, 0, .unstable, "made\n")).status);
        try testing.expectEqual(cl.Status.ok, (try n.commit(made, 0, 0)).status);
    }
    for ([_]cl.Cred{ writer, reader, stranger, .{ .uid = 0, .gid = 0 } }) |cred| {
        if (cred.uid == own.uid) continue;
        const n = try t.nfsAs(cred);
        try testing.expectEqual(@as(u32, 0), try granted(n, root, asked));
        try testing.expectEqual(cl.Status.acces, (try n.lookup(root, "seed")).status);
        try testing.expectEqual(cl.Status.acces, (try create(n, root, "skynet")).status);
    }
    try d.stop();
    try testing.expectEqualStrings("made\n", try r.read("share/made"));
    try testing.expectError(error.FileNotFound, r.read("share/skynet"));
    const log = try d.logText();
    const line = try std.fmt.allocPrint(r.arena.allocator(), "znfsd: {s} 127.0.0.1: writers {d}", .{ r.share, own.uid });
    try testing.expect(std.mem.indexOf(u8, log, line) != null);
    try testing.expect(std.mem.indexOf(u8, log, "; readers none; insecure\n") != null);
}

/// The `n`th fenced block (0-based) after `## Walkthrough` in the README,
/// without its fences.
fn walkthroughBlock(text: []const u8, n: usize) ![]const u8 {
    var at = (std.mem.indexOf(u8, text, "\n## Walkthrough\n") orelse return error.NoWalkthrough) + 1;
    const end_at = std.mem.indexOfPos(u8, text, at, "\n## ") orelse text.len;
    var i: usize = 0;
    while (true) : (i += 1) {
        const open = std.mem.indexOfPos(u8, text[0..end_at], at, "\n```") orelse return error.NoBlock;
        const start = (std.mem.indexOfScalarPos(u8, text, open + 1, '\n') orelse return error.NoBlock) + 1;
        const close = std.mem.indexOfPos(u8, text[0..end_at], start - 1, "\n```\n") orelse return error.NoBlock;
        if (i == n) return text[start .. close + 1];
        at = close + 4;
    }
}

// README.md, Walkthrough: step 1's command and the log it shows (unwrapped,
// for a share and user of the test's own), and step 4's "Ctrl-C on the
// server; `serve` ... exits 0". Mounting (step 2) needs a kernel client.
test "the README's walkthrough serves and logs as it shows, and Ctrl-C ends it with exit 0" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.arena.allocator();
    // Step 1: `znfsd serve FOLDER`; the README's folder becomes the share.
    var words = std.mem.tokenizeAny(u8, try walkthroughBlock(readme, 0), " \n");
    try testing.expectEqualStrings("znfsd", words.next() orelse "");
    try testing.expectEqualStrings("serve", words.next() orelse "");
    const folder = words.next() orelse return error.NoFolder;
    try testing.expectEqual(@as(?[]const u8, null), words.next());
    // Its log, with each wrapped line rejoined to the one before.
    var shown: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, try walkthroughBlock(readme, 1), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "  ")) {
            try shown.append(a, ' ');
            try shown.appendSlice(a, std.mem.trimStart(u8, line, " "));
        } else {
            if (shown.items.len > 0) try shown.append(a, '\n');
            try shown.appendSlice(a, line);
        }
    }
    try shown.append(a, '\n');
    // The README's user is `art`, UID 501, sharing `/Users/art/media`.
    const own = try daemonCred();
    const pw = std.c.getpwuid(own.uid) orelse return error.NoUserName;
    const user = try std.fmt.allocPrint(a, "{d} ({s})", .{ own.uid, std.mem.span(pw.name.?) });
    try testing.expectEqualStrings("~/media", folder);
    var want = try std.mem.replaceOwned(u8, a, shown.items, "/Users/art/media", r.share);
    want = try std.mem.replaceOwned(u8, a, want, "501 (art)", user);

    var d = try Daemon.start(r, .{ .args = &.{r.share} });
    defer d.deinit();
    errdefer d.showLog();
    try d.signal(.INT);
    try testing.expectEqual(@as(?u8, 0), (try d.wait(10_000)).code);
    // Its own lines, without a debug build's `debug(libnfsd)` ones.
    var logged: std.ArrayList(u8) = .empty;
    var got = std.mem.splitScalar(u8, try d.logText(), '\n');
    while (got.next()) |line| if (std.mem.startsWith(u8, line, "znfsd: ")) {
        try logged.appendSlice(a, line);
        try logged.append(a, '\n');
    };
    try testing.expectEqualStrings(want, logged.items);
}

// docs/reference.md, Identity and access, User names: "an ID of digits only is a
// UID, any other a name, looked up once, at start, ... and taken as that
// UID"; and serve, Start: "names beside their UIDs".
test "a user name in writers stands for its UID" {
    const r = try Run.init();
    defer r.deinit();
    // `nobody` is on every host: 65534 on Linux, 4294967294 on macOS.
    const pw = std.c.getpwnam("nobody") orelse return error.NoUserNobody;
    const named: cl.Cred = .{ .uid = pw.uid, .gid = pw.gid };
    const args = try std.fmt.allocPrint(r.arena.allocator(), "writers=nobody,readers={d}", .{reader.uid});
    var d = try Daemon.start(r, .{ .args = &.{try r.exportWith(args)} });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    const root = try t.root(r.share);
    {
        const n = try t.nfsAs(named);
        _ = try make(n, root, "by-nobody");
    }
    {
        const n = try t.nfsAs(reader);
        _ = try n.find(root, "by-nobody");
        try testing.expectEqual(cl.Status.acces, (try create(n, root, "skynet")).status);
    }
    // The daemon's own UID, no longer the default writer, is no one here.
    if (try daemonUid() != named.uid) {
        const n = try t.nfsAs(try daemonCred());
        try testing.expectEqual(cl.Status.acces, (try n.lookup(root, "by-nobody")).status);
    }
    try d.stop();
    const line = try std.fmt.allocPrint(r.arena.allocator(), "znfsd: {s} 127.0.0.1: writers {d} (nobody); readers {d}; insecure\n", .{ r.share, named.uid, reader.uid });
    try testing.expect(std.mem.indexOf(u8, try d.logText(), line) != null);
}

// docs/reference.md, Identity and access, UID lists: "or nothing (`readers=`) for
// none".
test "empty lists admit no one, not even the daemon's own UID" {
    const r = try Run.init();
    defer r.deinit();
    try r.write("share/seed", "seed\n");
    var d = try Daemon.start(r, .{ .args = &.{try r.exportWith("writers=,readers=")} });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    const root = try t.root(r.share);
    for ([_]cl.Cred{ try daemonCred(), writer, .{ .uid = 0, .gid = 0 } }) |cred| {
        const n = try t.nfsAs(cred);
        try testing.expectEqual(cl.Status.ok, (try n.getattr(root)).status);
        try testing.expectEqual(cl.Status.acces, (try n.lookup(root, "seed")).status);
        try testing.expectEqual(cl.Status.acces, (try create(n, root, "skynet")).status);
    }
    try d.stop();
    try testing.expect(std.mem.indexOf(u8, try d.logText(), ": writers none; readers none; insecure\n") != null);
}

// docs/reference.md, Identity and access, UID lists: "GIDs are ignored".
test "UID lists ignore GIDs: a listed GID admits no one, and a writer's GID doesn't matter" {
    const r = try Run.init();
    defer r.deinit();
    try r.write("share/seed", "seed\n");
    const uids = try std.fmt.allocPrint(r.arena.allocator(), "writers={d},readers={d}", .{ writer.uid, reader.uid });
    var d = try Daemon.start(r, .{ .args = &.{try r.exportWith(uids)} });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    const root = try t.root(r.share);
    const asked = cl.access.read | cl.access.lookup | cl.access.modify | cl.access.extend | cl.access.delete;
    // A stranger whose GID and groups are the listed IDs.
    {
        const n = try t.nfsAs(.{ .uid = stranger.uid, .gid = writer.uid, .gids = &.{ writer.uid, reader.uid } });
        try testing.expectEqual(@as(u32, 0), try granted(n, root, asked));
        try testing.expectEqual(cl.Status.acces, (try n.lookup(root, "seed")).status);
        try testing.expectEqual(cl.Status.acces, (try create(n, root, "skynet")).status);
    }
    // The writer and reader with a stranger's GID and no groups.
    {
        const n = try t.nfsAs(.{ .uid = writer.uid, .gid = stranger.gid });
        try testing.expectEqual(asked, try granted(n, root, asked));
        _ = try make(n, root, "made");
    }
    {
        const n = try t.nfsAs(.{ .uid = reader.uid, .gid = stranger.gid });
        try testing.expectEqual(cl.access.read | cl.access.lookup, try granted(n, root, asked));
        _ = try n.find(root, "seed");
    }
    try d.stop();
    try testing.expectError(error.FileNotFound, r.read("share/skynet"));
}

/// The names in `dir`, sorted.
fn names(r: *Run, dir: []const u8) ![]const []const u8 {
    const a = r.arena.allocator();
    var d = try Io.Dir.cwd().openDir(r.io, dir, .{ .iterate = true });
    defer d.close(r.io);
    var list: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(r.io)) |entry| try list.append(a, try a.dupe(u8, entry.name));
    std.mem.sort([]const u8, list.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    return list.items;
}

// docs/reference.md, Files, Storage: "none: no config, state, lock, or
// socket file; mount records and paths live in memory".
test "serve writes no file: none where it starts, in its HOME or TMPDIR, or beside its export" {
    const r = try Run.init();
    defer r.deinit();
    const home = try r.path("home");
    try Io.Dir.cwd().createDir(r.io, home, .default_dir);
    var d = try Daemon.start(r, .{ .args = &.{try r.exportWith("writers=*")}, .home = home });
    defer d.deinit();
    errdefer d.showLog();
    {
        var t = d.case();
        defer end(&t);
        const m = try t.mount();
        try testing.expectEqual(cl.MountStatus.ok, (try m.mnt(r.share)).status);
        const root = try t.root(r.share);
        const n = try t.nfsAs(writer);
        const made = try make(n, root, "made");
        try testing.expectEqual(cl.Status.ok, (try n.write(made, 0, .unstable, "made\n")).status);
        try testing.expectEqual(cl.Status.ok, (try n.commit(made, 0, 0)).status);
        try m.umnt(r.share);
    }
    try d.stop();
    try testing.expectEqual(@as(usize, 0), (try names(r, home)).len);
    const share = try names(r, r.share);
    try testing.expectEqual(@as(usize, 1), share.len);
    try testing.expectEqualStrings("made", share[0]);
    // Beside the share: the home and the log the test made.
    const run = try names(r, r.dir);
    try testing.expectEqual(@as(usize, 3), run.len);
    try testing.expectEqualStrings("home", run[0]);
    try testing.expectEqualStrings(std.fs.path.basename(d.log), run[1]);
    try testing.expectEqualStrings("share", run[2]);
}

// docs/reference.md, Portmapper, `portmap`: "until SIGINT or SIGTERM,
// exiting 0"; CLI, Stopping: "SIGHUP is ignored".
test "portmap ignores SIGHUP, and ends with exit 0 on SIGINT and SIGTERM" {
    const r = try Run.init();
    defer r.deinit();
    for ([_]std.posix.SIG{ .INT, .TERM }) |sig| {
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            const port = try sparePort(r.io, &.{});
            var d = try spawnPortmap(r, port, &.{}, .{});
            defer d.deinit();
            if (!try d.listensWithin(port)) {
                if (attempt < 4) continue;
                d.showLog();
                return error.PortmapDidNotStart;
            }
            for (0..3) |_| try d.signal(.HUP);
            try r.io.sleep(.fromMilliseconds(300), .awake);
            try testing.expect(try d.running());
            try testing.expect(listening(r.io, port));
            try d.signal(sig);
            const e = try d.wait(10_000);
            // Another run's portmap may have answered at the port first,
            // so this one exits finding it taken.
            const text = try d.logText();
            const lost = std.mem.indexOf(u8, text, "is in use") != null or std.mem.indexOf(u8, text, "already answers") != null;
            if (e.code != 0 and lost and attempt < 4) continue;
            try testing.expectEqual(@as(?u8, 0), e.code);
            break;
        }
    }
}

// docs/reference.md, CLI, Limit: "`serve` and `portmap` started with SIGINT
// ignored ... keep it ignored ..., so SIGINT doesn't stop them; SIGTERM
// does".
test "portmap started with SIGINT ignored keeps serving on SIGINT, and SIGTERM ends it with exit 0" {
    const r = try Run.init();
    defer r.deinit();
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        const port = try sparePort(r.io, &.{});
        var d = try spawnPortmap(r, port, &.{}, .{ .ignore_sigint = true });
        defer d.deinit();
        if (!try d.listensWithin(port)) {
            if (attempt < 4) continue;
            d.showLog();
            return error.PortmapDidNotStart;
        }
        for (0..3) |_| try d.signal(.INT);
        try r.io.sleep(.fromMilliseconds(300), .awake);
        if (!try d.running()) {
            // Another run's portmap may have answered at the port first.
            const text = try d.logText();
            const lost = std.mem.indexOf(u8, text, "is in use") != null or std.mem.indexOf(u8, text, "already answers") != null;
            if (lost and attempt < 4) continue;
            d.showLog();
        }
        try testing.expect(try d.running());
        try testing.expect(listening(r.io, port));
        try d.stop();
        break;
    }
}

// docs/reference.md, Resource limits, TCP connections: "up to 1024 in all, half
// the descriptor limit (raised to its hard limit at start)".
test "connections are capped at half the descriptor limit, and serving resumes once they close" {
    const r = try Run.init();
    defer r.deinit();
    const limit = 64;
    var d = try Daemon.start(r, .{ .args = &.{try r.exportWith("readers=*")}, .nofile = limit });
    defer d.deinit();
    errdefer d.showLog();

    var conns: std.ArrayList(*cl.Conn) = .empty;
    defer {
        for (conns.items) |c| c.deinit();
        conns.deinit(testing.allocator);
    }
    // Past the cap, a connection is accepted and closed at once; fewer
    // than the cap's descriptors are left past it, so none run out.
    var served: usize = 0;
    for (0..limit / 2 + 8) |_| {
        const c = try d.connect(.nfs, null, reply_timeout_ms);
        try conns.append(testing.allocator, c);
        const reply = c.call(0, "") catch continue;
        defer reply.deinit();
        if (reply.outcome == .success) served += 1;
    }
    try testing.expectEqual(@as(usize, limit / 2), served);

    for (conns.items) |c| c.deinit();
    conns.clearRetainingCapacity();
    try testing.expect(try d.answersAgain());
    try d.stop();
}

/// `znfsd portmap` on a spare port, as `child` says, accepting
/// connections; retried if another process takes the port first.
fn startSparePortmap(r: *Run, child: Child) !struct { d: Daemon, port: u16 } {
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        const port = try sparePort(r.io, &.{});
        var d = try spawnPortmap(r, port, &.{}, child);
        if (try d.listensWithin(port)) return .{ .d = d, .port = port };
        d.deinit();
        if (attempt >= 4) {
            d.showLog();
            return error.PortmapDidNotStart;
        }
    }
}

/// A TCP connection to the portmapper at 127.0.0.1:`port`.
fn portmapConn(r: *Run, port: u16) !*cl.Conn {
    return cl.Conn.connect(testing.allocator, r.io, .{ .ip4 = .loopback(port) }, .nfs, null, reply_timeout_ms, "process test");
}

/// Whether the portmapper answers NULL on `c`.
fn portmapAnswers(c: *cl.Conn) bool {
    const reply = c.callRaw(100000, 2, 0, null, "") catch return false;
    defer reply.deinit();
    return reply.outcome == .success;
}

// docs/reference.md, Portmapper, `portmap` calls: "TCP limited as the
// daemon's"; and Resource limits, Wire bounds: "TCP records at most ...
// (`znfsd portmap`'s 64 KiB)".
test "portmap takes TCP records up to 64 KiB, closing a connection sending a longer one" {
    const r = try Run.init();
    defer r.deinit();
    var pm = try startSparePortmap(r, .{});
    defer pm.d.deinit();
    errdefer pm.d.showLog();
    // A NULL call of 64 KiB in all, its header 40 bytes with AUTH_NONE,
    // gets a reply (its arguments ignored or refused).
    {
        const c = try portmapConn(r, pm.port);
        defer c.deinit();
        const args = try r.arena.allocator().alloc(u8, 64 * 1024 - 40);
        @memset(args, 0);
        const reply = try c.callRaw(100000, 2, 0, null, args);
        reply.deinit();
        try testing.expect(portmapAnswers(c));
    }
    // One byte more closes the connection, before the record arrives.
    {
        const c = try portmapConn(r, pm.port);
        defer c.deinit();
        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u32, &hdr, 0x8000_0000 | (64 * 1024 + 1), .big);
        try c.sendBytes(&hdr);
        try testing.expect(c.closedWithin(5000));
    }
    const c = try portmapConn(r, pm.port);
    defer c.deinit();
    try testing.expect(portmapAnswers(c));
    try pm.d.stop();
}

// docs/reference.md, Portmapper, `portmap` calls: "TCP limited as the
// daemon's"; and Resource limits, TCP connections: "half the descriptor
// limit".
test "portmap caps connections at half the descriptor limit, and serves again once they close" {
    const r = try Run.init();
    defer r.deinit();
    const limit = 64;
    var pm = try startSparePortmap(r, .{ .nofile = limit });
    defer pm.d.deinit();
    errdefer pm.d.showLog();
    var conns: std.ArrayList(*cl.Conn) = .empty;
    defer {
        for (conns.items) |c| c.deinit();
        conns.deinit(testing.allocator);
    }
    var served: usize = 0;
    for (0..limit / 2 + 8) |_| {
        const c = try portmapConn(r, pm.port);
        try conns.append(testing.allocator, c);
        if (portmapAnswers(c)) served += 1;
    }
    try testing.expectEqual(@as(usize, limit / 2), served);
    for (conns.items) |c| c.deinit();
    conns.clearRetainingCapacity();
    for (0..50) |_| {
        const c = try portmapConn(r, pm.port);
        defer c.deinit();
        if (portmapAnswers(c)) break;
        try r.io.sleep(.fromMilliseconds(100), .awake);
    } else return error.PortmapDidNotAnswerAgain;
    try pm.d.stop();
}

// docs/reference.md, Resource limits, TCP connections: "accepting backs off
// while descriptors run out".
test "accepting backs off while descriptors run out, and resumes once they free" {
    const r = try Run.init();
    defer r.deinit();
    // So low that the daemon's own descriptors (standard streams and
    // listeners) hold over half, and accepting runs out before the cap at
    // half is reached.
    const limit = 8;
    var d = try Daemon.start(r, .{ .args = &.{try r.exportWith("readers=*")}, .nofile = limit });
    defer d.deinit();
    errdefer d.showLog();

    var conns: std.ArrayList(*cl.Conn) = .empty;
    defer {
        for (conns.items) |c| c.deinit();
        conns.deinit(testing.allocator);
    }
    // Served until descriptors run out, before the cap.
    var served: usize = 0;
    while (served < limit) {
        const c = try d.connect(.nfs, null, 300);
        try conns.append(testing.allocator, c);
        const reply = c.call(0, "") catch break;
        defer reply.deinit();
        try testing.expect(reply.outcome == .success);
        served += 1;
    }
    try testing.expect(served > 0);
    try testing.expect(served < limit / 2);

    // Connections the kernel completes but znfsd can't accept wait in its
    // backlog: on Linux until accepted; on macOS, each failed accept
    // resets one. So spinning on accept would burn CPU on Linux, and
    // reset every one at once on macOS; backing off (10 ms, doubling to
    // 1 s), znfsd tries a few times in the seconds this holds them.
    const queued = 40;
    const first = conns.items.len;
    for (0..queued) |_| try conns.append(testing.allocator, try d.connect(.nfs, null, 300));
    try r.io.sleep(.fromMilliseconds(500), .awake);
    var reset: usize = 0;
    for (conns.items[first..]) |c| {
        if (c.closedWithin(1)) reset += 1;
    }
    try testing.expect(reset < queued / 2);
    try r.io.sleep(.fromSeconds(1), .awake);
    try testing.expect(try d.running());

    for (conns.items) |c| c.deinit();
    conns.clearRetainingCapacity();
    try testing.expect(try d.answersAgain());
    try d.stop();
    const log = try d.logText();
    try testing.expect(std.mem.indexOf(u8, log, "backing off") != null);
    // None was refused by the cap, which isn't what this checks.
    try testing.expect(std.mem.indexOf(u8, log, "TooManyConnections") == null);
    // Debug builds log every call, so allow well under the time held.
    try testing.expect(d.exit.?.cpu_us < 1_000_000);
}

// docs/reference.md, Portmapper, No portmapper: "finding none,
// `serve` warns, naming the system's `rpcbind`, `znfsd portmap`, and
// `--no-portmap`, and serves unregistered".
test "serve with no portmapper warns, naming rpcbind, znfsd portmap, and --no-portmap, and serves" {
    // Only where nothing answers at 127.0.0.1:111: never on macOS, whose
    // rpcbind starts on demand and no test may register with; and not
    // where a portmapper runs, which serve would register with.
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    const r = try Run.init();
    defer r.deinit();
    if (listening(r.io, 111)) return error.SkipZigTest;
    var d = try Daemon.start(r, .{ .no_portmap = false, .args = &.{try r.exportWith("readers=*")} });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    try testing.expectEqual(cl.MountStatus.ok, try mntStatus(&t, r.share));
    try d.stop();
    const text = try d.logText();
    for ([_][]const u8{ "no portmapper answers at 127.0.0.1:111", "unregistered", "rpcbind", "znfsd portmap", "--no-portmap" }) |word| {
        try testing.expect(std.mem.indexOf(u8, text, word) != null);
    }
}

// docs/reference.md, Exports, No exports: "`serve` given none runs, logging that
// it exports nothing, and answers every MNT ACCES".
test "serve with no exports runs, refusing every MNT, as its log says" {
    const r = try Run.init();
    defer r.deinit();
    var d = try Daemon.start(r, .{});
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    for ([_][]const u8{ r.share, "/" }) |path| try testing.expectEqual(cl.MountStatus.acces, try mntStatus(&t, path));
    try d.stop();
    try testing.expect(std.mem.indexOf(u8, try d.logText(), "znfsd: exporting nothing, so every MNT is refused\n") != null);
}

// docs/reference.md, Identity and access, AUTH_NONE: "served as UID 65534 and GID
// 65534 (`nobody`) ..., so admitted where a list holds 65534 or `*`".
test "AUTH_NONE is 65534: a writer where writers list it, a stranger elsewhere" {
    const r = try Run.init();
    defer r.deinit();
    const open_dir = try r.path("open");
    try Io.Dir.cwd().createDir(r.io, open_dir, .default_dir);
    if (isRoot()) {
        if (std.c.chmod(try r.arena.allocator().dupeSentinel(u8, open_dir, 0), 0o777) != 0) return error.ChmodFailed;
    }
    const open_export = try std.fmt.allocPrint(r.arena.allocator(), "{s}:insecure,writers=65534:127.0.0.1", .{open_dir});
    // Lists without 65534, which is the daemon's own UID where it runs as
    // `nobody`, and so would be the default writer.
    var d = try Daemon.start(r, .{ .args = &.{ try r.exportWith("writers=1001,readers=1002"), open_export } });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    const share = try t.root(r.share);
    const open = try t.root(open_dir);
    const n = try t.nfsAs(null);
    try testing.expectEqual(cl.Status.ok, (try n.getattr(share)).status);
    try testing.expectEqual(cl.Status.acces, (try n.lookup(share, "seed")).status);
    _ = try make(n, open, "by-nobody");
    try d.stop();
}

// docs/reference.md, CLI, Exit status: "1 on failure (a port taken, ...)".
test "serve exits 1 on a taken port, naming it" {
    const r = try Run.init();
    defer r.deinit();
    // Taken for TCP, as NFS listens over TCP alone.
    const port = try sparePort(r.io, &.{});
    const at: net.IpAddress = .{ .ip4 = .loopback(port) };
    var taken = try at.listen(r.io, .{});
    defer taken.deinit(r.io);
    var d = try Daemon.spawnOnly(r, .{ .nfs_port = port, .args = &.{try r.exportWith("")} });
    defer d.deinit();
    errdefer d.showLog();
    try testing.expectEqual(@as(?u8, 1), (try d.wait(10_000)).code);
    const want = try std.fmt.allocPrint(r.arena.allocator(), "znfsd: nfs: 127.0.0.1:{d} is in use\n", .{port});
    try testing.expect(std.mem.indexOf(u8, try d.logText(), want) != null);
}

// docs/reference.md, Portmapper, `portmap` exits 1: "if a port is
// taken".
test "portmap exits 1 on a taken port, naming it" {
    const r = try Run.init();
    defer r.deinit();
    // Taken for UDP alone, by a socket that answers nothing, so the probe
    // finds no portmapper there.
    const port = try sparePort(r.io, &.{});
    const at: net.IpAddress = .{ .ip4 = .loopback(port) };
    const taken = try at.bind(r.io, .{ .mode = .dgram, .protocol = .udp });
    defer taken.close(r.io);
    var d = try spawnPortmap(r, port, &.{}, .{});
    defer d.deinit();
    errdefer d.showLog();
    try testing.expectEqual(@as(?u8, 1), (try d.wait(10_000)).code);
    const want = try std.fmt.allocPrint(r.arena.allocator(), "127.0.0.1:{d} is in use\n", .{port});
    try testing.expect(std.mem.indexOf(u8, try d.logText(), want) != null);
}

// ---------------------------------------------------------------- root cases
//
// Cases needing root, run only where root can't reach anything shared:
// on Linux, as root, opted in with ZNFSD_PROCESS_ROOT=1 (which CI's
// containers and DEVELOPMENT.md's container command set, and nothing on
// a shared host should), and only while nothing answers at
// 127.0.0.1:111. There they run `znfsd portmap` on port 111. Never on
// macOS, whose rpcbind and fixed ports are the host's.

/// Whether the reason root cases skip has been printed, once per run.
var root_skip_said = false;

/// Skips unless this is a throwaway root environment. Opted in, it says
/// why once; not opted in, it skips quietly, as `zig build` shows a
/// passing test's output as a failed command's.
fn requireIsolatedRoot(io: Io) error{SkipZigTest}!void {
    const opted = std.mem.eql(u8, testing.environ.getPosix("ZNFSD_PROCESS_ROOT") orelse "", "1");
    const why: ?[]const u8 = why: {
        if (!opted) break :why null;
        if (builtin.os.tag != .linux) break :why "they run only on Linux";
        if (!isRoot()) break :why "not root";
        if (listening(io, 111)) break :why "a portmapper answers at 127.0.0.1:111";
        return;
    };
    if (why) |reason| if (!root_skip_said) std.debug.print("process tests: root cases skipped: {s}\n", .{reason});
    root_skip_said = true;
    return error.SkipZigTest;
}

/// `znfsd portmap` on 127.0.0.1:111, with `args` after the command,
/// running once it accepts connections.
fn startPortmap(r: *Run, args: []const []const u8) !Daemon {
    var d = try spawnPortmap(r, 111, args, .{});
    errdefer d.deinit();
    if (try d.listensWithin(111)) return d;
    d.showLog();
    return error.PortmapDidNotStart;
}

/// GETPORT over TCP from the portmapper at 127.0.0.1:111: `prog`'s TCP
/// port, 0 if unregistered.
fn getport(r: *Run, prog: u32, vers: u32) !u32 {
    const c = try cl.Conn.connect(testing.allocator, r.io, .{ .ip4 = .loopback(111) }, .nfs, null, reply_timeout_ms, "process test");
    defer c.deinit();
    var args: cl.Args = .init(testing.allocator);
    defer args.deinit();
    for ([_]u32{ prog, vers, 6, 0 }) |w| try args.u32_(w);
    const reply = try c.callRaw(100000, 2, 3, null, args.bytes());
    defer reply.deinit();
    if (reply.outcome != .success) return error.RpcFailed;
    var dec = reply.decoder();
    return dec.u32_();
}

/// UNSET of `prog` `vers` over TCP at the portmapper at 127.0.0.1:111,
/// from a port the kernel picks, which isn't reserved (Linux's ephemeral
/// range starts above 1024); whether it answered true.
fn unset(r: *Run, prog: u32, vers: u32) !bool {
    const c = try cl.Conn.connect(testing.allocator, r.io, .{ .ip4 = .loopback(111) }, .nfs, null, reply_timeout_ms, "process test");
    defer c.deinit();
    var args: cl.Args = .init(testing.allocator);
    defer args.deinit();
    for ([_]u32{ prog, vers, 6, 0 }) |w| try args.u32_(w);
    const reply = try c.callRaw(100000, 2, 2, null, args.bytes());
    defer reply.deinit();
    if (reply.outcome != .success) return error.RpcFailed;
    var dec = reply.decoder();
    return try dec.u32_() != 0;
}

// docs/reference.md, serve, Not root: "started as root without
// `--run-as USER`, it exits 2 before binding anything, saying to run it as
// the exports' owner ... or give `--run-as`"; and `--run-as USER`: "a USER
// whose UID is 0 (root, or another name for it) exits 2, naming the
// argument".
test "root: serve refuses root, without --run-as and with --run-as root, exiting 2 before binding" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    const share = try std.fmt.allocPrint(r.arena.allocator(), "{s}:insecure:127.0.0.1", .{r.share});
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{share}, "znfsd: serve won't run as root; run it as the user who owns the exports (systemd's User=, launchd's UserName), or give --run-as USER\n" },
        .{ &.{ "--run-as", "root", share }, "znfsd: --run-as root: that user is root\n" },
    };
    for (cases) |c| {
        var d = try Daemon.spawnOnly(r, .{ .as_root = true, .args = c[0] });
        defer d.deinit();
        try testing.expectEqual(@as(?u8, 2), (try d.wait(10_000)).code);
        // Refused before any rule is logged or any port bound.
        try testing.expectEqualStrings(c[1], try d.logText());
    }
}

// docs/reference.md, serve, Root kept otherwise: "started as another
// user, `serve` exits 2 likewise, before binding anything, if its real
// UID is 0 ... or if on Linux it holds any permitted capability but
// `CAP_DAC_READ_SEARCH`".
test "root: serve refuses a real UID of 0 and capabilities but CAP_DAC_READ_SEARCH, and serves with that one" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    const share = try std.fmt.allocPrint(r.arena.allocator(), "{s}:insecure:127.0.0.1", .{r.share});
    const cap_chown = 1 << 0;
    const cap_dac_read_search = 1 << 2;
    const cases = [_]struct { Keep, []const u8 }{
        .{ .{ .real_root = true }, "znfsd: serve won't run with a real or saved UID of 0, from which root could be taken back; start it as the user who owns the exports alone, or as root with --run-as USER\n" },
        .{ .{ .ambient = cap_chown }, "znfsd: serve won't run with capabilities but CAP_DAC_READ_SEARCH, as writers could use them; grant that one alone (systemd's AmbientCapabilities=), or none\n" },
        .{ .{ .ambient = cap_chown | cap_dac_read_search }, "znfsd: serve won't run with capabilities but CAP_DAC_READ_SEARCH, as writers could use them; grant that one alone (systemd's AmbientCapabilities=), or none\n" },
    };
    for (cases) |c| {
        var d = try Daemon.spawnOnly(r, .{ .keep = c[0], .args = &.{share} });
        defer d.deinit();
        try testing.expectEqual(@as(?u8, 2), (try d.wait(10_000)).code);
        // Refused before any rule is logged or any port bound.
        try testing.expectEqualStrings(c[1], try d.logText());
    }
    // CAP_DAC_READ_SEARCH alone, as docs/guide.md's systemd unit grants it.
    var d = try Daemon.start(r, .{ .keep = .{ .ambient = cap_dac_read_search }, .args = &.{share} });
    defer d.deinit();
    errdefer d.showLog();
    try testing.expectEqual(cap_dac_read_search, (try Ids.of(r, d.pid)).cap_prm);
    // Permitted, but effective in no thread (docs/reference.md, File
    // handles, Capability in use).
    for (try Ids.tasks(r, d.pid)) |task| {
        try testing.expectEqual(cap_dac_read_search, task.cap_prm);
        try testing.expectEqual(@as(u64, 0), task.cap_eff);
    }
    try d.stop();
}

// docs/reference.md, Portmapper, `portmap` never serves as root: "started
// as another user, it exits 2 before binding anything if its real UID ...
// is 0".
test "root: portmap refuses a real UID of 0, exiting 2 before binding" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    const port = try sparePort(r.io, &.{});
    var d = try spawnPortmap(r, port, &.{}, .{ .user = try nobody(), .keep = .{ .real_root = true } });
    defer d.deinit();
    try testing.expectEqual(@as(?u8, 2), (try d.wait(10_000)).code);
    try testing.expectEqualStrings("znfsd: portmap won't run with a real or saved UID of 0, from which root could be taken back; start it as its user alone, or as root\n", try d.logText());
}

// docs/reference.md, Portmapper, Registration: "`serve` registers NFS
// and MOUNT"; and CLI, Stopping: "exiting 0, `serve` once it has
// unregistered".
test "root: serve registers NFS and MOUNT alone, and unregisters as it stops" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    var pm = try startPortmap(r, &.{});
    defer pm.deinit();
    errdefer pm.showLog();
    var d = try Daemon.start(r, .{ .no_portmap = false, .args = &.{try r.exportWith("readers=*")} });
    defer d.deinit();
    errdefer d.showLog();
    try testing.expectEqual(@as(u32, d.env.?.ports.nfs), try getport(r, 100003, 3));
    try testing.expectEqual(@as(u32, d.env.?.ports.mount), try getport(r, 100005, 3));
    // No NLM or NSM.
    try testing.expectEqual(@as(u32, 0), try getport(r, 100021, 4));
    try testing.expectEqual(@as(u32, 0), try getport(r, 100024, 1));
    try d.stop();
    try testing.expectEqual(@as(u32, 0), try getport(r, 100003, 3));
    try testing.expectEqual(@as(u32, 0), try getport(r, 100005, 3));
    try pm.stop();
}

// docs/reference.md, Portmapper, Multiple instances: "only one per host
// registers"; and CLI, Exit status: "1 on failure (... a registration
// refused ...)".
test "root: a second serve, finding NFS and MOUNT registered, exits 1, naming one, and leaves the first's registrations" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    var pm = try startPortmap(r, &.{});
    defer pm.deinit();
    errdefer pm.showLog();
    var first = try Daemon.start(r, .{ .no_portmap = false, .args = &.{try r.exportWith("readers=*")} });
    defer first.deinit();
    errdefer first.showLog();
    var second = try Daemon.spawnOnly(r, .{ .no_portmap = false, .args = &.{try r.exportWith("readers=*")} });
    defer second.deinit();
    errdefer second.showLog();
    try testing.expectEqual(@as(?u8, 1), (try second.wait(10_000)).code);
    // MOUNT's or NFS's, whichever it registers first.
    const log = try second.logText();
    const a = r.arena.allocator();
    const nfs = try std.fmt.allocPrint(a, "znfsd: program 100003 version 3 is already registered, on port {d}\n", .{first.env.?.ports.nfs});
    const mount = try std.fmt.allocPrint(a, " is already registered, on port {d}\n", .{first.env.?.ports.mount});
    try testing.expect(std.mem.indexOf(u8, log, nfs) != null or std.mem.indexOf(u8, log, "znfsd: program 100005 version ") != null and std.mem.indexOf(u8, log, mount) != null);
    try testing.expectEqual(@as(u32, first.env.?.ports.nfs), try getport(r, 100003, 3));
    try testing.expectEqual(@as(u32, first.env.?.ports.mount), try getport(r, 100005, 3));
    try testing.expect(first.answers(.nfs));
    try first.stop();
    try pm.stop();
}

// docs/reference.md, serve, `--run-as USER`: "as root, `serve` binds
// every port, then takes USER's UID, primary GID, and supplementary groups
// for good, before serving anything, keeping no capability"; Identity and
// access, Default lists: "`writers` the daemon's user's UID (after
// `--run-as`)"; and Portmapper, Registration.
test "root: serve --run-as drops root once bound, serves as its user, and unregisters" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    const user = try nobody();
    var pm = try startPortmap(r, &.{});
    defer pm.deinit();
    errdefer pm.showLog();
    var d = try Daemon.start(r, .{ .as_root = true, .no_portmap = false, .args = &.{ "--run-as", "nobody", try std.fmt.allocPrint(r.arena.allocator(), "{s}:insecure:127.0.0.1", .{r.share}) } });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    // It answers only once root is dropped, in every thread.
    for (try Ids.tasks(r, d.pid)) |ids| {
        try testing.expectEqual(@as([4]u32, @splat(user.uid)), ids.uids);
        try testing.expectEqual(@as([4]u32, @splat(user.gid)), ids.gids);
        for (ids.groups) |g| try testing.expect(g != 0);
        try testing.expectEqual(@as(u64, 0), ids.cap_prm);
        try testing.expectEqual(@as(u64, 0), ids.cap_eff);
    }
    try testing.expectEqual(@as(u32, d.env.?.ports.nfs), try getport(r, 100003, 3));

    // The default writer is nobody, whose files these are.
    const root = try t.root(r.share);
    {
        const n = try t.nfsAs(.{ .uid = user.uid, .gid = user.gid });
        _ = try make(n, root, "made");
    }
    {
        const n = try t.nfsAs(.{ .uid = 0, .gid = 0 });
        try testing.expectEqual(cl.Status.acces, (try create(n, root, "skynet")).status);
    }
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        const made = try std.fmt.allocPrintSentinel(r.arena.allocator(), "{s}/made", .{r.share}, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.statx(linux.AT.FDCWD, made, 0, .{ .UID = true }, &st)));
        try testing.expectEqual(user.uid, st.uid);
    }

    // Registered as root, from a reserved port, so an UNSET from an
    // unreserved one is refused and changes nothing; unregistered after.
    try testing.expect(!try unset(r, 100003, 3));
    try testing.expectEqual(@as(u32, d.env.?.ports.nfs), try getport(r, 100003, 3));
    try d.stop();
    try testing.expectEqual(@as(u32, 0), try getport(r, 100003, 3));
    try testing.expectEqual(@as(u32, 0), try getport(r, 100005, 3));
    const line = try std.fmt.allocPrint(r.arena.allocator(), ": writers {d} (nobody); readers none; insecure\n", .{user.uid});
    try testing.expect(std.mem.indexOf(u8, try d.logText(), line) != null);
    try pm.stop();
}

// docs/reference.md, serve, `--run-as USER`: "takes USER's UID,
// primary GID, and supplementary groups for good", GID 0 included.
test "root: serve --run-as a user whose group is root's drops root and serves" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    // Alpine's and Fedora's `sync` (UID 5, GID 0); skipped where it's
    // missing or otherwise.
    const pw = std.c.getpwnam("sync") orelse return error.SkipZigTest;
    if (pw.uid == 0 or pw.gid != 0) return error.SkipZigTest;
    var d = try Daemon.start(r, .{ .as_root = true, .args = &.{ "--run-as", "sync", try std.fmt.allocPrint(r.arena.allocator(), "{s}:insecure:127.0.0.1", .{r.share}) } });
    defer d.deinit();
    errdefer d.showLog();
    var t = d.case();
    defer end(&t);
    for (try Ids.tasks(r, d.pid)) |ids| {
        try testing.expectEqual(@as([4]u32, @splat(pw.uid)), ids.uids);
        try testing.expectEqual(@as([4]u32, @splat(0)), ids.gids);
        try testing.expectEqual(@as(u64, 0), ids.cap_prm);
        try testing.expectEqual(@as(u64, 0), ids.cap_eff);
    }
    const root = try t.root(r.share);
    const n = try t.nfsAs(.{ .uid = pw.uid, .gid = 0 });
    _ = try make(n, root, "made");
    try d.stop();
}

// docs/reference.md, Portmapper, `portmap --run-as USER`: "as root,
// once bound, takes USER's UID, primary GID, and supplementary groups
// for good, keeping no capability and giving USER nothing more"; and
// `portmap` never serves as root: "started as root without `--run-as`,
// it runs as `nobody`".
test "root: portmap --run-as, or as root without it, drops root once bound, and still serves" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    const user = try nobody();
    for ([_][]const []const u8{ &.{ "--run-as", "nobody" }, &.{} }) |args| {
        var pm = try startPortmap(r, args);
        defer pm.deinit();
        errdefer pm.showLog();
        // Bound before it drops root, so it may still be root at first.
        var ids = try Ids.of(r, pm.pid);
        for (0..40) |_| {
            if (ids.all(user)) break;
            try r.io.sleep(.fromMilliseconds(50), .awake);
            ids = try Ids.of(r, pm.pid);
        }
        try testing.expect(ids.all(user));
        // In every thread, with no capability.
        for (try Ids.tasks(r, pm.pid)) |task| {
            try testing.expectEqual(@as([4]u32, @splat(user.uid)), task.uids);
            try testing.expectEqual(@as([4]u32, @splat(user.gid)), task.gids);
            for (task.groups) |g| try testing.expect(g != 0);
            try testing.expectEqual(@as(u64, 0), task.cap_prm);
            try testing.expectEqual(@as(u64, 0), task.cap_eff);
        }

        // It still answers on port 111, which it bound as root, and maps
        // itself.
        try testing.expectEqual(@as(u32, 111), try getport(r, 100000, 2));
        try pm.stop();
    }
}

/// A process's or thread's real, effective, saved, and file-system IDs,
/// its supplementary groups, and its permitted and effective
/// capabilities, from /proc/PID/status.
const Ids = struct {
    uids: [4]u32,
    gids: [4]u32,
    groups: []const u32,
    cap_prm: u64 = 0,
    cap_eff: u64 = 0,

    fn of(r: *Run, pid: std.c.pid_t) !Ids {
        return read(r, try std.fmt.allocPrint(r.arena.allocator(), "/proc/{d}/status", .{pid}));
    }

    /// Each of the process's threads', as IDs are per thread in Linux's
    /// kernel, and libc changes them in every one.
    fn tasks(r: *Run, pid: std.c.pid_t) ![]const Ids {
        const a = r.arena.allocator();
        const dir_path = try std.fmt.allocPrint(a, "/proc/{d}/task", .{pid});
        var dir = try Io.Dir.cwd().openDir(r.io, dir_path, .{ .iterate = true });
        defer dir.close(r.io);
        var list: std.ArrayList(Ids) = .empty;
        var it = dir.iterate();
        while (try it.next(r.io)) |entry| {
            try list.append(a, try read(r, try std.fmt.allocPrint(a, "{s}/{s}/status", .{ dir_path, entry.name })));
        }
        if (list.items.len == 0) return error.NoTasks;
        return list.items;
    }

    fn read(r: *Run, status_path: []const u8) !Ids {
        const a = r.arena.allocator();
        // Read to its end, as /proc reports a size of 0.
        const fd = std.c.open(try a.dupeSentinel(u8, status_path, 0), .{ .CLOEXEC = true }, @as(std.c.mode_t, 0));
        if (fd < 0) return error.NoStatus;
        defer _ = std.c.close(fd);
        const buf = try a.alloc(u8, 1 << 16);
        var len: usize = 0;
        while (len < buf.len) {
            const n = std.c.read(fd, buf[len..].ptr, buf.len - len);
            if (n < 0) return error.NoStatus;
            if (n == 0) break;
            len += @intCast(n);
        }
        const text = buf[0..len];
        var ids: Ids = .{ .uids = undefined, .gids = undefined, .groups = &.{} };
        var seen: u2 = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const key = line[0..colon];
            var words = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t");
            if (std.mem.eql(u8, key, "Uid") or std.mem.eql(u8, key, "Gid")) {
                const into = if (key[0] == 'U') &ids.uids else &ids.gids;
                for (into) |*x| x.* = try std.fmt.parseInt(u32, words.next() orelse return error.BadStatus, 10);
                seen += 1;
            } else if (std.mem.eql(u8, key, "CapPrm") or std.mem.eql(u8, key, "CapEff")) {
                const value = try std.fmt.parseInt(u64, words.next() orelse return error.BadStatus, 16);
                if (key[3] == 'P') ids.cap_prm = value else ids.cap_eff = value;
            } else if (std.mem.eql(u8, key, "Groups")) {
                var list: std.ArrayList(u32) = .empty;
                while (words.next()) |w| try list.append(a, try std.fmt.parseInt(u32, w, 10));
                ids.groups = list.items;
            }
        }
        if (seen != 2) return error.BadStatus;
        return ids;
    }

    fn all(ids: Ids, user: User) bool {
        for (ids.uids) |u| if (u != user.uid) return false;
        for (ids.gids) |g| if (g != user.gid) return false;
        for (ids.groups) |g| if (g == 0) return false;
        return true;
    }
};
