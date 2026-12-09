//! Process tests: the built `znfsd`, run unprivileged as a process of its
//! own, checked for what only a real `serve` shows: its signals, its
//! starts and stops, its state file across them, and its descriptor
//! limit. Each daemon serves on loopback ports the OS reports free, with
//! `--no-portmap` (never the fixed NFS ports, nor any portmapper of the
//! host's), and a config file, state file, and control socket in a short
//! directory of its own under `/tmp`, so test binaries can run at once.
//! Every daemon started is stopped and reaped before its test returns;
//! on Linux, one whose test process dies is killed with it.
//!
//! Root cases (named `root: ...`, below) run only on Linux as root with
//! ZNFSD_PROCESS_ROOT=1 and nothing at 127.0.0.1:111, as in a throwaway
//! container: they run `znfsd portmap` on port 111, so `serve` serves NLM
//! and NSM, and run commands as `nobody`. Elsewhere they skip.
//!
//! Each test names the AGENTS.md line it checks.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const cl = @import("client");

/// The znfsd under test: build.zig's, unless `ZNFSD` names another (as
/// when the test binary runs in a container).
fn znfsdPath() []const u8 {
    return testing.environ.getPosix("ZNFSD") orelse @import("process_options").znfsd;
}

/// The daemon's fixed ports, which no test may take.
const fixed_ports = [_]u16{ 111, 2049, 20048, 32765, 32803 };

const reply_timeout_ms = 5000;

fn isRoot() bool {
    return std.c.geteuid() == 0;
}

// ---------------------------------------------------------------- run directory

/// A directory of the test's own: a share to export, and the config file,
/// state file, and control socket (in a directory `serve` must make).
const Run = struct {
    io: Io,
    arena: std.heap.ArenaAllocator,
    dir: []const u8,
    share: []const u8,
    config: []const u8,
    state: []const u8,
    socket: []const u8,
    /// Daemons started, numbering their logs.
    starts: u32 = 0,

    fn init() !*Run {
        const io = testing.io;
        const r = try testing.allocator.create(Run);
        errdefer testing.allocator.destroy(r);
        r.* = .{ .io = io, .arena = .init(testing.allocator), .dir = "", .share = "", .config = "", .state = "", .socket = "" };
        errdefer r.arena.deinit();
        const a = r.arena.allocator();
        var rnd: [6]u8 = undefined;
        io.random(&rnd);
        // Short, as a socket's path is at most 103 bytes on macOS.
        const made = try std.fmt.allocPrint(a, "/tmp/znfsd-{x}", .{&rnd});
        try Io.Dir.cwd().createDir(io, made, .default_dir);
        errdefer Io.Dir.cwd().deleteTree(io, made) catch {};
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try Io.Dir.cwd().realPathFile(io, made, &buf);
        r.dir = try a.dupe(u8, buf[0..n]);
        r.share = try r.path("share");
        try Io.Dir.cwd().createDir(io, r.share, .default_dir);
        // As root, calls come as an ordinary user, who must write here.
        if (isRoot()) {
            if (std.c.chmod(try a.dupeSentinel(u8, r.share, 0), 0o777) != 0) return error.ChmodFailed;
        }
        r.config = try r.path("znfsd.conf");
        r.state = try r.path("state");
        r.socket = try r.path("sock/control");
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

    /// The global options naming this run's files.
    fn globals(r: *Run) [7][]const u8 {
        return .{ znfsdPath(), "--socket", r.socket, "--config", r.config, "--state", r.state };
    }

    /// Runs a znfsd command (not `serve`) to its end.
    fn command(r: *Run, args: []const []const u8) !Result {
        const a = r.arena.allocator();
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &r.globals());
        try argv.appendSlice(a, args);
        return runArgv(a, r.io, argv.items);
    }
};

const Result = struct {
    code: ?u8,
    stdout: []const u8,
    stderr: []const u8,

    fn expectCode(res: Result, want: u8) !void {
        if (res.code == want) return;
        std.debug.print("exit {?d}, want {d}\nstdout: {s}\nstderr: {s}\n", .{ res.code, want, res.stdout, res.stderr });
        return error.TestUnexpectedResult;
    }
};

fn runArgv(a: Allocator, io: Io, argv: []const []const u8) !Result {
    const res = try std.process.run(a, io, .{ .argv = argv });
    return .{ .code = switch (res.term) {
        .exited => |c| c,
        else => null,
    }, .stdout = res.stdout, .stderr = res.stderr };
}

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

const Ports = struct {
    nfs: u16,
    mount: u16,
    stat: u16,
    lock: u16,

    fn spare(io: Io) !Ports {
        var p: [4]u16 = undefined;
        for (&p, 0..) |*x, i| x.* = try sparePort(io, p[0..i]);
        return .{ .nfs = p[0], .mount = p[1], .stat = p[2], .lock = p[3] };
    }
};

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
    /// Global options after the run's files.
    globals: []const []const u8 = &.{},
    /// Arguments after `serve`'s ports and `--no-portmap`: exports.
    args: []const []const u8 = &.{},
    /// Lowers RLIMIT_NOFILE, soft and hard, so znfsd can't raise it.
    nofile: ?u64 = null,
    /// Holds the stat and lock ports over UDP, which znfsd binds first,
    /// so a serve that binds them fails to start, and no other run's
    /// daemon can take them.
    hold_locking_ports: bool = false,
};

