//! perf-server: the server side of the performance baseline, run as root in
//! a Fedora VM: setup, storage, znfsd or the kernel's nfsd, cache drops,
//! CPU counters, sync tracing, and profiles. See README.md beside this file.

const std = @import("std");
const guest = @import("guest");
const Guest = guest.Guest;

const usage =
    \\usage: perf-server prep | user | storage [GIB] | znfsd BIN | kernel | stop | drop | trim | cpu
    \\       | syncs SECONDS | profile SECONDS OUT [znfsd|all] | report OUT
    \\
;

const export_path = "/srv/perf";
const state_dir = "/var/lib/znfsd-perf";
const image = state_dir ++ "/disk.img";

const Command = enum { prep, user, storage, znfsd, kernel, stop, drop, trim, cpu, syncs, profile, report };

pub fn main(init: std.process.Init) !u8 {
    return guest.main(init, usage, run);
}

fn run(g: Guest, args: []const []const u8) !void {
    if (args.len == 0) return error.Usage;
    const command = std.meta.stringToEnum(Command, args[0]) orelse return error.Usage;
    const rest = args[1..];
    const clients = g.getenv("CLIENTS", "192.168.213.0/24");
    switch (command) {
        .prep => {
            if (rest.len != 0) return error.Usage;
            try g.prepNetwork(&.{ "nfs-utils", "rpcbind", "perf", "strace" });
        },
        .user => {
            if (rest.len != 0) return error.Usage;
            try g.addTestUser("/sbin/nologin");
        },
        .storage => {
            if (rest.len > 1) return error.Usage;
            const gib = if (rest.len == 1) try guest.parseCount(u32, rest[0]) else 3;
            try storage(g, gib);
        },
        .znfsd => {
            if (rest.len != 1) return error.Usage;
            try znfsd(g, rest[0], clients);
        },
        .kernel => {
            if (rest.len != 0) return error.Usage;
            try kernel(g, clients);
        },
        .stop => {
            if (rest.len != 0) return error.Usage;
            _ = try g.succeeds(60, &.{ "systemctl", "stop", "znfsd-perf" });
            _ = try g.succeeds(60, &.{ "systemctl", "stop", "nfs-server" });
        },
        .drop => {
            if (rest.len != 0) return error.Usage;
            try g.dropCaches();
        },
        .trim => {
            // Returns deleted blocks to the root file system, which the
            // loop file otherwise fills (a 5 GB root holds little else).
            if (rest.len != 0) return error.Usage;
            try g.run(300, &.{ "fstrim", export_path });
        },
        .cpu => {
            // Busy CPU time since boot, all CPUs, in seconds; diff two
            // readings.
            if (rest.len != 0) return error.Usage;
            // /proc/stat counts in USER_HZ, which `getconf CLK_TCK` gives:
            // 100 in every Linux ABI.
            const busy = busySeconds(try g.readFile("/proc/stat", 1 << 20), 100) orelse
                return g.fail("/proc/stat: no cpu line", .{});
            try g.print("{d:.2}\n", .{busy});
        },
        .syncs => {
            if (rest.len != 1) return error.Usage;
            try syncs(g, try guest.parseCount(u32, rest[0]));
        },
        .profile => {
            if (rest.len < 2 or rest.len > 3) return error.Usage;
            const secs = try guest.parseCount(u32, rest[0]);
            const what = std.meta.stringToEnum(Profiled, if (rest.len == 3) rest[2] else "znfsd") orelse return error.Usage;
            try profile(g, secs, rest[1], what);
        },
        .report => {
            if (rest.len != 1) return error.Usage;
            try report(g, rest[0]);
        },
    }
}

/// ext4 on a loop device over a file on the VM's root file system (btrfs,
/// copy-on-write off), with direct I/O so pages aren't cached twice.
fn storage(g: Guest, gib: u32) !void {
    try g.makePath(state_dir);
    try g.makePath(export_path);
    if (!try g.isMountpoint(export_path)) {
        try g.removeFile(image);
        // Empty, as chattr +C takes only on a file with no data yet.
        const file = std.Io.Dir.cwd().createFile(g.io, image, .{}) catch |e| return g.fail("{s}: {t}", .{ image, e });
        defer file.close(g.io);
        _ = try g.succeeds(10, &.{ "chattr", "+C", image });
        file.setLength(g.io, @as(u64, gib) << 30) catch |e| return g.fail("{s}: {t}", .{ image, e });
        const dev = std.mem.trim(u8, try g.output(30, &.{ "losetup", "--direct-io=on", "-f", "--show", image }), " \n");
        try g.run(300, &.{ "mkfs.ext4", "-q", dev });
        try g.run(30, &.{ "mount", dev, export_path });
    }
    try g.chownTest(export_path);
    try g.print("{s}\n", .{lastLine(try g.output(10, &.{ "df", "-hT", export_path }))});
}

