//! What a case sees: the target (`Env`), a `T` that opens connections and
//! records failures, the `Case` entry the suites list, and helpers for each
//! program's procedures.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
/// The client the helpers call with, for those importing the harness
/// alone (the process tests).
pub const cl = @import("client.zig");
const Fh = cl.Fh;
const Status = cl.Status;
const Args = cl.Args;
const Decoder = cl.Decoder;

/// Whose behavior a run is judged against. Cases of znfsd's own choices
/// (where RFC 1813 leaves room, or znfsd refuses more than it must) skip
/// under `linux`, the Linux kernel's nfsd with its `rpc.mountd`.
pub const Profile = enum { znfsd, linux };

/// The server's exports, as paths on the server. Only `rw` is required;
/// cases needing another skip without it.
pub const Exports = struct {
    /// Every caller a writer (`writers=*`), admitting both addresses.
    rw: []const u8,
    /// Another export, a directory directly inside `rw`.
    nested: ?[]const u8 = null,
    /// No writers (read-only), holding a regular file.
    ro: ?[]const u8 = null,
    /// UID lists: `writers=4242,readers=4243` (`lists.writer` and
    /// `lists.reader`), both addresses; znfsd's alone.
    lists: ?[]const u8 = null,
    /// Admitting the IPv4 address only.
    v4only: ?[]const u8 = null,
    /// Admitting neither address.
    hidden: ?[]const u8 = null,
};

pub const Ports = struct {
    nfs: u16,
    mount: u16,
};

/// The UIDs of the `lists` export's rule, and one in neither list.
pub const lists = struct {
    pub const writer: cl.Cred = .{ .uid = 4242, .gid = 4242 };
    pub const reader: cl.Cred = .{ .uid = 4243, .gid = 4243 };
    pub const other: cl.Cred = .{ .uid = 4244, .gid = 4244 };
};

pub const Env = struct {
    gpa: Allocator,
    io: Io,
    /// The server's IPv4 address, its port ignored.
    v4: net.IpAddress,
    /// Its IPv6 address, for cases needing a second client address.
    v6: ?net.IpAddress = null,
    ports: Ports,
    exports: Exports,
    profile: Profile,
    /// Whether the server's own access is root's, so file modes never
    /// refuse it (libnfsd in-process, run as root); znfsd refuses root.
    server_root: bool = false,
    /// The credentials cases call with unless they choose others; the
    /// exports must be writable to them.
    cred: cl.Cred,
    timeout_ms: u32 = 5000,
    /// The server's record timeout; null skips the case that waits it out.
    record_timeout_s: ?u32 = null,
    /// The largest record the server takes.
    max_record: u32 = 1024 * 1024 + 4096,
};

pub const Case = struct {
    /// `suite.name`.
    name: []const u8,
    /// The AGENTS.md line or RFC section the case checks.
    spec: []const u8,
    run: *const fn (*T) anyerror!void,
};

pub const Family = enum { v4, v6 };