/// A `znfsd serve` started by `start` and ended by `deinit`, which kills
/// and reaps it if it's still running.
const Daemon = struct {
    run: *Run,
    pid: std.c.pid_t,
    ports: Ports,
    log: []const u8,
    exit: ?Exit = null,
    /// The stat and lock ports' UDP sockets, if held.
    held: ?[2]net.Socket = null,
    /// Serves `start` spawned, each advancing the NSM state number, as
    /// one that loses a port to another process does so before binding.
    spawned: u32 = 1,

    /// Starts serve and waits until it answers NULL on its NFS port and
    /// `activity` through its socket, retrying with other ports if one was
    /// taken meanwhile.
    fn start(r: *Run, o: StartOptions) !Daemon {
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            var d = try spawnOnly(r, o);
            d.spawned = attempt + 1;
            errdefer d.deinit();
            if (try d.ready()) return d;
            d.deinit();
            const text = r.read(std.fs.path.basename(d.log)) catch "";
            // Another process took a port the daemon was to bind; not one
            // held, which the daemon mustn't bind.
            const a = r.arena.allocator();
            const collided = std.mem.indexOf(u8, text, try std.fmt.allocPrint(a, ":{d} is in use", .{d.ports.nfs})) != null or
                std.mem.indexOf(u8, text, try std.fmt.allocPrint(a, ":{d} is in use", .{d.ports.mount})) != null or
                (!o.hold_locking_ports and std.mem.indexOf(u8, text, "is in use") != null);
            if (!collided or attempt >= 4) {
                std.debug.print("znfsd didn't start; its log:\n{s}\n", .{text});
                return error.ServerDidNotStart;
            }
        }
    }

    /// Starts serve on spare ports, not waiting for it.
    fn spawnOnly(r: *Run, o: StartOptions) !Daemon {
        r.starts += 1;
        const log = try r.path(try std.fmt.allocPrint(r.arena.allocator(), "serve-{d}.log", .{r.starts}));
        var d: Daemon = .{ .run = r, .pid = undefined, .ports = try .spare(r.io), .log = log };
        if (o.hold_locking_ports) {
            var held: [2]net.Socket = undefined;
            for (&held, [_]u16{ d.ports.stat, d.ports.lock }, 0..) |*h, port, i| {
                const at: net.IpAddress = .{ .ip4 = .loopback(port) };
                h.* = at.bind(r.io, .{ .mode = .dgram, .protocol = .udp }) catch |err| {
                    for (held[0..i]) |x| x.close(r.io);
                    return err;
                };
            }
            d.held = held;
        }
        errdefer d.release();
        d.pid = try d.spawn(o);
        return d;
    }

    fn spawn(d: *Daemon, o: StartOptions) !std.c.pid_t {
        const r = d.run;
        const a = r.arena.allocator();
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &r.globals());
        try argv.appendSlice(a, o.globals);
        try argv.appendSlice(a, &.{ "--bind", "127.0.0.1", "serve" });
        if (o.no_portmap) try argv.append(a, "--no-portmap");
        inline for (.{ .{ "--nfs-port", "nfs" }, .{ "--mount-port", "mount" }, .{ "--stat-port", "stat" }, .{ "--lock-port", "lock" } }) |x| {
            try argv.appendSlice(a, &.{ x[0], try std.fmt.allocPrint(a, "{d}", .{@field(d.ports, x[1])}) });
        }
        try argv.appendSlice(a, o.args);
        return forkExec(a, r.io, argv.items, d.log, .{ .nofile = o.nofile });
    }

    fn ready(d: *Daemon) !bool {
        for (0..200) |_| {
            if (try d.poll()) return false;
            if (d.answers(.nfs)) {
                const res = try d.run.command(&.{"activity"});
                if (res.code == 0) return true;
            }
            try d.run.io.sleep(.fromMilliseconds(50), .awake);
        }
        return false;
    }

    /// Whether `program` answers NULL over a new TCP connection.
    fn answers(d: *Daemon, program: cl.Program) bool {
        const c = d.connect(program, 1000) catch return false;
        defer c.deinit();
        const reply = c.call(0, "") catch return false;
        defer reply.deinit();
        return reply.outcome == .success;
    }

    fn connect(d: *Daemon, program: cl.Program, timeout_ms: u32) !*cl.Conn {
        const port = switch (program) {
            .nfs => d.ports.nfs,
            .mount => d.ports.mount,
            .nsm => d.ports.stat,
            .nlm => d.ports.lock,
        };
        return cl.Conn.connect(testing.allocator, d.run.io, .{ .ip4 = .loopback(port) }, program, caller(), timeout_ms, "process test");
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

    fn showLog(d: *Daemon) void {
        const text = d.run.read(std.fs.path.basename(d.log)) catch return;
        std.debug.print("znfsd's log ({s}):\n{s}\n", .{ d.log, text });
    }

    fn release(d: *Daemon) void {
        if (d.held) |held| for (held) |h| h.close(d.run.io);
        d.held = null;
    }

    fn deinit(d: *Daemon) void {
        d.release();
        if (d.exit != null) return;
        _ = std.c.kill(d.pid, .KILL);
        var status: c_int = 0;
        _ = std.c.waitpid(d.pid, &status, 0);
        d.exit = .{ .code = null, .signal = .KILL, .cpu_us = 0 };
    }

    /// Stops it through its control socket; it must exit 0.
    fn stop(d: *Daemon) !void {
        const res = try d.run.command(&.{"stop"});
        try res.expectCode(0);
        const e = try d.wait(10_000);
        try testing.expectEqual(@as(?u8, 0), e.code);
    }
};

/// How `forkExec` starts a child.
const Child = struct {
    /// Lowers RLIMIT_NOFILE, soft and hard, so the program can't raise it.
    nofile: ?u64 = null,
    /// Runs it as this user, with only their group (Linux, as root).
    user: ?User = null,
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
    const none = std.posix.sigemptyset();
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        // Only async-signal-safe calls between fork and exec. The signals
        // tests send are reset to their defaults, unblocked, as a shell
        // running the tests in the background ignores SIGINT, which
        // znfsd would inherit, and `nohup` SIGHUP.
        for ([_]std.posix.SIG{ .INT, .TERM, .HUP }) |sig| std.posix.sigaction(sig, &default, null);
        std.posix.sigprocmask(std.posix.SIG.SETMASK, &none, null);
        if (nofile != null and std.c.setrlimit(.NOFILE, &limit) != 0) std.c._exit(126);
        if (o.user) |u| {
            if (builtin.os.tag != .linux) std.c._exit(126);
            const linux = std.os.linux;
            const groups = [_]std.os.linux.gid_t{u.gid};
            if (linux.errno(linux.setgroups(1, &groups)) != .SUCCESS or
                linux.errno(linux.setgid(u.gid)) != .SUCCESS or
                linux.errno(linux.setuid(u.uid)) != .SUCCESS) std.c._exit(126);
        }
        if (builtin.os.tag == .linux) _ = std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_PDEATHSIG), @backingInt(std.os.linux.SIG.KILL), 0, 0, 0);
        if (std.c.dup2(null_file.handle, 0) < 0 or std.c.dup2(log_file.handle, 1) < 0 or std.c.dup2(log_file.handle, 2) < 0) std.c._exit(126);
        _ = std.c.execve(argv_z[0].?, argv_z.ptr, @ptrCast(std.c.environ));
        std.c._exit(127);
    }
    return pid;
}

