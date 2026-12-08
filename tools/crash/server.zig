//! crash-server: the server side of the crash-consistency audit, run as
//! root in a Fedora VM: znfsd started plainly or under strace, which can
//! SIGKILL it at the Nth call of a system call on one file; kills; state
//! file checks; whole-VM crashes. See README.md beside this file.

const std = @import("std");
const Io = std.Io;
const guest = @import("guest");
const Guest = guest.Guest;

const usage =
    \\usage: crash-server prep | storage | start [SYSCALL WHEN FILE] | attach SYSCALL WHEN FILE | kill
    \\       | wait-dead SECONDS | unregister | check [LABEL] | save | restore STATE
    \\       | monitor NAME ADDRESS | trace SECONDS | crash
    \\
;

const export_path = "/srv/crash";
const ext = "/srv/ext";
const state_dir = "/var/lib/znfsd-crash";
const state_file = state_dir ++ "/state";
const config = state_dir ++ "/znfsd.conf";
const socket = "/run/znfsd-crash.sock";
const log_path = state_dir ++ "/znfsd.log";
const evidence = state_dir ++ "/evidence";

/// ONC RPC programs znfsd registers: NFS, MOUNT, NLM, and NSM.
const programs = [_][]const u8{ "100003", "100005", "100021", "100024" };

const Command = enum { prep, storage, start, attach, kill, @"wait-dead", unregister, check, save, restore, monitor, trace, crash };

pub fn main(init: std.process.Init) !u8 {
    return guest.main(init, usage, run);
}

fn run(g: Guest, args: []const []const u8) !void {
    if (args.len == 0) return error.Usage;
    const command = std.meta.stringToEnum(Command, args[0]) orelse return error.Usage;
    const rest = args[1..];
    const bin = g.getenv("BIN", "/usr/local/bin/znfsd");
    switch (command) {
        .prep => {
            // As perf-server prep, then the host name and test user.
            if (rest.len != 0) return error.Usage;
            try g.prepNetwork(&.{ "nfs-utils", "rpcbind", "strace" });
            try g.run(30, &.{ "hostnamectl", "set-hostname", "server" });
            try g.addTestUser("/sbin/nologin");
        },
        .storage => {
            if (rest.len != 0) return error.Usage;
            try storage(g);
        },
        .start => {
            if (rest.len != 0 and rest.len != 3) return error.Usage;
            const inject: ?Injection = if (rest.len == 3) try .parse(rest) else null;
            try start(g, bin, inject);
        },
        .attach => {
            if (rest.len != 3) return error.Usage;
            try attach(g, try .parse(rest));
        },
        .kill => {
            // SIGKILL, then forget its registrations, which a killed znfsd
            // leaves.
            if (rest.len != 0) return error.Usage;
            if (try g.pidof("znfsd")) |pids| {
                var it = std.mem.tokenizeScalar(u8, pids, ' ');
                while (it.next()) |pid| std.posix.kill(std.fmt.parseInt(std.posix.pid_t, pid, 10) catch continue, .KILL) catch {};
            }
            try waitDead(g, 5);
            try unregister(g);
        },
        .@"wait-dead" => {
            if (rest.len != 1) return error.Usage;
            try waitDead(g, try guest.parseCount(u32, rest[0]));
        },
        .unregister => {
            if (rest.len != 0) return error.Usage;
            try unregister(g);
        },
        .check => {
            if (rest.len > 1) return error.Usage;
            try check(g, if (rest.len == 1) rest[0] else "check");
        },
        .save => {
            // Keeps the stopped daemon's state file as the starting point
            // for restore.
            if (rest.len != 0) return error.Usage;
            try g.run(30, &.{ "rm", "-rf", state_dir ++ "/saved" });
            try g.makePath(state_dir ++ "/saved");
            try g.run(30, &.{ "cp", "-p", state_file, state_dir ++ "/saved/" });
        },
        .restore => {
            // Puts the saved state file back with NSM state STATE (odd, and
            // above any the client has seen, so its statd takes the next
            // notice as news).
            if (rest.len != 1) return error.Usage;
            const n = try guest.parseCount(u32, rest[0]);
            try g.writeFile(state_file, try withState(g.arena, try g.readFile(state_dir ++ "/saved/state", 64 << 20), n));
        },
        .monitor => {
            // A monitored host that never answers, as a crashed client,
            // which keeps the next start's notices retrying (and its grace
            // period on); znfsd must be stopped.
            if (rest.len != 2) return error.Usage;
            const line = try std.fmt.allocPrint(g.arena, "monitor {s} {s}", .{ rest[0], rest[1] });
            const text = if (g.exists(state_file)) try g.readFile(state_file, 64 << 20) else "";
            if (!hasLine(text, line)) {
                const file = try openAppend(g, state_file);
                defer file.close(g.io);
                file.writeStreamingAll(g.io, try std.fmt.allocPrint(g.arena, "{s}\n", .{line})) catch |e| return g.fail("{s}: {t}", .{ state_file, e });
            }
        },
        .trace => {
            if (rest.len != 1) return error.Usage;
            try trace(g, try guest.parseCount(u32, rest[0]));
        },
        .crash => {
            // Reboots at once, syncing nothing, as a power loss would leave
            // the guest's disk (the host's own cache aside). The exec's
            // connection drops; wait for the guest to come back.
            if (rest.len != 0) return error.Usage;
            try g.writeFile("/proc/sysrq-trigger", "b\n");
        },
    }
}

