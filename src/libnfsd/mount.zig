//! MOUNT version 3 (RFC 1813, appendix I): root file handles for exports,
//! the export list, and records of who has mounted what. Versions 1 and 2
//! (RFC 1094, appendix A) serve all but MNT as version 3 does, as their
//! arguments and replies share its layout, so `showmount` and macOS's
//! `/net` list exports, and macOS's `umount`, which sends version 1's
//! UMNT, drops its record; their MNT, which can't carry NFS v3's handles,
//! and the rest answer PROC_UNAVAIL.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const rpc = @import("rpc.zig");
const xdr = @import("xdr.zig");
const server = @import("server.zig");
const exports = @import("exports.zig");
const fh = @import("fh.zig");
const sys = @import("sys.zig");
const quota = @import("quota.zig");
const files_ = @import("files.zig");
const Files = files_.Files;

pub const prog: u32 = 100005;
/// The version that mounts: MNT, UMNT, and UMNTALL are served in it alone.
pub const vers: u32 = 3;
/// The lowest version served (and registered): 1 and 2 list, not mount.
pub const low_vers: u32 = 1;
/// MNTPATHLEN: the protocol's own bound on dirpath, so a longer one is
/// garbage, unlike NFS names, which are unbounded.
pub const max_path = 1024;
pub const max_name = 255;

pub const Proc = enum(u32) {
    null = 0,
    mnt = 1,
    dump = 2,
    umnt = 3,
    umntall = 4,
    @"export" = 5,
    _,
};

pub const Status = enum(u32) {
    ok = 0,
    perm = 1,
    noent = 2,
    io = 5,
    acces = 13,
    notdir = 20,
    inval = 22,
    nametoolong = 63,
    notsupp = 10004,
    serverfault = 10006,
};

const exportId = exports.exportId;

/// A client's mount of a path, as MNT recorded it.
pub const Record = struct {
    host: []const u8,
    path: []const u8,
};

/// Where an embedder keeps mount records across restarts.
pub const Store = struct {
    ptr: *anyopaque,
    /// Records `host`'s mount of `path`.
    mounted: *const fn (ptr: *anyopaque, host: []const u8, path: []const u8) void,
    /// Forgets `host`'s mount of `path`.
    unmounted: *const fn (ptr: *anyopaque, host: []const u8, path: []const u8) void,
    /// Forgets all of `host`'s mounts.
    unmountedAll: *const fn (ptr: *anyopaque, host: []const u8) void,
};

/// How many mount records may be kept, so no host can grow them unbounded:
/// per address and in all, the last 2048 for addresses with under 16.
pub const default_limits: quota.Limits = .{
    .per_address = 256,
    .total = 16384,
    .reserve = 2048,
    .reserve_each = 16,
};

