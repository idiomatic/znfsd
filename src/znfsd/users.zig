//! The server's user database (`getpwnam`, `getpwuid`: macOS's Directory
//! Services, Linux's NSS, or `/etc/passwd` alone in static musl builds),
//! and dropping root for a user, which `serve --run-as` and `portmap
//! --run-as` share.

const std = @import("std");
const builtin = @import("builtin");
const libnfsd = @import("libnfsd");

/// A user, as `--run-as` names one.
pub const User = struct {
    name: [:0]const u8,
    uid: u32,
    gid: u32,
};

/// The user named `name`; null if none has it.
fn lookup(arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!?User {
    const z = try arena.dupeSentinel(u8, name, 0);
    const pw = std.c.getpwnam(z) orelse return null;
    return .{ .name = z, .uid = pw.uid, .gid = pw.gid };
}

/// What `--run-as` asks of a process.
pub const RunAs = union(enum) {
    /// Run as it is: no `--run-as`, or one naming its own user.
    stay,
    /// Drop root for this user, once bound (`become`).
    become: User,
    /// Not possible, as reported: a user no one is, a user whose UID is
    /// 0, as `serve` and `portmap` never serve as root, or another user
    /// without root, as switching users needs root.
    refused,
};

/// What `--run-as NAME` (null: none given) asks of this process, reporting
/// a refusal to `stderr`. Without root, naming the process's own user
/// changes nothing.
pub fn runAs(arena: std.mem.Allocator, name: ?[]const u8, stderr: *std.Io.Writer) (std.mem.Allocator.Error || std.Io.Writer.Error)!RunAs {
    const n = name orelse return .stay;
    const user = try lookup(arena, n) orelse {
        try stderr.print("znfsd: --run-as {s}: no such user\n", .{n});
        return .refused;
    };
    if (libnfsd.sys.isRoot()) {
        if (user.uid != 0) return .{ .become = user };
        try stderr.print("znfsd: --run-as {s}: that user is root\n", .{n});
        return .refused;
    }
    if (user.uid == std.c.geteuid()) return .stay;
    try stderr.print("znfsd: --run-as {s}: switching users needs root\n", .{n});
    return .refused;
}

/// A user database: names to UIDs, for UID lists, and UIDs to names, for
/// showing them. The system's, or a test's.
pub const Database = struct {
    ptr: *anyopaque,
    /// The UID of the user `name`; null if none has it.
    uidOf: *const fn (ptr: *anyopaque, name: []const u8) ?u32,
    /// The name of the user with `uid`, if any, in the database's memory.
    nameOf: *const fn (ptr: *anyopaque, uid: u32) ?[]const u8,
};

/// The system's user database, names copied into `arena`.
pub const System = struct {
    arena: std.mem.Allocator,

    pub fn database(s: *System) Database {
        return .{ .ptr = s, .uidOf = uidOf, .nameOf = nameOf };
    }

    fn uidOf(ptr: *anyopaque, name: []const u8) ?u32 {
        // No user database takes names this long (macOS's longest is 255
        // bytes, Linux's 32), so none has it.
        _ = ptr;
        var buf: [256]u8 = undefined;
        if (name.len >= buf.len or std.mem.indexOfScalar(u8, name, 0) != null) return null;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        const pw = std.c.getpwnam(buf[0..name.len :0]) orelse return null;
        return pw.uid;
    }

    fn nameOf(ptr: *anyopaque, uid: u32) ?[]const u8 {
        const s: *System = @ptrCast(@alignCast(ptr));
        const pw = std.c.getpwuid(uid) orelse return null;
        // Only for showing, so a name that can't be copied isn't shown.
        return s.arena.dupe(u8, std.mem.span(pw.name orelse return null)) catch null;
    }
};

/// Drops root for `user`, for good: its supplementary groups, then its
/// GID and UID, real, effective, and saved; then checks that root can't be
/// taken back and, on Linux, that no capability is left, so a `user` whose
/// UID is 0, which `serve` and `portmap` refuse, fails too; one whose GID
/// is 0 keeps that group, which root's UID doesn't come with. False, with
/// `diag` set, if any step fails.
pub fn become(user: User, diag: *libnfsd.service.Diagnostic) bool {
    if (initgroups(user.name, @bitCast(user.gid)) != 0 or std.c.setgid(user.gid) != 0 or std.c.setuid(user.uid) != 0) {
        diag.set("--run-as {s}: can't drop root", .{user.name});
        return false;
    }
    // `setgid(0)` succeeding shows root kept, unless 0 is the user's own
    // GID (Alpine's `sync`), which it may always set.
    if (std.c.setuid(0) == 0 or (user.gid != 0 and std.c.setgid(0) == 0) or std.c.geteuid() != user.uid or std.c.getuid() != user.uid or
        std.c.getegid() != user.gid or std.c.getgid() != user.gid)
    {
        diag.set("--run-as {s}: root wasn't dropped", .{user.name});
        return false;
    }
    if (builtin.os.tag == .linux and hasCapabilities()) {
        diag.set("--run-as {s}: capabilities were kept", .{user.name});
        return false;
    }
    return true;
}

extern "c" fn initgroups(user: [*:0]const u8, group: c_int) c_int;

/// Whether the process holds any capability, permitted or effective
/// (ambient ones are permitted too; inheritable ones, which setuid keeps,
/// count only across an exec, which znfsd never makes); as setuid from
/// root clears them unless a securebit says otherwise, there should be
/// none.
fn hasCapabilities() bool {
    const caps = capabilities() orelse return true;
    return caps.effective | caps.permitted != 0;
}

/// The calling thread's effective and permitted capabilities, a bit for
/// each (`CAP_CHOWN` bit 0); null if `capget` fails.
fn capabilities() ?struct { effective: u64, permitted: u64 } {
    const linux = std.os.linux;
    // `capget`'s version 3 header and two words of each set: std's
    // `cap_user_header_t` has the wrong pid width, and one word.
    const Header = extern struct { version: u32, pid: c_int };
    const Data = extern struct { effective: u32, permitted: u32, inheritable: u32 };
    var header: Header = .{ .version = 0x20080522, .pid = 0 };
    var data: [2]Data = @splat(.{ .effective = 0, .permitted = 0, .inheritable = 0 });
    if (linux.errno(linux.syscall2(.capget, @intFromPtr(&header), @intFromPtr(&data))) != .SUCCESS) return null;
    return .{
        .effective = @as(u64, data[1].effective) << 32 | data[0].effective,
        .permitted = @as(u64, data[1].permitted) << 32 | data[0].permitted,
    };
}

/// `CAP_DAC_READ_SEARCH`'s bit, the one capability `serve` may hold, for
/// finding files by the kernel's handle.
const cap_dac_read_search: u64 = 1 << 2;

/// What, besides an effective UID of 0, would let `serve`'s writers do
/// as root could.
pub const Retained = enum {
    none,
    /// A real or saved UID of 0, from which root could be taken back.
    root_uid,
    /// A permitted capability but `CAP_DAC_READ_SEARCH`.
    capabilities,
};

/// What this process, not running as root, keeps of root: on Linux, its
/// real and saved UIDs and its permitted capabilities; elsewhere, its
/// real UID, as macOS can't tell its saved one. Ambient capabilities are
/// permitted too. A failed `capget` counts as capabilities held.
pub fn retained() Retained {
    if (builtin.os.tag != .linux) return judge(.{ std.c.getuid(), std.c.geteuid(), std.c.geteuid() }, 0);
    const linux = std.os.linux;
    var ids: [3]linux.uid_t = undefined;
    if (linux.errno(linux.getresuid(&ids[0], &ids[1], &ids[2])) != .SUCCESS) return .root_uid;
    const caps = capabilities() orelse return .capabilities;
    return judge(ids, caps.permitted);
}

/// `retained`'s verdict on real, effective, and saved UIDs and permitted
/// capabilities.
fn judge(ids: [3]u32, permitted: u64) Retained {
    for (ids) |id| if (id == 0) return .root_uid;
    if (permitted & ~cap_dac_read_search != 0) return .capabilities;
    return .none;
}

const testing = std.testing;

test "--run-as: none or one's own user stays; another needs root; no user, or root, is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&buf);
    try testing.expectEqual(RunAs.stay, try runAs(arena, null, &err));
    const own = std.mem.span(std.c.getpwuid(std.c.geteuid()).?.name.?);
    const other = if (libnfsd.sys.isRoot()) "nobody" else "root";
    if (libnfsd.sys.isRoot()) {
        // Root becomes whomever it's told, but root by any name.
        try testing.expectEqual(RunAs.refused, try runAs(arena, own, &err));
        try testing.expectEqualStrings("znfsd: --run-as root: that user is root\n", err.buffered());
        try testing.expect(try runAs(arena, other, &err) == .become);
    } else {
        try testing.expectEqual(RunAs.stay, try runAs(arena, own, &err));
        try testing.expectEqual(RunAs.refused, try runAs(arena, other, &err));
        try testing.expectEqualStrings("znfsd: --run-as root: switching users needs root\n", err.buffered());
    }
    err.end = 0;
    try testing.expectEqual(RunAs.refused, try runAs(arena, "znfsd-no-such-user", &err));
    try testing.expectEqualStrings("znfsd: --run-as znfsd-no-such-user: no such user\n", err.buffered());
}