pub const T = struct {
    env: *const Env,
    gpa: Allocator,
    name: []const u8,
    /// Results and other allocations that last the case.
    arena: std.heap.ArenaAllocator,
    conns: std.ArrayList(*cl.Conn) = .empty,
    /// Scratch directories to remove when the case ends: their parents,
    /// names, and who may remove them (null: `env.cred`).
    scratches: std.ArrayList(struct { parent: Fh, name: []const u8, cred: ?cl.Cred = null }) = .empty,
    failure: ?[]u8 = null,
    skip_reason: []const u8 = "",

    pub fn init(env: *const Env, name: []const u8) T {
        return .{ .env = env, .gpa = env.gpa, .name = name, .arena = .init(env.gpa) };
    }

    pub fn deinit(t: *T) void {
        for (t.conns.items) |c| c.deinit();
        if (t.scratches.items.len > 0) t.cleanup();
        t.conns.deinit(t.gpa);
        t.scratches.deinit(t.gpa);
        t.arena.deinit();
        if (t.failure) |f| t.gpa.free(f);
    }

    pub fn a(t: *T) Allocator {
        return t.arena.allocator();
    }

    pub fn str(t: *T, comptime f: []const u8, args: anytype) ![]u8 {
        return std.fmt.allocPrint(t.a(), f, args);
    }

    /// Random bytes as hex, for unique names.
    pub fn unique(t: *T) ![]u8 {
        var rnd: [4]u8 = undefined;
        t.env.io.random(&rnd);
        return t.str("{x}", .{&rnd});
    }

    // ------------------------------------------------------------ outcomes

    pub fn skip(t: *T, why: []const u8) error{SkipTest} {
        t.skip_reason = why;
        return error.SkipTest;
    }

    /// Skips unless judged against `p`: the case checks znfsd's own choice.
    pub fn only(t: *T, p: Profile) !void {
        if (t.env.profile != p) return t.skip(switch (p) {
            .znfsd => "znfsd's own choice",
            .linux => "the Linux kernel's own behavior",
        });
    }

    /// Skips if file modes don't refuse the server, as root's don't.
    pub fn needModes(t: *T) !void {
        if (t.env.server_root) return t.skip("the server runs as root, so file modes don't refuse it");
    }

    pub fn need(t: *T, v: anytype, why: []const u8) !@TypeOf(v.?) {
        return v orelse t.skip(why);
    }

    pub fn fail(t: *T, comptime f: []const u8, args: anytype) error{TestFailed} {
        if (t.failure) |x| t.gpa.free(x);
        t.failure = std.fmt.allocPrint(t.gpa, f, args) catch null;
        return error.TestFailed;
    }

    pub fn expect(t: *T, ok: bool, comptime f: []const u8, args: anytype) !void {
        if (!ok) return t.fail(f, args);
    }

    pub fn expectEq(t: *T, want: anytype, got: @TypeOf(want), what: []const u8) !void {
        if (want != got) return t.fail("{s}: want {any}, got {any}", .{ what, want, got });
    }

    pub fn expectStatus(t: *T, want: Status, got: Status) !void {
        if (want != got) return t.fail("status: want {s}, got {s}", .{ stName(Status, want), stName(Status, got) });
    }

    /// One of several statuses, where servers legitimately differ.
    pub fn expectStatusIn(t: *T, want: []const Status, got: Status) !void {
        for (want) |w| if (w == got) return;
        return t.fail("status: want one of {any}, got {s}", .{ want, stName(Status, got) });
    }

    pub fn expectMount(t: *T, want: cl.MountStatus, got: cl.MountStatus) !void {
        if (want != got) return t.fail("MOUNT status: want {s}, got {s}", .{ stName(cl.MountStatus, want), stName(cl.MountStatus, got) });
    }

    pub fn writeTrace(t: *T, w: *Io.Writer) !void {
        for (t.conns.items) |c| {
            try w.print("  {s}:\n", .{c.label});
            try c.writeTrace(w);
        }
    }

    // ------------------------------------------------------------ connections

    pub fn addr(t: *T, family: Family, number: u16) !net.IpAddress {
        var x = switch (family) {
            .v4 => t.env.v4,
            .v6 => t.env.v6 orelse return t.skip("no IPv6 address to call from"),
        };
        x.setPort(number);
        return x;
    }

    pub fn port(t: *T, p: cl.Program) !u16 {
        return switch (p) {
            .nfs => t.env.ports.nfs,
            .mount => t.env.ports.mount,
        };
    }

    /// A new TCP connection for `p`'s calls.
    pub fn connAs(t: *T, p: cl.Program, family: Family, cred: ?cl.Cred) !*cl.Conn {
        const to = try t.addr(family, try t.port(p));
        const label = try t.str("connection {d} ({t} over {t})", .{ t.conns.items.len + 1, p, family });
        const c = try cl.Conn.connect(t.gpa, t.env.io, to, p, cred, t.env.timeout_ms, label);
        errdefer c.deinit();
        try t.conns.append(t.gpa, c);
        return c;
    }

    pub fn conn(t: *T, p: cl.Program) !*cl.Conn {
        return t.connAs(p, .v4, t.env.cred);
    }

    pub fn nfs(t: *T) !Nfs {
        return .{ .t = t, .c = try t.conn(.nfs) };
    }

    pub fn nfsAs(t: *T, cred: ?cl.Cred) !Nfs {
        return .{ .t = t, .c = try t.connAs(.nfs, .v4, cred) };
    }

    pub fn mount(t: *T) !Mount {
        return .{ .t = t, .c = try t.conn(.mount) };
    }

    pub fn mountAs(t: *T, cred: ?cl.Cred) !Mount {
        return .{ .t = t, .c = try t.connAs(.mount, .v4, cred) };
    }

    /// The root handle of `path`, which must mount.
    pub fn root(t: *T, path: []const u8) !Fh {
        const m = try t.mount();
        const r = try m.mnt(path);
        try t.expectMount(.ok, r.status);
        return r.fh.?;
    }

    /// An empty directory of the case's own in `export_path`, made over a
    /// connection of its own, and removed when the case ends.
    pub fn scratchIn(t: *T, export_path: []const u8) !Dir {
        const n = try t.nfs();
        const parent = try t.root(export_path);
        const name = try t.str("znfst-{s}-{s}", .{ t.name, try t.unique() });
        const made = try n.mkdir(parent, name, .{ .mode = 0o777 });
        try t.expectStatus(.ok, made.status);
        try t.scratches.append(t.gpa, .{ .parent = parent, .name = name });
        return .{ .n = n, .fh = made.fh orelse return t.fail("MKDIR returned no handle", .{}), .parent = parent, .name = name };
    }

    pub fn scratch(t: *T) !Dir {
        return t.scratchIn(t.env.exports.rw);
    }

    /// Removes the scratch directories over a fresh connection, as the
    /// case's own may be broken. Failures are ignored.
    fn cleanup(t: *T) void {
        const to = t.addr(.v4, t.env.ports.nfs) catch return;
        var sub: T = .init(t.env, t.name);
        defer sub.arena.deinit();
        for (t.scratches.items) |s| {
            const c = cl.Conn.connect(t.gpa, t.env.io, to, .nfs, s.cred orelse t.env.cred, t.env.timeout_ms, "cleanup") catch return;
            defer c.deinit();
            removeTree(.{ .t = &sub, .c = c }, s.parent, s.name, 0);
        }
    }
};