/// The MOUNT program (version 3) over an export table, sharing
/// `Files` with `Nfs`; it keeps this run's mount records.
pub const Mount = struct {
    gpa: std.mem.Allocator,
    store: ?Store = null,
    /// Exported paths must be canonical.
    table: *const exports.Table,
    /// For making handles: the path cache's file systems.
    files: *Files,
    mutex: Io.Mutex = .init,
    records: std.ArrayList(Record) = .empty,
    /// DUMP's bytes for all the records, read without the lock to bound
    /// DUMP's reply.
    records_size: usize = 0,
    /// Mount records per address and in all; MNT of a path not yet
    /// recorded is refused past them, so no host can grow them unbounded.
    limits: quota.Limits = default_limits,

    pub fn init(gpa: std.mem.Allocator, table: *const exports.Table, files: *Files) Mount {
        return .{ .gpa = gpa, .table = table, .files = files };
    }

    /// Replaces the export table while serving. The old table must outlive
    /// any request still using it.
    pub fn setTable(m: *Mount, table: *const exports.Table) void {
        @atomicStore(*const exports.Table, &m.table, table, .release);
    }

    fn currentTable(m: *Mount) *const exports.Table {
        return @atomicLoad(*const exports.Table, &m.table, .acquire);
    }

    /// Forgets `host`'s mount of `path`, as UMNT does.
    pub fn unmount(m: *Mount, io: Io, host: []const u8, path: []const u8) (std.mem.Allocator.Error || Io.Cancelable)!void {
        if (m.store) |s| s.unmounted(s.ptr, host, path);
        const Match = struct {
            host: []const u8,
            path: []const u8,
            fn matches(k: @This(), r: Record) bool {
                return std.mem.eql(u8, r.host, k.host) and std.mem.eql(u8, r.path, k.path);
            }
        };
        try m.forgetWhere(io, Match{ .host = host, .path = path });
    }

    /// Forgets all of `host`'s mounts, as UMNTALL does.
    pub fn unmountAll(m: *Mount, io: Io, host: []const u8) (std.mem.Allocator.Error || Io.Cancelable)!void {
        if (m.store) |s| s.unmountedAll(s.ptr, host);
        const Match = struct {
            host: []const u8,
            fn matches(k: @This(), r: Record) bool {
                return std.mem.eql(u8, r.host, k.host);
            }
        };
        try m.forgetWhere(io, Match{ .host = host });
    }

    pub fn deinit(m: *Mount) void {
        for (m.records.items) |r| m.freeRecord(r);
        m.records.deinit(m.gpa);
    }

    /// Adds a record kept from before a restart, without storing it again
    /// and whatever the limits, as they held when it was made.
    pub fn restore(m: *Mount, io: Io, host: []const u8, path: []const u8) (std.mem.Allocator.Error || Io.Cancelable)!void {
        try m.mutex.lock(io);
        defer m.mutex.unlock(io);
        if (!m.known(host, path)) try m.insert(host, path);
    }

    /// MNT's error status, for observers; the other procedures have none.
    fn failure(call: rpc.Call, results: []const u8) ?[]const u8 {
        if (call.proc != @backingInt(Proc.mnt) or results.len < 4) return null;
        return server.statusName(Status, std.mem.readInt(u32, results[0..4], .big));
    }

    pub fn program(m: *Mount) server.Program {
        return .{ .prog = prog, .low = low_vers, .high = vers, .ptr = m, .handle = handle, .reply_bound = replyBound, .failure = failure };
    }

    /// The most bytes of results a call can produce: a few, but for DUMP
    /// and EXPORT, those of the records and rules there are now; should
    /// they grow meanwhile, each sends as many as fit.
    fn replyBound(ptr: *anyopaque, call: rpc.Call) usize {
        const m: *Mount = @ptrCast(@alignCast(ptr));
        return switch (@as(Proc, @fromBackingInt(@intCast(call.proc)))) {
            // A procedure it lacks has no results.
            .null, .umnt, .umntall, _ => 0,
            // Status, handle, and one flavor.
            .mnt => 4 + 4 + fh.size + 4 + 4,
            .dump => @atomicLoad(usize, &m.records_size, .monotonic) + 4,
            .@"export" => exportSize(m.currentTable()),
        };
    }

    fn handle(ptr: *anyopaque, ctx: server.Context, call: rpc.Call, results: *Io.Writer) rpc.Reply {
        const m: *Mount = @ptrCast(@alignCast(ptr));
        return m.handleCall(ctx, call, results) catch |err| switch (err) {
            error.Truncated, error.TooLong, error.Invalid => .garbage_args,
            error.WriteFailed, error.OutOfMemory, error.Canceled => .system_err,
        };
    }

    fn handleCall(m: *Mount, ctx: server.Context, call: rpc.Call, results: *Io.Writer) !rpc.Reply {
        const e: xdr.Encoder = .init(results);
        var d: xdr.Decoder = .init(call.args);
        var host_buf: [64]u8 = undefined;
        const host = hostName(ctx.from, &host_buf);
        const proc: Proc = @fromBackingInt(@intCast(call.proc));
        if (call.vers != vers and !inVersions1And2(proc)) return .proc_unavail;
        switch (proc) {
            .null => {},
            .mnt => {
                const path = try d.string(max_path);
                var handle_buf: [fh.size]u8 = undefined;
                const status = try m.mnt(ctx, host, path, &handle_buf);
                try e.enumeration(status);
                if (status == .ok) {
                    try e.opaque_(&handle_buf);
                    try e.u32_(1);
                    try e.enumeration(rpc.AuthFlavor.sys);
                }
            },
            .dump => {
                // Only the caller's own mounts: others' are no business of
                // its own, and `showmount -a` needs nothing more. As many as
                // fit, should restored records exceed the limits.
                try m.mutex.lock(ctx.io);
                defer m.mutex.unlock(ctx.io);
                for (m.records.items) |r| {
                    if (!std.mem.eql(u8, r.host, host)) continue;
                    if (results.end + dumpSize(r) + 4 > results.buffer.len) break;
                    try e.boolean(true);
                    try e.string(r.host);
                    try e.string(r.path);
                }
                try e.boolean(false);
            },
            .umnt => {
                // Records hold MNT's paths by name, export roots spelled as
                // their rules spell them. Only a path that may lie in an
                // export admitting the caller's address is respelled, as
                // MNT looks up no other, which costs a stat per component
                // and could block on a dead mount or trigger an automount;
                // MNT recorded no other, so any other matches only records
                // from before a rule change, taken by name, or by trimmed
                // text if `..` climbs above `/`.
                const path = try d.string(max_path);
                const table = m.currentTable();
                var named_buf: [sys.max_path]u8 = undefined;
                var spelled_buf: [sys.max_path]u8 = undefined;
                const key = if (byName(path, &named_buf)) |n|
                    if (table.mayHoldHost(n, ctx.peer())) table.respell(n, &spelled_buf) else n
                else
                    trimmedPath(path);
                try m.unmount(ctx.io, host, key);
            },
            .umntall => try m.unmountAll(ctx.io, host),
            .@"export" => {
                // Only the exports the caller may mount, each with the
                // client of the rule it gets, so `showmount -e` and
                // automounters see what they can use and nothing of others'.
                // By address alone, as Linux's `rpc.mountd`, so any user's
                // `showmount -e` lists them, though only root mounts them.
                var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
                defer arena_state.deinit();
                const table = m.currentTable();
                for (try table.paths(arena_state.allocator())) |path| {
                    const match = table.matchHost(path, ctx.peer()) orelse continue;
                    var buf: [max_name]u8 = undefined;
                    var w: Io.Writer = .fixed(&buf);
                    try match.rule.client.format(&w);
                    // As many as fit, should the table have grown since
                    // its reply was bounded.
                    if (results.end + exportEntrySize(path) + 4 > results.buffer.len) break;
                    try e.boolean(true);
                    try e.string(path);
                    try e.boolean(true);
                    try e.string(w.buffered());
                    try e.boolean(false);
                }
                try e.boolean(false);
            },
            _ => return .proc_unavail,
        }
        return .success;
    }

    /// Whether `proc` is served in versions 1 and 2 too: all but MNT, as
    /// their arguments and replies have version 3's layout (RFC 1094,
    /// appendix A).
    fn inVersions1And2(proc: Proc) bool {
        return switch (proc) {
            .null, .dump, .@"export", .umnt, .umntall => true,
            .mnt, _ => false,
        };
    }

    /// Checks access to `path` and makes its handle.
    fn mnt(m: *Mount, ctx: server.Context, host: []const u8, path: []const u8, out: *[fh.size]u8) !Status {
        // Callers learn what exists only inside exports that admit them,
        // reached without following links, as NFS reaches files: a path
        // not inside one, by its components as named, is refused before
        // anything of it is looked up, as following it could block on a
        // dead mount or trigger an automount. One table throughout, as
        // `setTable` may replace it mid-call.
        const table = m.currentTable();
        var named_buf: [sys.max_path]u8 = undefined;
        const named = byName(path, &named_buf) orelse return .acces;
        if (!table.mayHold(named, ctx.peer())) return .acces;
        // Export roots are matched as their rules spell them, whatever
        // spelling a case-insensitive file system took.
        var spelled_buf: [sys.max_path]u8 = undefined;
        const spelled = table.respell(named, &spelled_buf);
        const match = table.match(spelled, ctx.peer()) orelse return .acces;

        var z: [sys.max_path + 1]u8 = undefined;
        var attr: sys.Attr = undefined;
        const spelled_z = sys.toZ(&z, spelled) orelse return .acces;
        switch (sys.lstatSafe(spelled_z, &attr)) {
            .SUCCESS => {},
            .NOENT => return .noent,
            .NOTDIR => return .notdir,
            .NAMETOOLONG => return .nametoolong,
            // A link on the way (ELOOP), whatever lies past it.
            else => return .acces,
        }
        switch (attr.mode & std.posix.S.IFMT) {
            std.posix.S.IFDIR => {},
            // A link mounts only by its target's own path.
            std.posix.S.IFLNK => return .acces,
            else => return .notdir,
        }
        // An export covers the file system its root is on, without crossmnt.
        if (!files_.onFileSystemOf(match.path, attr)) return .acces;
        // The handle first, so a failure records nothing, and its path
        // kept, so it's found where the kernel can't find it by handle.
        var h: fh.Handle = undefined;
        if (try m.files.handleOf(ctx.io, exportId(match.path), spelled_z, &attr, &h) != .SUCCESS) return .acces;
        if (attr.mode & std.posix.S.IFMT != std.posix.S.IFDIR) return .notdir;
        // Past the limits, SERVERFAULT: the path may be mounted, but the
        // server can't record it now; ACCES would send an administrator
        // to the export rules, and some clients remember it.
        switch (try m.add(ctx.io, host, spelled)) {
            .new => if (m.store) |s| s.mounted(s.ptr, host, spelled),
            .known => {},
            .full => return .serverfault,
        }
        m.files.remember(ctx.io, h, spelled) catch |err| switch (err) {
            // Only a cache: the handle still resolves where the kernel finds it.
            error.OutOfMemory => {},
            else => |e| return e,
        };
        out.* = h.encode();
        return .ok;
    }

    const Added = enum { new, known, full };

    /// Adds a record unless it's known, or `limits` leave no room.
    fn add(m: *Mount, io: Io, host: []const u8, path: []const u8) !Added {
        try m.mutex.lock(io);
        defer m.mutex.unlock(io);
        if (m.known(host, path)) return .known;
        if (!m.limits.admitsHeld(m.records.items.len, m.held(host))) return .full;
        try m.insert(host, path);
        return .new;
    }

    /// What `host`'s peer and its IPv6 /48 hold, or null for an
    /// unspecified address, which counts in none.
    fn held(m: *const Mount, host: []const u8) ?quota.Held {
        const a = net.IpAddress.parse(host, 0) catch return null;
        const peer = quota.peerOf(a) orelse return null;
        const site = quota.siteOf(a);
        var h: quota.Held = .{ .peer = 0 };
        for (m.records.items) |r| {
            const ra = net.IpAddress.parse(r.host, 0) catch continue;
            if (std.meta.eql(quota.peerOf(ra), peer)) h.peer += 1;
            if (site != null and std.meta.eql(quota.siteOf(ra), site)) h.site += 1;
        }
        return h;
    }

    fn known(m: *const Mount, host: []const u8, path: []const u8) bool {
        for (m.records.items) |r| {
            if (std.mem.eql(u8, r.host, host) and std.mem.eql(u8, r.path, path)) return true;
        }
        return false;
    }

    fn insert(m: *Mount, host: []const u8, path: []const u8) !void {
        const host_copy = try m.gpa.dupe(u8, host);
        errdefer m.gpa.free(host_copy);
        const record: Record = .{ .host = host_copy, .path = try m.gpa.dupe(u8, path) };
        errdefer m.gpa.free(record.path);
        try m.records.append(m.gpa, record);
        @atomicStore(usize, &m.records_size, m.records_size + dumpSize(record), .monotonic);
    }

    /// Drops the records `match.matches`, without storing that.
    fn forgetWhere(m: *Mount, io: Io, match: anytype) !void {
        try m.mutex.lock(io);
        defer m.mutex.unlock(io);
        var i: usize = 0;
        while (i < m.records.items.len) {
            if (match.matches(m.records.items[i])) {
                const r = m.records.orderedRemove(i);
                @atomicStore(usize, &m.records_size, m.records_size - dumpSize(r), .monotonic);
                m.freeRecord(r);
            } else i += 1;
        }
    }

    fn freeRecord(m: *Mount, r: Record) void {
        m.gpa.free(r.host);
        m.gpa.free(r.path);
    }
};