/// znfsd as the test user, the export's owner, with only
/// CAP_DAC_READ_SEARCH (to find files by handle), on its fixed ports,
/// registered with the VM's rpcbind; the test user writes, all read;
/// `insecure`, as the Mac's mount as a user can't take `resvport`.
fn znfsd(g: Guest, bin: []const u8, clients: []const u8) !void {
    _ = try g.succeeds(60, &.{ "systemctl", "stop", "nfs-server", "rpc-statd", "nfs-mountd" });
    _ = try g.succeeds(30, &.{ "exportfs", "-ua" });
    _ = try g.succeeds(60, &.{ "systemctl", "stop", "znfsd-perf" });
    _ = try g.succeeds(10, &.{ "systemctl", "reset-failed", "znfsd-perf" });
    try g.run(60, &.{ "systemctl", "start", "rpcbind" });
    // Installed where SELinux lets systemd run it, as znfsd for pidof.
    try g.run(30, &.{ "install", "-m", "755", bin, "/usr/local/bin/znfsd" });
    _ = try g.succeeds(30, &.{ "restorecon", "/usr/local/bin/znfsd" });
    const spec = try std.fmt.allocPrint(g.arena, "{s}:writers={d},readers=*,insecure:{s}", .{ export_path, guest.uid, clients });
    try g.run(30, &.{
        "systemd-run",                             "--unit=znfsd-perf",    "--collect",
        "-p",                                      "User=" ++ guest.user,  "-p",
        "AmbientCapabilities=CAP_DAC_READ_SEARCH", "/usr/local/bin/znfsd", "serve",
        spec,
    });
    try g.sleep(2000);
    try g.run(10, &.{ "systemctl", "is-active", "znfsd-perf" });
    const pids = try g.pidof("znfsd") orelse return g.fail("znfsd: not running", .{});
    try g.print("{s}\n", .{pids});
}

/// Linux's nfsd on the same storage: sync, root squash, read-write.
fn kernel(g: Guest, clients: []const u8) !void {
    _ = try g.succeeds(60, &.{ "systemctl", "stop", "znfsd-perf" });
    try g.run(30, &.{ "nfsconf", "--set", "nfsd", "vers3", "y" });
    try g.writeFile("/etc/exports.d/perf.exports", try std.fmt.allocPrint(g.arena, "{s} {s}(rw,sync,no_subtree_check,insecure)\n", .{ export_path, clients }));
    // 1 MiB transfers, as znfsd offers (the default scales with RAM: 256
    // KiB at 2 GB); settable only while nfsd is stopped.
    try g.run(60, &.{ "systemctl", "stop", "nfs-server" });
    if (!try g.isMountpoint("/proc/fs/nfsd")) try g.run(10, &.{ "mount", "-t", "nfsd", "nfsd", "/proc/fs/nfsd" });
    const block = try guest.parseCount(u32, g.getenv("KERNEL_BLOCK", "1048576"));
    try g.writeFile("/proc/fs/nfsd/max_block_size", try std.fmt.allocPrint(g.arena, "{d}\n", .{block}));
    try g.run(60, &.{ "systemctl", "start", "nfs-server" });
    try g.run(30, &.{ "exportfs", "-ra" });
    // A first start's mountd can exit, not finding etab yet.
    try g.run(60, &.{ "systemctl", "restart", "nfs-mountd" });
    // Fedora 45's nfsdctl can start no threads ("Protocol not supported").
    if (std.mem.eql(u8, try procValue(g, "threads"), "0")) _ = try g.succeeds(20, &.{ "rpc.nfsd", "16" });
    try g.run(30, &.{ "exportfs", "-v" });
    try g.print("threads {s}, max_block_size {s}\n", .{ try procValue(g, "threads"), try procValue(g, "max_block_size") });
}

fn procValue(g: Guest, name: []const u8) ![]const u8 {
    const path = try std.fmt.allocPrint(g.arena, "/proc/fs/nfsd/{s}", .{name});
    return std.mem.trim(u8, try g.readFile(path, 4096), " \n");
}