fn stName(comptime E: type, v: E) []const u8 {
    return std.enums.tagName(E, v) orelse "unknown";
}

/// Removes `name` in `dir` and all it holds, ignoring failures.
fn removeTree(n: Nfs, dir: Fh, name: []const u8, depth: u32) void {
    if (depth > 8) return;
    const l = n.lookup(dir, name) catch return;
    if (l.status != .ok) return;
    const attr = l.attr orelse return;
    if (attr.type != .dir) {
        _ = n.remove(dir, name) catch {};
        return;
    }
    // Make it ours to empty, if it was made unreadable.
    _ = n.setattr(l.fh.?, .{ .mode = 0o777 }) catch {};
    var cookie: u64 = 0;
    var verf: [8]u8 = @splat(0);
    for (0..64) |_| {
        const r = n.readdir(l.fh.?, cookie, verf, 64 * 1024) catch return;
        if (r.status != .ok) break;
        for (r.entries) |e| {
            if (std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
            removeTree(n, l.fh.?, e.name, depth + 1);
        }
        if (r.eof or r.entries.len == 0) break;
        cookie = 0;
        verf = @splat(0);
    }
    _ = n.rmdir(dir, name) catch {};
}

// ---------------------------------------------------------------- NFS

/// A test's directory and the connection that made it.
pub const Dir = struct {
    n: Nfs,
    fh: Fh,
    parent: Fh,
    name: []const u8,

    /// A new regular file in the directory, which must be created.
    pub fn file(d: Dir, name: []const u8, data: []const u8) !Fh {
        const r = try d.n.create(d.fh, name, .{ .guarded = .{ .mode = 0o644 } });
        try d.n.t.expectStatus(.ok, r.status);
        const h = r.fh orelse return d.n.t.fail("CREATE returned no handle", .{});
        if (data.len > 0) {
            const w = try d.n.write(h, 0, .file_sync, data);
            try d.n.t.expectStatus(.ok, w.status);
        }
        return h;
    }

    pub fn dir(d: Dir, name: []const u8) !Fh {
        const r = try d.n.mkdir(d.fh, name, .{ .mode = 0o755 });
        try d.n.t.expectStatus(.ok, r.status);
        return r.fh orelse d.n.t.fail("MKDIR returned no handle", .{});
    }
};

pub const CreateHow = union(enum) {
    unchecked: cl.Sattr,
    guarded: cl.Sattr,
    exclusive: [8]u8,
};

/// Results of CREATE, MKDIR, SYMLINK, and MKNOD.
pub const Made = struct { status: Status, fh: ?Fh = null, attr: ?cl.Fattr = null, dir: ?cl.Wcc = null };
pub const Looked = struct { status: Status, fh: ?Fh = null, attr: ?cl.Fattr = null, dir_attr: ?cl.Fattr = null };
pub const Changed = struct { status: Status, wcc: ?cl.Wcc = null };
pub const Got = struct { status: Status, attr: ?cl.Fattr = null };
pub const Read = struct { status: Status, attr: ?cl.Fattr = null, count: u32 = 0, eof: bool = false, data: []const u8 = "" };
pub const Written = struct { status: Status, wcc: cl.Wcc, count: u32 = 0, committed: cl.Stable = .unstable, verf: [8]u8 = @splat(0) };
pub const Committed = struct { status: Status, wcc: cl.Wcc, verf: [8]u8 = @splat(0) };
pub const Renamed = struct { status: Status, from: cl.Wcc, to: cl.Wcc };

/// NFS v3 calls on one connection, results kept in the case's arena.
pub const Nfs = struct {
    t: *T,
    c: *cl.Conn,

    /// Calls `proc`; the RPC must succeed. Returns the results, kept.
    pub fn call(n: Nfs, proc: cl.NfsProc, args: []const u8) ![]const u8 {
        const r = try n.c.callOf(.nfs, @backingInt(proc), args);
        defer r.deinit();
        if (r.outcome != .success) return n.t.fail("{t}: RPC {any}", .{ proc, r.outcome });
        return n.t.a().dupe(u8, r.results);
    }

    fn newArgs(n: Nfs) Args {
        return .init(n.t.a());
    }

    fn decodeFailed(n: Nfs, proc: cl.NfsProc, e: anyerror) error{TestFailed} {
        return n.t.fail("{t}: results don't decode: {t}", .{ proc, e });
    }

    pub fn getattr(n: Nfs, h: Fh) !Got {
        var a = n.newArgs();
        try a.opaque_(h.slice());
        var d: Decoder = .init(try n.call(.getattr, a.bytes()));
        return parseGot(&d) catch |e| n.decodeFailed(.getattr, e);
    }

    fn parseGot(d: *Decoder) !Got {
        const s: Status = @fromBackingInt(@intCast(try d.u32_()));
        if (s != .ok) return .{ .status = s };
        return .{ .status = s, .attr = try cl.Fattr.decode(d) };
    }

    /// GETATTR that must succeed.
    pub fn attr(n: Nfs, h: Fh) !cl.Fattr {
        const g = try n.getattr(h);
        try n.t.expectStatus(.ok, g.status);
        return g.attr.?;
    }

    pub fn setattr(n: Nfs, h: Fh, s: cl.Sattr) !Changed {
        return n.setattrGuarded(h, s, null);
    }

    /// SETATTR applying only if the file's ctime is `guard`.
    pub fn setattrGuarded(n: Nfs, h: Fh, s: cl.Sattr, guard: ?cl.Time) !Changed {
        var a = n.newArgs();
        try a.opaque_(h.slice());
        try a.sattr(s);
        try a.boolean(guard != null);
        if (guard) |g| {
            try a.u32_(g.sec);
            try a.u32_(g.nsec);
        }
        var d: Decoder = .init(try n.call(.setattr, a.bytes()));
        return parseChanged(&d) catch |e| n.decodeFailed(.setattr, e);
    }

    fn parseChanged(d: *Decoder) !Changed {
        return .{ .status = @fromBackingInt(@intCast(try d.u32_())), .wcc = try cl.wcc(d) };
    }

    pub fn lookup(n: Nfs, dir: Fh, name: []const u8) !Looked {
        var a = n.newArgs();
        try cl.dirop(&a, dir, name);
        var d: Decoder = .init(try n.call(.lookup, a.bytes()));
        return parseLooked(&d) catch |e| n.decodeFailed(.lookup, e);
    }

    fn parseLooked(d: *Decoder) !Looked {
        const s: Status = @fromBackingInt(@intCast(try d.u32_()));
        if (s != .ok) return .{ .status = s, .dir_attr = try cl.postOp(d) };
        return .{ .status = s, .fh = try cl.fh(d), .attr = try cl.postOp(d), .dir_attr = try cl.postOp(d) };
    }

    /// LOOKUP that must succeed.
    pub fn find(n: Nfs, dir: Fh, name: []const u8) !Fh {
        const l = try n.lookup(dir, name);
        try n.t.expectStatus(.ok, l.status);
        return l.fh.?;
    }

    pub fn access(n: Nfs, h: Fh, mask: u32) !struct { status: Status, granted: u32 } {
        var a = n.newArgs();
        try a.opaque_(h.slice());
        try a.u32_(mask);
        var d: Decoder = .init(try n.call(.access, a.bytes()));
        const s: Status = @fromBackingInt(@intCast(d.u32_() catch |e| return n.decodeFailed(.access, e)));
        _ = cl.postOp(&d) catch |e| return n.decodeFailed(.access, e);
        if (s != .ok) return .{ .status = s, .granted = 0 };
        return .{ .status = s, .granted = d.u32_() catch |e| return n.decodeFailed(.access, e) };
    }

    pub fn readlink(n: Nfs, h: Fh) !struct { status: Status, path: []const u8 } {
        var a = n.newArgs();
        try a.opaque_(h.slice());
        var d: Decoder = .init(try n.call(.readlink, a.bytes()));
        const s: Status = @fromBackingInt(@intCast(d.u32_() catch |e| return n.decodeFailed(.readlink, e)));
        _ = cl.postOp(&d) catch |e| return n.decodeFailed(.readlink, e);
        if (s != .ok) return .{ .status = s, .path = "" };
        return .{ .status = s, .path = d.string(std.math.maxInt(u32)) catch |e| return n.decodeFailed(.readlink, e) };
    }

    pub fn read(n: Nfs, h: Fh, offset: u64, count: u32) !Read {
        var a = n.newArgs();
        try a.opaque_(h.slice());
        try a.u64_(offset);
        try a.u32_(count);
        var d: Decoder = .init(try n.call(.read, a.bytes()));
        return parseRead(&d) catch |e| n.decodeFailed(.read, e);
    }

    fn parseRead(d: *Decoder) !Read {
        const s: Status = @fromBackingInt(@intCast(try d.u32_()));
        const at = try cl.postOp(d);
        if (s != .ok) return .{ .status = s, .attr = at };
        return .{ .status = s, .attr = at, .count = try d.u32_(), .eof = try d.boolean(), .data = try d.opaque_(std.math.maxInt(u32)) };
    }

    pub fn write(n: Nfs, h: Fh, offset: u64, stable: cl.Stable, data: []const u8) !Written {
        var a = n.newArgs();
        try a.opaque_(h.slice());
        try a.u64_(offset);
        try a.u32_(@intCast(data.len));
        try a.u32_(@backingInt(stable));
        try a.opaque_(data);
        var d: Decoder = .init(try n.call(.write, a.bytes()));
        return parseWritten(&d) catch |e| n.decodeFailed(.write, e);
    }

    fn parseWritten(d: *Decoder) !Written {
        const s: Status = @fromBackingInt(@intCast(try d.u32_()));
        const w = try cl.wcc(d);
        if (s != .ok) return .{ .status = s, .wcc = w };
        return .{ .status = s, .wcc = w, .count = try d.u32_(), .committed = @fromBackingInt(@intCast(try d.u32_())), .verf = (try d.fixedOpaque(8))[0..8].* };
    }

    pub fn commit(n: Nfs, h: Fh, offset: u64, count: u32) !Committed {
        var a = n.newArgs();
        try a.opaque_(h.slice());
        try a.u64_(offset);
        try a.u32_(count);
        var d: Decoder = .init(try n.call(.commit, a.bytes()));
        const s: Status = @fromBackingInt(@intCast(d.u32_() catch |e| return n.decodeFailed(.commit, e)));
        const w = cl.wcc(&d) catch |e| return n.decodeFailed(.commit, e);
        if (s != .ok) return .{ .status = s, .wcc = w };
        return .{ .status = s, .wcc = w, .verf = (d.fixedOpaque(8) catch |e| return n.decodeFailed(.commit, e))[0..8].* };
    }

    pub fn create(n: Nfs, dir: Fh, name: []const u8, how: CreateHow) !Made {
        var a = n.newArgs();
        try cl.dirop(&a, dir, name);
        switch (how) {
            .unchecked => |s| {
                try a.u32_(0);
                try a.sattr(s);
            },
            .guarded => |s| {
                try a.u32_(1);
                try a.sattr(s);
            },
            .exclusive => |v| {
                try a.u32_(2);
                try a.fixed(&v);
            },
        }
        return n.made(.create, a.bytes());
    }

    pub fn made(n: Nfs, proc: cl.NfsProc, a: []const u8) !Made {
        var d: Decoder = .init(try n.call(proc, a));
        return parseMade(&d) catch |e| n.decodeFailed(proc, e);
    }

    fn parseMade(d: *Decoder) !Made {
        const s: Status = @fromBackingInt(@intCast(try d.u32_()));
        if (s != .ok) return .{ .status = s, .dir = try cl.wcc(d) };
        return .{ .status = s, .fh = try cl.postOpFh(d), .attr = try cl.postOp(d), .dir = try cl.wcc(d) };
    }

    pub fn mkdir(n: Nfs, dir: Fh, name: []const u8, s: cl.Sattr) !Made {
        var a = n.newArgs();
        try cl.dirop(&a, dir, name);
        try a.sattr(s);
        return n.made(.mkdir, a.bytes());
    }

    pub fn symlink(n: Nfs, dir: Fh, name: []const u8, target: []const u8) !Made {
        var a = n.newArgs();
        try cl.dirop(&a, dir, name);
        try a.sattr(.{});
        try a.string(target);
        return n.made(.symlink, a.bytes());
    }

    /// MKNOD of a FIFO.
    pub fn mkfifo(n: Nfs, dir: Fh, name: []const u8) !Made {
        var a = n.newArgs();
        try cl.dirop(&a, dir, name);
        try a.u32_(@backingInt(cl.Ftype.fifo));
        try a.sattr(.{ .mode = 0o644 });
        return n.made(.mknod, a.bytes());
    }

    fn changed(n: Nfs, proc: cl.NfsProc, a: []const u8) !Changed {
        var d: Decoder = .init(try n.call(proc, a));
        return parseChanged(&d) catch |e| n.decodeFailed(proc, e);
    }

    pub fn remove(n: Nfs, dir: Fh, name: []const u8) !Changed {
        var a = n.newArgs();
        try cl.dirop(&a, dir, name);
        return n.changed(.remove, a.bytes());
    }

    pub fn rmdir(n: Nfs, dir: Fh, name: []const u8) !Changed {
        var a = n.newArgs();
        try cl.dirop(&a, dir, name);
        return n.changed(.rmdir, a.bytes());
    }

    pub fn rename(n: Nfs, from: Fh, from_name: []const u8, to: Fh, to_name: []const u8) !Renamed {
        var a = n.newArgs();
        try cl.dirop(&a, from, from_name);
        try cl.dirop(&a, to, to_name);
        var d: Decoder = .init(try n.call(.rename, a.bytes()));
        return parseRenamed(&d) catch |e| n.decodeFailed(.rename, e);
    }

    fn parseRenamed(d: *Decoder) !Renamed {
        return .{ .status = @fromBackingInt(@intCast(try d.u32_())), .from = try cl.wcc(d), .to = try cl.wcc(d) };
    }

    pub fn link(n: Nfs, file: Fh, dir: Fh, name: []const u8) !Status {
        var a = n.newArgs();
        try a.opaque_(file.slice());
        try cl.dirop(&a, dir, name);
        var d: Decoder = .init(try n.call(.link, a.bytes()));
        const s: Status = @fromBackingInt(@intCast(d.u32_() catch |e| return n.decodeFailed(.link, e)));
        _ = cl.postOp(&d) catch |e| return n.decodeFailed(.link, e);
        _ = cl.wcc(&d) catch |e| return n.decodeFailed(.link, e);
        return s;
    }

    pub fn readdir(n: Nfs, dir: Fh, cookie: u64, verf: [8]u8, count: u32) !cl.Listing {
        var a = n.newArgs();
        try a.opaque_(dir.slice());
        try a.u64_(cookie);
        try a.fixed(&verf);
        try a.u32_(count);
        const results = try n.call(.readdir, a.bytes());
        return cl.listing(n.t.a(), results, false) catch |e| n.decodeFailed(.readdir, e);
    }

    pub fn readdirplus(n: Nfs, dir: Fh, cookie: u64, verf: [8]u8, dircount: u32, maxcount: u32) !cl.Listing {
        var a = n.newArgs();
        try a.opaque_(dir.slice());
        try a.u64_(cookie);
        try a.fixed(&verf);
        try a.u32_(dircount);
        try a.u32_(maxcount);
        const results = try n.call(.readdirplus, a.bytes());
        return cl.listing(n.t.a(), results, true) catch |e| n.decodeFailed(.readdirplus, e);
    }

    /// Every name in `dir`, read in calls of `count` bytes.
    pub fn names(n: Nfs, dir: Fh, count: u32) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var cookie: u64 = 0;
        var verf: [8]u8 = @splat(0);
        for (0..10000) |_| {
            const l = try n.readdir(dir, cookie, verf, count);
            try n.t.expectStatus(.ok, l.status);
            for (l.entries) |e| try out.append(n.t.a(), e.name);
            if (l.eof) return out.items;
            if (l.entries.len == 0) return n.t.fail("READDIR: no entries, not at the end", .{});
            cookie = l.entries[l.entries.len - 1].cookie;
            verf = l.verf;
        }
        return n.t.fail("READDIR never reached the end", .{});
    }

    pub fn fsinfo(n: Nfs, h: Fh) !struct { status: Status, info: ?cl.FsInfo } {
        var a = n.newArgs();
        try a.opaque_(h.slice());
        var d: Decoder = .init(try n.call(.fsinfo, a.bytes()));
        const s: Status = @fromBackingInt(@intCast(d.u32_() catch |e| return n.decodeFailed(.fsinfo, e)));
        _ = cl.postOp(&d) catch |e| return n.decodeFailed(.fsinfo, e);
        if (s != .ok) return .{ .status = s, .info = null };
        return .{ .status = s, .info = cl.FsInfo.decode(&d) catch |e| return n.decodeFailed(.fsinfo, e) };
    }

    /// The status a procedure taking only a handle answers.
    pub fn statusOf(n: Nfs, proc: cl.NfsProc, h: []const u8) !Status {
        var a = n.newArgs();
        try a.opaque_(h);
        const results = try n.call(proc, a.bytes());
        if (results.len < 4) return n.t.fail("{t}: {d} bytes of results", .{ proc, results.len });
        return @fromBackingInt(@intCast(std.mem.readInt(u32, results[0..4], .big)));
    }
};