/// A record's bytes in DUMP's reply, its list's `true` included.
fn dumpSize(r: Record) usize {
    return 4 + 4 + r.host.len + xdr.padding(r.host.len) + 4 + r.path.len + xdr.padding(r.path.len);
}

/// An export's most bytes in EXPORT's reply, its list's `true` included:
/// the path, then one client, as long as `max_name`.
fn exportEntrySize(path: []const u8) usize {
    return 4 + 4 + path.len + xdr.padding(path.len) + 4 + 4 + max_name + xdr.padding(max_name) + 4;
}

/// The most bytes EXPORT's results can take with `table`'s rules.
fn exportSize(table: *const exports.Table) usize {
    var size: usize = 4;
    for (table.rules) |r| size += exportEntrySize(r.path);
    return size;
}

/// Absolute `path` resolved by name alone, following no link: empty and
/// `.` components dropped, and each `..` taking off the one before it, as
/// MNT reaches no further than its export by name. Null if `path` isn't
/// absolute, `..` climbs above `/`, or it doesn't fit.
fn byName(path: []const u8, out: *[sys.max_path]u8) ?[]const u8 {
    if (path.len == 0 or path[0] != '/') return null;
    var len: usize = 0;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (len == 0) return null;
            len = std.mem.lastIndexOfScalar(u8, out[0..len], '/').?;
            continue;
        }
        if (len + 1 + part.len > out.len) return null;
        out[len] = '/';
        @memcpy(out[len + 1 ..][0..part.len], part);
        len += 1 + part.len;
    }
    if (len == 0) return "/";
    return out[0..len];
}