/// The durability export on the root file system (btrfs on the virtio
/// disk, no loop device), and an ext4 one on a loop device, which reuses
/// inode numbers, for checking that old handles never reach new files. The
/// loop device isn't set up again at boot; run this after a crash.
fn storage(g: Guest) !void {
    for ([_][]const u8{ state_dir, export_path, ext }) |d| try g.makePath(d);
    try g.chownTest(export_path);
    if (!try g.isMountpoint(ext)) {
        const img = state_dir ++ "/ext.img";
        if (!g.exists(img)) {
            const file = Io.Dir.cwd().createFile(g.io, img, .{}) catch |e| return g.fail("{s}: {t}", .{ img, e });
            defer file.close(g.io);
            file.setLength(g.io, 256 << 20) catch |e| return g.fail("{s}: {t}", .{ img, e });
            try g.run(120, &.{ "mkfs.ext4", "-q", img });
        }
        try g.run(30, &.{ "mount", "-o", "loop", img, ext });
    }
    try g.chownTest(ext);
    for ([_][]const u8{ export_path, ext }) |d| {
        const mount = try g.output(10, &.{ "findmnt", "-no", "SOURCE,FSTYPE,OPTIONS", "-T", d });
        try g.print("{s} {s}\n", .{ d, std.mem.trim(u8, mount, " \n") });
    }
}

/// strace's fault injection: SIGKILL on entering the `when`th `syscall` on
/// `file` (`-P`), so the call doesn't happen.
const Injection = struct {
    syscall: []const u8,
    when: u32,
    file: []const u8,

    fn parse(args: []const []const u8) error{Usage}!Injection {
        return .{ .syscall = args[0], .when = try guest.parseCount(u32, args[1]), .file = args[2] };
    }

    fn argv(i: Injection, g: Guest) ![]const []const u8 {
        return g.arena.dupe([]const u8, &.{
            "-f", "-qq",
            "-o", state_dir ++ "/strace.log",
            "-e", try std.fmt.allocPrint(g.arena, "trace={s}", .{i.syscall}),
            "-e", try std.fmt.allocPrint(g.arena, "inject={s}:signal=KILL:when={d}", .{ i.syscall, i.when }),
            "-P", i.file,
        });
    }
};