/// Which files znfsd syncs, and how many directory changes it makes, for
/// `secs` while a client works.
fn syncs(g: Guest, secs: u32) !void {
    const pid = try g.pidof("znfsd") orelse return g.fail("znfsd: not running", .{});
    const out = state_dir ++ "/syncs.txt";
    try g.interruptAfter(secs, &.{
        "strace",                                                                                  "-f", "-y", "-qq", "-o", out, "-e",
        "trace=fsync,fdatasync,syncfs,sync_file_range,mkdirat,unlinkat,renameat,renameat2,openat", "-p", pid,
    });
    const tally = try Tally.of(g.arena, try g.readFile(out, 1 << 30));
    try g.print("syncs: {d}\n", .{tally.syncs});
    // Synced paths, each marked dir or file as it is now (a removed one
    // counts as a file, so keep what the client made until this ends).
    var dirs: usize = 0;
    for (tally.synced.keys()) |path| {
        if (g.isDir(path)) dirs += 1;
    }
    try g.print("synced paths: {d} dirs, {d} files\n", .{ dirs, tally.synced.count() - dirs });
    try g.print("creates {d}, mkdirs {d}, unlinks {d}, renames {d}\n", .{ tally.creates, tally.mkdirs, tally.unlinks, tally.renames });
}

const Profiled = enum { znfsd, all };

/// Samples znfsd (or every CPU, for the kernel's nfsd) for `secs`.
fn profile(g: Guest, secs: u32, out: []const u8, what: Profiled) !void {
    const sleep = [_][]const u8{ "--", "sleep", try std.fmt.allocPrint(g.arena, "{d}", .{secs}) };
    const record = [_][]const u8{ "perf", "record", "-q", "-F", "499" };
    const argv = switch (what) {
        .znfsd => try std.mem.concat(g.arena, []const u8, &.{
            &record, &.{ "--call-graph", "dwarf,16384", "-p", try g.pidof("znfsd") orelse return g.fail("znfsd: not running", .{}), "-o", out }, &sleep,
        }),
        .all => try std.mem.concat(g.arena, []const u8, &.{ &record, &.{ "-a", "-g", "-o", out }, &sleep }),
    };
    try g.run(secs + 120, argv);
}

/// Self time by symbol, then time including callees.
fn report(g: Guest, out: []const u8) !void {
    const self = try g.output(600, &.{ "perf", "report", "-i", out, "--stdio", "--no-children", "--sort", "sym", "--percent-limit", "1" });
    try writeRows(g, self, 30);
    try g.print("---\n", .{});
    const children = try g.output(600, &.{ "perf", "report", "-i", out, "--stdio", "--children", "--sort", "sym", "--percent-limit", "3", "-g", "none" });
    try writeRows(g, children, 60);
}

fn writeRows(g: Guest, text: []const u8, limit: usize) !void {
    var rows = Rows{ .lines = std.mem.splitScalar(u8, text, '\n') };
    var n: usize = 0;
    while (rows.next()) |row| : (n += 1) {
        if (n == limit) break;
        try g.out.print("{s}\n", .{row});
    }
    try g.out.flush();
}

/// perf report's rows: lines of spaces then a digit, as `grep -E '^ +[0-9]'`.
const Rows = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    fn next(r: *Rows) ?[]const u8 {
        while (r.lines.next()) |line| {
            const digits = std.mem.trimStart(u8, line, " ");
            if (digits.len < line.len and digits.len > 0 and std.ascii.isDigit(digits[0])) return line;
        }
        return null;
    }
};

/// Busy seconds since boot from /proc/stat's `cpu` line: user, nice,
/// system, irq, and softirq, at `hz` ticks a second.
fn busySeconds(stat: []const u8, hz: u32) ?f64 {
    var lines = std.mem.splitScalar(u8, stat, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "cpu ")) continue;
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next();
        var ticks: u64 = 0;
        var i: usize = 0;
        while (fields.next()) |f| : (i += 1) {
            // user nice system idle iowait irq softirq ...
            switch (i) {
                0, 1, 2, 5, 6 => ticks += std.fmt.parseUnsigned(u64, f, 10) catch return null,
                else => {},
            }
        }
        return @as(f64, @floatFromInt(ticks)) / @as(f64, @floatFromInt(hz));
    }
    return null;
}

