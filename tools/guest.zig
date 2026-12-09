//! Shared by the guest tools (tools/perf, test/interop), which run as
//! root in Linux VMs and containers: running system commands with timeouts, timing, the
//! network fix every Fedora guest on terrarium's named network needs, the
//! test user, and dropping to it in-process.

const std = @import("std");
const Io = std.Io;
const c = std.c;

/// The tests' user and group, UID and GID 501, as a macOS VM's first account.
pub const user = "perf";
pub const uid: c.uid_t = 501;
pub const gid: c.gid_t = 501;

/// Exit statuses, as every CLI here: 1 on failure, 2 on a usage error.
pub const Failure = error{ Failed, Usage };

pub const Guest = struct {
    io: Io,
    arena: std.mem.Allocator,
    out: *Io.Writer,
    err: *Io.Writer,
    env: *const std.process.Environ.Map,

    /// An environment variable's value, or `default` if unset or empty.
    pub fn getenv(g: Guest, name: []const u8, default: []const u8) []const u8 {
        const v = g.env.get(name) orelse return default;
        return if (v.len == 0) default else v;
    }

    /// Prints to stdout, flushed at once, so output interleaves with
    /// commands' in order.
    pub fn print(g: Guest, comptime fmt: []const u8, args: anytype) !void {
        try g.out.print(fmt, args);
        try g.out.flush();
    }

    /// Prints to stderr and fails with exit status 1.
    pub fn fail(g: Guest, comptime fmt: []const u8, args: anytype) error{Failed} {
        g.err.print(fmt ++ "\n", args) catch {};
        g.err.flush() catch {};
        return error.Failed;
    }

    /// Runs `argv` for at most `seconds`, then copies its stdout and stderr
    /// to ours; fails (exit 1) unless it exits 0, as `set -e` did.
    pub fn run(g: Guest, seconds: u32, argv: []const []const u8) !void {
        const r = try g.capture(seconds, argv);
        try g.out.writeAll(r.stdout);
        try g.out.flush();
        try g.err.writeAll(r.stderr);
        try g.err.flush();
        if (!r.term.success()) return g.fail("{s}: {f}", .{ argv[0], r.term });
    }

    /// Runs `argv` for at most `seconds`, discarding its output, and says
    /// whether it exited 0, as `cmd >/dev/null 2>&1 || true` did; a timeout
    /// is a failure, noted on stderr.
    pub fn succeeds(g: Guest, seconds: u32, argv: []const []const u8) !bool {
        const r = g.capture(seconds, argv) catch return false;
        return r.term.success();
    }

    /// Runs `argv` for at most `seconds`, returning its stdout; fails
    /// (exit 1) unless it exits 0, copying its stderr to ours.
    pub fn output(g: Guest, seconds: u32, argv: []const []const u8) ![]const u8 {
        const r = try g.capture(seconds, argv);
        if (!r.term.success()) {
            try g.err.writeAll(r.stderr);
            return g.fail("{s}: {f}", .{ argv[0], r.term });
        }
        return r.stdout;
    }

    pub const Captured = struct { term: std.process.Child.Term, stdout: []u8, stderr: []u8 };

    /// Runs `argv` in a process group of its own, collecting its output;
    /// past `seconds`, kills the whole group, as coreutils' `timeout`
    /// does, so helpers it started (mount's mount.nfs) go too.
    pub fn capture(g: Guest, seconds: u32, argv: []const []const u8) error{Failed}!Captured {
        const deadline: Io.Timeout = .{ .deadline = .fromNow(g.io, .{ .raw = .fromSeconds(seconds), .clock = .awake }) };
        var child = std.process.spawn(g.io, .{ .argv = argv, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe, .pgid = 0 }) catch |e| switch (e) {
            error.FileNotFound => return g.fail("{s}: not found", .{argv[0]}),
            else => return g.fail("{s}: {t}", .{ argv[0], e }),
        };
        defer child.kill(g.io);
        const group = child.id.?;
        var buffers: Io.File.MultiReader.Buffer(2) = undefined;
        var streams: Io.File.MultiReader = undefined;
        streams.init(g.arena, g.io, buffers.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer streams.deinit();
        while (streams.fill(64, deadline)) |_| {} else |e| switch (e) {
            error.EndOfStream => {},
            error.Timeout => {
                std.posix.kill(-group, .KILL) catch {};
                return g.fail("{s}: timed out after {d} s", .{ argv[0], seconds });
            },
            else => return g.fail("{s}: {t}", .{ argv[0], e }),
        }
        streams.checkAnyError() catch |e| return g.fail("{s}: {t}", .{ argv[0], e });
        const term = child.wait(g.io) catch |e| return g.fail("{s}: {t}", .{ argv[0], e });
        return .{
            .term = term,
            .stdout = streams.toOwnedSlice(0) catch return g.fail("out of memory", .{}),
            .stderr = streams.toOwnedSlice(1) catch return g.fail("out of memory", .{}),
        };
    }

    /// `argv` run as the test user by `runuser`, with HOME set, for
    /// commands that run as it.
    pub fn as(g: Guest, home: []const u8, argv: []const []const u8) ![]const []const u8 {
        const prefix = [_][]const u8{ "runuser", "-u", user, "--", "env", try std.fmt.allocPrint(g.arena, "HOME={s}", .{home}) };
        return std.mem.concat(g.arena, []const u8, &.{ &prefix, argv });
    }

    /// Starts `argv` and leaves it running past this process's exit, its
    /// stdin from /dev/null and its output to `log` (or /dev/null).
    pub fn spawnDetached(g: Guest, argv: []const []const u8, log: ?Io.File) !void {
        const stdio: std.process.SpawnOptions.StdIo = if (log) |f| .{ .file = f } else .ignore;
        _ = std.process.spawn(g.io, .{ .argv = argv, .stdin = .ignore, .stdout = stdio, .stderr = stdio }) catch |e|
            return g.fail("{s}: {t}", .{ argv[0], e });
    }

    /// Runs `argv` for `seconds`, then interrupts it (SIGINT) and waits for
    /// it, as `timeout -s INT SECONDS ... || true`: for tracers and
    /// samplers that end cleanly on it.
    pub fn interruptAfter(g: Guest, seconds_: u32, argv: []const []const u8) !void {
        var child = std.process.spawn(g.io, .{ .argv = argv, .stdin = .ignore }) catch |e|
            return g.fail("{s}: {t}", .{ argv[0], e });
        defer child.kill(g.io);
        try g.io.sleep(.fromSeconds(seconds_), .awake);
        std.posix.kill(child.id.?, .INT) catch {};
        _ = try child.wait(g.io);
    }

    /// The monotonic clock's reading, for timing.
    pub fn now(g: Guest) Io.Timestamp {
        return Io.Clock.awake.now(g.io);
    }

    /// Seconds since `start`.
    pub fn since(g: Guest, start: Io.Timestamp) f64 {
        return toSeconds(start.durationTo(g.now()));
    }

    pub fn sleep(g: Guest, ms: i64) !void {
        try g.io.sleep(.fromMilliseconds(ms), .awake);
    }

    /// Reads a whole file, streaming, as /proc's files report no size.
    pub fn readFile(g: Guest, path: []const u8, limit: usize) ![]u8 {
        return readStreaming(g.io, g.arena, path, limit) catch |e| g.fail("{s}: {t}", .{ path, e });
    }

    pub fn writeFile(g: Guest, path: []const u8, data: []const u8) !void {
        Io.Dir.cwd().writeFile(g.io, .{ .sub_path = path, .data = data }) catch |e|
            return g.fail("{s}: {t}", .{ path, e });
    }

    /// Removes a file if it's there, as `rm -f`.
    pub fn removeFile(g: Guest, path: []const u8) !void {
        Io.Dir.cwd().deleteFile(g.io, path) catch |e| switch (e) {
            error.FileNotFound => {},
            else => return g.fail("{s}: {t}", .{ path, e }),
        };
    }

    pub fn makePath(g: Guest, path: []const u8) !void {
        Io.Dir.cwd().createDirPath(g.io, path) catch |e| return g.fail("{s}: {t}", .{ path, e });
    }

    /// Gives `path` to the test user, through libc, as Zig 0.17's
    /// `Io.Threaded` doesn't implement `Dir.setFileOwner` (it panics).
    pub fn chownTest(g: Guest, path: []const u8) !void {
        const z = try g.arena.dupeSentinel(u8, path, 0);
        if (c.fchownat(c.AT.FDCWD, z, uid, gid, 0) != 0) return g.fail("chown {s}: {t}", .{ path, c.errno(@as(c_int, -1)) });
    }

    pub fn exists(g: Guest, path: []const u8) bool {
        _ = Io.Dir.cwd().statFile(g.io, path, .{}) catch return false;
        return true;
    }

    pub fn isDir(g: Guest, path: []const u8) bool {
        const st = Io.Dir.cwd().statFile(g.io, path, .{}) catch return false;
        return st.kind == .directory;
    }

    pub fn isMountpoint(g: Guest, path: []const u8) !bool {
        return g.succeeds(10, &.{ "mountpoint", "-q", path });
    }

    /// Drops caches after a sync, as `sync; echo 3 >/proc/sys/vm/drop_caches`.
    pub fn dropCaches(g: Guest) !void {
        c.sync();
        try g.writeFile("/proc/sys/vm/drop_caches", "3\n");
    }

    /// terrarium's named network hands out a default route via the VM's
    /// own address and a DNS server that doesn't answer, and
    /// systemd-resolved can wedge; resolve through 1.1.1.1 over the NAT
    /// interface instead. Then installs `packages` with dnf.
    pub fn prepNetwork(g: Guest, packages: []const []const u8) !void {
        const routes = try g.output(10, &.{ "ip", "route", "show", "default" });
        if (routeVia(routes, "enp0s2")) |route| {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(g.arena, &.{ "ip", "route", "del" });
            var words = std.mem.tokenizeAny(u8, route, " \t");
            while (words.next()) |w| try argv.append(g.arena, w);
            try g.run(10, argv.items);
        }
        const nsswitch = "/etc/nsswitch.conf";
        try g.writeFile(nsswitch, try hostsLine(g.arena, try g.readFile(nsswitch, 1 << 20)));
        try g.removeFile("/etc/resolv.conf");
        try g.writeFile("/etc/resolv.conf", "nameserver 1.1.1.1\n");
        const dnf = [_][]const u8{ "dnf", "-y", "-q", "install" };
        try g.run(600, try std.mem.concat(g.arena, []const u8, &.{ &dnf, packages }));
    }

    /// The test user and group, if missing; `shell` for useradd's -s.
    pub fn addTestUser(g: Guest, shell: ?[]const u8) !void {
        if (!try g.succeeds(10, &.{ "getent", "group", user }))
            try g.run(30, &.{ "groupadd", "-g", "501", user });
        if (!try g.succeeds(10, &.{ "id", user })) {
            if (shell) |s|
                try g.run(30, &.{ "useradd", "-u", "501", "-g", "501", "-M", "-N", "-s", s, user })
            else
                try g.run(30, &.{ "useradd", "-u", "501", "-g", "501", "-M", "-N", user });
        }
    }

    /// Becomes the test user for good, with it as the only group, as
    /// `runuser -u perf` leaves a process, so what follows reaches the
    /// server with the test user's credentials.
    pub fn becomeTestUser(g: Guest) !void {
        const groups = [_]c.gid_t{gid};
        if (setgroups(groups.len, &groups) != 0) return g.fail("setgroups: {t}", .{c.errno(@as(c_int, -1))});
        if (c.setgid(gid) != 0) return g.fail("setgid: {t}", .{c.errno(@as(c_int, -1))});
        if (c.setuid(uid) != 0) return g.fail("setuid: {t}", .{c.errno(@as(c_int, -1))});
    }

    /// The PIDs of processes named `name`, as `pidof` prints them, or
    /// null if none.
    pub fn pidof(g: Guest, name: []const u8) !?[]const u8 {
        const r = try g.capture(10, &.{ "pidof", name });
        if (!r.term.success()) return null;
        return std.mem.trim(u8, r.stdout, " \n");
    }
};

/// Reads a whole file, streaming, as /proc's files report no size (a
/// positional read of their stated size reads nothing).
pub fn readStreaming(io: Io, gpa: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(gpa, .limited(limit)) catch |e| switch (e) {
        error.ReadFailed => return reader.err orelse error.ReadFailed,
        else => |other| return other,
    };
}

extern "c" fn setgroups(size: usize, list: [*]const c.gid_t) c_int;

pub fn toSeconds(d: Io.Duration) f64 {
    return @as(f64, @floatFromInt(d.nanoseconds)) / std.time.ns_per_s;
}

/// The first line of `ip route show default`'s output that goes through
/// `device`, which on a named network points at the VM's own address.
pub fn routeVia(routes: []const u8, device: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, routes, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        while (words.next()) |w| {
            if (std.mem.eql(u8, w, "dev")) {
                const dev = words.next() orelse break;
                if (std.mem.eql(u8, dev, device)) return std.mem.trim(u8, line, " \t");
            }
        }
    }
    return null;
}