/// The credentials calls carry: our own, or, as root (whom the default
/// squash makes `nobody`), an ordinary user's.
fn caller() cl.Cred {
    if (isRoot()) return .{ .uid = 4242, .gid = 4242 };
    return .{ .uid = std.c.getuid(), .gid = std.c.getgid() };
}

// ---------------------------------------------------------------- calls

/// MNT of `path`: its root handle, or null if refused.
fn mnt(d: *Daemon, path: []const u8) !?cl.Fh {
    const c = try d.connect(.mount, reply_timeout_ms);
    defer c.deinit();
    var args: cl.Args = .init(testing.allocator);
    defer args.deinit();
    try args.string(path);
    const reply = try c.callOf(.mount, 1, args.bytes());
    defer reply.deinit();
    if (reply.outcome != .success) return error.RpcFailed;
    var dec = reply.decoder();
    if (try dec.u32_() != 0) return null;
    return try cl.fh(&dec);
}

const Written = struct { status: u32, verf: [8]u8 = @splat(0) };

/// Calls on one NFS connection.
const Nfs = struct {
    c: *cl.Conn,

    fn open(d: *Daemon) !Nfs {
        return .{ .c = try d.connect(.nfs, reply_timeout_ms) };
    }

    fn close(n: Nfs) void {
        n.c.deinit();
    }

    fn call(n: Nfs, proc: cl.NfsProc, args: *cl.Args) !cl.Reply {
        const reply = try n.c.callOf(.nfs, @backingInt(proc), args.bytes());
        errdefer reply.deinit();
        if (reply.outcome != .success) return error.RpcFailed;
        return reply;
    }

    /// CREATE UNCHECKED of `name` in `dir`; its handle.
    fn create(n: Nfs, dir: cl.Fh, name: []const u8) !cl.Fh {
        var args: cl.Args = .init(testing.allocator);
        defer args.deinit();
        try cl.dirop(&args, dir, name);
        try args.u32_(0);
        try args.sattr(.{ .mode = 0o644 });
        const reply = try n.call(.create, &args);
        defer reply.deinit();
        var dec = reply.decoder();
        try testing.expectEqual(@as(u32, 0), try dec.u32_());
        return (try cl.postOpFh(&dec)) orelse error.NoHandle;
    }

    fn lookup(n: Nfs, dir: cl.Fh, name: []const u8) !cl.Fh {
        var args: cl.Args = .init(testing.allocator);
        defer args.deinit();
        try cl.dirop(&args, dir, name);
        const reply = try n.call(.lookup, &args);
        defer reply.deinit();
        var dec = reply.decoder();
        try testing.expectEqual(@as(u32, 0), try dec.u32_());
        return cl.fh(&dec);
    }

    fn write(n: Nfs, file: cl.Fh, offset: u64, data: []const u8) !Written {
        var args: cl.Args = .init(testing.allocator);
        defer args.deinit();
        try args.opaque_(file.slice());
        try args.u64_(offset);
        try args.u32_(@intCast(data.len));
        try args.u32_(@backingInt(cl.Stable.unstable));
        try args.opaque_(data);
        const reply = try n.call(.write, &args);
        defer reply.deinit();
        var dec = reply.decoder();
        const status = try dec.u32_();
        _ = try cl.wcc(&dec);
        if (status != 0) return .{ .status = status };
        _ = try dec.u32_(); // count
        _ = try dec.u32_(); // committed
        return .{ .status = status, .verf = (try dec.fixedOpaque(8))[0..8].* };
    }

    fn commit(n: Nfs, file: cl.Fh) !Written {
        var args: cl.Args = .init(testing.allocator);
        defer args.deinit();
        try args.opaque_(file.slice());
        try args.u64_(0);
        try args.u32_(0);
        const reply = try n.call(.commit, &args);
        defer reply.deinit();
        var dec = reply.decoder();
        const status = try dec.u32_();
        _ = try cl.wcc(&dec);
        if (status != 0) return .{ .status = status };
        return .{ .status = status, .verf = (try dec.fixedOpaque(8))[0..8].* };
    }
};

/// Whether anything accepts TCP connections at 127.0.0.1:`port`.
fn listening(io: Io, port: u16) bool {
    const at: net.IpAddress = .{ .ip4 = .loopback(port) };
    const s = at.connect(io, .{ .mode = .stream }) catch return false;
    s.close(io);
    return true;
}

fn shareExport(r: *Run) ![]const u8 {
    return std.fmt.allocPrint(r.arena.allocator(), "{s}:rw:127.0.0.1", .{r.share});
}

// ---------------------------------------------------------------- tests

// AGENTS.md, Config and state files, SIGHUP: "ignored, rather than ending
// the daemon as by default, as nothing needs a reload".
test "SIGHUP is ignored, and a hand edit still applies by reread" {
    const r = try Run.init();
    defer r.deinit();
    const other = try r.path("other");
    try Io.Dir.cwd().createDir(r.io, other, .default_dir);
    try r.write("znfsd.conf", try std.fmt.allocPrint(r.arena.allocator(), "export {s} 127.0.0.1\n", .{r.share}));
    var d = try Daemon.start(r, .{});
    defer d.deinit();
    errdefer d.showLog();
    try testing.expect(try mnt(&d, r.share) != null);
    try testing.expect(try mnt(&d, other) == null);

    for (0..3) |_| try d.signal(.HUP);
    try r.io.sleep(.fromMilliseconds(300), .awake);
    try testing.expect(try d.running());
    try testing.expect(d.answers(.nfs));

    // The hand edit applies with no signal; rereads come at most once a
    // second, so it may take that long.
    try r.write("znfsd.conf", try std.fmt.allocPrint(r.arena.allocator(), "export {s} 127.0.0.1\nexport {s} 127.0.0.1\n", .{ r.share, other }));
    try d.signal(.HUP);
    var mounted = false;
    for (0..30) |_| {
        if (try mnt(&d, other) != null) {
            mounted = true;
            break;
        }
        try r.io.sleep(.fromMilliseconds(100), .awake);
    }
    try testing.expect(mounted);
    try testing.expect(try d.running());
    try d.stop();
}