/// `path` without trailing slashes, `/` staying itself.
fn trimmedPath(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return if (trimmed.len == 0 and path.len > 0) "/" else trimmed;
}

/// A client's address as text, without the port.
fn hostName(address: net.IpAddress, buf: []u8) []const u8 {
    const c: exports.Cidr = switch (exports.normalize(address)) {
        .ip4 => |a| .{ .address = .{ .ip4 = a }, .prefix = 32 },
        .ip6 => |a| .{ .address = .{ .ip6 = a }, .prefix = 128 },
    };
    var w: Io.Writer = .fixed(buf);
    c.format(&w) catch {};
    return w.buffered();
}

const testing = std.testing;

fn callMount(m: *Mount, proc: Proc, args: []const u8, from: net.IpAddress, out: []u8) ![]const u8 {
    const reply = try callMountIn(m, vers, proc, args, from, out);
    try testing.expectEqual(0, std.mem.readInt(u32, reply[20..24], .big));
    return reply[24..];
}

/// The whole reply to `proc` in MOUNT version `version`.
fn callMountIn(m: *Mount, version: u32, proc: Proc, args: []const u8, from: net.IpAddress, out: []u8) ![]const u8 {
    const programs = [_]server.Program{m.program()};
    var buf: [max_path + 256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    const call: rpc.Call = .{ .xid = 1, .prog = prog, .vers = version, .proc = @backingInt(proc), .cred = .none, .verf = .none, .args = args };
    try call.encode(.init(&w));
    const ctx: server.Context = .{ .io = testing.io, .from = from, .protocol = .udp };
    return server.dispatch(&programs, ctx, w.buffered(), out).?;
}

fn pathArg(buf: []u8, path: []const u8) []const u8 {
    var w: Io.Writer = .fixed(buf);
    xdr.Encoder.init(&w).string(path) catch unreachable;
    return w.buffered();
}

test "mount, list, and unmount" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "share/sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "share/file", .data = "hal" });
    var root_buf: [sys.max_path]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buf);
    const share = try std.fmt.allocPrint(testing.allocator, "{s}/share", .{root_buf[0..root_len]});
    defer testing.allocator.free(share);

    const rules = [_]exports.Rule{
        .{ .path = share, .client = try .parse("10.0.0.0/8"), .options = .{} },
        .{ .path = share, .client = try .parse("10.1.0.0/16"), .options = .{} },
    };
    const table: exports.Table = .{ .rules = &rules };
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var m: Mount = .init(testing.allocator, &table, &files);
    defer m.deinit();

    const lab = try net.IpAddress.parse("10.1.2.3", 700);
    const skynet = try net.IpAddress.parse("192.0.2.66", 700);
    var args_buf: [sys.max_path + 8]u8 = undefined;
    var out: [512]u8 = undefined;

    // The export and a directory inside it mount; files, outsiders, and
    // escapes through `..` don't.
    var r = try callMount(&m, .mnt, pathArg(&args_buf, share), lab, &out);
    try testing.expectEqual(0, std.mem.readInt(u32, r[0..4], .big));
    try testing.expectEqual(fh.size, std.mem.readInt(u32, r[4..8], .big));
    const h: fh.Handle = try .decode(r[8 .. 8 + fh.size]);
    try testing.expectEqual(exportId(share), h.export_id);

    const sub = try std.fmt.allocPrint(testing.allocator, "{s}/sub/../sub", .{share});
    defer testing.allocator.free(sub);
    r = try callMount(&m, .mnt, pathArg(&args_buf, sub), lab, &out);
    try testing.expectEqual(0, std.mem.readInt(u32, r[0..4], .big));

    const file = try std.fmt.allocPrint(testing.allocator, "{s}/file", .{share});
    defer testing.allocator.free(file);
    r = try callMount(&m, .mnt, pathArg(&args_buf, file), lab, &out);
    try testing.expectEqual(@backingInt(Status.notdir), std.mem.readInt(u32, r[0..4], .big));

    r = try callMount(&m, .mnt, pathArg(&args_buf, share), skynet, &out);
    try testing.expectEqual(@backingInt(Status.acces), std.mem.readInt(u32, r[0..4], .big));
    // docs/reference.md, Exports, Reserved ports: an admitted host's call
    // from an unreserved port is refused, as a stranger's.
    r = try callMount(&m, .mnt, pathArg(&args_buf, share), try .parse("10.1.2.3", 50000), &out);
    try testing.expectEqual(@backingInt(Status.acces), std.mem.readInt(u32, r[0..4], .big));

    const escape = try std.fmt.allocPrint(testing.allocator, "{s}/..", .{share});
    defer testing.allocator.free(escape);
    r = try callMount(&m, .mnt, pathArg(&args_buf, escape), lab, &out);
    try testing.expectEqual(@backingInt(Status.acces), std.mem.readInt(u32, r[0..4], .big));

    // docs/reference.md, Exports, Versions 1 and 2: they serve NULL,
    // EXPORT, and DUMP as version 3 does; MNT and the rest answer
    // PROC_UNAVAIL, changing no record; UMNT and UMNTALL, below, drop
    // records. Version 4 is refused whole, naming 1 to 3.
    var v3_out: [512]u8 = undefined;
    for ([_]u32{ 1, 2 }) |v| {
        for ([_]Proc{ .null, .dump, .@"export" }) |p| {
            const v3 = try callMountIn(&m, vers, p, "", lab, &v3_out);
            const reply = try callMountIn(&m, v, p, "", lab, &out);
            try testing.expectEqualSlices(u8, v3, reply);
        }
        for ([_]Proc{ .mnt, @fromBackingInt(6) }) |p| {
            const args = if (p == .mnt) pathArg(&args_buf, share) else "";
            const reply = try callMountIn(&m, v, p, args, lab, &out);
            try testing.expectEqual(@backingInt(rpc.AcceptStat.proc_unavail), std.mem.readInt(u32, reply[20..24], .big));
            try testing.expectEqual(24, reply.len);
            try testing.expectEqual(2, m.records.items.len);
        }
    }
    const v4 = try callMountIn(&m, 4, .mnt, pathArg(&args_buf, share), lab, &out);
    try testing.expectEqual(@backingInt(rpc.AcceptStat.prog_mismatch), std.mem.readInt(u32, v4[20..24], .big));
    try testing.expectEqual(1, std.mem.readInt(u32, v4[24..28], .big));
    try testing.expectEqual(3, std.mem.readInt(u32, v4[28..32], .big));

    // What's missing inside is missing; through a link out, nothing is
    // told, whether or not it exists.
    try tmp.dir.createDirPath(testing.io, "outside/present");
    try tmp.dir.symLink(testing.io, "../outside", "share/out", .{});
    try tmp.dir.symLink(testing.io, "../outside/present", "share/to-present", .{});
    try tmp.dir.symLink(testing.io, "../outside/missing", "share/to-missing", .{});
    for ([_]struct { []const u8, Status }{
        .{ "missing", .noent },
        .{ "file/sub", .notdir },
        .{ "out/present", .acces },
        .{ "out/missing", .acces },
        .{ "out/present/missing", .acces },
        .{ "to-present", .acces },
        .{ "to-missing", .acces },
    }) |c| {
        const p = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ share, c[0] });
        defer testing.allocator.free(p);
        r = try callMount(&m, .mnt, pathArg(&args_buf, p), lab, &out);
        try testing.expectEqual(@backingInt(c[1]), std.mem.readInt(u32, r[0..4], .big));
    }

    // Two records, for the export and its subdirectory.
    r = try callMount(&m, .dump, "", lab, &out);
    var d: xdr.Decoder = .init(r);
    var count: usize = 0;
    while (try d.boolean()) : (count += 1) {
        try testing.expectEqualStrings("10.1.2.3", try d.string(max_name));
        _ = try d.string(max_path);
    }
    try testing.expectEqual(2, count);
    // Another host sees none of them.
    r = try callMount(&m, .dump, "", try net.IpAddress.parse("10.9.9.9", 700), &out);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, r);

    // UMNT finds MNT's records by any spelling of their paths by name,
    // even once they're gone.
    const spelled = try std.fmt.allocPrint(testing.allocator, "{s}/sub/../", .{share});
    defer testing.allocator.free(spelled);
    _ = try callMount(&m, .umnt, pathArg(&args_buf, spelled), lab, &out);
    try testing.expectEqual(1, m.records.items.len);
    try tmp.dir.deleteDir(testing.io, "share/sub");
    const gone = try std.fmt.allocPrint(testing.allocator, "{s}/sub//", .{share});
    defer testing.allocator.free(gone);
    _ = try callMount(&m, .umnt, pathArg(&args_buf, gone), lab, &out);
    try testing.expectEqual(0, m.records.items.len);
    r = try callMount(&m, .mnt, pathArg(&args_buf, share), lab, &out);
    try testing.expectEqual(0, std.mem.readInt(u32, r[0..4], .big));
    try testing.expectEqual(1, m.records.items.len);
    _ = try callMount(&m, .umntall, "", lab, &out);
    try testing.expectEqual(0, m.records.items.len);
    // docs/reference.md, Exports, Reserved ports: "other MOUNT procedures
    // going by address", so UMNT from an unreserved port takes its path by
    // name too.
    _ = try callMount(&m, .mnt, pathArg(&args_buf, share), lab, &out);
    const dotted = try std.fmt.allocPrint(testing.allocator, "{s}/.", .{share});
    defer testing.allocator.free(dotted);
    _ = try callMount(&m, .umnt, pathArg(&args_buf, dotted), try .parse("10.1.2.3", 50000), &out);
    try testing.expectEqual(0, m.records.items.len);

    // Versions 1 and 2's UMNT and UMNTALL drop records as version 3's do
    // (macOS's `umount` sends version 1's UMNT), replying void.
    for ([_]struct { u32, Proc }{ .{ 1, .umnt }, .{ 2, .umnt }, .{ 1, .umntall }, .{ 2, .umntall } }) |c| {
        _ = try callMount(&m, .mnt, pathArg(&args_buf, share), lab, &out);
        try testing.expectEqual(1, m.records.items.len);
        const args = if (c[1] == .umnt) pathArg(&args_buf, share) else "";
        const reply = try callMountIn(&m, c[0], c[1], args, lab, &out);
        try testing.expectEqual(0, std.mem.readInt(u32, reply[20..24], .big));
        try testing.expectEqual(24, reply.len);
        try testing.expectEqual(0, m.records.items.len);
    }

    // The export list names only what the caller may mount, with the
    // client of the rule it gets; outsiders get an empty one.
    r = try callMount(&m, .@"export", "", lab, &out);
    d = .init(r);
    try testing.expect(try d.boolean());
    try testing.expectEqualStrings(share, try d.string(max_path));
    try testing.expect(try d.boolean());
    try testing.expectEqualStrings("10.1.0.0/16", try d.string(max_name));
    try testing.expect(!try d.boolean());
    try testing.expect(!try d.boolean());
    r = try callMount(&m, .@"export", "", skynet, &out);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, r);
    // By address alone: from an unreserved port too.
    r = try callMount(&m, .@"export", "", try .parse("10.1.2.3", 50000), &out);
    d = .init(r);
    try testing.expect(try d.boolean());
    try testing.expectEqualStrings(share, try d.string(max_path));
}

