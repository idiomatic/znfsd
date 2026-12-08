//! crash-client: the Linux client side of the crash-consistency audit, run
//! as root; files are made and locked as the user perf (UID and GID 501).
//! See README.md beside this file.

const std = @import("std");
const Io = std.Io;
const c = std.c;
const guest = @import("guest");
const Guest = guest.Guest;

const usage =
    \\usage: crash-client prep | mount SERVER | umount | populate DIR COUNT | list DIR | hold DIR...
    \\       | held | lock FILE | trylock FILE | locked | block SERVER | unblock | ops DIR | verify DIR
    \\
;

const mnt = "/mnt/crash";
const ext = "/mnt/ext";
const work = "/var/tmp/znfsd-crash";

/// The holders' own commands, which `hold` and `lock` start detached:
/// each name is the marker `pkill -f` finds them by.
const holder = "znfsd-crash-holder";
const locker = "znfsd-crash-locker";

const Command = enum { prep, mount, umount, populate, list, hold, held, lock, trylock, locked, block, unblock, ops, verify, @"znfsd-crash-holder", @"znfsd-crash-locker" };

pub fn main(init: std.process.Init) !u8 {
    return guest.main(init, usage, run);
}

fn run(g: Guest, args: []const []const u8) !void {
    if (args.len == 0) return error.Usage;
    const command = std.meta.stringToEnum(Command, args[0]) orelse return error.Usage;
    const rest = args[1..];
    try g.makePath(work);
    g.chownTest(work) catch {};
    switch (command) {
        .prep => {
            // After perf-client prep, user, and the reboot it asks for: a
            // name of its own for NLM and NSM (both VMs boot as
            // "terrarium").
            if (rest.len != 0) return error.Usage;
            try g.run(30, &.{ "hostnamectl", "set-hostname", "fedora" });
            _ = try g.succeeds(60, &.{ "systemctl", "restart", "rpc-statd" });
            try g.makePath(mnt);
            try g.makePath(ext);
        },
        .mount => {
            if (rest.len != 1) return error.Usage;
            try mount(g, rest[0]);
        },
        .umount => {
            if (rest.len != 0) return error.Usage;
            try g.run(120, &.{ "umount", mnt, ext });
        },
        .populate => {
            if (rest.len != 2) return error.Usage;
            try populate(g, rest[0], try guest.parseCount(u32, rest[1]));
        },
        .list => {
            // READDIRPLUS, from a cold cache, so its replies carry every
            // handle.
            if (rest.len != 1) return error.Usage;
            try g.dropCaches();
            const listing = try g.output(1800, try g.as(work, &.{ "ls", "-l", rest[0] }));
            try g.print("listed {d}\n", .{std.mem.count(u8, listing, "\n")});
        },
        .hold => {
            if (rest.len == 0) return error.Usage;
            try hold(g, rest);
        },
        .held => {
            if (rest.len != 0) return error.Usage;
            try held(g);
        },
        .lock => {
            if (rest.len != 1) return error.Usage;
            try lock(g, rest[0]);
        },
        .trylock => {
            if (rest.len != 1) return error.Usage;
            try trylock(g, rest[0]);
        },
        .locked => {
            // The holder, and what the kernel said of reclaims.
            if (rest.len != 0) return error.Usage;
            const pgrep = try g.capture(10, &.{ "pgrep", "-af", "[z]nfsd-crash-locker" });
            if (pgrep.term.success()) try g.print("{s}", .{pgrep.stdout}) else try g.print("no locker\n", .{});
            const dmesg = try g.output(30, &.{"dmesg"});
            try g.print("{s}", .{try kernelNotes(g.arena, dmesg, 5)});
        },
        .block => {
            // Drops what this client sends to SERVER's NLM port, so it hears
            // a restart's notice but can't reclaim until unblock.
            if (rest.len != 1) return error.Usage;
            try g.run(30, &.{ "nft", "add", "table", "inet", "crash" });
            try g.run(30, &.{ "nft", "add", "chain", "inet", "crash", "out", "{ type filter hook output priority 0; }" });
            try g.run(30, &.{ "nft", "add", "rule", "inet", "crash", "out", "ip", "daddr", rest[0], "th", "dport", "32803", "drop" });
        },
        .unblock => {
            if (rest.len != 0) return error.Usage;
            try g.run(30, &.{ "nft", "delete", "table", "inet", "crash" });
        },
        .ops => {
            if (rest.len != 1) return error.Usage;
            try ops(g, rest[0]);
        },
        .verify => {
            if (rest.len != 1) return error.Usage;
            try verify(g, rest[0]);
        },
        .@"znfsd-crash-holder" => {
            if (rest.len == 0) return error.Usage;
            try holdFiles(g, rest);
        },
        .@"znfsd-crash-locker" => {
            if (rest.len != 1) return error.Usage;
            try holdLock(g, rest[0]);
        },
    }
}