// AGENTS.md, Writes and sync, Write verifier: "the start time, so it
// changes at each start and clients resend UNSTABLE writes a restart may
// have lost".
test "the write verifier is constant within a run and changes at each start" {
    const r = try Run.init();
    defer r.deinit();
    const exported = try shareExport(r);

    var first: [8]u8 = undefined;
    {
        var d = try Daemon.start(r, .{ .args = &.{exported} });
        defer d.deinit();
        errdefer d.showLog();
        const root = (try mnt(&d, r.share)).?;
        const n: Nfs = try .open(&d);
        defer n.close();
        const file = try n.create(root, "f");
        const w1 = try n.write(file, 0, "one");
        try testing.expectEqual(@as(u32, 0), w1.status);
        const c1 = try n.commit(file);
        const w2 = try n.write(file, 3, "two");
        try testing.expectEqual(@as(u32, 0), c1.status);
        try testing.expectEqualSlices(u8, &w1.verf, &c1.verf);
        try testing.expectEqualSlices(u8, &w1.verf, &w2.verf);
        first = w1.verf;
        try d.stop();
    }
    var d = try Daemon.start(r, .{ .args = &.{exported} });
    defer d.deinit();
    errdefer d.showLog();
    const root = (try mnt(&d, r.share)).?;
    const n: Nfs = try .open(&d);
    defer n.close();
    const file = try n.lookup(root, "f");
    const w = try n.write(file, 6, "three");
    try testing.expectEqual(@as(u32, 0), w.status);
    const c = try n.commit(file);
    try testing.expectEqualSlices(u8, &w.verf, &c.verf);
    try testing.expect(!std.mem.eql(u8, &first, &w.verf));
    try d.stop();
}

// AGENTS.md, Network and portmapper, Registration: "`--no-portmap` doesn't
// register, so clients must name ports, and NLM and NSM are off,
// monitored hosts kept, untold, for the next start with them"; and
// Locking, Restart: "advance the NSM state number to the next odd one".
test "--no-portmap serves no NLM or NSM, keeps monitored hosts, and advances the state to the next odd number" {
    const r = try Run.init();
    defer r.deinit();
    try r.write("state", "# written by hand\nstate 5\nmonitor hal 127.0.0.1\nmonitor perihelion ::1\n");
    var number: u32 = 5;
    for (0..2) |_| {
        // Started with the stat and lock ports held, so it bound neither.
        var d = try Daemon.start(r, .{ .args = &.{try shareExport(r)}, .hold_locking_ports = true });
        defer d.deinit();
        errdefer d.showLog();
        number += 2 * d.spawned;
        const want = number;
        // The state number is written at the start, before serving.
        const during = try r.read("state");
        try testing.expect(std.mem.indexOf(u8, during, try std.fmt.allocPrint(r.arena.allocator(), "\nstate {d}\n", .{want})) != null);
        try testing.expect(d.answers(.mount));
        try d.stop();
        const after = try r.read("state");
        try testing.expect(std.mem.indexOf(u8, after, try std.fmt.allocPrint(r.arena.allocator(), "\nstate {d}\n", .{want})) != null);
        try testing.expect(std.mem.indexOf(u8, after, "\nmonitor hal 127.0.0.1\n") != null);
        try testing.expect(std.mem.indexOf(u8, after, "\nmonitor perihelion ::1\n") != null);
    }
}

// AGENTS.md, Network and portmapper, `portmap`: "until SIGINT or SIGTERM,
// exiting 0"; the same of `serve`, whose `sigwait` takes both; and
// Daemon and commands, Control socket: "at `--socket` ... its directory
// made if missing".
test "SIGINT, SIGTERM, and stop through the socket each end serve with exit 0" {
    const r = try Run.init();
    defer r.deinit();
    for ([_]?std.posix.SIG{ .INT, .TERM, null }) |sig| {
        var d = try Daemon.start(r, .{ .args = &.{try shareExport(r)} });
        defer d.deinit();
        errdefer d.showLog();
        // Its directory, missing before the first start, was made.
        const st = try Io.Dir.cwd().statFile(r.io, r.socket, .{});
        try testing.expectEqual(Io.File.Kind.unix_domain_socket, st.kind);
        if (sig) |s| {
            try d.signal(s);
            const e = try d.wait(10_000);
            try testing.expectEqual(@as(?u8, 0), e.code);
        } else try d.stop();
        // Its socket goes with it, so the next start finds none.
        try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(r.io, r.socket, .{}));
    }
}

// AGENTS.md, Daemon and commands, Control socket and Exit status: `stop`
// through the socket answers 0 and the daemon exits 0, every time. It
// once raced: `stop` signaled before writing its reply, and a cancelation
// landing in the write left the control server waiting forever, about
// one stop in five on macOS. ZNFSD_STOP_ITERATIONS (default 20) runs it
// longer, as 300 did to show the fix.
test "stop answers, and the daemon exits, start after start" {
    const r = try Run.init();
    defer r.deinit();
    const iterations = if (testing.environ.getPosix("ZNFSD_STOP_ITERATIONS")) |text| try std.fmt.parseInt(u32, text, 10) else 20;
    for (0..iterations) |_| {
        var d = try Daemon.start(r, .{ .args = &.{try shareExport(r)} });
        defer d.deinit();
        errdefer d.showLog();
        try d.stop();
    }
}

// AGENTS.md, Network and portmapper, `portmap`: "until SIGINT or SIGTERM,
// exiting 0".
test "portmap ends with exit 0 on SIGINT and SIGTERM" {
    const r = try Run.init();
    defer r.deinit();
    for ([_]std.posix.SIG{ .INT, .TERM }) |sig| {
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            const port = try sparePort(r.io, &.{});
            const a = r.arena.allocator();
            const log = try r.path(try std.fmt.allocPrint(a, "portmap-{d}.log", .{attempt}));
            var d: Daemon = .{ .run = r, .pid = undefined, .ports = undefined, .log = log };
            d.pid = try forkExec(a, r.io, &.{ znfsdPath(), "--bind", "127.0.0.1", "portmap", "--port", try std.fmt.allocPrint(a, "{d}", .{port}) }, log, .{});
            defer d.deinit();
            var up = false;
            for (0..200) |_| {
                if (try d.poll()) break;
                if (listening(r.io, port)) {
                    up = true;
                    break;
                }
                try r.io.sleep(.fromMilliseconds(50), .awake);
            }
            if (!up) {
                if (attempt < 4) continue;
                d.showLog();
                return error.PortmapDidNotStart;
            }
            try d.signal(sig);
            const e = try d.wait(10_000);
            // Another run's portmap may have answered at the port first,
            // so this one exits finding it taken.
            const text = try r.read(std.fs.path.basename(log));
            const lost = std.mem.indexOf(u8, text, "is in use") != null or std.mem.indexOf(u8, text, "already answers") != null;
            if (e.code != 0 and lost and attempt < 4) continue;
            try testing.expectEqual(@as(?u8, 0), e.code);
            break;
        }
    }
}