// ---------------------------------------------------------------- MOUNT

pub const Mount = struct {
    t: *T,
    c: *cl.Conn,

    pub fn call(m: Mount, proc: cl.MountProc, args: []const u8) ![]const u8 {
        const r = try m.c.callOf(.mount, @backingInt(proc), args);
        defer r.deinit();
        if (r.outcome != .success) return m.t.fail("MOUNT {t}: RPC {any}", .{ proc, r.outcome });
        return m.t.a().dupe(u8, r.results);
    }

    pub fn mnt(m: Mount, path: []const u8) !struct { status: cl.MountStatus, fh: ?Fh = null, flavors: []const u32 = &.{} } {
        var a: Args = .init(m.t.a());
        try a.string(path);
        var d: Decoder = .init(try m.call(.mnt, a.bytes()));
        const s: cl.MountStatus = @fromBackingInt(@intCast(d.u32_() catch return m.t.fail("MNT: no status", .{})));
        if (s != .ok) return .{ .status = s };
        const h = cl.fh(&d) catch return m.t.fail("MNT: no handle", .{});
        const count = d.u32_() catch return m.t.fail("MNT: no flavors", .{});
        const flavors = try m.t.a().alloc(u32, @min(count, 16));
        for (flavors) |*f| f.* = d.u32_() catch return m.t.fail("MNT: short flavors", .{});
        return .{ .status = s, .fh = h, .flavors = flavors };
    }

    pub fn umnt(m: Mount, path: []const u8) !void {
        var a: Args = .init(m.t.a());
        try a.string(path);
        const results = try m.call(.umnt, a.bytes());
        try m.t.expectEq(@as(usize, 0), results.len, "UMNT's results");
    }

    pub const Entry = struct { host: []const u8, dir: []const u8 };

    pub fn dump(m: Mount) ![]Entry {
        var d: Decoder = .init(try m.call(.dump, ""));
        var out: std.ArrayList(Entry) = .empty;
        while (d.boolean() catch return m.t.fail("DUMP: bad list", .{})) {
            try out.append(m.t.a(), .{
                .host = d.string(255) catch return m.t.fail("DUMP: bad host", .{}),
                .dir = d.string(cl.mnt_path_len) catch return m.t.fail("DUMP: bad path", .{}),
            });
        }
        return out.items;
    }

    pub const Export = struct { dir: []const u8, groups: []const []const u8 };

    pub fn exportList(m: Mount) ![]Export {
        var d: Decoder = .init(try m.call(.@"export", ""));
        var out: std.ArrayList(Export) = .empty;
        while (d.boolean() catch return m.t.fail("EXPORT: bad list", .{})) {
            const dir = d.string(cl.mnt_path_len) catch return m.t.fail("EXPORT: bad path", .{});
            var groups: std.ArrayList([]const u8) = .empty;
            while (d.boolean() catch return m.t.fail("EXPORT: bad groups", .{})) {
                try groups.append(m.t.a(), d.string(255) catch return m.t.fail("EXPORT: bad group", .{}));
            }
            try out.append(m.t.a(), .{ .dir = dir, .groups = groups.items });
        }
        return out.items;
    }
};
