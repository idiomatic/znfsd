//! The state file: the NSM state number and the hosts monitored for
//! holding locks, so each start advances the one and tells the others.
//!
//!     # znfsd's NSM state number and monitored hosts; znfsd rewrites it
//!     state 7
//!     monitor art 192.168.213.11
//!
//! A monitor's name is as the client gave it, with `%` and bytes outside
//! printable ASCII, the space included, written `%XX`; its address is as
//! `nsm.addressText` writes it. The file is replaced whole, through
//! `durable`: the state number durably before the start goes on, and each
//! new host before its LOCK's reply, when NSM's store `sync`s it, outside
//! NSM's and NLM's locks, so other calls don't wait on storage; syncs at
//! once share a write. A dropped host is marked, not written: it goes
//! with the next write (a new host's, the grace period's end, `forget`,
//! or exit), as one kept by a crash only hears of the next restart once
//! more, and a host dropped and monitored again before then needs none.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const libnfsd = @import("libnfsd");
const nsm = libnfsd.nsm;
const durable = @import("durable.zig");

const log = std.log.scoped(.znfsd);

/// The largest state file read: 16384 hosts (`nsm.default_limits`) with
/// names of 1024 bytes (`nlm.max_string`), each byte escaped.
pub const max_size = 64 * 1024 * 1024;

/// A new state file's mode; an existing one's is kept.
pub const mode = 0o600;