fn mount(g: Guest, server: []const u8) !void {
    for ([_][]const u8{ mnt, ext }) |d| {
        if (try g.isMountpoint(d)) try g.run(120, &.{ "umount", d });
        try g.makePath(d);
    }
    try g.run(120, &.{ "mount", "-t", "nfs", "-o", "vers=3,proto=tcp", try std.fmt.allocPrint(g.arena, "{s}:/srv/crash", .{server}), mnt });
    try g.run(120, &.{ "mount", "-t", "nfs", "-o", "vers=3,proto=tcp", try std.fmt.allocPrint(g.arena, "{s}:/srv/ext", .{server}), ext });
    var lines = std.mem.splitScalar(u8, try g.readFile("/proc/mounts", 1 << 20), '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, " " ++ mnt ++ " ") != null or std.mem.indexOf(u8, line, " " ++ ext ++ " ") != null)
            try g.print("{s}\n", .{line});
    }
}

/// COUNT files in DIR, each holding its own path, for hold to check.
fn populate(g: Guest, dir: []const u8, count: u32) !void {
    try g.becomeTestUser();
    try g.makePath(dir);
    var buf: [4096]u8 = undefined;
    for (0..count) |i| {
        const path = try std.fmt.bufPrint(&buf, "{s}/f{d:0>5}", .{ dir, i });
        try g.writeFile(path, path);
    }
    try g.print("populated {s} with {d}\n", .{ dir, count });
}

/// Starts this tool's `command` detached, with `args`, its output to `log`,
/// then waits up to `tenths` tenths of a second for `ready` in the log, and
/// prints the log.
fn startHolder(g: Guest, command: []const u8, args: []const []const u8, log: []const u8, ready: []const u8, tenths: u32) !void {
    const exe = std.process.executablePathAlloc(g.io, g.arena) catch |e| return g.fail("executable path: {t}", .{e});
    const file = Io.Dir.cwd().createFile(g.io, log, .{}) catch |e| return g.fail("{s}: {t}", .{ log, e });
    defer file.close(g.io);
    try g.spawnDetached(try std.mem.concat(g.arena, []const u8, &.{ &.{ exe, command }, args }), file);
    var text: []const u8 = "";
    for (0..tenths) |_| {
        text = try g.readFile(log, 1 << 20);
        if (std.mem.indexOf(u8, text, ready) != null) break;
        try g.sleep(100);
    }
    try g.print("{s}", .{text});
}

/// Opens every regular file in each DIR (its handle from the reply that
/// found or made it, as the client caches it) and reads its first 4 KiB; on
/// SIGUSR1, reads each again through its open descriptor and reports ok
/// (the same bytes), stale, or WRONG (other bytes: another file, as nothing
/// changes the files meanwhile), to held.txt in the work directory.
fn hold(g: Guest, dirs: []const []const u8) !void {
    _ = try g.succeeds(10, &.{ "pkill", "-f", "[z]nfsd-crash-holder" });
    try g.removeFile(work ++ "/held.txt");
    // Ready once its signal mask is in place; SIGUSR1 before then kills it.
    try startHolder(g, holder, dirs, work ++ "/hold.log", "holding", 1200);
}

/// Drops the client's caches so reads go to the server, then has the
/// holder check its files.
fn held(g: Guest) !void {
    try g.dropCaches();
    try g.removeFile(work ++ "/held.txt");
    _ = try g.succeeds(10, &.{ "pkill", "-USR1", "-f", "[z]nfsd-crash-holder" });
    for (0..600) |_| {
        if (g.exists(work ++ "/held.txt")) {
            try g.print("{s}", .{try g.readFile(work ++ "/held.txt", 1 << 20)});
            return;
        }
        try g.sleep(100);
    }
    try g.print("held: no report in 60 s\n", .{});
}