// AGENTS.md, Daemon and commands, Socket peers and claim: "`serve` claims
// the socket before changing stored state, so a second `serve` changes
// nothing".
test "a second serve on a running daemon's socket exits 1, naming it, and changes nothing stored" {
    const r = try Run.init();
    defer r.deinit();
    var d = try Daemon.start(r, .{ .args = &.{try shareExport(r)} });
    defer d.deinit();
    errdefer d.showLog();
    const state = try r.read("state");

    var second = try Daemon.spawnOnly(r, .{ .args = &.{try shareExport(r)} });
    defer second.deinit();
    const e = try second.wait(10_000);
    const text = try r.read(std.fs.path.basename(second.log));
    try testing.expectEqual(@as(?u8, 1), e.code);
    try testing.expect(std.mem.indexOf(u8, text, r.socket) != null);
    try testing.expectEqualStrings(state, try r.read("state"));
    try testing.expect(try d.running());
    try testing.expect(d.answers(.nfs));
    try d.stop();
}

// AGENTS.md, Limits on clients, TCP connections: "up to 1024 in all, half
// the descriptor limit (raised to its hard limit at start)".
test "connections are capped at half the descriptor limit, and serving resumes once they close" {
    const r = try Run.init();
    defer r.deinit();
    const limit = 64;
    var d = try Daemon.start(r, .{ .args = &.{try shareExport(r)}, .nofile = limit });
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
        const c = try d.connect(.nfs, reply_timeout_ms);
        try conns.append(testing.allocator, c);
        const reply = c.call(0, "") catch continue;
        defer reply.deinit();
        if (reply.outcome == .success) served += 1;
    }
    try testing.expectEqual(@as(usize, limit / 2), served);

    for (conns.items) |c| c.deinit();
    conns.clearRetainingCapacity();
    var again = false;
    for (0..50) |_| {
        if (d.answers(.nfs)) {
            again = true;
            break;
        }
        try r.io.sleep(.fromMilliseconds(100), .awake);
    }
    try testing.expect(again);
    try d.stop();
}

// AGENTS.md, Limits on clients, TCP connections: "accepting backs off
// while descriptors run out".
test "accepting backs off while descriptors run out, and resumes once they free" {
    const r = try Run.init();
    defer r.deinit();
    // So low that the daemon's own descriptors (10 on macOS: standard
    // streams, listeners, control socket) hold over half, and accepting
    // runs out before the cap at half is reached.
    const limit = 14;
    var d = try Daemon.start(r, .{ .args = &.{try shareExport(r)}, .nofile = limit });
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
        const c = try d.connect(.nfs, 300);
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
    for (0..queued) |_| try conns.append(testing.allocator, try d.connect(.nfs, 300));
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
    var again = false;
    for (0..50) |_| {
        if (d.answers(.nfs)) {
            again = true;
            break;
        }
        try r.io.sleep(.fromMilliseconds(100), .awake);
    }
    try testing.expect(again);
    try d.stop();
    const log = try r.read(std.fs.path.basename(d.log));
    try testing.expect(std.mem.indexOf(u8, log, "backing off") != null);
    // None was refused by the cap, which isn't what this checks.
    try testing.expect(std.mem.indexOf(u8, log, "TooManyConnections") == null);
    // Debug builds log every call, so allow well under the time held.
    try testing.expect(d.exit.?.cpu_us < 1_000_000);
}

// AGENTS.md, Daemon and commands, Commands: "`export add` and `set` need
// PATH to exist, `list` and `del` take it as given".
test "export add and set through the daemon need PATH to exist" {
    const r = try Run.init();
    defer r.deinit();
    var d = try Daemon.start(r, .{});
    defer d.deinit();
    errdefer d.showLog();
    const missing = try r.path("missing");
    for ([_][]const u8{ "add", "set" }) |verb| {
        const res = try r.command(&.{ "export", verb, missing, "127.0.0.1", "rw" });
        try res.expectCode(1);
        try testing.expect(std.mem.indexOf(u8, res.stderr, missing) != null);
    }
    try testing.expect(try mnt(&d, missing) == null);
    try (try r.command(&.{ "export", "add", r.share, "127.0.0.1" })).expectCode(0);
    try (try r.command(&.{ "export", "set", r.share, "127.0.0.1", "ro" })).expectCode(0);
    try testing.expect(try mnt(&d, r.share) != null);
    // `del` takes PATH as given: a rule outlives its directory.
    const gone = try r.path("gone");
    try Io.Dir.cwd().createDir(r.io, gone, .default_dir);
    try (try r.command(&.{ "export", "add", gone, "127.0.0.1" })).expectCode(0);
    try Io.Dir.cwd().deleteDir(r.io, gone);
    try (try r.command(&.{ "export", "del", gone })).expectCode(0);
    try d.stop();
}

// AGENTS.md, Daemon and commands, Exit status: "a bad value (... `--run-as`
// not as root or naming no user ...) exits 2 naming it, without the
// synopsis".
test "--run-as refusals exit 2, naming it, without the synopsis" {
    const r = try Run.init();
    defer r.deinit();
    // Not as root, any user is refused; as root, one that doesn't exist.
    const user = if (isRoot()) "znfsd-no-such-user" else "nobody";
    // Spawned, not run, so a serve that wrongly starts is killed, not
    // waited on.
    var d = try Daemon.spawnOnly(r, .{ .globals = &.{ "--run-as", user }, .args = &.{try shareExport(r)} });
    defer d.deinit();
    const e = try d.wait(10_000);
    const text = try r.read(std.fs.path.basename(d.log));
    try testing.expectEqual(@as(?u8, 2), e.code);
    try testing.expect(std.mem.indexOf(u8, text, "--run-as") != null);
    try testing.expect(std.mem.indexOf(u8, text, "usage") == null);
}

// AGENTS.md, Network and portmapper, Registration: "else fails, naming
// the system's `rpcbind`, `znfsd portmap`, and `--no-portmap`".
test "serve with no portmapper fails, naming rpcbind, znfsd portmap, and --no-portmap" {
    // Only where nothing answers at 127.0.0.1:111: never on macOS, whose
    // rpcbind starts on demand and no test may register with; and not
    // where a portmapper runs, which serve would register with.
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    const r = try Run.init();
    defer r.deinit();
    if (listening(r.io, 111)) return error.SkipZigTest;
    var d = try Daemon.spawnOnly(r, .{ .no_portmap = false, .args = &.{try shareExport(r)} });
    defer d.deinit();
    const e = try d.wait(10_000);
    const text = try r.read(std.fs.path.basename(d.log));
    try testing.expectEqual(@as(?u8, 1), e.code);
    for ([_][]const u8{ "rpcbind", "znfsd portmap", "--no-portmap" }) |word| {
        try testing.expect(std.mem.indexOf(u8, text, word) != null);
    }
}