test "the system's database: root by name, and back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var system: System = .{ .arena = arena_state.allocator() };
    const db = system.database();
    try testing.expectEqual(@as(?u32, 0), db.uidOf(db.ptr, "root"));
    try testing.expectEqualStrings("root", db.nameOf(db.ptr, 0).?);
    try testing.expectEqual(@as(?u32, null), db.uidOf(db.ptr, "znfsd-no-such-user"));
    try testing.expectEqual(@as(?u32, null), db.uidOf(db.ptr, "a\x00b"));
    try testing.expectEqual(@as(?u32, null), db.uidOf(db.ptr, &@as([300]u8, @splat('a'))));
    try testing.expectEqual(0, (try lookup(arena_state.allocator(), "root")).?.uid);
    try testing.expectEqual(null, try lookup(arena_state.allocator(), "znfsd-no-such-user"));
}

// docs/reference.md, serve, Root kept otherwise
test "root kept by a real or saved UID, or a capability but CAP_DAC_READ_SEARCH, is retained" {
    try testing.expectEqual(Retained.none, judge(.{ 501, 501, 501 }, 0));
    try testing.expectEqual(Retained.none, judge(.{ 501, 501, 501 }, cap_dac_read_search));
    try testing.expectEqual(Retained.root_uid, judge(.{ 0, 501, 501 }, 0));
    try testing.expectEqual(Retained.root_uid, judge(.{ 501, 501, 0 }, 0));
    // CAP_CHOWN, CAP_DAC_OVERRIDE, CAP_FOWNER, CAP_FSETID, CAP_MKNOD,
    // CAP_SETUID, and one in the second word (CAP_SYSLOG).
    for ([_]u6{ 0, 1, 3, 4, 27, 7, 34 }) |bit| {
        try testing.expectEqual(Retained.capabilities, judge(.{ 501, 501, 501 }, cap_dac_read_search | @as(u64, 1) << bit));
    }
    // As this process runs: unprivileged, none (tests as root skip).
    if (!libnfsd.sys.isRoot()) try testing.expectEqual(Retained.none, retained());
}