// docs/reference.md, Exports, MNT: "a path not inside an export admitting
// the caller's host, by its components as named, answers ACCES before
// anything of it is looked up ... following no link"; docs/reference.md,
// Resource limits, Mount records: UMNT's other paths "touching no file
// system".
test "MNT and UMNT look up no path outside admitting exports, and MNT follows no link" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "share/sub");
    try tmp.dir.createDirPath(testing.io, "outside/present");
    try tmp.dir.symLink(testing.io, "sub", "share/alias", .{});
    var root_buf: [sys.max_path]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const share = try std.fmt.allocPrint(testing.allocator, "{s}/share", .{root});
    defer testing.allocator.free(share);
    const rules = [_]exports.Rule{.{ .path = share, .client = try .parse("10.0.0.0/8"), .options = .{} }};
    const table: exports.Table = .{ .rules = &rules };
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var m: Mount = .init(testing.allocator, &table, &files);
    defer m.deinit();
    const lab = try net.IpAddress.parse("10.1.2.3", 700);
    var args_buf: [sys.max_path + 8]u8 = undefined;
    var out: [512]u8 = undefined;

    // Outside, existing or not, or reached by `..`: refused, nothing of
    // it looked up, as an automount (`/net/HOST`) might be.
    for ([_][]const u8{ "{s}/outside/present", "{s}/share/../outside/present", "{s}/sharex", "{s}/\u{f1}/deeper", "/net/skynet/{s}", "{s}/../../../../../../..", "relative{s}" }) |f| {
        const p = try std.mem.replaceOwned(u8, testing.allocator, f, "{s}", root);
        defer testing.allocator.free(p);
        sys.parents_opened = 0;
        const r = try callMount(&m, .mnt, pathArg(&args_buf, p), lab, &out);
        try testing.expectEqual(@backingInt(Status.acces), std.mem.readInt(u32, r[0..4], .big));
        try testing.expectEqual(0, sys.parents_opened);
        _ = try callMount(&m, .umnt, pathArg(&args_buf, p), lab, &out);
        try testing.expectEqual(0, sys.parents_opened);
    }
    // A link inside mounts only by its target's path; `.` and `..` are
    // taken by name.
    for ([_]struct { []const u8, Status }{
        .{ "alias", .acces },
        .{ "alias/", .acces },
        .{ "sub", .ok },
        .{ "./alias/../sub/.", .ok },
    }) |c| {
        const p = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ share, c[0] });
        defer testing.allocator.free(p);
        const r = try callMount(&m, .mnt, pathArg(&args_buf, p), lab, &out);
        try testing.expectEqual(@backingInt(c[1]), std.mem.readInt(u32, r[0..4], .big));
    }
    try testing.expectEqual(1, m.records.items.len);
}