// ---------------------------------------------------------------- root cases
//
// Cases needing root, run only where root can't reach anything shared:
// on Linux, as root, opted in with ZNFSD_PROCESS_ROOT=1 (which CI's
// containers and DEVELOPMENT.md's container command set, and nothing on
// a shared host should), and only while nothing answers at
// 127.0.0.1:111. There they run `znfsd portmap` on port 111, so `serve`
// registers with it and serves NLM and NSM, and run commands as `nobody`.
// Never on macOS, whose rpcbind and fixed ports are the host's.

const User = struct { uid: u32, gid: u32 };

fn nobody() !User {
    const pw = std.c.getpwnam("nobody") orelse return error.NoUserNobody;
    if (pw.uid == 0) return error.NobodyIsRoot;
    return .{ .uid = pw.uid, .gid = pw.gid };
}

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

/// `znfsd portmap` on 127.0.0.1:111, with `globals` before the command,
/// running once it accepts connections.
fn startPortmap(r: *Run, globals: []const []const u8) !Daemon {
    const a = r.arena.allocator();
    r.starts += 1;
    const log = try r.path(try std.fmt.allocPrint(a, "portmap-{d}.log", .{r.starts}));
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ znfsdPath(), "--bind", "127.0.0.1" });
    try argv.appendSlice(a, globals);
    try argv.append(a, "portmap");
    var d: Daemon = .{ .run = r, .pid = undefined, .ports = undefined, .log = log };
    d.pid = try forkExec(a, r.io, argv.items, log, .{});
    errdefer d.deinit();
    for (0..200) |_| {
        if (try d.poll()) break;
        if (listening(r.io, 111)) return d;
        try r.io.sleep(.fromMilliseconds(50), .awake);
    }
    d.showLog();
    return error.PortmapDidNotStart;
}

/// Ends a portmap with SIGTERM; it must exit 0.
fn stopPortmap(d: *Daemon) !void {
    try d.signal(.TERM);
    const e = try d.wait(10_000);
    try testing.expectEqual(@as(?u8, 0), e.code);
}

/// Runs a znfsd command (not `serve`) as `user` to its end: its exit
/// code and its output.
fn commandAs(r: *Run, user: User, args: []const []const u8) !struct { code: ?u8, output: []const u8 } {
    const a = r.arena.allocator();
    r.starts += 1;
    const log = try r.path(try std.fmt.allocPrint(a, "command-{d}.log", .{r.starts}));
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &r.globals());
    try argv.appendSlice(a, args);
    var d: Daemon = .{ .run = r, .pid = undefined, .ports = undefined, .log = log };
    d.pid = try forkExec(a, r.io, argv.items, log, .{ .user = user });
    defer d.deinit();
    const e = try d.wait(10_000);
    return .{ .code = e.code, .output = try r.read(std.fs.path.basename(log)) };
}

/// A process's real, effective, saved, and file-system IDs, and its
/// supplementary groups, from /proc/PID/status.
const Ids = struct {
    uids: [4]u32,
    gids: [4]u32,
    groups: []const u32,

    fn of(r: *Run, pid: std.c.pid_t) !Ids {
        const a = r.arena.allocator();
        // Read to its end, as /proc reports a size of 0.
        const fd = std.c.open(try std.fmt.allocPrintSentinel(a, "/proc/{d}/status", .{pid}, 0), .{ .CLOEXEC = true }, @as(std.c.mode_t, 0));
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

/// A file's type, mode, and owner, not following a final link.
const Owner = struct {
    kind: u32,
    mode: u32,
    uid: u32,
    gid: u32,

    fn of(r: *Run, path: []const u8) !Owner {
        if (builtin.os.tag != .linux) return error.LinuxOnly;
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        const z = try r.arena.allocator().dupeSentinel(u8, path, 0);
        const rc = linux.statx(linux.AT.FDCWD, z, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true, .GID = true }, &st);
        if (linux.errno(rc) != .SUCCESS) return error.StatFailed;
        return .{ .kind = st.mode & linux.S.IFMT, .mode = st.mode & 0o7777, .uid = st.uid, .gid = st.gid };
    }
};

fn chown(r: *Run, path: []const u8, user: User) !void {
    const z = try r.arena.allocator().dupeSentinel(u8, path, 0);
    if (std.c.fchownat(std.c.AT.FDCWD, z, user.uid, user.gid, std.c.AT.SYMLINK_NOFOLLOW) != 0) return error.ChownFailed;
}

fn chmod(r: *Run, path: []const u8, mode: std.c.mode_t) !void {
    if (std.c.chmod(try r.arena.allocator().dupeSentinel(u8, path, 0), mode) != 0) return error.ChmodFailed;
}

/// The NSM state number in the state file.
fn stateNumber(r: *Run) !u32 {
    const text = try r.read(std.fs.path.basename(r.state));
    const at = (std.mem.indexOf(u8, text, "\nstate ") orelse return error.NoStateNumber) + "\nstate ".len;
    const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
    return std.fmt.parseInt(u32, text[at..end], 10);
}

/// A new file in the run's share, made over NFS: its handle.
fn newFile(d: *Daemon, name: []const u8) !cl.Fh {
    const root = (try mnt(d, d.run.share)) orelse return error.MountRefused;
    const n: Nfs = try .open(d);
    defer n.close();
    return n.create(root, name);
}

/// NLM LOCK of all of `file`, exclusive and not blocking, as host `art`.
fn nlmLock(d: *Daemon, file: cl.Fh, reclaim: bool) !cl.NlmStat {
    const c = try d.connect(.nlm, reply_timeout_ms);
    defer c.deinit();
    var args: cl.Args = .init(testing.allocator);
    defer args.deinit();
    try args.opaque_("cookie");
    try args.boolean(false); // block
    try args.boolean(true); // exclusive
    try (cl.Lock{ .caller = "art", .fh = file.slice(), .oh = "process test", .svid = 1 }).encode(&args);
    try args.boolean(reclaim);
    try args.i32_(1); // the client's NSM state
    const reply = try c.callOf(.nlm, @backingInt(cl.NlmProc.lock), args.bytes());
    defer reply.deinit();
    if (reply.outcome != .success) return error.RpcFailed;
    var dec = reply.decoder();
    try testing.expectEqualStrings("cookie", try dec.opaque_(1024));
    return @fromBackingInt(@intCast(try dec.u32_()));
}

/// An RPC call received over UDP.
const Received = struct {
    from: net.IpAddress,
    xid: u32,
    prog: u32,
    vers: u32,
    proc: u32,
    args: cl.Decoder,

    /// The next call on `socket`, or null after `ms` without one.
    fn next(io: Io, socket: net.Socket, buf: []u8, ms: i64) !?Received {
        const in = socket.receiveTimeout(io, buf, .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => return null,
            else => return err,
        };
        var d: cl.Decoder = .init(in.data);
        const xid = try d.u32_();
        if (try d.u32_() != 0) return error.NotACall;
        if (try d.u32_() != 2) return error.NotRpc2;
        var c: Received = .{ .from = in.from, .xid = xid, .prog = try d.u32_(), .vers = try d.u32_(), .proc = try d.u32_(), .args = undefined };
        for (0..2) |_| { // credentials and verifier
            _ = try d.u32_();
            _ = try d.opaque_(400);
        }
        c.args = .init(d.rest());
        return c;
    }

    /// Answers SUCCESS with `results`, words already encoded.
    fn reply(c: Received, io: Io, socket: net.Socket, results: []const u32) !void {
        var words: [16]u32 = undefined;
        const head = [_]u32{ c.xid, 1, 0, 0, 0, 0 }; // REPLY, MSG_ACCEPTED, AUTH_NONE, SUCCESS
        @memcpy(words[0..head.len], &head);
        @memcpy(words[head.len..][0..results.len], results);
        var bytes: [64]u8 = undefined;
        for (words[0 .. head.len + results.len], 0..) |w, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], w, .big);
        try socket.send(io, &c.from, bytes[0 .. (head.len + results.len) * 4]);
    }
};