const Held = struct { path: []const u8, fd: c.fd_t, first: []const u8 };

/// The holder itself, started by `hold`.
fn holdFiles(g: Guest, dirs: []const []const u8) !void {
    // Waits for SIGUSR1 with sigwait, so it's blocked before anything,
    // and every thread started after inherits the mask.
    var set = std.posix.sigemptyset();
    std.posix.sigaddset(&set, .USR1);
    std.posix.sigprocmask(c.SIG.BLOCK, &set, null);
    _ = c.setsid();
    try g.becomeTestUser();
    const limit = std.posix.getrlimit(.NOFILE) catch |e| return g.fail("getrlimit: {t}", .{e});
    std.posix.setrlimit(.NOFILE, .{ .cur = limit.max, .max = limit.max }) catch |e| return g.fail("setrlimit: {t}", .{e});

    var files: std.ArrayList(Held) = .empty;
    for (dirs) |dir| {
        const names = try regularFiles(g, dir);
        for (names) |name| {
            const path = try std.fmt.allocPrint(g.arena, "{s}/{s}", .{ dir, name });
            const file = Io.Dir.cwd().openFile(g.io, path, .{}) catch |e| return g.fail("{s}: {t}", .{ path, e });
            const first = switch (readFirst(g.arena, file.handle)) {
                .bytes => |b| b,
                .err => |e| return g.fail("{s}: {t}", .{ path, e }),
            };
            try files.append(g.arena, .{ .path = path, .fd = file.handle, .first = first });
        }
    }
    try g.print("holding {d}\n", .{files.items.len});

    while (true) {
        var sig: c_int = 0;
        if (c.sigwait(&set, &sig) != 0) continue;
        try reportHeld(g, files.items);
    }
}