pub const State = struct {
    io: Io,
    gpa: std.mem.Allocator,
    file: durable.File,
    /// The state number written.
    number: u32 = 0,
    /// The monitored hosts, keyed by `key`, owning their keys, and those
    /// dropped since the last write.
    hosts: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    /// How many hosts have been added; a host is in the file once
    /// `written` reaches its `Entry.added`.
    added: u64 = 0,
    /// `added` as of the last write that succeeded.
    written: u64 = 0,
    /// Whether hosts were dropped since the last write, or it failed.
    dirty: bool = false,
    /// Held while reading or changing the fields above, briefly.
    mutex: Io.Mutex = .init,
    /// Held while writing the file, so writes go one at a time, and a sync
    /// can find another's write has done its work. Taken before `mutex`.
    writing: Io.Mutex = .init,

    const Entry = struct {
        /// `added` once it was added; 0 if it was read from the file.
        added: u64,
        /// Dropped since the last write, so in the file still if it was
        /// written; the next write forgets it.
        dropped: bool = false,
    };

    /// Opens and reads the state file at `path`, creating its directory;
    /// no file is state 0 with no hosts. A file znfsd didn't write is
    /// refused, rather than risk repeating a state number.
    pub fn open(io: Io, gpa: std.mem.Allocator, path: []const u8, diag: *durable.Diagnostic) !State {
        // The file's path and name outlive the call, in `gpa`.
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const owned = try gpa.dupe(u8, path);
        var file = durable.File.open(io, arena_state.allocator(), owned, .create, diag) catch |e| {
            gpa.free(owned);
            return switch (e) {
                error.Missing => unreachable,
                else => |x| x,
            };
        };
        file.name = gpa.dupeSentinel(u8, file.name, 0) catch |e| {
            file.close();
            gpa.free(owned);
            return e;
        };
        var s: State = .{ .io = io, .gpa = gpa, .file = file };
        errdefer s.deinit();
        const text = try file.read(arena_state.allocator(), max_size, diag) orelse return s;
        try s.parse(text, diag);
        return s;
    }

    pub fn deinit(s: *State) void {
        for (s.hosts.keys()) |k| s.gpa.free(k);
        s.hosts.deinit(s.gpa);
        s.gpa.free(s.file.name);
        s.gpa.free(s.file.path);
        s.file.close();
    }

    fn parse(s: *State, text: []const u8, diag: *durable.Diagnostic) !void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var number: usize = 0;
        var seen_state = false;
        while (lines.next()) |line| {
            number += 1;
            if (lines.index == null and line.len == 0) break;
            if (line.len == 0 or line[0] == '#') continue;
            var words = std.mem.splitScalar(u8, line, ' ');
            const keyword = words.next().?;
            if (std.mem.eql(u8, keyword, "state") and !seen_state) {
                const value = words.next() orelse "";
                s.number = std.fmt.parseInt(u32, value, 10) catch return bad(s, diag, number);
                if (words.next() != null) return bad(s, diag, number);
                seen_state = true;
            } else if (std.mem.eql(u8, keyword, "monitor")) {
                const name = words.next() orelse return bad(s, diag, number);
                const address = words.next() orelse return bad(s, diag, number);
                if (words.next() != null or address.len == 0) return bad(s, diag, number);
                var buf: [libnfsd.nlm.max_string]u8 = undefined;
                const decoded = decode(name, &buf) orelse return bad(s, diag, number);
                const k = try key(s.gpa, .{ .name = decoded, .address = address });
                const gop = s.hosts.getOrPut(s.gpa, k) catch |e| {
                    s.gpa.free(k);
                    return e;
                };
                if (gop.found_existing) s.gpa.free(k) else gop.value_ptr.* = .{ .added = 0 };
            } else return bad(s, diag, number);
        }
        if (!seen_state) {
            diag.set("{s}: no state number; it isn't znfsd's state file", .{s.file.path});
            return error.Failed;
        }
    }

    fn bad(s: *const State, diag: *durable.Diagnostic, line: usize) error{Failed} {
        diag.set("{s}:{d}: not a line znfsd writes; it isn't znfsd's state file, or was damaged", .{ s.file.path, line });
        return error.Failed;
    }

    /// Advances the state number, as at each start, and writes it durably
    /// before returning it, since a repeated number would make clients
    /// ignore the restart. Removes, first, temporary files a write killed
    /// before its rename left: `serve` advances once it has claimed the
    /// control socket, so no other daemon's write can be under way.
    pub fn advance(s: *State, diag: *durable.Diagnostic) !u32 {
        s.writing.lockUncancelable(s.io);
        defer s.writing.unlock(s.io);
        _ = s.file.removeTemporaries();
        const previous = s.number;
        s.number = nsm.nextState(previous);
        s.writeHeld(diag) catch |e| {
            s.number = previous;
            return e;
        };
        return s.number;
    }

    /// The monitored hosts, in `arena`.
    pub fn monitors(s: *State, arena: std.mem.Allocator) ![]nsm.Host {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var out: std.ArrayList(nsm.Host) = .empty;
        for (s.hosts.keys(), s.hosts.values()) |k, e| {
            if (e.dropped) continue;
            const host = unkey(k);
            try out.append(arena, .{ .name = try arena.dupe(u8, host.name), .address = try arena.dupe(u8, host.address) });
        }
        return out.items;
    }

    /// Drops every host, durably, as when locking is off.
    pub fn clear(s: *State, diag: *durable.Diagnostic) !void {
        s.writing.lockUncancelable(s.io);
        defer s.writing.unlock(s.io);
        {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            if (s.hosts.count() == 0) return;
            for (s.hosts.keys()) |k| s.gpa.free(k);
            s.hosts.clearRetainingCapacity();
        }
        try s.writeHeld(diag);
    }

    /// Writes what changed since the last write, if anything did.
    pub fn flush(s: *State) void {
        s.writing.lockUncancelable(s.io);
        defer s.writing.unlock(s.io);
        const changed = changed: {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            break :changed s.dirty or s.added > s.written;
        };
        if (changed) s.writeLogged() catch {};
    }

    /// Writes, logging a failure; `writing` held.
    fn writeLogged(s: *State) error{Failed}!void {
        var diag: durable.Diagnostic = .{};
        s.writeHeld(&diag) catch |e| {
            switch (e) {
                error.Failed => log.warn("{s}", .{diag.message()}),
                error.OutOfMemory => log.warn("{s}: out of memory", .{s.file.path}),
            }
            return error.Failed;
        };
    }

    /// Writes the state number and hosts, leaving out and forgetting those
    /// dropped; `writing` held, and `mutex` only to read them.
    fn writeHeld(s: *State, diag: *durable.Diagnostic) durable.Error!void {
        var text: Io.Writer.Allocating = .init(s.gpa);
        defer text.deinit();
        const upto = upto: {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            var i: usize = 0;
            while (i < s.hosts.count()) {
                if (s.hosts.values()[i].dropped) {
                    s.gpa.free(s.hosts.keys()[i]);
                    s.hosts.swapRemoveAt(i);
                } else i += 1;
            }
            s.render(&text.writer) catch return error.OutOfMemory;
            s.dirty = false;
            break :upto s.added;
        };
        s.file.replace(s.io, text.written(), mode, diag) catch |e| {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            s.dirty = true;
            return e;
        };
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.written = upto;
    }

    /// Renders the state number and every host, dropped ones included.
    fn render(s: *const State, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("# znfsd's NSM state number and monitored hosts; znfsd rewrites it\nstate {d}\n", .{s.number});
        for (s.hosts.keys()) |k| {
            const host = unkey(k);
            try w.writeAll("monitor ");
            for (host.name) |b| {
                if (b <= ' ' or b >= 0x7f or b == '%') try w.print("%{X:0>2}", .{b}) else try w.writeByte(b);
            }
            try w.print(" {s}\n", .{host.address});
        }
    }

    /// Keeps NSM's monitored hosts here. `monitor` and `unmonitor` change
    /// only memory, under NSM's lock; `sync` writes a new host durably,
    /// outside it, before its LOCK's reply: a crash then can't lose a host
    /// holding a lock, which would hear of no restart.
    pub fn store(s: *State) nsm.Store {
        const S = struct {
            fn monitor(ptr: *anyopaque, host: nsm.Host) void {
                const st: *State = @ptrCast(@alignCast(ptr));
                st.mutex.lockUncancelable(st.io);
                defer st.mutex.unlock(st.io);
                const k = key(st.gpa, host) catch return log.warn("{s}: out of memory", .{st.file.path});
                const gop = st.hosts.getOrPut(st.gpa, k) catch {
                    st.gpa.free(k);
                    return log.warn("{s}: out of memory", .{st.file.path});
                };
                if (gop.found_existing) {
                    st.gpa.free(k);
                    // In the file still, so it needs no write.
                    gop.value_ptr.dropped = false;
                    return;
                }
                st.added += 1;
                gop.value_ptr.* = .{ .added = st.added };
            }
            fn sync(ptr: *anyopaque, host: nsm.Host) error{Failed}!void {
                const st: *State = @ptrCast(@alignCast(ptr));
                const needed = needed: {
                    st.mutex.lockUncancelable(st.io);
                    defer st.mutex.unlock(st.io);
                    const e = st.entry(host) orelse return;
                    if (e.dropped or e.added <= st.written) return;
                    break :needed e.added;
                };
                st.writing.lockUncancelable(st.io);
                defer st.writing.unlock(st.io);
                {
                    // Another sync's write may have taken it.
                    st.mutex.lockUncancelable(st.io);
                    defer st.mutex.unlock(st.io);
                    if (needed <= st.written) return;
                }
                try st.writeLogged();
            }
            fn unmonitor(ptr: *anyopaque, host: nsm.Host) void {
                const st: *State = @ptrCast(@alignCast(ptr));
                st.mutex.lockUncancelable(st.io);
                defer st.mutex.unlock(st.io);
                const e = st.entry(host) orelse return;
                e.dropped = true;
                st.dirty = true;
            }
            fn forget(ptr: *anyopaque, k: []const u8) void {
                const st: *State = @ptrCast(@alignCast(ptr));
                st.writing.lockUncancelable(st.io);
                defer st.writing.unlock(st.io);
                const forgot = forgot: {
                    st.mutex.lockUncancelable(st.io);
                    defer st.mutex.unlock(st.io);
                    var forgot = false;
                    var i: usize = 0;
                    while (i < st.hosts.count()) {
                        const host = unkey(st.hosts.keys()[i]);
                        if (std.mem.eql(u8, host.name, k) or std.mem.eql(u8, host.address, k)) {
                            st.gpa.free(st.hosts.keys()[i]);
                            st.hosts.swapRemoveAt(i);
                            forgot = true;
                        } else i += 1;
                    }
                    break :forgot forgot;
                };
                if (forgot) st.writeLogged() catch {};
            }
        };
        return .{ .ptr = s, .monitor = S.monitor, .unmonitor = S.unmonitor, .forget = S.forget, .sync = S.sync };
    }

    /// `host`'s entry; `mutex` held.
    fn entry(s: *State, host: nsm.Host) ?*Entry {
        var buf: [2048]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const k = key(fba.allocator(), host) catch return null;
        return s.hosts.getPtr(k);
    }
};