/// nsswitch.conf with its `hosts:` lines resolving by files and DNS only,
/// as `sed 's/^hosts:.*/hosts: files dns myhostname/'`.
pub fn hostsLine(arena: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(arena, '\n');
        first = false;
        try out.appendSlice(arena, if (std.mem.startsWith(u8, line, "hosts:")) "hosts: files dns myhostname" else line);
    }
    return out.toOwnedSlice(arena);
}

/// Parses a count or seconds argument, refusing anything else as a usage
/// error.
pub fn parseCount(comptime T: type, text: []const u8) error{Usage}!T {
    return std.fmt.parseUnsigned(T, text, 10) catch error.Usage;
}

/// Runs a tool's `main`, mapping its errors to exit statuses: usage errors
/// print `usage` and exit 2, failures (already reported) exit 1.
pub fn main(init: std.process.Init, usage: []const u8, comptime body: fn (Guest, []const []const u8) anyerror!void) !u8 {
    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out = Io.File.stdout().writer(init.io, &out_buffer);
    var err = Io.File.stderr().writer(init.io, &err_buffer);
    const arena = init.arena.allocator();
    const g: Guest = .{ .io = init.io, .arena = arena, .out = &out.interface, .err = &err.interface, .env = init.environ_map };
    const args = try init.minimal.args.toSlice(arena);
    body(g, args[1..]) catch |e| {
        g.out.flush() catch {};
        switch (e) {
            error.Usage => {
                try g.err.writeAll(usage);
                try g.err.flush();
                return 2;
            },
            error.Failed => return 1,
            else => {
                g.err.print("{t}\n", .{e}) catch {};
                g.err.flush() catch {};
                return 1;
            },
        }
    };
    try g.out.flush();
    return 0;
}

test routeVia {
    const routes =
        \\default via 192.168.213.1 dev enp0s1 proto dhcp src 192.168.213.10 metric 100
        \\default via 192.168.65.1 dev enp0s2 proto dhcp src 192.168.65.7 metric 101
        \\
    ;
    try std.testing.expectEqualStrings("default via 192.168.65.1 dev enp0s2 proto dhcp src 192.168.65.7 metric 101", routeVia(routes, "enp0s2").?);
    try std.testing.expect(routeVia(routes, "enp0s3") == null);
    try std.testing.expect(routeVia("", "enp0s2") == null);
}

test hostsLine {
    const got = try hostsLine(std.testing.allocator, "# x\nhosts:      files resolve [!UNAVAIL=return] myhostname dns\npasswd: files\n");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("# x\nhosts: files dns myhostname\npasswd: files\n", got);
}