fn regularFiles(g: Guest, dir: []const u8) ![]const []const u8 {
    var d = Io.Dir.cwd().openDir(g.io, dir, .{ .iterate = true }) catch |e| return g.fail("{s}: {t}", .{ dir, e });
    defer d.close(g.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (it.next(g.io) catch |e| return g.fail("{s}: {t}", .{ dir, e })) |entry| {
        const kind = if (entry.kind == .sym_link or entry.kind == .unknown)
            (d.statFile(g.io, entry.name, .{}) catch continue).kind
        else
            entry.kind;
        if (kind == .file) try names.append(g.arena, try g.arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return names.items;
}

const Read = union(enum) { bytes: []const u8, err: c.E };

/// The first 4 KiB of an open file, read from offset 0 through libc, so
/// ESTALE comes back as itself.
fn readFirst(arena: std.mem.Allocator, fd: c.fd_t) Read {
    const buf = arena.alloc(u8, 4096) catch return .{ .err = .NOMEM };
    while (true) {
        const n = c.pread(fd, buf.ptr, buf.len, 0);
        if (n >= 0) return .{ .bytes = buf[0..@intCast(n)] };
        const e = c.errno(n);
        if (e != .INTR) return .{ .err = e };
    }
}

const Verdict = enum { ok, stale, WRONG, other };

fn reportHeld(g: Guest, files: []const Held) !void {
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var counts: std.EnumArray(Verdict, usize) = .initFill(0);
    var bad: std.ArrayList(u8) = .empty;
    var shown: usize = 0;
    for (files) |f| {
        const r = readFirst(a, f.fd);
        const verdict: Verdict = switch (r) {
            .bytes => |b| if (std.mem.eql(u8, b, f.first)) .ok else .WRONG,
            .err => |e| if (e == .STALE) .stale else .other,
        };
        counts.getPtr(verdict).* += 1;
        if (verdict == .ok or shown == 20) continue;
        shown += 1;
        switch (r) {
            .bytes => |b| try bad.print(a, "{t} {s} \"{f}\"\n", .{ verdict, f.path, std.zig.fmtString(b[0..@min(b.len, 60)]) }),
            .err => |e| try bad.print(a, "{t} {s} E{t}\n", .{ verdict, f.path, e }),
        }
    }
    var text: std.ArrayList(u8) = .empty;
    try text.print(a, "held {d}: ok {d}, stale {d}, WRONG {d}, other {d}\n{s}", .{
        files.len, counts.get(.ok), counts.get(.stale), counts.get(.WRONG), counts.get(.other), bad.items,
    });
    // Written whole, then renamed into place, so `held` reads all or none.
    const out = work ++ "/held.txt";
    try g.writeFile(out ++ ".tmp", text.items);
    Io.Dir.cwd().rename(out ++ ".tmp", .cwd(), out, g.io) catch |e| return g.fail("{s}: {t}", .{ out, e });
}

/// An fcntl write lock on FILE, held by a sleeping process.
fn lock(g: Guest, path: []const u8) !void {
    _ = try g.succeeds(10, &.{ "pkill", "-f", "[z]nfsd-crash-locker" });
    try g.run(60, try g.as(work, &.{ "touch", path }));
    try startHolder(g, locker, &.{path}, work ++ "/lock.log", "locked", 100);
}

/// The locker itself, started by `lock`: a whole-file write lock, waiting
/// for it (F_SETLKW), held until killed.
fn holdLock(g: Guest, path: []const u8) !void {
    _ = c.setsid();
    try g.becomeTestUser();
    const file = Io.Dir.cwd().openFile(g.io, path, .{ .mode = .read_write }) catch |e| return g.fail("{s}: {t}", .{ path, e });
    if (setLock(file.handle, .wait) != .SUCCESS) return g.fail("{s}: lock: {t}", .{ path, c.errno(@as(c_int, -1)) });
    try g.print("locked\n", .{});
    while (true) try g.io.sleep(.fromSeconds(3600), .awake);
}

/// Another process's try at the same lock: refused while the holder has it
/// (or the server is in grace, which the client waits out), else got.
fn trylock(g: Guest, path: []const u8) !void {
    try g.becomeTestUser();
    // Ends the process past 150 s, as `timeout 150` did.
    _ = c.alarm(150);
    const file = Io.Dir.cwd().openFile(g.io, path, .{ .mode = .read_write }) catch |e| return g.fail("{s}: {t}", .{ path, e });
    const t = g.now();
    const e = setLock(file.handle, .try_once);
    if (e == .SUCCESS)
        try g.print("trylock got it after {d:.1} s\n", .{g.since(t)})
    else
        try g.print("trylock refused after {d:.1} s: E{t}\n", .{ g.since(t), e });
}

const Wait = enum { wait, try_once };

/// A write lock over the whole file, as Python's `lockf(f, LOCK_EX)` takes
/// one from offset 0 of a newly opened file.
fn setLock(fd: c.fd_t, wait: Wait) c.E {
    var l: c.Flock = std.mem.zeroes(c.Flock);
    l.type = c.F.WRLCK;
    l.whence = 0; // SEEK_SET; start 0 and len 0 cover the whole file.
    const cmd: c_int = switch (wait) {
        .wait => c.F.SETLKW,
        .try_once => c.F.SETLK,
    };
    while (true) {
        if (c.fcntl(fd, cmd, &l) == 0) return .SUCCESS;
        const e = c.errno(@as(c_int, -1));
        if (e != .INTR) return e;
    }
}

/// One of each change, each returning once its reply is in: CREATE, MKDIR,
/// RENAME, REMOVE, a FILE_SYNC WRITE (O_SYNC), and UNSTABLE WRITEs then
/// COMMIT (fsync). DIR is fresh; verify checks them.
fn ops(g: Guest, dir: []const u8) !void {
    try g.becomeTestUser();
    const cwd = Io.Dir.cwd();
    cwd.createDir(g.io, dir, .default_dir) catch |e| return g.fail("{s}: {t}", .{ dir, e });
    var d = cwd.openDir(g.io, dir, .{}) catch |e| return g.fail("{s}: {t}", .{ dir, e });
    defer d.close(g.io);
    for ([_][]const u8{ "old", "gone" }) |name| {
        const f = d.createFile(g.io, name, .{}) catch |e| return g.fail("{s}/{s}: {t}", .{ dir, name, e });
        f.close(g.io);
    }
    c.sync();
    // The changes under test, from here.
    const created = d.createFile(g.io, "created", .{ .exclusive = true }) catch |e| return g.fail("{s}/created: {t}", .{ dir, e });
    created.close(g.io);
    d.createDir(g.io, "made", .default_dir) catch |e| return g.fail("{s}/made: {t}", .{ dir, e });
    d.rename("old", d, "renamed", g.io) catch |e| return g.fail("{s}/old: {t}", .{ dir, e });
    d.deleteFile(g.io, "gone") catch |e| return g.fail("{s}/gone: {t}", .{ dir, e });
    // O_SYNC, which Io's options don't offer.
    const fd = std.posix.openat(d.handle, "filesync", .{ .ACCMODE = .WRONLY, .CREAT = true, .SYNC = true, .CLOEXEC = true }, 0o644) catch |e|
        return g.fail("{s}/filesync: {t}", .{ dir, e });
    const filesync: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    filesync.writeStreamingAll(g.io, try repeat(g.arena, "filesync ", 1000)) catch |e| return g.fail("{s}/filesync: {t}", .{ dir, e });
    filesync.close(g.io);
    const committed = d.createFile(g.io, "committed", .{}) catch |e| return g.fail("{s}/committed: {t}", .{ dir, e });
    committed.writeStreamingAll(g.io, try repeat(g.arena, "committed ", 100000)) catch |e| return g.fail("{s}/committed: {t}", .{ dir, e });
    committed.sync(g.io) catch |e| return g.fail("{s}/committed: {t}", .{ dir, e });
    committed.close(g.io);
    try g.print("ops done\n", .{});
}

fn verify(g: Guest, dir: []const u8) !void {
    try g.becomeTestUser();
    const j = struct {
        fn path(gg: Guest, d: []const u8, name: []const u8) []const u8 {
            return std.fmt.allocPrint(gg.arena, "{s}/{s}", .{ d, name }) catch "";
        }
    }.path;
    const isFile = struct {
        fn f(gg: Guest, p: []const u8) bool {
            const st = Io.Dir.cwd().statFile(gg.io, p, .{}) catch return false;
            return st.kind == .file;
        }
    }.f;
    try show(g, "create", isFile(g, j(g, dir, "created")));
    try show(g, "mkdir", g.isDir(j(g, dir, "made")));
    try show(g, "rename", isFile(g, j(g, dir, "renamed")) and !g.exists(j(g, dir, "old")));
    try show(g, "remove", !g.exists(j(g, dir, "gone")));
    try show(g, "filesync", try holds(g, j(g, dir, "filesync"), try repeat(g.arena, "filesync ", 1000)));
    try show(g, "commit", try holds(g, j(g, dir, "committed"), try repeat(g.arena, "committed ", 100000)));
}

fn show(g: Guest, name: []const u8, ok: bool) !void {
    try g.print("{s:<10} {s}\n", .{ name, if (ok) "held" else "LOST" });
}

fn holds(g: Guest, path: []const u8, want: []const u8) !bool {
    const got = Io.Dir.cwd().readFileAlloc(g.io, path, g.arena, .limited(want.len + 1)) catch return false;
    return std.mem.eql(u8, got, want);
}

fn repeat(arena: std.mem.Allocator, s: []const u8, n: usize) ![]u8 {
    const out = try arena.alloc(u8, s.len * n);
    for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
    return out;
}

/// The last `n` kernel log lines naming lockd, NFS, or statd, any case, as
/// `dmesg | grep -iE 'lockd|nfs|statd' | tail -n`.
fn kernelNotes(arena: std.mem.Allocator, dmesg: []const u8, n: usize) ![]const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, dmesg, '\n');
    while (lines.next()) |line| {
        for ([_][]const u8{ "lockd", "nfs", "statd" }) |word| {
            if (std.ascii.findIgnoreCase(line, word) != null) {
                try found.append(arena, line);
                break;
            }
        }
    }
    var out: std.ArrayList(u8) = .empty;
    for (found.items[found.items.len -| n..]) |line| try out.print(arena, "{s}\n", .{line});
    return out.items;
}

test kernelNotes {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const dmesg = "[1] a\n[2] NFS: server not responding\n[3] lockd: reclaim\n[4] x\n[5] statd up\n";
    try std.testing.expectEqualStrings("[3] lockd: reclaim\n[5] statd up\n", try kernelNotes(arena.allocator(), dmesg, 2));
    try std.testing.expectEqualStrings("", try kernelNotes(arena.allocator(), "[1] a\n", 5));
}

test repeat {
    const got = try repeat(std.testing.allocator, "ab ", 3);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("ab ab ab ", got);
}