/// A host as one string: its address, a NUL (which addresses hold none
/// of), then its name.
fn key(gpa: std.mem.Allocator, host: nsm.Host) ![]u8 {
    return std.mem.concat(gpa, u8, &.{ host.address, "\x00", host.name });
}

fn unkey(k: []const u8) nsm.Host {
    const nul = std.mem.indexOfScalar(u8, k, 0).?;
    return .{ .address = k[0..nul], .name = k[nul + 1 ..] };
}

/// Undoes `%XX` escapes into `buf`; null if they're malformed or the name
/// is too long.
fn decode(text: []const u8, buf: []u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        if (n == buf.len) return null;
        if (text[i] == '%') {
            if (i + 3 > text.len) return null;
            buf[n] = std.fmt.parseInt(u8, text[i + 1 .. i + 3], 16) catch return null;
            i += 3;
        } else {
            if (text[i] <= ' ' or text[i] >= 0x7f) return null;
            buf[n] = text[i];
            i += 1;
        }
    }
    return buf[0..n];
}

/// The default path: per the user unless root, per the OS.
pub fn defaultPath(arena: std.mem.Allocator, environ: *const std.process.Environ.Map, root: bool) error{ OutOfMemory, NoHome }![]const u8 {
    const mac = builtin.os.tag.isDarwin();
    if (root) return if (mac) "/var/db/znfsd/state" else "/var/lib/znfsd/state";
    const home = environ.get("HOME") orelse return error.NoHome;
    if (mac) return std.fmt.allocPrint(arena, "{s}/Library/Application Support/znfsd/state", .{home});
    if (environ.get("XDG_STATE_HOME")) |dir| return std.fmt.allocPrint(arena, "{s}/znfsd/state", .{dir});
    return std.fmt.allocPrint(arena, "{s}/.local/state/znfsd/state", .{home});
}