// AGENTS.md, Locking, Grace period: "only lock reclaims, ...; only when
// hosts were monitored before the start, unlike Linux's lockd, as only
// told hosts reclaim".
test "root: the grace period opens only when hosts were monitored before the start" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    var pm = try startPortmap(r, &.{});
    defer pm.deinit();
    errdefer pm.showLog();
    const exported = try shareExport(r);
    {
        // hal held locks before, at an address where nothing answers, so
        // its notices go unanswered and the grace period stays open.
        try r.write("state", "# written by hand\nstate 5\nmonitor hal 127.0.0.3\n");
        var d = try Daemon.start(r, .{ .no_portmap = false, .args = &.{exported} });
        defer d.deinit();
        errdefer d.showLog();
        const file = try newFile(&d, "recovering");
        try testing.expectEqual(cl.NlmStat.denied_grace_period, try nlmLock(&d, file, false));
        try testing.expectEqual(cl.NlmStat.granted, try nlmLock(&d, file, true));
        try d.stop();
    }
    {
        // No host monitored: no grace period, so a lock is granted at once.
        try Io.Dir.cwd().deleteFile(r.io, r.state);
        var d = try Daemon.start(r, .{ .no_portmap = false, .args = &.{exported} });
        defer d.deinit();
        errdefer d.showLog();
        const file = try newFile(&d, "fresh");
        try testing.expectEqual(cl.NlmStat.granted, try nlmLock(&d, file, false));
        try d.stop();
    }
    try stopPortmap(&pm);
}

// AGENTS.md, Locking, Restart: "once every service is bound and
// registered, send SM_NOTIFY to monitored hosts"; and Network and
// portmapper, Outgoing calls: "replies count only from the address
// called".
test "root: a host monitored before a start is sent SM_NOTIFY with the new state number" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    var pm = try startPortmap(r, &.{});
    defer pm.deinit();
    errdefer pm.showLog();
    // hal's statd at 127.0.0.2, over UDP as notices go: a portmapper on
    // port 111 answering GETPORT, and NSM on a port of its own.
    const pmap_at = try net.IpAddress.parse("127.0.0.2", 111);
    const pmap = try pmap_at.bind(r.io, .{ .mode = .dgram, .protocol = .udp });
    defer pmap.close(r.io);
    const statd_at = try net.IpAddress.parse("127.0.0.2", 0);
    const statd = try statd_at.bind(r.io, .{ .mode = .dgram, .protocol = .udp });
    defer statd.close(r.io);
    const statd_port = statd.address.getPort();

    try r.write("state", "# written by hand\nstate 5\nmonitor hal 127.0.0.2\n");
    var d = try Daemon.start(r, .{ .no_portmap = false, .args = &.{try shareExport(r)} });
    defer d.deinit();
    errdefer d.showLog();
    const number = try stateNumber(r);
    try testing.expect(number > 5 and number % 2 == 1);

    // Notice rounds come 2 s apart, so answer GETPORTs as they come
    // until the notice does.
    var buf: [2048]u8 = undefined;
    var notice: ?struct { name: []const u8, state: u32 } = null;
    var waited: u32 = 0;
    while (notice == null and waited < 20_000) : (waited += 200) {
        if (try Received.next(r.io, pmap, &buf, 100)) |c| {
            try testing.expectEqual(@as(u32, 100000), c.prog);
            try testing.expectEqual(@as(u32, 3), c.proc); // GETPORT
            var args = c.args;
            try testing.expectEqual(@as(u32, 100024), try args.u32_());
            try testing.expectEqual(@as(u32, 1), try args.u32_());
            try testing.expectEqual(@as(u32, 17), try args.u32_()); // UDP
            try c.reply(r.io, pmap, &.{statd_port});
        }
        if (try Received.next(r.io, statd, &buf, 100)) |c| {
            try testing.expectEqual(@as(u32, 100024), c.prog);
            try testing.expectEqual(@as(u32, 1), c.vers);
            try testing.expectEqual(@as(u32, 6), c.proc); // SM_NOTIFY
            var args = c.args;
            const name = try r.arena.allocator().dupe(u8, try args.string(1024));
            notice = .{ .name = name, .state = try args.u32_() };
            try c.reply(r.io, statd, &.{});
        }
    }
    const got = notice orelse return error.NoNotice;
    try testing.expectEqual(number, got.state);
    try testing.expect(got.name.len > 0);
    try d.stop();
    try stopPortmap(&pm);
}