/// Starts znfsd detached, appending to its log; with an injection, under
/// strace. Ready once the daemon answers `activity`, or gone.
fn start(g: Guest, bin: []const u8, inject: ?Injection) !void {
    try g.makePath(state_dir);
    try g.run(60, &.{ "systemctl", "start", "rpcbind" });
    const log = try openAppend(g, log_path);
    defer log.close(g.io);
    var header: std.ArrayList(u8) = .empty;
    try header.print(g.arena, "=== start {f}", .{timeOfDay(Io.Clock.real.now(g.io))});
    if (inject) |i| try header.print(g.arena, " inject {s} #{d} on {s}", .{ i.syscall, i.when, i.file });
    try header.append(g.arena, '\n');
    log.writeStreamingAll(g.io, header.items) catch |e| return g.fail("{s}: {t}", .{ log_path, e });

    const clients = g.getenv("CLIENTS", "192.168.213.0/24");
    const daemon = [_][]const u8{
        bin,                                                                      "--state",                                                        state_file, "--config", config, "--socket", socket, "serve",
        try std.fmt.allocPrint(g.arena, "{s}:rw:{s}", .{ export_path, clients }), try std.fmt.allocPrint(g.arena, "{s}:rw:{s}", .{ ext, clients }),
    };
    const argv = if (inject) |i|
        try std.mem.concat(g.arena, []const u8, &.{ &.{ "setsid", "strace" }, try i.argv(g), &daemon })
    else
        try std.mem.concat(g.arena, []const u8, &.{ &.{"setsid"}, &daemon });
    try g.spawnDetached(argv, log);

    for (0..100) |_| {
        try g.sleep(100);
        if (try g.pidof("znfsd") == null) {
            try g.print("znfsd: exited\n", .{});
            try g.out.writeAll(lastLines(try g.readFile(log_path, 64 << 20), 5));
            try g.out.flush();
            return error.Failed;
        }
        if (try g.succeeds(5, &.{ bin, "--socket", socket, "activity" })) break;
    }
    try g.print("znfsd {s}\n", .{try g.pidof("znfsd") orelse "none"});
}

/// Attaches strace to the running znfsd, which then kills it on entering
/// the WHENth SYSCALL on FILE, counted per thread from now; FILE may be the
/// state file's directory, to kill just after a change and before what it
/// stores (its rename, or the directory's sync after).
fn attach(g: Guest, inject: Injection) !void {
    const pid = try g.pidof("znfsd") orelse return g.fail("znfsd: not running", .{});
    try g.spawnDetached(try std.mem.concat(g.arena, []const u8, &.{ &.{ "setsid", "strace" }, try inject.argv(g), &.{ "-p", pid } }), null);
    try g.sleep(1000);
    try g.print("attached\n", .{});
}

fn waitDead(g: Guest, seconds: u32) !void {
    var i: u64 = 0;
    while (try g.pidof("znfsd") != null) : (i += 1) {
        if (i >= @as(u64, seconds) * 10) return g.fail("znfsd: still running", .{});
        try g.sleep(100);
    }
}

fn unregister(g: Guest) !void {
    for (programs) |p| {
        for ([_][]const u8{ "1", "2", "3", "4" }) |v| _ = try g.succeeds(10, &.{ "rpcinfo", "-d", p, v });
    }
}

/// Copies the state file as it is (evidence) and shows it; the live file
/// stays for znfsd's next start.
fn check(g: Guest, label: []const u8) !void {
    const dir = try std.fmt.allocPrint(g.arena, "{s}/{s}", .{ evidence, label });
    try g.run(30, &.{ "rm", "-rf", dir });
    try g.makePath(dir);
    _ = try g.succeeds(30, &.{ "cp", "-p", state_file, try std.fmt.allocPrint(g.arena, "{s}/", .{dir}) });

    // The state file and any temporary ones beside it, by name, with sizes.
    var names: std.ArrayList([]const u8) = .empty;
    var sizes: std.StringHashMapUnmanaged(u64) = .empty;
    var d = Io.Dir.cwd().openDir(g.io, state_dir, .{ .iterate = true }) catch |e| return g.fail("{s}: {t}", .{ state_dir, e });
    defer d.close(g.io);
    var it = d.iterate();
    while (it.next(g.io) catch |e| return g.fail("{s}: {t}", .{ state_dir, e })) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "state")) continue;
        const name = try g.arena.dupe(u8, entry.name);
        const st = d.statFile(g.io, name, .{ .follow_symlinks = false }) catch continue;
        try names.append(g.arena, name);
        try sizes.put(g.arena, name, st.size);
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    try g.out.writeAll("files: ");
    for (names.items) |name| try g.out.print("{s} {d}; ", .{ name, sizes.get(name).? });
    try g.out.writeAll("\n");

    const copy = try std.fmt.allocPrint(g.arena, "{s}/state", .{dir});
    if (g.exists(copy)) {
        const s = summarize(try g.readFile(copy, 64 << 20));
        try g.out.print("{s}\nmonitors ", .{s.state orelse "state none"});
        var lines = std.mem.splitScalar(u8, s.text, '\n');
        while (lines.next()) |line| {
            if (monitorOf(line)) |m| try g.out.print("{s}@{s} ", .{ m.name, m.address });
        }
        try g.out.writeAll("\n");
    } else {
        try g.out.writeAll("no state file\n");
    }
    try g.out.flush();
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// znfsd's writes and syncs on its state file and renames, in order, for
/// `seconds`, to choose WHEN for start's and attach's injections.
fn trace(g: Guest, seconds: u32) !void {
    const pid = try g.pidof("znfsd") orelse return g.fail("znfsd: not running", .{});
    const log = state_dir ++ "/trace.log";
    try g.interruptAfter(seconds, &.{ "strace", "-f", "-qq", "-y", "-o", log, "-e", "trace=pwrite64,fsync,renameat,renameat2", "-p", pid });
    var runs: Runs = .{};
    var lines = std.mem.splitScalar(u8, try g.readFile(log, 1 << 30), '\n');
    while (lines.next()) |line| {
        if (lines.peek() == null and line.len == 0) break;
        if (runs.add(traceStep(line))) |done| try g.out.print("{d:>7} {f}\n", .{ done.count, done.step });
    }
    if (runs.last) |done| try g.out.print("{d:>7} {f}\n", .{ done.count, done.step });
    try g.out.flush();
}