const testing = std.testing;
const sys = libnfsd.sys;

fn scratchPath(tmp: *testing.TmpDir, arena: std.mem.Allocator) ![]const u8 {
    var buf: [sys.max_path]u8 = undefined;
    return std.fmt.allocPrint(arena, "{s}/state/state", .{buf[0..try tmp.dir.realPath(testing.io, &buf)]});
}

test "the state number advances at each start, and monitored hosts survive a crash" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try scratchPath(&tmp, arena);
    var diag: durable.Diagnostic = .{};

    {
        var s: State = try .open(testing.io, testing.allocator, path, &diag);
        // A crash: no flush, and deinit writes nothing.
        defer s.deinit();
        try testing.expectEqual(1, try s.advance(&diag));
        const store = s.store();
        // One name at two addresses is two hosts; odd names are escaped.
        for ([_]nsm.Host{
            .{ .name = "art", .address = "192.168.213.11" },
            .{ .name = "art", .address = "192.168.213.66" },
            .{ .name = "art", .address = "192.168.213.11" },
            .{ .name = "hal 9000%\n", .address = "fd00::9" },
            .{ .name = "", .address = "192.168.213.12" },
        }) |h| {
            store.monitor(store.ptr, h);
            try store.sync.?(store.ptr, h);
        }
        try testing.expectEqualStrings(
            \\# znfsd's NSM state number and monitored hosts; znfsd rewrites it
            \\state 1
            \\monitor art 192.168.213.11
            \\monitor art 192.168.213.66
            \\monitor hal%209000%25%0A fd00::9
            \\monitor  192.168.213.12
            \\
        , try tmp.dir.readFileAlloc(testing.io, "state/state", arena, .unlimited));
    }

    var s: State = try .open(testing.io, testing.allocator, path, &diag);
    defer s.deinit();
    try testing.expectEqual(3, try s.advance(&diag));
    const hosts = try s.monitors(arena);
    try testing.expectEqual(4, hosts.len);
    try testing.expectEqualStrings("hal 9000%\n", hosts[2].name);
    try testing.expectEqualStrings("", hosts[3].name);
}

test "a start removes temporary files a killed write left, and only those" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try scratchPath(&tmp, arena);
    try tmp.dir.createDir(io, "state", .default_dir);
    // As a kill between writing and renaming leaves them.
    try tmp.dir.writeFile(io, .{ .sub_path = "state/state", .data = "state 4\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "state/state.tmp-00112233445566ff", .data = "state 5\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "state/state.tmp-mine", .data = "" });
    var diag: durable.Diagnostic = .{};
    var s: State = try .open(io, testing.allocator, path, &diag);
    defer s.deinit();
    try testing.expectEqual(5, try s.advance(&diag));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "state/state.tmp-00112233445566ff", .{}));
    try tmp.dir.access(io, "state/state.tmp-mine", .{});
}