// AGENTS.md, Network and portmapper, `portmap`: "`--run-as USER` drops
// root once bound, giving USER nothing".
test "root: portmap --run-as drops root once bound, and still serves" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    const user = try nobody();
    var pm = try startPortmap(r, &.{ "--run-as", "nobody" });
    defer pm.deinit();
    errdefer pm.showLog();
    // Bound before it drops root, so it may still be root at first.
    var ids = try Ids.of(r, pm.pid);
    for (0..40) |_| {
        if (ids.all(user)) break;
        try r.io.sleep(.fromMilliseconds(50), .awake);
        ids = try Ids.of(r, pm.pid);
    }
    try testing.expectEqual(@as([4]u32, @splat(user.uid)), ids.uids);
    try testing.expectEqual(@as([4]u32, @splat(user.gid)), ids.gids);
    for (ids.groups) |g| try testing.expect(g != 0);

    // It still answers on port 111, which it bound as root, and maps
    // itself.
    const c = try cl.Conn.connect(testing.allocator, r.io, .{ .ip4 = .loopback(111) }, .nfs, null, reply_timeout_ms, "process test");
    defer c.deinit();
    const null_reply = try c.callRaw(100000, 2, 0, null, "");
    defer null_reply.deinit();
    try testing.expect(null_reply.outcome == .success);
    var args: cl.Args = .init(testing.allocator);
    defer args.deinit();
    for ([_]u32{ 100000, 2, 6, 0 }) |w| try args.u32_(w);
    const getport = try c.callRaw(100000, 2, 3, null, args.bytes());
    defer getport.deinit();
    try testing.expect(getport.outcome == .success);
    var dec = getport.decoder();
    try testing.expectEqual(@as(u32, 111), try dec.u32_());
    try stopPortmap(&pm);
}

// AGENTS.md, Daemon and commands, Socket peers and claim: "the daemon
// answers only its user and root".
test "root: the control socket refuses a peer that's neither the daemon's user nor root" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    const user = try nobody();
    var d = try Daemon.start(r, .{ .args = &.{try shareExport(r)} });
    defer d.deinit();
    errdefer d.showLog();
    // Opened to all, as if its mode changed, so only the peer check
    // stands in nobody's way.
    try chmod(r, std.fs.path.dirname(r.socket).?, 0o755);
    try chmod(r, r.socket, 0o666);
    const res = try commandAs(r, user, &.{"activity"});
    if (res.code != 1) std.debug.print("as nobody: exit {?d}\n{s}\n", .{ res.code, res.output });
    try testing.expectEqual(@as(?u8, 1), res.code);
    try testing.expect(std.mem.indexOf(u8, res.output, "\"clients\"") == null);
    const log = try r.read(std.fs.path.basename(d.log));
    try testing.expect(std.mem.indexOf(u8, log, try std.fmt.allocPrint(r.arena.allocator(), "refused a peer running as uid {d}", .{user.uid})) != null);
    // Root is still answered.
    try (try r.command(&.{"activity"})).expectCode(0);
    try d.stop();
}

// AGENTS.md, Config and state files, Edits: "under an exclusive `flock` of
// `CONFIG.lock` beside it (mode 0600, its user's, never a link, made by
// root for the directory's owner)"; and File writes: "mode kept ..., and
// as root its owner".
test "root: root's edit keeps the config file's owner and mode, and gives its lock file to the directory's owner" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    const user = try nobody();
    const etc = try r.path("etc");
    try Io.Dir.cwd().createDir(r.io, etc, .default_dir);
    try chown(r, etc, user);
    r.config = try r.path("etc/znfsd.conf");
    try r.write("etc/znfsd.conf", "# nobody's\n");
    try chown(r, r.config, user);
    try chmod(r, r.config, 0o640);

    // No daemon runs, so the command edits the file.
    try (try r.command(&.{ "export", "add", r.share, "127.0.0.1" })).expectCode(0);
    const conf = try Owner.of(r, r.config);
    try testing.expectEqual(@as(u32, std.os.linux.S.IFREG), conf.kind);
    try testing.expectEqual(@as(u32, 0o640), conf.mode);
    try testing.expectEqual(user.uid, conf.uid);
    try testing.expectEqual(user.gid, conf.gid);
    try testing.expect(std.mem.indexOf(u8, try r.read("etc/znfsd.conf"), "export ") != null);
    const lock = try Owner.of(r, try r.path("etc/znfsd.conf.lock"));
    try testing.expectEqual(@as(u32, std.os.linux.S.IFREG), lock.kind);
    try testing.expectEqual(@as(u32, 0o600), lock.mode);
    try testing.expectEqual(user.uid, lock.uid);
    try testing.expectEqual(user.gid, lock.gid);
}

// AGENTS.md, Daemon and commands, `--run-as USER`: "drops root after
// binding low ports, then accesses the host as USER; ... gives USER the
// state and config files and each one's directory (made if missing)";
// and its Limit: "every new file and directory belongs to USER".
test "root: serve --run-as drops root once bound, serves as the user, and gives it its files" {
    const r = try Run.init();
    defer r.deinit();
    try requireIsolatedRoot(r.io);
    const user = try nobody();
    // Directories holding only znfsd's files, which it may give away.
    r.config = try r.path("etc/znfsd.conf");
    r.state = try r.path("var/state");
    r.socket = try r.path("etc/znfsd.conf.sock");
    var d = try Daemon.start(r, .{ .globals = &.{ "--run-as", "nobody" }, .args = &.{try shareExport(r)} });
    defer d.deinit();
    errdefer d.showLog();
    const ids = try Ids.of(r, d.pid);
    try testing.expectEqual(@as([4]u32, @splat(user.uid)), ids.uids);
    try testing.expectEqual(@as([4]u32, @splat(user.gid)), ids.gids);
    for (ids.groups) |g| try testing.expect(g != 0);
    for ([_][]const u8{ "etc", "var", "var/state", "etc/znfsd.conf.sock" }) |name| {
        const o = try Owner.of(r, try r.path(name));
        if (o.uid != user.uid) std.debug.print("{s} belongs to {d}\n", .{ name, o.uid });
        try testing.expectEqual(user.uid, o.uid);
    }
    // A caller's new file is the user's, as acting as callers needs root.
    _ = try newFile(&d, "made");
    try testing.expectEqual(user.uid, (try Owner.of(r, try r.path("share/made"))).uid);
    try d.stop();
}