test "paths by name" {
    var buf: [sys.max_path]u8 = undefined;
    try testing.expectEqualStrings("/srv/a", byName("//srv/./b/../a/", &buf).?);
    try testing.expectEqualStrings("/", byName("/srv/..", &buf).?);
    try testing.expectEqual(null, byName("/..", &buf));
    try testing.expectEqual(null, byName("srv", &buf));
    try testing.expectEqual(null, byName("", &buf));
}

test "dirpaths past MNTPATHLEN are GARBAGE_ARGS" {
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    const table: exports.Table = .{};
    var m: Mount = .init(testing.allocator, &table, &files);
    defer m.deinit();
    const programs = [_]server.Program{m.program()};
    const ctx: server.Context = .{ .io = testing.io, .from = try net.IpAddress.parse("10.1.2.3", 700), .protocol = .udp };
    var path: [max_path + 1]u8 = @splat('a');
    path[0] = '/';
    for ([_]Proc{ .mnt, .umnt }) |proc| {
        // At MNTPATHLEN, answered (ACCES or nothing, for a stranger); past
        // it, refused as garbage.
        for ([_]struct { usize, rpc.AcceptStat }{ .{ max_path, .success }, .{ max_path + 1, .garbage_args } }) |c| {
            var args_buf: [max_path + 8]u8 = undefined;
            var buf: [max_path + 256]u8 = undefined;
            var w: Io.Writer = .fixed(&buf);
            const call: rpc.Call = .{ .xid = 1, .prog = prog, .vers = 3, .proc = @backingInt(proc), .cred = .none, .verf = .none, .args = pathArg(&args_buf, path[0..c[0]]) };
            try call.encode(.init(&w));
            var out: [512]u8 = undefined;
            const reply = server.dispatch(&programs, ctx, w.buffered(), &out).?;
            try testing.expectEqual(@backingInt(c[1]), std.mem.readInt(u32, reply[20..24], .big));
        }
    }
    try testing.expectEqual(0, m.records.items.len);
}