test "new hosts are written durably when synced; dropped ones wait for the next write" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try scratchPath(&tmp, arena);
    var diag: durable.Diagnostic = .{};
    var s: State = try .open(testing.io, testing.allocator, path, &diag);
    defer s.deinit();
    _ = try s.advance(&diag);
    const store = s.store();
    const art: nsm.Host = .{ .name = "art", .address = "192.168.213.11" };
    const hal: nsm.Host = .{ .name = "hal", .address = "192.168.213.12" };

    sys.sync_log = .{};
    defer sys.sync_log = .{};
    store.monitor(store.ptr, art);
    try testing.expectEqual(0, sys.sync_log.synced().len);
    try store.sync.?(store.ptr, art);
    var file_attr: sys.Attr = undefined;
    try testing.expectEqual(.SUCCESS, sys.statAt(s.file.dir, s.file.name, &file_attr));
    var dir_attr: sys.Attr = undefined;
    try testing.expectEqual(.SUCCESS, sys.fstat(s.file.dir, &dir_attr));
    // The new file, then its directory, before `sync` returned.
    try testing.expectEqualSlices(u64, &.{ file_attr.ino, dir_attr.ino }, sys.sync_log.synced());

    // Dropped and monitored again, as by UNLOCK and LOCK, it's written no more.
    sys.sync_log = .{};
    for (0..3) |_| {
        store.unmonitor(store.ptr, art);
        store.monitor(store.ptr, art);
        try store.sync.?(store.ptr, art);
    }
    try testing.expectEqual(0, sys.sync_log.synced().len);

    store.monitor(store.ptr, hal);
    try store.sync.?(store.ptr, hal);
    try testing.expectEqual(2, sys.sync_log.synced().len);
    store.unmonitor(store.ptr, art);
    try testing.expectEqual(2, try storedCount(arena, path));
    s.flush();
    try testing.expectEqualStrings("hal", (try storedOnly(arena, path)).name);

    // Forgetting, by name or address, writes at once.
    store.forget(store.ptr, "192.168.213.12");
    try testing.expectEqual(0, try storedCount(arena, path));
}

test "a state file znfsd didn't write is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try scratchPath(&tmp, arena);
    try tmp.dir.createDirPath(testing.io, "state");
    var diag: durable.Diagnostic = .{};
    for ([_][]const u8{
        "monitor art 192.168.213.11\n",
        "state 1\nstate 3\n",
        "state -1\n",
        "state 1\nmonitor art\n",
        "state 1\nmonitor art%2 192.168.213.11\n",
        "state 1\nmonitor art 192.168.213.11 extra\n",
        "state 1\nskynet\n",
    }) |text| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "state/state", .data = text });
        try testing.expectError(error.Failed, State.open(testing.io, testing.allocator, path, &diag));
    }
    try testing.expectStringEndsWith(diag.message(), "state:2: not a line znfsd writes; it isn't znfsd's state file, or was damaged");
}

test "a state file past 64 MiB is refused, unread" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const path = try scratchPath(&tmp, arena_state.allocator());
    try tmp.dir.createDirPath(testing.io, "state");
    // Sparse, so nothing is written.
    const file = try tmp.dir.createFile(testing.io, "state/state", .{});
    try file.setLength(testing.io, max_size + 1);
    file.close(testing.io);
    var diag: durable.Diagnostic = .{};
    try testing.expectError(error.Failed, State.open(testing.io, testing.allocator, path, &diag));
    try testing.expectStringEndsWith(diag.message(), "state: larger than 67108864 bytes");
}

test "the state file's default path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    const mac = builtin.os.tag.isDarwin();
    try testing.expectError(error.NoHome, defaultPath(arena, &environ, false));
    try testing.expectEqualStrings(if (mac) "/var/db/znfsd/state" else "/var/lib/znfsd/state", try defaultPath(arena, &environ, true));
    try environ.put("HOME", "/home/hal");
    try environ.put("XDG_STATE_HOME", "/home/hal/xdg");
    // macOS has no XDG directories.
    try testing.expectEqualStrings(if (mac) "/home/hal/Library/Application Support/znfsd/state" else "/home/hal/xdg/znfsd/state", try defaultPath(arena, &environ, false));
    if (!mac) {
        _ = environ.swapRemove("XDG_STATE_HOME");
        try testing.expectEqualStrings("/home/hal/.local/state/znfsd/state", try defaultPath(arena, &environ, false));
    }
}

test "fuzz state file" {
    var prng: std.Random.DefaultPrng = .init(0x9000);
    var input: [8192]u8 = undefined;
    for (0..300) |_| {
        const len = prng.random().uintLessThan(usize, input.len);
        prng.random().bytes(input[0..len]);
        var smith: testing.Smith = .{ .in = input[0..len] };
        try stateOne({}, &smith);
    }
    try testing.fuzz({}, stateOne, .{});
}