/// A trace line with its call's arguments cut to the first one's path:
/// `PID fsync(5</var/lib/x/state>) = 0` as `PID fsync /var/lib/x/state`,
/// as `sed -E 's/\(([0-9]+)<([^>]*)>.*/ \2/'`; others unchanged.
fn traceStep(line: []const u8) Step {
    const open = std.mem.indexOfScalar(u8, line, '(') orelse return .{ .head = line, .path = null };
    var i = open + 1;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    if (i == open + 1 or i == line.len or line[i] != '<') return .{ .head = line, .path = null };
    const end = std.mem.indexOfScalarPos(u8, line, i + 1, '>') orelse return .{ .head = line, .path = null };
    return .{ .head = line[0..open], .path = line[i + 1 .. end] };
}

const Step = struct {
    head: []const u8,
    path: ?[]const u8,

    fn eql(a: Step, b: Step) bool {
        if (!std.mem.eql(u8, a.head, b.head)) return false;
        if (a.path == null or b.path == null) return a.path == null and b.path == null;
        return std.mem.eql(u8, a.path.?, b.path.?);
    }

    pub fn format(s: Step, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeAll(s.head);
        if (s.path) |p| try w.print(" {s}", .{p});
    }
};

/// Counts runs of equal steps, as `uniq -c`.
const Runs = struct {
    last: ?Run = null,

    const Run = struct { step: Step, count: usize };

    /// Adds a step, returning the run it ended, if any.
    fn add(r: *Runs, step: Step) ?Run {
        if (r.last) |*last| {
            if (last.step.eql(step)) {
                last.count += 1;
                return null;
            }
            const done = last.*;
            r.last = .{ .step = step, .count = 1 };
            return done;
        }
        r.last = .{ .step = step, .count = 1 };
        return null;
    }
};

const Summary = struct { state: ?[]const u8, text: []const u8 };

/// The state file's `state N` line, if any.
fn summarize(text: []const u8) Summary {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "state ")) return .{ .state = line, .text = text };
    }
    return .{ .state = null, .text = text };
}

const Monitor = struct { name: []const u8, address: []const u8 };

fn monitorOf(line: []const u8) ?Monitor {
    if (!std.mem.startsWith(u8, line, "monitor ")) return null;
    var words = std.mem.tokenizeScalar(u8, line["monitor ".len..], ' ');
    const name = words.next() orelse return null;
    return .{ .name = name, .address = words.next() orelse "" };
}

/// The state file with its `state` line set to `n`.
fn withState(arena: std.mem.Allocator, text: []const u8, n: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(arena, '\n');
        first = false;
        if (std.mem.startsWith(u8, line, "state ")) try out.print(arena, "state {d}", .{n}) else try out.appendSlice(arena, line);
    }
    return out.toOwnedSlice(arena);
}