test "MNT keeps the path of the handle it makes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "share/sub");
    var root_buf: [sys.max_path]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buf);
    const share = try std.fmt.allocPrint(testing.allocator, "{s}/share", .{root_buf[0..root_len]});
    defer testing.allocator.free(share);
    const sub = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/sub", .{share}, 0);
    defer testing.allocator.free(sub);
    const rules = [_]exports.Rule{.{ .path = share, .client = .any, .options = .{} }};
    const table: exports.Table = .{ .rules = &rules };
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var m: Mount = .init(testing.allocator, &table, &files);
    defer m.deinit();
    var args_buf: [sys.max_path + 8]u8 = undefined;
    var out: [512]u8 = undefined;
    const from = try net.IpAddress.parse("10.0.0.1", 700);

    // Kept, the handle resolves without the kernel, as on Linux without
    // `CAP_DAC_READ_SEARCH`.
    const r = try callMount(&m, .mnt, pathArg(&args_buf, sub), from, &out);
    try testing.expectEqual(0, std.mem.readInt(u32, r[0..4], .big));
    try testing.expectEqual(1, m.records.items.len);
    const h: fh.Handle = try .decode(r[8 .. 8 + fh.size]);
    var p: [sys.max_path + 1]u8 = undefined;
    var attr: sys.Attr = undefined;
    try testing.expectEqualStrings(sub, try files.resolve(testing.io, h, &table, &p, &attr));
}

test "a stranger's UMNT removes its record without resolving the path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "elsewhere");
    try tmp.dir.symLink(testing.io, "elsewhere", "link", .{});
    var root_buf: [sys.max_path]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const link = try std.fmt.allocPrint(testing.allocator, "{s}/link", .{root});
    defer testing.allocator.free(link);
    const sent = try std.fmt.allocPrint(testing.allocator, "{s}//", .{link});
    defer testing.allocator.free(sent);

    const rules = [_]exports.Rule{.{ .path = "/srv/share", .client = try .parse("10.0.0.0/8"), .options = .{} }};
    const table: exports.Table = .{ .rules = &rules };
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var m: Mount = .init(testing.allocator, &table, &files);
    defer m.deinit();
    // A record from before a rule change. Resolving its path would follow
    // the link elsewhere; a stranger's is only trimmed, so it matches.
    try m.restore(testing.io, "192.0.2.66", link);
    var args_buf: [sys.max_path + 8]u8 = undefined;
    var out: [64]u8 = undefined;
    sys.parents_opened = 0;
    _ = try callMount(&m, .umnt, pathArg(&args_buf, sent), try .parse("192.0.2.66", 700), &out);
    try testing.expectEqual(0, m.records.items.len);
    // Nothing of its path was looked up, however many components it has.
    var many: [max_path]u8 = undefined;
    for (0..many.len / 2) |i| many[2 * i ..][0..2].* = "/.".*;
    _ = try callMount(&m, .umnt, pathArg(&args_buf, &many), try .parse("192.0.2.66", 700), &out);
    try testing.expectEqual(0, sys.parents_opened);
}