/// A state file with no file behind it, for parsing and rendering.
fn scratchState() State {
    return .{ .io = testing.io, .gpa = testing.allocator, .file = .{ .dir = -1, .path = "state", .name = "state" } };
}

test "a failed write is retried by the next sync, and dropped hosts by the next flush" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try scratchPath(&tmp, arena);
    var diag: durable.Diagnostic = .{};
    var s: State = try .open(testing.io, testing.allocator, path, &diag);
    defer s.deinit();
    _ = try s.advance(&diag);
    const store = s.store();
    const art: nsm.Host = .{ .name = "art", .address = "192.168.213.11" };
    const hal: nsm.Host = .{ .name = "hal", .address = "192.168.213.12" };
    store.monitor(store.ptr, hal);
    try store.sync.?(store.ptr, hal);

    // Out of memory, art's write fails; its next sync writes it.
    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 1 });
    s.gpa = failing.allocator();
    store.monitor(store.ptr, art);
    store.unmonitor(store.ptr, hal);
    try testing.expectError(error.Failed, store.sync.?(store.ptr, art));
    s.gpa = testing.allocator;
    try testing.expectEqual(1, try storedCount(arena, path));
    try store.sync.?(store.ptr, art);
    try testing.expectEqualStrings("art", (try storedOnly(arena, path)).name);
    store.unmonitor(store.ptr, art);
    s.flush();
    try testing.expectEqual(0, try storedCount(arena, path));
}

fn storedCount(arena: std.mem.Allocator, path: []const u8) !usize {
    var diag: durable.Diagnostic = .{};
    var reread: State = try .open(testing.io, testing.allocator, path, &diag);
    defer reread.deinit();
    return (try reread.monitors(arena)).len;
}

fn storedOnly(arena: std.mem.Allocator, path: []const u8) !nsm.Host {
    var diag: durable.Diagnostic = .{};
    var reread: State = try .open(testing.io, testing.allocator, path, &diag);
    defer reread.deinit();
    const hosts = try reread.monitors(arena);
    try testing.expectEqual(1, hosts.len);
    return hosts[0];
}

fn freeHosts(s: *State) void {
    for (s.hosts.keys()) |k| testing.allocator.free(k);
    s.hosts.deinit(testing.allocator);
}

/// Monitored hosts' names come from clients, as any bytes NLM and NSM
/// take (up to 1024): every set of hosts reads back as written, and any
/// text is read or refused without failing otherwise.
fn stateOne(_: void, smith: *testing.Smith) anyerror!void {
    var s = scratchState();
    defer freeHosts(&s);
    s.number = @truncate(smith.value(u64));
    for (0..smith.value(u64) % 4) |_| {
        var name_buf: [libnfsd.nlm.max_string]u8 = undefined;
        const name = name_buf[0 .. smith.value(u64) % (name_buf.len + 1)];
        smith.bytes(name);
        var ip6: [16]u8 = undefined;
        smith.bytes(&ip6);
        const address: std.Io.net.IpAddress = if (smith.value(u64) % 2 == 0)
            .{ .ip4 = .{ .bytes = ip6[0..4].*, .port = 0 } }
        else
            .{ .ip6 = .{ .bytes = ip6, .port = 0 } };
        var address_buf: [64]u8 = undefined;
        const k = try key(testing.allocator, .{ .name = name, .address = nsm.addressText(address, &address_buf) });
        const gop = try s.hosts.getOrPut(testing.allocator, k);
        if (gop.found_existing) testing.allocator.free(k) else gop.value_ptr.* = .{ .added = 0 };
    }
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try s.render(&text.writer);

    var diag: durable.Diagnostic = .{};
    var back = scratchState();
    defer freeHosts(&back);
    try back.parse(text.written(), &diag);
    try testing.expectEqual(s.number, back.number);
    try testing.expectEqual(s.hosts.count(), back.hosts.count());
    for (s.hosts.keys()) |k| try testing.expect(back.hosts.contains(k));

    var raw_buf: [512]u8 = undefined;
    const raw = raw_buf[0 .. smith.value(u64) % (raw_buf.len + 1)];
    smith.bytes(raw);
    var other = scratchState();
    defer freeHosts(&other);
    other.parse(raw, &diag) catch |e| try testing.expectEqual(error.Failed, e);
}