/// What an `strace -f -y` log of znfsd shows: sync calls, the paths
/// fsync, fdatasync, and syncfs synced, and directory changes, each call
/// counted once by name (its `<... resumed>` line aside).
const Tally = struct {
    syncs: usize = 0,
    creates: usize = 0,
    mkdirs: usize = 0,
    unlinks: usize = 0,
    renames: usize = 0,
    synced: std.StringArrayHashMapUnmanaged(void) = .empty,

    fn of(arena: std.mem.Allocator, log: []const u8) !Tally {
        var t: Tally = .{};
        var lines = std.mem.splitScalar(u8, log, '\n');
        while (lines.next()) |line| {
            const call = callOf(line) orelse continue;
            const name = call.name;
            if (eql(name, "fsync") or eql(name, "fdatasync") or eql(name, "syncfs") or eql(name, "sync_file_range")) t.syncs += 1;
            if (eql(name, "fsync") or eql(name, "fdatasync") or eql(name, "syncfs")) {
                if (call.path) |p| try t.synced.put(arena, p, {});
            }
            if (eql(name, "openat") and std.mem.indexOf(u8, line, "O_CREAT") != null) t.creates += 1;
            if (eql(name, "mkdirat")) t.mkdirs += 1;
            if (eql(name, "unlinkat")) t.unlinks += 1;
            if (eql(name, "renameat") or eql(name, "renameat2")) t.renames += 1;
        }
        return t;
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// A traced call: its name, and the path of its first argument if strace
/// decoded it (`-y`'s `FD<PATH>`).
const Call = struct { name: []const u8, path: ?[]const u8 };

/// Parses `PID NAME(FD<PATH>, ...` as `strace -f` writes it; null for
/// other lines (`<... NAME resumed>`, signals, exits).
fn callOf(line: []const u8) ?Call {
    const space = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const rest = std.mem.trimStart(u8, line[space..], " ");
    const open = std.mem.indexOfScalar(u8, rest, '(') orelse return null;
    const name = rest[0..open];
    if (name.len == 0) return null;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return null;
    const args = rest[open + 1 ..];
    var digits: usize = 0;
    while (digits < args.len and std.ascii.isDigit(args[digits])) digits += 1;
    if (digits == 0 or digits == args.len or args[digits] != '<') return .{ .name = name, .path = null };
    const end = std.mem.indexOfScalarPos(u8, args, digits + 1, '>') orelse return .{ .name = name, .path = null };
    return .{ .name = name, .path = args[digits + 1 .. end] };
}

fn lastLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    const nl = std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse return trimmed;
    return trimmed[nl + 1 ..];
}

test busySeconds {
    const stat = "cpu  100 20 30 5000 40 5 5 0 0 0\ncpu0 1 2 3 4 5 6 7\n";
    try std.testing.expectEqual(@as(?f64, 1.6), busySeconds(stat, 100));
    try std.testing.expectEqual(@as(?f64, null), busySeconds("intr 1\n", 100));
}

test Tally {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const log =
        \\812 openat(5</srv/perf/dirops>, "f1", O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC, 0644) = 9</srv/perf/dirops/f1>
        \\812 fsync(9</srv/perf/dirops/f1>) = 0
        \\813 fsync(5</srv/perf/dirops> <unfinished ...>
        \\813 <... fsync resumed>) = 0
        \\812 fdatasync(5</srv/perf/dirops>) = 0
        \\812 mkdirat(5</srv/perf/dirops>, "d1", 0755) = 0
        \\812 renameat2(5</srv/perf/dirops>, "f1", 5</srv/perf/dirops>, "g1", 0) = 0
        \\812 unlinkat(5</srv/perf/dirops>, "g1", 0) = 0
        \\812 openat(5</srv/perf/dirops>, "g1", O_RDONLY) = 9</srv/perf/dirops/g1>
        \\812 sync_file_range(9</srv/perf/dirops/g1>, 0, 0, 0) = 0
        \\812 +++ killed by SIGKILL +++
    ;
    const t = try Tally.of(arena.allocator(), log);
    try std.testing.expectEqual(4, t.syncs);
    try std.testing.expectEqual(1, t.creates);
    try std.testing.expectEqual(1, t.mkdirs);
    try std.testing.expectEqual(1, t.unlinks);
    try std.testing.expectEqual(1, t.renames);
    try std.testing.expectEqual(2, t.synced.count());
}

test Rows {
    var rows = Rows{ .lines = std.mem.splitScalar(u8, "# header\n\n    18.70%  [k] __arch_copy_to_user\n  4.1%  x\n#\n", '\n') };
    try std.testing.expectEqualStrings("    18.70%  [k] __arch_copy_to_user", rows.next().?);
    try std.testing.expectEqualStrings("  4.1%  x", rows.next().?);
    try std.testing.expect(rows.next() == null);
}