fn hasLine(text: []const u8, want: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, line, want)) return true;
    return false;
}

/// Opens `path` for appending, creating it (0644) if missing, so writers
/// sharing it (znfsd and strace, then the next start) don't overwrite.
fn openAppend(g: Guest, path: []const u8) !Io.File {
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o644) catch |e|
        return g.fail("{s}: {t}", .{ path, e });
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

fn lastLines(text: []const u8, n: usize) []const u8 {
    var end = text.len;
    if (end > 0 and text[end - 1] == '\n') end -= 1;
    var found: usize = 0;
    var i = end;
    while (i > 0) : (i -= 1) {
        if (text[i - 1] == '\n') {
            found += 1;
            if (found == n) return text[i..];
        }
    }
    return text;
}

/// UTC time of day, `HH:MM:SS.NNNNNNNNN`, as `date +%T.%N` in the guests.
fn timeOfDay(t: Io.Timestamp) std.fmt.Alt(Io.Timestamp, formatTimeOfDay) {
    return .{ .data = t };
}

fn formatTimeOfDay(t: Io.Timestamp, w: *Io.Writer) Io.Writer.Error!void {
    const ns: u64 = @intCast(@mod(t.nanoseconds, std.time.ns_per_day));
    const s = ns / std.time.ns_per_s;
    try w.print("{d:0>2}:{d:0>2}:{d:0>2}.{d:0>9}", .{ s / 3600, s / 60 % 60, s % 60, ns % std.time.ns_per_s });
}

test traceStep {
    var buf: [128]u8 = undefined;
    const s = traceStep("1203  pwrite64(7</var/lib/znfsd-crash/.state.tmp.a1b2>, \"# znfsd\"..., 120, 0) = 120");
    try std.testing.expectEqualStrings("1203  pwrite64 /var/lib/znfsd-crash/.state.tmp.a1b2", try std.fmt.bufPrint(&buf, "{f}", .{s}));
    const plain = traceStep("1203  +++ killed by SIGKILL +++");
    try std.testing.expectEqualStrings("1203  +++ killed by SIGKILL +++", try std.fmt.bufPrint(&buf, "{f}", .{plain}));
}

test Runs {
    var r: Runs = .{};
    try std.testing.expect(r.add(traceStep("1 fsync(3</a>) = 0")) == null);
    try std.testing.expect(r.add(traceStep("1 fsync(3</a>) = 0")) == null);
    const done = r.add(traceStep("1 renameat(3</a>, \"x\") = 0")).?;
    try std.testing.expectEqual(2, done.count);
    try std.testing.expectEqualStrings("/a", done.step.path.?);
    try std.testing.expectEqual(1, r.last.?.count);
}

test withState {
    const got = try withState(std.testing.allocator, "# znfsd state\nstate 41\nmonitor fedora 192.168.213.20\n", 1001);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("# znfsd state\nstate 1001\nmonitor fedora 192.168.213.20\n", got);
}

test summarize {
    const s = summarize("# x\nstate 7\nmonitor fedora 192.168.213.20\nmonitor %41b ::1\n");
    try std.testing.expectEqualStrings("state 7", s.state.?);
    try std.testing.expectEqualStrings("%41b", monitorOf("monitor %41b ::1").?.name);
    try std.testing.expect(summarize("").state == null);
    try std.testing.expect(hasLine("a\nmonitor x y\n", "monitor x y"));
    try std.testing.expect(!hasLine("a\nmonitor x yz\n", "monitor x y"));
}

test timeOfDay {
    var buf: [32]u8 = undefined;
    const t: Io.Timestamp = .{ .nanoseconds = (3 * std.time.ns_per_day) + (13 * 3600 + 4 * 60 + 5) * std.time.ns_per_s + 7 };
    try std.testing.expectEqualStrings("13:04:05.000000007", try std.fmt.bufPrint(&buf, "{f}", .{timeOfDay(t)}));
}

test lastLines {
    try std.testing.expectEqualStrings("c\nd\n", lastLines("a\nb\nc\nd\n", 2));
    try std.testing.expectEqualStrings("a\n", lastLines("a\n", 5));
}