test "replies hold no more than they need, DUMP's and EXPORT's as their tables grow" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "share");
    var root_buf: [sys.max_path]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buf);
    const share = try std.fmt.allocPrint(testing.allocator, "{s}/share", .{root_buf[0..root_len]});
    defer testing.allocator.free(share);
    var rules = [_]exports.Rule{
        .{ .path = share, .client = .any, .options = .{} },
        .{ .path = "/srv/a-rather-longer-export-path", .client = try .parse("fd12:3456:789a:bcde::/64"), .options = .{} },
    };
    var table: exports.Table = .{ .rules = rules[0..1] };
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var m: Mount = .init(testing.allocator, &table, &files);
    defer m.deinit();
    const from = try net.IpAddress.parse("fd12:3456:789a:bcde::1", 700);
    const programs = [_]server.Program{m.program()};
    const max_record = 1 << 20;

    const Room = struct {
        /// Answers `proc` into the room its bound gives, checking it's
        /// small (a TCP call holds it from the pool) and fits.
        fn answer(ps: []const server.Program, at: net.IpAddress, proc: Proc, args: []const u8, out: []u8) ![]const u8 {
            var buf: [sys.max_path + 256]u8 = undefined;
            var w: Io.Writer = .fixed(&buf);
            const call: rpc.Call = .{ .xid = 1, .prog = prog, .vers = 3, .proc = @backingInt(proc), .cred = .none, .verf = .none, .args = args };
            try call.encode(.init(&w));
            const room = server.replyRoom(ps, w.buffered(), max_record);
            try testing.expect(room <= out.len);
            const reply = server.dispatch(ps, .{ .io = testing.io, .from = at, .protocol = .tcp }, w.buffered(), out[0..room]).?;
            try testing.expectEqual(0, std.mem.readInt(u32, reply[20..24], .big));
            return reply[24..];
        }
    };
    var out: [8192]u8 = undefined;
    var args_buf: [sys.max_path + 8]u8 = undefined;
    _ = try Room.answer(&programs, from, .null, "", &out);
    const r = try Room.answer(&programs, from, .mnt, pathArg(&args_buf, share), &out);
    try testing.expectEqual(0, std.mem.readInt(u32, r[0..4], .big));

    // DUMP lists every record, however many there are.
    var path_buf: [64]u8 = undefined;
    for (0..20) |i| try m.restore(testing.io, "fd12:3456:789a:bcde::1", try std.fmt.bufPrint(&path_buf, "/srv/{d}", .{i}));
    var d: xdr.Decoder = .init(try Room.answer(&programs, from, .dump, "", &out));
    var count: usize = 0;
    while (try d.boolean()) : (count += 1) {
        _ = try d.string(max_name);
        _ = try d.string(max_path);
    }
    try testing.expectEqual(21, count);
    _ = try Room.answer(&programs, from, .umntall, "", &out);
    try testing.expectEqual(0, m.records_size);

    // EXPORT lists every export, the longest client included.
    table.rules = &rules;
    d = .init(try Room.answer(&programs, from, .@"export", "", &out));
    count = 0;
    while (try d.boolean()) : (count += 1) {
        _ = try d.string(max_path);
        while (try d.boolean()) _ = try d.string(max_name);
    }
    try testing.expectEqual(2, count);
}

test "mount records are limited per address and in all" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "share/a", "share/b", "share/c" }) |d| try tmp.dir.createDirPath(testing.io, d);
    var root_buf: [sys.max_path]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buf);
    const share = try std.fmt.allocPrint(testing.allocator, "{s}/share", .{root_buf[0..root_len]});
    defer testing.allocator.free(share);
    const rules = [_]exports.Rule{.{ .path = share, .client = .any, .options = .{} }};
    const table: exports.Table = .{ .rules = &rules };
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var m: Mount = .init(testing.allocator, &table, &files);
    defer m.deinit();
    m.limits = .{ .per_address = 2, .total = 3, .reserve = 1, .reserve_each = 1 };

    var args_buf: [sys.max_path + 8]u8 = undefined;
    var out: [512]u8 = undefined;
    const Case = struct { []const u8, []const u8, Status };
    for ([_]Case{
        .{ "10.0.0.1", "a", .ok },
        .{ "10.0.0.1", "b", .ok },
        // Its own limit reached, but a path it has may be mounted again.
        .{ "10.0.0.1", "c", .serverfault },
        .{ "10.0.0.1", "a", .ok },
        // The last of the total goes to an address holding none.
        .{ "10.0.0.2", "a", .ok },
        .{ "10.0.0.3", "a", .serverfault },
    }) |c| {
        const p = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ share, c[1] });
        defer testing.allocator.free(p);
        const r = try callMount(&m, .mnt, pathArg(&args_buf, p), try net.IpAddress.parse(c[0], 700), &out);
        try testing.expectEqual(@backingInt(c[2]), std.mem.readInt(u32, r[0..4], .big));
    }
    try testing.expectEqual(3, m.records.items.len);
    // Restored records aren't limited.
    try m.restore(testing.io, "10.0.0.1", "/srv/old");
    try testing.expectEqual(4, m.records.items.len);
}

test "mount records are limited per IPv6 /48 too" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "share");
    var root_buf: [sys.max_path]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buf);
    const share = try std.fmt.allocPrint(testing.allocator, "{s}/share", .{root_buf[0..root_len]});
    defer testing.allocator.free(share);
    const rules = [_]exports.Rule{.{ .path = share, .client = .any, .options = .{} }};
    const table: exports.Table = .{ .rules = &rules };
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var m: Mount = .init(testing.allocator, &table, &files);
    defer m.deinit();
    m.limits = .{ .per_address = 1, .total = 100, .reserve = 10, .reserve_each = 1 };

    var args_buf: [sys.max_path + 8]u8 = undefined;
    var out: [512]u8 = undefined;
    const Case = struct { []const u8, Status };
    for ([_]Case{
        // One /48's /64s together hold four addresses' limits.
        .{ "2001:db8:1:1::1", .ok },
        .{ "2001:db8:1:2::1", .ok },
        .{ "2001:db8:1:3::1", .ok },
        .{ "2001:db8:1:4::1", .ok },
        .{ "2001:db8:1:5::1", .serverfault },
        // Another /48, and IPv4, are counted apart.
        .{ "2001:db8:2:1::1", .ok },
        .{ "10.0.0.1", .ok },
    }) |c| {
        const r = try callMount(&m, .mnt, pathArg(&args_buf, share), try net.IpAddress.parse(c[0], 700), &out);
        try testing.expectEqual(@backingInt(c[1]), std.mem.readInt(u32, r[0..4], .big));
    }
    try testing.expectEqual(6, m.records.items.len);
}
