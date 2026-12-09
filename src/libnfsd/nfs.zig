//! NFS version 3 (RFC 1813).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const rpc = @import("rpc.zig");
const xdr = @import("xdr.zig");
const server = @import("server.zig");
const exports = @import("exports.zig");
const fh = @import("fh.zig");
const sys = @import("sys.zig");
const files_ = @import("files.zig");
const Files = files_.Files;
const exportId = exports.exportId;

pub const prog: u32 = 100003;
pub const vers: u32 = 3;

/// Largest READ or WRITE, and READ's preferred size.
pub const max_transfer: u32 = 1024 * 1024;
/// WRITE's preferred size (FSINFO `wtpref`). macOS's client lowers its
/// `wsize` to it, and stalls with WRITEs past 128 KiB as its 16 KiB mbuf
/// clusters run short (AGENTS.md's Limit), so 64 KiB steers it clear.
pub const pref_write: u32 = 64 * 1024;
/// The longest name a component may have: `NAME_MAX` on Linux and macOS.
/// Names (filename3) decode at any length the record holds, so a longer
/// one is NAMETOOLONG, not garbage.
pub const max_name = 255;
pub const max_handle = 64;

/// Strings bounded only by the record holding them.
const any_length = std.math.maxInt(u32);

pub const Proc = enum(u32) {
    null = 0,
    getattr = 1,
    setattr = 2,
    lookup = 3,
    access = 4,
    readlink = 5,
    read = 6,
    write = 7,
    create = 8,
    mkdir = 9,
    symlink = 10,
    mknod = 11,
    remove = 12,
    rmdir = 13,
    rename = 14,
    link = 15,
    readdir = 16,
    readdirplus = 17,
    fsstat = 18,
    fsinfo = 19,
    pathconf = 20,
    commit = 21,
};

pub const Status = enum(u32) {
    ok = 0,
    perm = 1,
    noent = 2,
    io = 5,
    nxio = 6,
    acces = 13,
    exist = 17,
    xdev = 18,
    nodev = 19,
    notdir = 20,
    isdir = 21,
    inval = 22,
    fbig = 27,
    nospc = 28,
    rofs = 30,
    mlink = 31,
    nametoolong = 63,
    notempty = 66,
    dquot = 69,
    stale = 70,
    remote = 71,
    badhandle = 10001,
    not_sync = 10002,
    bad_cookie = 10003,
    notsupp = 10004,
    toosmall = 10005,
    serverfault = 10006,
    badtype = 10007,
    jukebox = 10008,

    pub fn fromErrno(e: sys.E) Status {
        return switch (e) {
            .SUCCESS => .ok,
            .PERM => .perm,
            .NOENT => .noent,
            .NXIO => .nxio,
            .ACCES => .acces,
            .EXIST => .exist,
            .XDEV => .xdev,
            .NODEV => .nodev,
            .NOTDIR, .LOOP => .notdir,
            .ISDIR => .isdir,
            .INVAL => .inval,
            .FBIG => .fbig,
            .NOSPC => .nospc,
            .ROFS => .rofs,
            .MLINK => .mlink,
            .NAMETOOLONG => .nametoolong,
            .NOTEMPTY => .notempty,
            .DQUOT => .dquot,
            .STALE => .stale,
            else => .io,
        };
    }
};

pub const Ftype = enum(u32) { reg = 1, dir = 2, blk = 3, chr = 4, lnk = 5, sock = 6, fifo = 7 };

pub fn ftype(mode: u32) Ftype {
    return switch (mode & posix.S.IFMT) {
        posix.S.IFDIR => .dir,
        posix.S.IFBLK => .blk,
        posix.S.IFCHR => .chr,
        posix.S.IFLNK => .lnk,
        posix.S.IFSOCK => .sock,
        posix.S.IFIFO => .fifo,
        else => .reg,
    };
}

/// ACCESS3 bits.
pub const Access = struct {
    pub const read: u32 = 0x01;
    pub const lookup: u32 = 0x02;
    pub const modify: u32 = 0x04;
    pub const extend: u32 = 0x08;
    pub const delete: u32 = 0x10;
    pub const execute: u32 = 0x20;
};

/// The caller's identity, after squashing.
pub const Creds = struct {
    uid: u32,
    gid: u32,
    gids: []const u32,

    /// Whether these credentials have all of `want` (bits 4, 2, 1 for read,
    /// write, execute) on a file with `attr`.
    pub fn allows(c: Creds, attr: sys.Attr, want: u32) bool {
        if (c.uid == 0) {
            // Root may execute only what someone may.
            return want & 1 == 0 or attr.mode & 0o111 != 0 or ftype(attr.mode) == .dir;
        }
        const bits = if (attr.uid == c.uid)
            attr.mode >> 6
        else if (attr.gid == c.gid or std.mem.indexOfScalar(u32, c.gids, attr.gid) != null)
            attr.mode >> 3
        else
            attr.mode;
        return bits & want == want;
    }
};

/// A write verifier for `Nfs.init` that differs at each start: the real
/// clock's nanoseconds, big-endian, so clients resend UNSTABLE writes a
/// restart may have lost.
pub fn startVerifier(io: Io) [8]u8 {
    var verifier: [8]u8 = undefined;
    std.mem.writeInt(i64, &verifier, @truncate(Io.Clock.real.now(io).nanoseconds), .big);
    return verifier;
}

/// The NFS program (version 3) over an export table, sharing `Files` with
/// `Mount`. It owns nothing, so has no `deinit`.
pub const Nfs = struct {
    gpa: std.mem.Allocator,
    table: *const exports.Table,
    files: *Files,
    nobody: @TypeOf(sys.nobody()),
    /// Changes whenever the server restarts, so clients know to resend
    /// unstable writes not yet committed.
    verifier: [8]u8,

    pub fn init(gpa: std.mem.Allocator, table: *const exports.Table, files: *Files, verifier: [8]u8) Nfs {
        return .{ .gpa = gpa, .table = table, .files = files, .nobody = sys.nobody(), .verifier = verifier };
    }

    /// Replaces the export table while serving. The old table must outlive
    /// any request still using it.
    pub fn setTable(n: *Nfs, table: *const exports.Table) void {
        @atomicStore(*const exports.Table, &n.table, table, .release);
    }

    /// The error status a reply's results begin with, for observers.
    fn failure(call: rpc.Call, results: []const u8) ?[]const u8 {
        if (call.proc == @backingInt(Proc.null) or results.len < 4) return null;
        return server.statusName(Status, std.mem.readInt(u32, results[0..4], .big));
    }

    pub fn program(n: *Nfs) server.Program {
        return .{ .prog = prog, .low = vers, .high = vers, .ptr = n, .handle = handle, .reply_bound = replyBound, .failure = failure };
    }

    /// Room for any reply's status, handle, and attributes: every reply but
    /// READ's, READDIR's, READDIRPLUS's, and READLINK's, which add their
    /// data, takes under 400 bytes.
    const small_reply = 1024;

    /// The most bytes of results a call's reply takes: READ's and READDIR's
    /// and READDIRPLUS's as their counts allow, READLINK's a path's.
    fn replyBound(ptr: *anyopaque, call: rpc.Call) usize {
        _ = ptr;
        var d: xdr.Decoder = .init(call.args);
        const proc = std.enums.fromInt(Proc, call.proc) orelse return small_reply;
        // Arguments that don't decode are garbage, a status reply.
        const count: u32 = switch (proc) {
            .read => count: {
                _ = d.opaque_(max_handle) catch return small_reply;
                _ = d.u64_() catch return small_reply;
                break :count @min(d.u32_() catch return small_reply, max_transfer);
            },
            .readdir, .readdirplus => {
                _ = d.opaque_(max_handle) catch return small_reply;
                _ = d.fixedOpaque(8 + 8) catch return small_reply; // cookie and verifier
                if (proc == .readdirplus) _ = d.u32_() catch return small_reply; // dircount
                // Whole replies, the RPC header too, limit listings.
                return @max(small_reply, d.u32_() catch return small_reply);
            },
            .readlink => sys.max_path,
            else => 0,
        };
        return small_reply + count;
    }

    pub const Located = struct {
        file: @import("locks.zig").File,
        path_buf: [sys.max_path + 1]u8,
        path_len: usize,
        gid_buf: [rpc.AuthSys.max_gids]u32,

        pub fn path(l: *const Located) []const u8 {
            return l.path_buf[0..l.path_len];
        }
    };

    /// Whether an export rule covers `from`, as NLM requires of any caller.
    pub fn admits(n: *Nfs, from: Io.net.IpAddress) bool {
        return @atomicLoad(*const exports.Table, &n.table, .acquire).admits(from, null);
    }

    /// What NLM asks of a file. As Linux's server opens a file to lock
    /// it, an exclusive lock needs writing (so not a read-only export), a
    /// shared one reading, and TEST either; owners may whatever the mode.
    pub const LockUse = enum { shared, exclusive, @"test" };

    pub const Location = enum { found, stale, refused };

    /// The file a handle names, if it still exists, `from` may reach it,
    /// and `cred` (AUTH_SYS, else anon) may lock it for `use`, as for
    /// NLM's lock requests.
    pub fn locate(n: *Nfs, io: Io, bytes: []const u8, from: Io.net.IpAddress, cred: rpc.OpaqueAuth, use: LockUse, out: *Located) Location {
        const h = fh.Handle.decode(bytes) catch return .stale;
        const table = @atomicLoad(*const exports.Table, &n.table, .acquire);
        var attr: sys.Attr = undefined;
        const path = n.files.resolve(io, h, table, &out.path_buf, &attr) catch return .stale;
        const match = table.match(path, from, null) orelse return .stale;
        if (exportId(match.path) != h.export_id) return .stale;
        const auth: ?rpc.AuthSys = if (cred.flavor == .sys) rpc.AuthSys.decode(cred.body) catch null else null;
        const c = credsUnder(table, n.nobody, if (auth) |*a| a else null, match.rule, &out.gid_buf);
        const owns = ftype(attr.mode) == .reg and c.uid == attr.uid;
        const writable = !match.rule.options.read_only and (owns or c.allows(attr, 2));
        const readable = owns or c.allows(attr, 4);
        const may = switch (use) {
            .exclusive => writable,
            .shared => readable,
            .@"test" => readable or writable,
        };
        if (!may) return .refused;
        out.file = .{ .fsid = h.fsid, .inode = h.inode, .generation = h.generation };
        out.path_len = path.len;
        return .found;
    }

    fn handle(ptr: *anyopaque, ctx: server.Context, call: rpc.Call, results: *Io.Writer) rpc.Reply {
        const n: *Nfs = @ptrCast(@alignCast(ptr));
        // RFC 5531 §9: a procedure the program lacks is PROC_UNAVAIL.
        const proc = std.enums.fromInt(Proc, call.proc) orelse return .proc_unavail;
        if (proc == .null) return .success;
        if (call.cred.flavor != .sys) return .{ .auth_error = .tooweak };
        const auth = rpc.AuthSys.decode(call.cred.body) catch return .{ .auth_error = .badcred };
        var r: Request = .{
            .n = n,
            .table = @atomicLoad(*const exports.Table, &n.table, .acquire),
            .ctx = ctx,
            .auth = auth,
            .d = .init(call.args),
            .e = .init(results),
            .results = results,
            .as_caller = sys.isRoot(),
        };
        defer if (r.as_caller) sys.revert();
        r.dispatch(proc) catch |err| return switch (err) {
            error.Truncated, error.TooLong, error.Invalid => .garbage_args,
            error.WriteFailed, error.OutOfMemory, error.Canceled, error.ResumeFailed => .system_err,
        };
        return .success;
    }
};

fn mapOf_(table: *const exports.Table, rule: *const exports.Rule) ?exports.Map {
    const name = rule.options.map orelse return null;
    return table.maps.get(name);
}

/// `auth`'s credentials under `rule`'s squashing and map, keeping groups
/// in `gid_buf`: squashed callers, and those without AUTH_SYS (null), act
/// as the map's anon, else the host's `nobody`.
fn credsUnder(table: *const exports.Table, nobody: @TypeOf(sys.nobody()), auth: ?*const rpc.AuthSys, rule: *const exports.Rule, gid_buf: *[rpc.AuthSys.max_gids]u32) Creds {
    const m = mapOf_(table, rule);
    const anon: Creds = .{
        .uid = if (m) |x| x.anonUid() orelse nobody.uid else nobody.uid,
        .gid = if (m) |x| x.anonGid() orelse nobody.gid else nobody.gid,
        .gids = &.{},
    };
    const a = auth orelse return anon;
    switch (rule.options.squash) {
        .all => return anon,
        .root => if (a.uid == 0) return anon,
        .none => {},
    }
    // Squashing root squashes group 0 too: as the primary group it
    // becomes the anon's, and from the supplementary groups it goes.
    const squash_group = rule.options.squash == .root;
    var n: usize = 0;
    for (a.gids()) |g| {
        if (squash_group and g == 0) continue;
        gid_buf[n] = if (m) |x| x.localGid(g) else g;
        n += 1;
    }
    const gid = if (squash_group and a.gid == 0)
        anon.gid
    else if (m) |x| x.localGid(a.gid) else a.gid;
    const uid = if (m) |x| x.localUid(a.uid) else a.uid;
    return .{ .uid = uid, .gid = gid, .gids = gid_buf[0..n] };
}

/// A file found from a handle: where it is, what it is, and the rule
/// covering it.
const FindResult = union(enum) { found: Found, failed: Status };

const Found = struct {
    handle: fh.Handle,
    path: [:0]const u8,
    attr: sys.Attr,
    match: exports.Table.Match,
};

const Error = xdr.DecodeError || Io.Writer.Error || std.mem.Allocator.Error || Io.Cancelable || sys.ResumeError;

const Request = struct {
    n: *Nfs,
    /// The export table when the request arrived.
    table: *const exports.Table,
    /// The map of the rule covering the last file found, if any.
    map: ?exports.Map = null,
    /// The device of the export root covering the last file found, if
    /// it could be read.
    root_dev: ?u64 = null,
    /// Supplementary GIDs after mapping.
    gid_buf: [rpc.AuthSys.max_gids]u32 = undefined,
    ctx: server.Context,
    auth: rpc.AuthSys,
    d: xdr.Decoder,
    e: xdr.Encoder,
    results: *Io.Writer,
    path_buf: [sys.max_path + 1]u8 = undefined,
    /// Whether it acts as its caller: as root, so the OS checks access with
    /// the caller's own credentials. Read as it arrives, as the server, so
    /// a process that drops root needn't say so; on macOS, acting changes
    /// the thread's effective UID.
    as_caller: bool,

    fn dispatch(r: *Request, proc: Proc) Error!void {
        switch (proc) {
            .null => {},
            .getattr => try r.getattr(),
            .lookup => try r.lookup(),
            .access => try r.access(),
            .readlink => try r.readlink(),
            .read => try r.read(),
            .readdir => try r.readdir(),
            .readdirplus => try r.readdirplus(),
            .fsstat => try r.fsstat(),
            .fsinfo => try r.fsinfo(),
            .pathconf => try r.pathconf(),
            .setattr => try r.setattr(),
            .write => try r.write(),
            .create => try r.create(),
            .mkdir => try r.mkdir(),
            .symlink => try r.symlink(),
            .mknod => try r.mknod(),
            .remove => try r.remove(),
            .rmdir => try r.rmdir(),
            .rename => try r.rename(),
            .link => try r.link(),
            .commit => try r.commit(),
        }
    }

    /// Attributes as the client sees them: owners mapped back to its IDs,
    /// and the fileid made unique across file systems.
    fn outward(r: *Request, a: sys.Attr) Error!Outward {
        var out = a;
        out.ino = try r.fileid(a.dev, a.ino);
        if (r.map) |m| {
            out.uid = m.remoteUid(a.uid);
            out.gid = m.remoteGid(a.gid);
        }
        return .{ .attr = out };
    }

    /// A file's fileid: its inode on the export root's own file system;
    /// elsewhere (crossmnt), its inode with bits of the file system's
    /// stable ID folded in (its device number until one is known), since
    /// clients report one device for the whole mount.
    fn fileid(r: *Request, dev: u64, ino: u64) Error!u64 {
        const root = r.root_dev orelse return ino;
        if (dev == root) return ino;
        const id = try r.n.files.volumes.idOfDev(r.ctx.io, dev) orelse dev;
        const salt = std.hash.Wyhash.hash(0, std.mem.asBytes(&id)) << 40 | 1 << 63;
        return ino ^ salt;
    }

    fn fattrOut(r: *Request, a: sys.Attr) Error!void {
        try fattr(r.e, try r.outward(a));
    }

    fn postOp(r: *Request, a: ?sys.Attr) Error!void {
        try postOpAttr(r.e, if (a) |x| try r.outward(x) else null);
    }

    fn wccData(r: *Request, pre: ?sys.Attr, post: ?sys.Attr) Error!void {
        try wcc(r.e, pre, if (post) |x| try r.outward(x) else null);
    }

    /// Owners a client asks to set, as host IDs.
    fn inward(r: *const Request, s: *Sattr) void {
        const m = r.map orelse return;
        if (s.uid) |u| s.uid = m.localUid(u);
        if (s.gid) |g| s.gid = m.localGid(g);
    }

    fn status(r: *Request, s: Status) Error!void {
        try r.e.enumeration(s);
    }

    fn emptyWcc(r: *Request) Error!void {
        try r.e.boolean(false);
        try r.e.boolean(false);
    }

    /// The caller's credentials under `rule`'s squashing and map.
    fn creds(r: *Request, rule: *const exports.Rule) Creds {
        return credsUnder(r.table, r.n.nobody, &r.auth, rule, &r.gid_buf);
    }

    fn mapOf(r: *const Request, rule: *const exports.Rule) ?exports.Map {
        return mapOf_(r.table, rule);
    }

    /// Decodes a handle and finds its file, keeping its path in `buf`, or
    /// returns the status to report.
    fn find(r: *Request, buf: *[sys.max_path + 1]u8) Error!FindResult {
        const bytes = try r.d.opaque_(max_handle);
        // Hosts no rule covers learn nothing of handles, and cost no lookups.
        if (!r.table.admits(r.ctx.from, null)) return .{ .failed = .acces };
        const h = fh.Handle.decode(bytes) catch return .{ .failed = .badhandle };
        var attr: sys.Attr = undefined;
        // As the server, as the first handle was, even after acting as the
        // caller for it (RENAME's and LINK's second): whether a file exists
        // isn't the caller's to decide, but whether they may reach it is,
        // when it's used.
        const caller = sys.pause();
        const resolved = r.n.files.resolve(r.ctx.io, h, r.table, buf, &attr);
        try sys.@"resume"(caller);
        const path = resolved catch |err| switch (err) {
            error.Stale => return .{ .failed = .stale },
            error.Canceled, error.ResumeFailed => |e| return e,
        };
        const match = r.table.match(path, r.ctx.from, null) orelse return .{ .failed = .acces };
        // A path now in another export (moved on the server) isn't where
        // the handle was given; its rules aren't the handle's.
        if (exportId(match.path) != h.export_id) return .{ .failed = .stale };
        r.map = r.mapOf(match.rule);
        r.root_dev = rootDev(match.path);
        if (r.as_caller) {
            const c = r.creds(match.rule);
            if (sys.become(.{ .uid = c.uid, .gid = c.gid, .gids = c.gids }) != .SUCCESS) return .{ .failed = .serverfault };
        }
        return .{ .found = .{ .handle = h, .path = path, .attr = attr, .match = match } };
    }

    fn getattr(r: *Request) Error!void {
        const f = switch (try r.find(&r.path_buf)) {
            .found => |f| f,
            .failed => |s| return r.status(s),
        };
        try r.status(.ok);
        try r.fattrOut(f.attr);
    }

    fn lookup(r: *Request) Error!void {
        const dir = switch (try r.find(&r.path_buf)) {
            .found => |f| f,
            .failed => |s| {
                _ = try r.d.string(any_length);
                try r.status(s);
                return r.postOp(null);
            },
        };
        const name = try r.d.string(any_length);
        const fail = struct {
            fn f(req: *Request, s: Status, attr: sys.Attr) Error!void {
                try req.status(s);
                try req.postOp(attr);
            }
        }.f;
        if (ftype(dir.attr.mode) != .dir) return fail(r, .notdir, dir.attr);
        if (!r.creds(dir.match.rule).allows(dir.attr, 1)) return fail(r, .acces, dir.attr);
        if (name.len > max_name) return fail(r, .nametoolong, dir.attr);
        if (!validName(name) and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) return fail(r, .noent, dir.attr);

        var target_buf: [sys.max_path + 1]u8 = undefined;
        const dot = std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
        var target: [:0]const u8 = if (std.mem.eql(u8, name, "."))
            dir.path
        else if (std.mem.eql(u8, name, "..")) parent: {
            const parent = std.fs.path.dirname(dir.path) orelse "/";
            // `..` stops at the export's root.
            if (!exports.contains(dir.match.path, parent)) break :parent dir.path;
            break :parent copyZ(&target_buf, parent);
        } else join(&target_buf, dir.path, name) orelse return fail(r, .nametoolong, dir.attr);

        var attr: sys.Attr = undefined;
        var parent: sys.Parent = undefined;
        var e = parent.open(target);
        if (e != .SUCCESS) return fail(r, .fromErrno(e), dir.attr);
        defer sys.closeFd(parent.fd);
        e = sys.statAt(parent.fd, parent.name, &attr);
        if (e != .SUCCESS) return fail(r, .fromErrno(e), dir.attr);
        const root = if (dot) null else r.table.rootAt(name, attr);
        const h = try r.n.files.handleAt(r.ctx.io, exportId(root orelse dir.match.path), parent.fd, parent.name, attr);
        if (root) |p| target = copyZ(&target_buf, p);
        try r.n.files.remember(r.ctx.io, h, target);
        try r.status(.ok);
        try r.e.opaque_(&h.encode());
        try r.postOp(attr);
        try r.postOp(dir.attr);
    }

    fn access(r: *Request) Error!void {
        const f = switch (try r.find(&r.path_buf)) {
            .found => |f| f,
            .failed => |s| {
                _ = try r.d.u32_();
                try r.status(s);
                return r.postOp(null);
            },
        };
        const wanted = try r.d.u32_();
        const c = r.creds(f.match.rule);
        // Owners may read and write their files whatever the mode, as READ
        // and WRITE allow, but for read-only exports, which don't override.
        const owns_file = ftype(f.attr.mode) == .reg and c.uid == f.attr.uid and !f.match.rule.options.read_only;
        const can_read = owns_file or c.allows(f.attr, 4);
        const can_write = owns_file or c.allows(f.attr, 2);
        const can_exec = c.allows(f.attr, 1);
        var granted: u32 = 0;
        if (can_read) granted |= Access.read;
        if (ftype(f.attr.mode) == .dir) {
            if (can_exec) granted |= Access.lookup;
            if (can_write) granted |= Access.modify | Access.extend | Access.delete;
        } else {
            if (can_write) granted |= Access.modify | Access.extend;
            if (can_exec) granted |= Access.execute;
        }
        if (f.match.rule.options.read_only) granted &= ~(Access.modify | Access.extend | Access.delete);
        try r.status(.ok);
        try r.postOp(f.attr);
        try r.e.u32_(granted & wanted);
    }

    fn readlink(r: *Request) Error!void {
        const f = switch (try r.find(&r.path_buf)) {
            .found => |f| f,
            .failed => |s| {
                try r.status(s);
                return r.postOp(null);
            },
        };
        if (ftype(f.attr.mode) != .lnk) {
            try r.status(.inval);
            return r.postOp(f.attr);
        }
        // A byte to spare shows a target too long to send whole.
        var buf: [sys.max_path + 1]u8 = undefined;
        var target: []const u8 = undefined;
        var e = sys.readLinkSafe(f.path, &buf, &target);
        if (e == .SUCCESS and target.len > sys.max_path) e = .NAMETOOLONG;
        try r.status(.fromErrno(e));
        try r.postOp(f.attr);
        if (e == .SUCCESS) try r.e.string(target);
    }

    fn read(r: *Request) Error!void {
        const found = try r.find(&r.path_buf);
        const offset = try r.d.u64_();
        const count = try r.d.u32_();
        const f = switch (found) {
            .found => |f| f,
            .failed => |s| {
                try r.status(s);
                return r.postOp(null);
            },
        };
        const fail = switch (ftype(f.attr.mode)) {
            .reg => if (r.creds(f.match.rule).allows(f.attr, 4) or r.creds(f.match.rule).uid == f.attr.uid) null else Status.acces,
            .dir => Status.isdir,
            else => Status.inval,
        };
        if (fail) |s| {
            try r.status(s);
            return r.postOp(f.attr);
        }
        // The data is read straight into the reply, after its status,
        // attributes, count, eof, and length, which are written once the
        // read shows what they are. `results` is a fixed writer, so its
        // spare room is the reply buffer's. Whole words keep the padding
        // inside the room.
        const start = r.results.end;
        const room = r.results.buffer.len - start;
        const want = @min(count, max_transfer, if (room > read_header) (room - read_header) & ~@as(usize, 3) else 0);
        const data = r.results.buffer[start + read_header ..][0..want];
        var got: usize = 0;
        var fd: sys.Fd = undefined;
        var now: sys.Attr = undefined;
        // The owner override changes the mode, briefly: not on read-only
        // exports.
        var e = if (f.match.rule.options.read_only)
            sys.openVerified(f.path, .{}, f.handle.inode, &fd, &now)
        else
            try sys.openOwned(r.ctx.io, f.path, .{}, f.handle.inode, &fd, &now);
        if (e == .SUCCESS) {
            e = sys.readFd(fd, offset, data, &got);
            sys.closeFd(fd);
        }
        try r.status(.fromErrno(e));
        try r.postOp(if (e == .SUCCESS) now else f.attr);
        if (e != .SUCCESS) return;
        try r.e.u32_(@intCast(got));
        try r.e.boolean(offset +| got >= now.size);
        try r.e.u32_(@intCast(got));
        std.debug.assert(r.results.end == start + read_header);
        r.results.advance(got);
        try r.e.w.splatByteAll(0, xdr.padding(got));
    }

    /// Bytes of a successful READ's results before its data: status,
    /// post-op attributes, count, eof, and the data's length.
    const read_header = 4 + 4 + 84 + 4 + 4 + 4;

    fn readdir(r: *Request) Error!void {
        const found = try r.find(&r.path_buf);
        const cookie = try r.d.u64_();
        const verf = (try r.d.fixedOpaque(8))[0..8].*;
        const maxcount = try r.d.u32_();
        var l: Listing = undefined;
        if (!try r.list(found, cookie, verf, std.math.maxInt(u32), maxcount, &l)) return;
        defer l.reader.close();
        while (l.next()) |entry| {
            switch (try l.fit(r, entry.name, 0)) {
                .fits => try l.encode(r, entry),
                .full => break,
                .toosmall => return,
            }
        }
        try l.finish(r);
    }

    fn readdirplus(r: *Request) Error!void {
        const found = try r.find(&r.path_buf);
        const cookie = try r.d.u64_();
        const verf = (try r.d.fixedOpaque(8))[0..8].*;
        const dircount = try r.d.u32_();
        const maxcount = try r.d.u32_();
        var l: Listing = undefined;
        if (!try r.list(found, cookie, verf, dircount, maxcount, &l)) return;
        defer l.reader.close();
        // Entries' paths, stored together after the loop.
        var arena_state: std.heap.ArenaAllocator = .init(r.n.gpa);
        defer arena_state.deinit();
        var entries: std.ArrayList(@import("files.zig").Entry) = .empty;
        while (l.next()) |entry| {
            switch (try l.fit(r, entry.name, 4 + 84 + 4 + 4 + fh.size)) {
                .fits => {},
                .full => break,
                .toosmall => return,
            }
            try l.encode(r, entry);
            var attr: sys.Attr = undefined;
            var path_buf: [sys.max_path + 1]u8 = undefined;
            const dot = std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..");
            const joined = if (dot) null else join(&path_buf, l.dir.path, entry.name);
            if (joined != null and sys.statAt(l.fd, entry.name, &attr) == .SUCCESS) {
                const root = r.table.rootAt(entry.name, attr);
                const path = root orelse joined.?;
                const h = try r.n.files.handleAt(r.ctx.io, exportId(root orelse l.dir.match.path), l.fd, entry.name, attr);
                try entries.append(arena_state.allocator(), .{
                    .key = .of(h),
                    .path = try arena_state.allocator().dupe(u8, path),
                });
                try r.postOp(attr);
                try r.e.boolean(true);
                try r.e.opaque_(&h.encode());
            } else {
                try r.e.boolean(false);
                try r.e.boolean(false);
            }
        }
        try l.finish(r);
        try r.n.files.rememberAll(r.ctx.io, entries.items);
    }

    /// A directory being listed by READDIR or READDIRPLUS, its reply begun.
    const Listing = struct {
        dir: Found,
        fd: sys.Fd,
        reader: sys.DirReader,
        cookie: u64,
        /// Where the reply began, to start it over as TOOSMALL.
        start: usize,
        /// Budgets: the whole reply (`maxcount`), and for READDIRPLUS the
        /// names and cookies alone (`dircount`), a hint the first entry may
        /// exceed.
        limit: usize,
        dircount: u32,
        dir_used: usize = 0,
        sent: usize = 0,
        index: u64 = 0,
        eof: bool = true,

        const Fit = enum { fits, full, toosmall };

        /// The next entry past the cookie.
        fn next(l: *Listing) ?sys.DirReader.Entry {
            while (l.reader.next()) |entry| {
                l.index += 1;
                if (l.index > l.cookie) return entry;
            }
            return null;
        }

        /// Counts in an entry named `name`, with `extra` bytes after its
        /// cookie, if it fits; when none does, answers TOOSMALL instead.
        fn fit(l: *Listing, r: *Request, name: []const u8, extra: usize) Error!Fit {
            const base = 4 + 8 + 4 + name.len + xdr.padding(name.len) + 8;
            if (r.results.end + base + extra + 8 <= l.limit and (l.sent == 0 or l.dir_used + base <= l.dircount)) {
                l.dir_used += base;
                l.sent += 1;
                return .fits;
            }
            if (l.sent == 0) {
                // An empty reply short of the end would be asked for again
                // forever.
                r.results.end = l.start;
                try r.status(.toosmall);
                try r.postOp(l.dir.attr);
                return .toosmall;
            }
            l.eof = false;
            return .full;
        }

        /// Encodes an entry's fileid, name, and cookie.
        fn encode(l: *const Listing, r: *Request, e: sys.DirReader.Entry) Error!void {
            try r.e.boolean(true);
            try r.e.u64_(try r.fileid(l.dir.attr.dev, e.ino));
            try r.e.string(e.name);
            try r.e.u64_(l.index);
        }

        fn finish(l: *const Listing, r: *Request) Error!void {
            try r.e.boolean(false);
            try r.e.boolean(l.eof);
        }
    };

    /// Whether a client's cookie verifier is the one sent, as is or with its
    /// bytes reversed, as Windows' client returns it; reversed, it still
    /// changes with the directory.
    fn verifierMatches(verf: [8]u8, sent: [8]u8) bool {
        var reversed = sent;
        std.mem.reverse(u8, &reversed);
        return std.mem.eql(u8, &verf, &sent) or std.mem.eql(u8, &verf, &reversed);
    }

    /// Checks a READDIR's or READDIRPLUS's directory and cookie, opens the
    /// directory, and begins the reply; false when it answered instead.
    fn list(r: *Request, found: FindResult, cookie: u64, sent_verf: [8]u8, dircount: u32, maxcount: u32, l: *Listing) Error!bool {
        const dir = switch (found) {
            .found => |f| f,
            .failed => |s| {
                try r.status(s);
                try r.postOp(null);
                return false;
            },
        };
        // Cookies count entries, so they hold only while the directory is
        // unchanged; after a change, the client starts over.
        var verf: [8]u8 = undefined;
        std.mem.writeInt(u32, verf[0..4], @truncate(@as(u64, @bitCast(dir.attr.mtime.sec))), .big);
        std.mem.writeInt(u32, verf[4..8], dir.attr.mtime.nsec, .big);
        const fail: ?Status = if (ftype(dir.attr.mode) != .dir)
            .notdir
        else if (!r.creds(dir.match.rule).allows(dir.attr, 4))
            .acces
        else if (maxcount < 256)
            .toosmall
        else if (cookie != 0 and !verifierMatches(verf, sent_verf))
            .bad_cookie
        else
            null;
        if (fail) |s| {
            try r.status(s);
            try r.postOp(dir.attr);
            return false;
        }
        var reader: sys.DirReader = undefined;
        var fd: sys.Fd = undefined;
        var now: sys.Attr = undefined;
        var e = sys.openVerified(dir.path, .{ .DIRECTORY = true }, dir.handle.inode, &fd, &now);
        if (e == .SUCCESS) e = sys.DirReader.fromFd(fd, &reader);
        if (e != .SUCCESS) {
            try r.status(.fromErrno(e));
            try r.postOp(dir.attr);
            return false;
        }
        errdefer reader.close();
        l.* = .{
            .dir = dir,
            .fd = fd,
            .reader = reader,
            .cookie = cookie,
            .start = r.results.end,
            // The 24 is the RPC header.
            .limit = @min(maxcount, r.results.buffer.len + 24) -| 24,
            .dircount = dircount,
        };
        try r.status(.ok);
        try r.postOp(dir.attr);
        try r.e.fixedOpaque(&verf);
        return true;
    }

    fn fsstat(r: *Request) Error!void {
        const f = switch (try r.find(&r.path_buf)) {
            .found => |f| f,
            .failed => |s| {
                try r.status(s);
                return r.postOp(null);
            },
        };
        var s: sys.FsStat = undefined;
        const e = sys.fsStat(f.path, &s);
        try r.status(.fromErrno(e));
        try r.postOp(f.attr);
        if (e != .SUCCESS) return;
        try r.e.u64_(s.blocks *| s.block_size);
        try r.e.u64_(s.blocks_free *| s.block_size);
        try r.e.u64_(s.blocks_avail *| s.block_size);
        try r.e.u64_(s.files);
        try r.e.u64_(s.files_free);
        try r.e.u64_(s.files_avail);
        try r.e.u32_(0);
    }

    fn fsinfo(r: *Request) Error!void {
        const f = switch (try r.find(&r.path_buf)) {
            .found => |f| f,
            .failed => |s| {
                try r.status(s);
                return r.postOp(null);
            },
        };
        try r.status(.ok);
        try r.postOp(f.attr);
        try r.e.u32_(max_transfer); // rtmax
        try r.e.u32_(max_transfer); // rtpref
        try r.e.u32_(4096); // rtmult
        try r.e.u32_(max_transfer); // wtmax
        try r.e.u32_(pref_write); // wtpref
        try r.e.u32_(4096); // wtmult
        try r.e.u32_(64 * 1024); // dtpref
        try r.e.u64_(std.math.maxInt(i64)); // maxfilesize
        try r.e.u32_(0); // time_delta: 1 ns
        try r.e.u32_(1);
        // FSF3_LINK, FSF3_SYMLINK, FSF3_HOMOGENEOUS, FSF3_CANSETTIME
        try r.e.u32_(0x0001 | 0x0002 | 0x0008 | 0x0010);
    }

    fn pathconf(r: *Request) Error!void {
        const f = switch (try r.find(&r.path_buf)) {
            .found => |f| f,
            .failed => |s| {
                try r.status(s);
                return r.postOp(null);
            },
        };
        try r.status(.ok);
        try r.postOp(f.attr);
        try r.e.u32_(32767); // linkmax
        try r.e.u32_(max_name);
        try r.e.boolean(true); // no_trunc
        try r.e.boolean(true); // chown_restricted
        try r.e.boolean(!sys.caseSensitive(f.path)); // case_insensitive
        try r.e.boolean(true); // case_preserving
    }

    // Writes. Each acts through descriptors opened without following links
    // and checked against the handle, never through a path alone.

    fn setattr(r: *Request) Error!void {
        const found = try r.find(&r.path_buf);
        const s = try decodeSattr(&r.d);
        const guard: ?sys.Timespec = if (try r.d.boolean()) try decodeTime(&r.d) else null;
        const f = switch (found) {
            .found => |f| f,
            .failed => |st| {
                try r.status(st);
                return r.emptyWcc();
            },
        };
        var mapped = s;
        r.inward(&mapped);
        const st = try r.applySattr(f, mapped, guard);
        var post: sys.Attr = undefined;
        const have_post = sys.lstatSafe(f.path, &post) == .SUCCESS;
        try r.status(st);
        try r.wccData(f.attr, if (have_post) post else null);
    }

    /// Checks and applies `s` to `f`'s file.
    fn applySattr(r: *Request, f: Found, s: Sattr, guard: ?sys.Timespec) (Io.Cancelable || sys.ResumeError)!Status {
        if (f.match.rule.options.read_only) return .rofs;
        if (guard) |g| if (g.sec != f.attr.ctime.sec or g.nsec != f.attr.ctime.nsec) return .not_sync;
        const c = r.creds(f.match.rule);
        const owner = c.uid == 0 or c.uid == f.attr.uid;
        if ((s.mode != null or s.uid != null or s.gid != null) and !owner) return .perm;
        if (s.uid) |uid| if (uid != f.attr.uid and c.uid != 0) return .perm;
        if (s.gid) |gid| if (gid != f.attr.gid and c.uid != 0 and gid != c.gid and std.mem.indexOfScalar(u32, c.gids, gid) == null) return .perm;
        if (s.size != null) {
            switch (ftype(f.attr.mode)) {
                .reg => {},
                .dir => return .isdir,
                else => return .inval,
            }
            if (!owner and !c.allows(f.attr, 2)) return .acces;
        }
        if (s.atime == .at or s.mtime == .at) {
            if (!owner) return .perm;
        } else if (s.atime == .now or s.mtime == .now) {
            if (!owner and !c.allows(f.attr, 2)) return .acces;
        }

        const kind = ftype(f.attr.mode);
        const more = s.mode != null or s.uid != null or s.gid != null or s.atime != .omit or s.mtime != .omit;
        // Only truncation needs the file open; the rest goes through its
        // directory, which works whatever the file's own mode.
        if (s.size) |size| {
            var fd: sys.Fd = undefined;
            var now: sys.Attr = undefined;
            var e = try sys.openOwned(r.ctx.io, f.path, .{ .ACCMODE = .WRONLY }, f.handle.inode, &fd, &now);
            if (e != .SUCCESS) return .fromErrno(e);
            defer sys.closeFd(fd);
            e = sys.truncateFd(fd, size);
            // Synced below otherwise, with the rest.
            if (e == .SUCCESS and !more) e = sys.sync(fd);
            if (e != .SUCCESS) return .fromErrno(e);
        }
        if (!more) return .ok;
        var parent: Parent = undefined;
        const pe = Request.openParent(f, &parent);
        if (pe != .ok) return pe;
        defer sys.closeFd(parent.fd);
        if (s.mode) |mode| if (kind != .lnk) {
            const e = try sys.chmodInOrdered(r.ctx.io, parent.fd, parent.name, f.handle.inode, mode & 0o7777);
            if (e != .SUCCESS) return .fromErrno(e);
        };
        if (s.uid != null or s.gid != null) {
            const e = sys.chownIn(parent.fd, parent.name, s.uid, s.gid);
            if (e != .SUCCESS) return .fromErrno(e);
        }
        if (s.atime != .omit or s.mtime != .omit) {
            const e = sys.setTimesIn(parent.fd, parent.name, s.atime, s.mtime);
            if (e != .SUCCESS) return .fromErrno(e);
        }
        // RFC 1813 §4.7: the change reaches storage before the reply, as
        // Linux's server's `commit_metadata` does.
        return if (try syncChanged(r.ctx.io, f, kind, parent.fd) == .SUCCESS) .ok else .io;
    }

    /// Flushes `f`'s changed attributes to stable storage. A file is opened
    /// as COMMIT opens it, the owner override included; a directory as the
    /// caller, else, lacking read permission, as the server, as only its
    /// sync needs it open. What can't be opened (links, devices, and FIFOs,
    /// unsafe to open, or what the server can't read either) is flushed
    /// through `parent`'s file system.
    fn syncChanged(io: Io, f: Found, kind: Ftype, parent: sys.Fd) (Io.Cancelable || sys.ResumeError)!sys.E {
        var fd: sys.Fd = undefined;
        var now: sys.Attr = undefined;
        var e: sys.E = undefined;
        switch (kind) {
            .reg => {
                e = try sys.openOwned(io, f.path, .{ .ACCMODE = .WRONLY }, f.handle.inode, &fd, &now);
                // A program running (`TXTBSY`) can't be opened for writing.
                if (e == .ACCES or e == .TXTBSY) e = try sys.openOwned(io, f.path, .{}, f.handle.inode, &fd, &now);
            },
            .dir => {
                e = sys.openVerified(f.path, .{ .DIRECTORY = true }, f.handle.inode, &fd, &now);
                if (e == .ACCES) {
                    const caller = sys.pause();
                    e = sys.openVerified(f.path, .{ .DIRECTORY = true }, f.handle.inode, &fd, &now);
                    sys.@"resume"(caller) catch |err| {
                        if (e == .SUCCESS) sys.closeFd(fd);
                        return err;
                    };
                }
            },
            else => return syncFileSystemOf(parent),
        }
        if (e == .ACCES or e == .PERM) return syncFileSystemOf(parent);
        if (e != .SUCCESS) return e;
        defer sys.closeFd(fd);
        return sys.sync(fd);
    }

    /// Flushes the file system holding the directory `parent` as the
    /// caller, else, lacking read permission there (Linux), as the server,
    /// as only the flush needs it open.
    fn syncFileSystemOf(parent: sys.Fd) sys.ResumeError!sys.E {
        const e = sys.syncFileSystem(parent);
        if (e != .ACCES) return e;
        const caller = sys.pause();
        const again = sys.syncFileSystem(parent);
        try sys.@"resume"(caller);
        return again;
    }

    const Parent = struct {
        /// Open for lookups only, so its search permission suffices.
        fd: sys.Fd,
        name: [:0]const u8,
        name_buf: [max_name + 1]u8,
    };

    /// Opens the directory holding `f` and checks the entry is still `f`.
    fn openParent(f: Found, p: *Parent) Status {
        const dir = std.fs.path.dirname(f.path) orelse return .inval;
        const base = std.fs.path.basename(f.path);
        if (base.len > max_name) return .nametoolong;
        @memcpy(p.name_buf[0..base.len], base);
        p.name_buf[base.len] = 0;
        p.name = p.name_buf[0..base.len :0];
        var dir_buf: [sys.max_path + 1]u8 = undefined;
        var e = sys.openDirSafe(copyZ(&dir_buf, dir), &p.fd);
        if (e != .SUCCESS) return if (e == .ACCES) .acces else .stale;
        var attr: sys.Attr = undefined;
        e = sys.statAt(p.fd, p.name, &attr);
        if (e != .SUCCESS or attr.ino != f.handle.inode) {
            sys.closeFd(p.fd);
            return .stale;
        }
        return .ok;
    }

    fn write(r: *Request) Error!void {
        const found = try r.find(&r.path_buf);
        const offset = try r.d.u64_();
        const count = try r.d.u32_();
        const stable = try r.d.enumeration(StableHow);
        const data = try r.d.opaque_(max_transfer);
        const f = switch (found) {
            .found => |f| f,
            .failed => |st| {
                try r.status(st);
                return r.emptyWcc();
            },
        };
        const c = r.creds(f.match.rule);
        const fail: ?Status = if (f.match.rule.options.read_only)
            .rofs
        else switch (ftype(f.attr.mode)) {
            // Owners may write files they made read-only, as local programs can
            // through a descriptor opened before the change.
            .reg => if (c.allows(f.attr, 2) or c.uid == f.attr.uid) null else .acces,
            .dir => .isdir,
            else => .inval,
        };
        // No pre-op attributes, as Linux's server sends none: the handle's
        // lookup isn't atomic with the write, so with WRITEs in flight
        // together it needn't be the file's state just before this one.
        if (fail) |st| {
            try r.status(st);
            return r.wccData(null, f.attr);
        }
        const n = @min(count, data.len);
        var fd: sys.Fd = undefined;
        var post: sys.Attr = undefined;
        var e = try sys.openOwned(r.ctx.io, f.path, .{ .ACCMODE = .WRONLY }, f.handle.inode, &fd, &post);
        if (e == .SUCCESS) {
            e = sys.writeAt(fd, offset, data[0..n]);
            if (e == .SUCCESS and stable != .unstable) e = sys.sync(fd);
            _ = sys.fstat(fd, &post);
            sys.closeFd(fd);
        }
        try r.status(.fromErrno(e));
        try r.wccData(null, if (e == .SUCCESS) post else null);
        if (e != .SUCCESS) return;
        try r.e.u32_(@intCast(n));
        try r.e.enumeration(if (stable == .unstable) StableHow.unstable else StableHow.file_sync);
        try r.e.fixedOpaque(&r.n.verifier);
    }

    fn commit(r: *Request) Error!void {
        const found = try r.find(&r.path_buf);
        _ = try r.d.u64_();
        _ = try r.d.u32_();
        const f = switch (found) {
            .found => |f| f,
            .failed => |st| {
                try r.status(st);
                return r.emptyWcc();
            },
        };
        // The whole file, whatever the range: fsync has no finer grain.
        // Writers may lack read permission, so open for writing first; on
        // read-only exports, only for reading, and without the owner
        // override, which changes the mode.
        var e: sys.E = .SUCCESS;
        if (ftype(f.attr.mode) == .reg) {
            var fd: sys.Fd = undefined;
            var post: sys.Attr = undefined;
            if (f.match.rule.options.read_only) {
                e = sys.openVerified(f.path, .{}, f.handle.inode, &fd, &post);
            } else {
                e = try sys.openOwned(r.ctx.io, f.path, .{ .ACCMODE = .WRONLY }, f.handle.inode, &fd, &post);
                if (e == .ACCES or e == .TXTBSY) e = try sys.openOwned(r.ctx.io, f.path, .{}, f.handle.inode, &fd, &post);
            }
            if (e == .SUCCESS) {
                e = sys.sync(fd);
                sys.closeFd(fd);
            }
        }
        try r.status(.fromErrno(e));
        try r.wccData(f.attr, f.attr);
        if (e != .SUCCESS) return;
        try r.e.fixedOpaque(&r.n.verifier);
    }

    /// The directory and new name of a CREATE, MKDIR, SYMLINK, MKNOD,
    /// REMOVE, RMDIR, RENAME, or LINK, opened and checked for changes.
    const Where = struct {
        dir: Found,
        /// Open for lookups only (`openDirSafe`).
        fd: sys.Fd,
        name: [:0]const u8,
        name_buf: [max_name + 1]u8,
        path_buf: [sys.max_path + 1]u8,

        fn close(w: *Where) void {
            sys.closeFd(w.fd);
        }

        /// The directory's attributes now, for wcc data.
        fn post(w: *const Where) ?sys.Attr {
            var a: sys.Attr = undefined;
            return if (sys.fstat(w.fd, &a) == .SUCCESS) a else null;
        }

        fn path(w: *const Where, buf: *[sys.max_path + 1]u8) ?[:0]const u8 {
            return join(buf, w.dir.path, w.name);
        }

        /// Flushes the directory's entries to stable storage, as RFC 1813
        /// asks of every change before its reply: as the caller, else,
        /// lacking read permission (Linux), as the server, as only the
        /// sync needs it, and failing that through its file system.
        fn sync(w: *const Where) sys.ResumeError!sys.E {
            const e = sys.syncDir(w.fd);
            if (e != .ACCES) return e;
            const caller = sys.pause();
            var again = sys.syncDir(w.fd);
            if (again == .ACCES) again = sys.syncFileSystem(w.fd);
            try sys.@"resume"(caller);
            return again;
        }
    };

    const WhereResult = union(enum) {
        ok: Where,
        /// The status, with the directory's attributes if it was found.
        failed: struct { status: Status, attr: ?sys.Attr },
    };

    /// Decodes diropargs3 and opens its directory for changing an entry.
    fn where(r: *Request, w: *Where) Error!WhereResult {
        const found = try r.find(&w.path_buf);
        const name = try r.d.string(any_length);
        const dir = switch (found) {
            .found => |f| f,
            .failed => |st| return .{ .failed = .{ .status = st, .attr = null } },
        };
        const fail = struct {
            fn f(st: Status, a: sys.Attr) WhereResult {
                return .{ .failed = .{ .status = st, .attr = a } };
            }
        }.f;
        if (ftype(dir.attr.mode) != .dir) return fail(.notdir, dir.attr);
        if (dir.match.rule.options.read_only) return fail(.rofs, dir.attr);
        if (!r.creds(dir.match.rule).allows(dir.attr, 3)) return fail(.acces, dir.attr);
        if (name.len > max_name) return fail(.nametoolong, dir.attr);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return fail(.exist, dir.attr);
        if (!validName(name)) return fail(.inval, dir.attr);
        var now: sys.Attr = undefined;
        // For lookups only, so a directory the caller may write and search
        // but not list (0300) serves, as with Linux's server.
        const e = sys.openDirVerified(dir.path, dir.handle.inode, &w.fd, &now);
        if (e != .SUCCESS) return fail(.fromErrno(e), dir.attr);
        @memcpy(w.name_buf[0..name.len], name);
        w.name_buf[name.len] = 0;
        w.name = w.name_buf[0..name.len :0];
        w.dir = dir;
        return .{ .ok = w.* };
    }

    /// Sets any mode asked for exactly, without the umask, and any owner
    /// asked for. Acting as the caller, a new entry is already theirs; on
    /// macOS, whose new entries take their directory's group, the caller's
    /// group is set too, where the host allows it.
    fn settle(r: *Request, w: *const Where, s: Sattr, kind: Ftype) sys.E {
        if (s.mode) |mode| if (kind != .lnk) {
            const e = sys.chmodIn(w.fd, w.name, mode & 0o7777);
            if (e != .SUCCESS) return e;
        };
        if (s.uid != null or s.gid != null) return sys.chownIn(w.fd, w.name, s.uid, s.gid);
        if (r.as_caller and builtin.os.tag.isDarwin()) {
            _ = sys.chownIn(w.fd, w.name, null, r.creds(w.dir.match.rule).gid);
        }
        return .SUCCESS;
    }

    /// Replies to a successful CREATE, MKDIR, SYMLINK, or MKNOD.
    fn created(r: *Request, w: *const Where) Error!void {
        var attr: sys.Attr = undefined;
        var buf: [sys.max_path + 1]u8 = undefined;
        const have = sys.statAt(w.fd, w.name, &attr) == .SUCCESS;
        try r.status(.ok);
        if (have) {
            // A new directory may be the root of an export that lacked one.
            const root = r.table.rootAt(w.name, attr);
            const h = try r.n.files.handleAt(r.ctx.io, exportId(root orelse w.dir.match.path), w.fd, w.name, attr);
            if (root orelse w.path(&buf)) |p| try r.n.files.remember(r.ctx.io, h, p);
            try r.e.boolean(true);
            try r.e.opaque_(&h.encode());
            try r.postOp(attr);
        } else {
            try r.e.boolean(false);
            try r.postOp(null);
        }
        try r.wccData(w.dir.attr, w.post());
    }

    fn whereFailed(r: *Request, failed: anytype) Error!void {
        try r.status(failed.status);
        try r.wccData(failed.attr, failed.attr);
    }

    fn create(r: *Request) Error!void {
        var w: Where = undefined;
        const result = try r.where(&w);
        var how = try CreateHow.decode(&r.d);
        switch (result) {
            .failed => |failed| return r.whereFailed(failed),
            .ok => {},
        }
        defer w.close();
        switch (how) {
            .unchecked => |*s| {
                r.inward(s);
                const e = try r.createNew(&w, s.*);
                return r.made(&w, if (e == .EXIST) try r.truncateExisting(&w, s.size) else e);
            },
            .guarded => |*s| {
                r.inward(s);
                return r.made(&w, try r.createNew(&w, s.*));
            },
            .exclusive => |verf| return r.createExclusive(&w, verf),
        }
    }

    /// Truncates the existing regular file UNCHECKED names to `size`, if
    /// given; the rest of its attributes stay, as with Linux's server, so
    /// a non-owner's CREATE isn't refused for want of changing them.
    /// Truncating needs write permission or ownership, as WRITE does;
    /// unprivileged, nothing else checks it.
    fn truncateExisting(r: *Request, w: *const Where, size: ?u64) (Io.Cancelable || sys.ResumeError)!sys.E {
        var existing: sys.Attr = undefined;
        var e = sys.statAt(w.fd, w.name, &existing);
        if (e != .SUCCESS) return e;
        // An existing device or FIFO isn't opened: opening can have effects.
        switch (ftype(existing.mode)) {
            .reg => {},
            .dir => return .ISDIR,
            else => return .INVAL,
        }
        const to = size orelse return .SUCCESS;
        const c = r.creds(w.dir.match.rule);
        if (!c.allows(existing, 2) and c.uid != existing.uid) return .ACCES;
        var buf: [sys.max_path + 1]u8 = undefined;
        const path = w.path(&buf) orelse return .NAMETOOLONG;
        var fd: sys.Fd = undefined;
        var now: sys.Attr = undefined;
        e = try sys.openOwned(r.ctx.io, path, .{ .ACCMODE = .WRONLY }, existing.ino, &fd, &now);
        if (e != .SUCCESS) return e;
        defer sys.closeFd(fd);
        e = sys.truncateFd(fd, to);
        return if (e == .SUCCESS) sys.sync(fd) else e;
    }

    /// Creates a new regular file, applies `s`, and flushes the file and
    /// its directory.
    fn createNew(r: *Request, w: *const Where, s: Sattr) sys.ResumeError!sys.E {
        var fd: sys.Fd = undefined;
        var e = sys.createIn(w.fd, w.name, s.mode orelse 0o600, &fd);
        if (e != .SUCCESS) return e;
        e = r.settleFile(w, fd, s);
        if (e == .SUCCESS) e = sys.sync(fd);
        sys.closeFd(fd);
        return if (e == .SUCCESS) try w.sync() else e;
    }

    /// Applies `s` to the regular file just created at `fd`.
    fn settleFile(r: *Request, w: *const Where, fd: sys.Fd, s: Sattr) sys.E {
        var e: sys.E = .SUCCESS;
        if (s.size) |size| e = sys.truncateFd(fd, size);
        if (e == .SUCCESS) e = r.settle(w, s, .reg);
        if (e == .SUCCESS and (s.atime != .omit or s.mtime != .omit)) e = sys.setTimesFd(fd, s.atime, s.mtime);
        return e;
    }

    /// EXCLUSIVE keeps its verifier in the file's times, so a retransmitted
    /// CREATE finds its own file and succeeds. The retransmission syncs the
    /// directory again, as the first may have failed to before replying;
    /// the file, still empty, has only its inode to flush, which a
    /// journaling file system commits with the directory (inferred).
    fn createExclusive(r: *Request, w: *const Where, verf: [8]u8) Error!void {
        const atime: sys.Timespec = .{ .sec = std.mem.readInt(u32, verf[0..4], .big), .nsec = 0 };
        const mtime: sys.Timespec = .{ .sec = std.mem.readInt(u32, verf[4..8], .big), .nsec = 0 };
        var fd: sys.Fd = undefined;
        var e = sys.createIn(w.fd, w.name, 0o600, &fd);
        if (e == .EXIST) {
            var existing: sys.Attr = undefined;
            if (sys.statAt(w.fd, w.name, &existing) == .SUCCESS and
                existing.atime.sec == atime.sec and existing.mtime.sec == mtime.sec)
            {
                return r.made(w, try w.sync());
            }
        }
        if (e == .SUCCESS) {
            e = sys.setTimesFd(fd, .{ .at = atime }, .{ .at = mtime });
            if (e == .SUCCESS) e = r.settle(w, .{}, .reg);
            if (e == .SUCCESS) e = sys.sync(fd);
            sys.closeFd(fd);
            if (e == .SUCCESS) e = try w.sync();
        }
        return r.made(w, e);
    }

    fn mkdir(r: *Request) Error!void {
        var w: Where = undefined;
        const result = try r.where(&w);
        var s = try decodeSattr(&r.d);
        switch (result) {
            .failed => |failed| return r.whereFailed(failed),
            .ok => {},
        }
        defer w.close();
        r.inward(&s);
        // Made readable by its owner (the caller) until `settle` sets the
        // mode asked for, so it opens to be flushed whatever that mode is.
        var e = sys.mkdirIn(w.fd, w.name, if (s.mode) |m| m | 0o700 else 0o755);
        if (e != .SUCCESS) return r.made(&w, e);
        var fd: sys.Fd = undefined;
        e = sys.openDirIn(w.fd, w.name, &fd);
        if (e != .SUCCESS) return r.made(&w, e);
        e = r.settle(&w, s, .dir);
        if (e == .SUCCESS) e = sys.sync(fd);
        sys.closeFd(fd);
        if (e == .SUCCESS) e = try w.sync();
        return r.made(&w, e);
    }

    fn symlink(r: *Request) Error!void {
        var w: Where = undefined;
        const result = try r.where(&w);
        var s = try decodeSattr(&r.d);
        // Any length decodes, so a target too long for the host is
        // NAMETOOLONG, not garbage.
        const t = try r.d.string(any_length);
        switch (result) {
            .failed => |failed| return r.whereFailed(failed),
            .ok => {},
        }
        defer w.close();
        r.inward(&s);
        if (t.len > sys.max_path) return r.made(&w, .NAMETOOLONG);
        var target_buf: [sys.max_path + 1]u8 = undefined;
        const target = copyZ(&target_buf, t);
        var e = sys.symlinkIn(target, w.fd, w.name);
        if (e == .SUCCESS) e = r.settle(&w, s, .lnk);
        // A link can't be opened to flush; the directory's sync carries it.
        if (e == .SUCCESS) e = try w.sync();
        return r.made(&w, e);
    }

    /// MKNOD, whose kind is in its arguments.
    fn mknod(r: *Request) Error!void {
        var w: Where = undefined;
        const result = try r.where(&w);
        var s: Sattr = .{};
        var major: u32 = 0;
        var minor: u32 = 0;
        const kind: ?Ftype = switch (try r.d.u32_()) {
            @backingInt(Ftype.chr), @backingInt(Ftype.blk) => |raw| device: {
                s = try decodeSattr(&r.d);
                major = try r.d.u32_();
                minor = try r.d.u32_();
                break :device @fromBackingInt(@intCast(raw));
            },
            @backingInt(Ftype.sock), @backingInt(Ftype.fifo) => |raw| node: {
                s = try decodeSattr(&r.d);
                break :node @fromBackingInt(@intCast(raw));
            },
            else => null,
        };
        switch (result) {
            .failed => |failed| return r.whereFailed(failed),
            .ok => {},
        }
        defer w.close();
        r.inward(&s);
        const k = kind orelse {
            try r.status(.badtype);
            return r.wccData(w.dir.attr, w.post());
        };
        const format: u32 = switch (k) {
            .chr => posix.S.IFCHR,
            .blk => posix.S.IFBLK,
            .sock => posix.S.IFSOCK,
            .fifo => posix.S.IFIFO,
            .reg, .dir, .lnk => unreachable,
        };
        var e = sys.mknodIn(w.fd, w.name, format | ((s.mode orelse 0o644) & 0o7777), sys.makeDev(major, minor));
        if (e == .SUCCESS) e = r.settle(&w, s, k);
        // Opening a device or FIFO can have effects, so the directory's
        // sync carries the new node.
        if (e == .SUCCESS) e = try w.sync();
        return r.made(&w, e);
    }

    /// Replies to a CREATE, MKDIR, SYMLINK, or MKNOD that ended in `e`.
    fn made(r: *Request, w: *const Where, e: sys.E) Error!void {
        if (e != .SUCCESS) {
            try r.status(.fromErrno(e));
            return r.wccData(w.dir.attr, w.post());
        }
        return r.created(w);
    }

    /// Whether a sticky directory stops `c` removing or renaming `target`.
    fn sticky(dir: sys.Attr, target: sys.Attr, c: Creds) bool {
        return dir.mode & posix.S.ISVTX != 0 and c.uid != 0 and c.uid != dir.uid and c.uid != target.uid;
    }

    /// `e`, or once a change to `w`'s directory succeeded, its sync's.
    fn synced(w: *const Where, e: sys.E) sys.ResumeError!sys.E {
        return if (e == .SUCCESS) try w.sync() else e;
    }

    fn remove(r: *Request) Error!void {
        var w: Where = undefined;
        switch (try r.where(&w)) {
            .failed => |failed| return r.whereFailed(failed),
            .ok => {},
        }
        defer w.close();
        var target: sys.Attr = undefined;
        const e = sys.statAt(w.fd, w.name, &target);
        const st: Status = if (e != .SUCCESS)
            .fromErrno(e)
        else if (ftype(target.mode) == .dir)
            .isdir
        else if (sticky(w.dir.attr, target, r.creds(w.dir.match.rule)))
            .acces
        else
            .fromErrno(try synced(&w, sys.unlinkIn(w.fd, w.name)));
        try r.status(st);
        try r.wccData(w.dir.attr, w.post());
    }

    fn rmdir(r: *Request) Error!void {
        var w: Where = undefined;
        switch (try r.where(&w)) {
            .failed => |failed| {
                // RMDIR of `.` is invalid, not an existing entry.
                if (failed.status == .exist) return r.whereFailed(.{ .status = Status.inval, .attr = failed.attr });
                return r.whereFailed(failed);
            },
            .ok => {},
        }
        defer w.close();
        var target: sys.Attr = undefined;
        const e = sys.statAt(w.fd, w.name, &target);
        const st: Status = if (e != .SUCCESS)
            .fromErrno(e)
        else if (ftype(target.mode) != .dir)
            .notdir
        else if (r.table.holdsRoot(w.name, target))
            .acces
        else if (sticky(w.dir.attr, target, r.creds(w.dir.match.rule)))
            .acces
        else
            .fromErrno(try synced(&w, sys.rmdirIn(w.fd, w.name)));
        try r.status(st);
        try r.wccData(w.dir.attr, w.post());
    }

    fn rename(r: *Request) Error!void {
        var from: Where = undefined;
        const from_result = try r.where(&from);
        var to: Where = undefined;
        const to_result = try r.where(&to);
        if (from_result == .failed or to_result == .failed) {
            if (from_result == .ok) from.close();
            if (to_result == .ok) to.close();
            const st = if (from_result == .failed) from_result.failed.status else to_result.failed.status;
            try r.status(st);
            const fa = if (from_result == .failed) from_result.failed.attr else from.dir.attr;
            const ta = if (to_result == .failed) to_result.failed.attr else to.dir.attr;
            try r.wccData(fa, fa);
            return r.wccData(ta, ta);
        }
        defer from.close();
        defer to.close();

        const c = r.creds(from.dir.match.rule);
        var source: sys.Attr = undefined;
        var existing: sys.Attr = undefined;
        var e = sys.statAt(from.fd, from.name, &source);
        const have_existing = sys.statAt(to.fd, to.name, &existing) == .SUCCESS;
        var st: Status = if (!std.mem.eql(u8, from.dir.match.path, to.dir.match.path))
            .xdev
        else if (e != .SUCCESS)
            .fromErrno(e)
        else if (r.table.holdsRoot(from.name, source) or
            r.table.takesRootsPlace(to.dir.attr, to.name, if (have_existing) existing else null))
            // As Linux answers for a root that's a mount point.
            .acces
        else if (sticky(from.dir.attr, source, c) or (have_existing and sticky(to.dir.attr, existing, c)))
            .acces
        else st: {
            e = sys.renameIn(from.fd, from.name, to.fd, to.name);
            break :st .fromErrno(e);
        };
        if (st == .ok) {
            var old_buf: [sys.max_path + 1]u8 = undefined;
            var new_buf: [sys.max_path + 1]u8 = undefined;
            if (from.path(&old_buf)) |old| if (to.path(&new_buf)) |new| {
                // Only its identity, the path cache's key.
                const h: fh.Handle = .of(exportId(to.dir.match.path), try r.n.files.volumes.idOf(r.ctx.io, source, to.fd, to.name), source);
                if (ftype(source.mode) == .dir)
                    try r.n.files.moveDir(r.ctx.io, h, old, new)
                else
                    try r.n.files.remember(r.ctx.io, h, new);
            };
            // Both directories, the target's only when it's another.
            e = try from.sync();
            if (e == .SUCCESS and (from.dir.attr.dev != to.dir.attr.dev or from.dir.attr.ino != to.dir.attr.ino)) e = try to.sync();
            st = .fromErrno(e);
        }
        try r.status(st);
        try r.wccData(from.dir.attr, from.post());
        try r.wccData(to.dir.attr, to.post());
    }

    fn link(r: *Request) Error!void {
        const found = try r.find(&r.path_buf);
        var w: Where = undefined;
        const result = try r.where(&w);
        const f = switch (found) {
            .found => |f| f,
            .failed => |st| {
                if (result == .ok) w.close();
                try r.status(st);
                try r.postOp(null);
                return r.wccData(null, null);
            },
        };
        switch (result) {
            .failed => |failed| {
                try r.status(failed.status);
                try r.postOp(f.attr);
                return r.wccData(failed.attr, failed.attr);
            },
            .ok => {},
        }
        defer w.close();
        var existing: sys.Attr = undefined;
        const have_existing = sys.statAt(w.fd, w.name, &existing) == .SUCCESS;
        var st: Status = if (!std.mem.eql(u8, f.match.path, w.dir.match.path))
            .xdev
        else if (ftype(f.attr.mode) == .dir)
            .isdir
        else if (r.table.takesRootsPlace(w.dir.attr, w.name, if (have_existing) existing else null))
            .acces
        else
            .ok;
        if (st == .ok) {
            var parent: Parent = undefined;
            st = Request.openParent(f, &parent);
            if (st == .ok) {
                // The new entry's directory only: the file may be a device,
                // a FIFO, or unreadable, none safely opened to flush its
                // link count, which a journaling file system commits with
                // the entry (inferred).
                st = .fromErrno(try synced(&w, sys.linkIn(parent.fd, parent.name, w.fd, w.name)));
                sys.closeFd(parent.fd);
            }
        }
        var post: sys.Attr = undefined;
        const have = sys.statAt(w.fd, w.name, &post) == .SUCCESS and post.ino == f.handle.inode;
        try r.status(st);
        try r.postOp(if (have) post else f.attr);
        try r.wccData(w.dir.attr, w.post());
    }
};

/// sattr3: which attributes to set.
const Sattr = struct {
    mode: ?u32 = null,
    uid: ?u32 = null,
    gid: ?u32 = null,
    size: ?u64 = null,
    atime: sys.SetTime = .omit,
    mtime: sys.SetTime = .omit,
};

/// createhow3: how CREATE treats an existing file, and what it sets.
const CreateHow = union(enum) {
    unchecked: Sattr,
    guarded: Sattr,
    exclusive: [8]u8,

    fn decode(d: *xdr.Decoder) xdr.DecodeError!CreateHow {
        const Mode = enum(u32) { unchecked = 0, guarded = 1, exclusive = 2 };
        return switch (try d.enumeration(Mode)) {
            .unchecked => .{ .unchecked = try decodeSattr(d) },
            .guarded => .{ .guarded = try decodeSattr(d) },
            .exclusive => .{ .exclusive = (try d.fixedOpaque(8))[0..8].* },
        };
    }
};

/// stable_how: UNSTABLE waits for COMMIT; the others are FILE_SYNC.
const StableHow = enum(u32) { unstable = 0, data_sync = 1, file_sync = 2 };

fn decodeSattr(d: *xdr.Decoder) xdr.DecodeError!Sattr {
    var s: Sattr = .{};
    if (try d.boolean()) s.mode = try d.u32_();
    if (try d.boolean()) s.uid = try d.u32_();
    if (try d.boolean()) s.gid = try d.u32_();
    if (try d.boolean()) s.size = try d.u64_();
    s.atime = try decodeSetTime(d);
    s.mtime = try decodeSetTime(d);
    return s;
}

fn decodeSetTime(d: *xdr.Decoder) xdr.DecodeError!sys.SetTime {
    return switch (try d.u32_()) {
        0 => .omit, // DONT_CHANGE
        1 => .now, // SET_TO_SERVER_TIME
        2 => .{ .at = try decodeTime(d) }, // SET_TO_CLIENT_TIME
        else => error.Invalid,
    };
}

fn decodeTime(d: *xdr.Decoder) xdr.DecodeError!sys.Timespec {
    return .{ .sec = try d.u32_(), .nsec = try d.u32_() };
}

/// Attributes ready for a reply, made only by `Request.outward`, so none
/// goes out with host owners or fileids.
const Outward = struct { attr: sys.Attr };

/// wcc_data: attributes before (size and times) and after a change.
fn wcc(e: xdr.Encoder, pre: ?sys.Attr, post: ?Outward) Error!void {
    try e.boolean(pre != null);
    if (pre) |a| {
        try e.u64_(a.size);
        try time(e, a.mtime);
        try time(e, a.ctime);
    }
    try postOpAttr(e, post);
}

/// The device of an export's root, as the server sees it.
fn rootDev(path: []const u8) ?u64 {
    var buf: [sys.max_path + 1]u8 = undefined;
    var attr: sys.Attr = undefined;
    if (path.len > sys.max_path or sys.lstatSafe(copyZ(&buf, path), &attr) != .SUCCESS) return null;
    return attr.dev;
}

/// Whether `name` is an ordinary directory entry name.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "/\x00") == null;
}

fn join(buf: *[sys.max_path + 1]u8, dir: []const u8, name: []const u8) ?[:0]const u8 {
    const sep: []const u8 = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
    const len = dir.len + sep.len + name.len;
    if (len > sys.max_path) return null;
    @memcpy(buf[0..dir.len], dir);
    @memcpy(buf[dir.len..][0..sep.len], sep);
    @memcpy(buf[dir.len + sep.len ..][0..name.len], name);
    buf[len] = 0;
    return buf[0..len :0];
}

fn copyZ(buf: *[sys.max_path + 1]u8, s: []const u8) [:0]const u8 {
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

fn time(e: xdr.Encoder, t: sys.Timespec) Error!void {
    try e.u32_(@truncate(@as(u64, @bitCast(t.sec))));
    try e.u32_(t.nsec);
}

/// fattr3: 84 bytes.
fn fattr(e: xdr.Encoder, out: Outward) Error!void {
    const a = out.attr;
    try e.enumeration(ftype(a.mode));
    try e.u32_(a.mode & 0o7777);
    try e.u32_(a.nlink);
    try e.u32_(a.uid);
    try e.u32_(a.gid);
    try e.u64_(a.size);
    try e.u64_(a.blocks * 512);
    const major, const minor = devParts(a.rdev);
    try e.u32_(major);
    try e.u32_(minor);
    try e.u64_(a.dev);
    try e.u64_(a.ino);
    try time(e, a.atime);
    try time(e, a.mtime);
    try time(e, a.ctime);
}

fn devParts(rdev: u64) struct { u32, u32 } {
    if (@import("builtin").os.tag.isDarwin()) return .{ @intCast(rdev >> 24 & 0xff), @intCast(rdev & 0xffffff) };
    return .{ @truncate(rdev >> 32), @truncate(rdev) };
}

fn postOpAttr(e: xdr.Encoder, attr: ?Outward) Error!void {
    try e.boolean(attr != null);
    if (attr) |a| try fattr(e, a);
}

const testing = std.testing;
const mount = @import("mount.zig");
const net = Io.net;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    rules: [1]exports.Rule,
    table: exports.Table,
    files: Files,
    nfs: Nfs,
    mount: mount.Mount,
    out: [70000]u8 = undefined,
    from: net.IpAddress,
    /// The client's UID and GID; by default, those running the tests.
    uid: u32 = 0,
    gid: u32 = 0,

    fn init(f: *Fixture) !void {
        const io = testing.io;
        f.tmp = testing.tmpDir(.{});
        try f.tmp.dir.createDirPath(io, "share/dir");
        try f.tmp.dir.writeFile(io, .{ .sub_path = "share/hal", .data = "I'm sorry, Dave." });
        try f.tmp.dir.writeFile(io, .{ .sub_path = "share/dir/art", .data = "" });
        try f.tmp.dir.symLink(io, "hal", "share/link", .{});
        var buf: [sys.max_path]u8 = undefined;
        const n = try f.tmp.dir.realPath(io, &buf);
        f.root = try std.fmt.allocPrint(testing.allocator, "{s}/share", .{buf[0..n]});
        // Root's calls aren't squashed, so they reach the test directory.
        f.rules = .{.{ .path = f.root, .client = .any, .options = .{ .squash = if (sys.isRoot()) .none else .root } }};
        f.table = .{ .rules = &f.rules };
        f.files = .init(testing.allocator);
        f.nfs = .init(testing.allocator, &f.table, &f.files, "znfsd-t\x00".*);
        f.mount = .init(testing.allocator, &f.table, &f.files);
        f.from = try .parse("10.1.2.3", 800);
        f.uid = std.c.getuid();
        f.gid = std.c.getgid();
    }

    fn deinit(f: *Fixture) void {
        f.mount.deinit();
        f.files.deinit();
        testing.allocator.free(f.root);
        f.tmp.cleanup();
    }

    /// Calls a program with AUTH_SYS as the user running the tests, and
    /// returns the results.
    fn call(f: *Fixture, p: server.Program, proc: u32, args: []const u8) ![]const u8 {
        const reply = try f.callWhole(p, proc, args);
        try testing.expectEqual(0, std.mem.readInt(u32, reply[20..24], .big));
        return reply[24..];
    }

    /// Calls as `call` does, returning the whole reply, whatever its status.
    fn callWhole(f: *Fixture, p: server.Program, proc: u32, args: []const u8) ![]const u8 {
        return f.callInto(p, proc, args, &f.out, .tcp);
    }

    /// Calls as `callWhole` does, answering into `out`: whole for UDP, as
    /// its datagram buffer is; for TCP, only the room the call would get
    /// with `out.len` as the largest record, so replies are checked to fit.
    fn callInto(f: *Fixture, p: server.Program, proc: u32, args: []const u8, out: []u8, protocol: net.Protocol) ![]const u8 {
        var cred_buf: [64]u8 = undefined;
        var cw: Io.Writer = .fixed(&cred_buf);
        const auth: rpc.AuthSys = .{ .stamp = 0, .machine_name = "perihelion", .uid = f.uid, .gid = f.gid };
        try auth.encode(.init(&cw));
        var buf: [sys.max_path + 4096]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        const c: rpc.Call = .{
            .xid = 1,
            .prog = p.prog,
            .vers = 3,
            .proc = proc,
            .cred = .{ .flavor = .sys, .body = cw.buffered() },
            .verf = .none,
            .args = args,
        };
        try c.encode(.init(&w));
        const programs = [_]server.Program{p};
        const ctx: server.Context = .{ .io = testing.io, .from = f.from, .protocol = protocol };
        const room = if (protocol == .udp) out.len else server.replyRoom(&programs, w.buffered(), out.len);
        return server.dispatch(&programs, ctx, w.buffered(), out[0..room]).?;
    }

    fn rootHandle(f: *Fixture) ![fh.size]u8 {
        var args: [sys.max_path + 8]u8 = undefined;
        var w: Io.Writer = .fixed(&args);
        try xdr.Encoder.init(&w).string(f.root);
        var d: xdr.Decoder = .init(try f.call(f.mount.program(), 1, w.buffered()));
        try testing.expectEqual(0, try d.u32_());
        return (try d.opaque_(64))[0..fh.size].*;
    }

    fn lookup(f: *Fixture, dir: [fh.size]u8, name: []const u8) !union(enum) { ok: [fh.size]u8, err: Status } {
        var args: [128]u8 = undefined;
        var w: Io.Writer = .fixed(&args);
        const e: xdr.Encoder = .init(&w);
        try e.opaque_(&dir);
        try e.string(name);
        var d: xdr.Decoder = .init(try f.call(f.nfs.program(), @backingInt(Proc.lookup), w.buffered()));
        const s = try d.enumeration(Status);
        if (s != .ok) return .{ .err = s };
        return .{ .ok = (try d.opaque_(64))[0..fh.size].* };
    }

    fn getattr(f: *Fixture, h: [fh.size]u8) !Status {
        var args: [128]u8 = undefined;
        var d: xdr.Decoder = .init(try f.call(f.nfs.program(), @backingInt(Proc.getattr), handleArgs(&args, h, "")));
        return d.enumeration(Status);
    }
};

fn handleArgs(buf: []u8, h: [fh.size]u8, extra: []const u8) []const u8 {
    var w: Io.Writer = .fixed(buf);
    xdr.Encoder.init(&w).opaque_(&h) catch unreachable;
    w.writeAll(extra) catch unreachable;
    return w.buffered();
}

test "look up, get attributes, read, and read links" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();

    const hal = (try f.lookup(root, "hal")).ok;
    try testing.expectEqual(Status.noent, (try f.lookup(root, "skynet")).err);
    try testing.expectEqual(Status.noent, (try f.lookup(root, "dir/art")).err);
    // `..` at the export's root stays there.
    try testing.expectEqualSlices(u8, &root, &(try f.lookup(root, "..")).ok);
    const dir = (try f.lookup(root, "dir")).ok;
    try testing.expectEqualSlices(u8, &root, &(try f.lookup(dir, "..")).ok);

    var args: [128]u8 = undefined;
    var d: xdr.Decoder = .init(try f.call(f.nfs.program(), @backingInt(Proc.getattr), handleArgs(&args, hal, "")));
    try testing.expectEqual(Status.ok, try d.enumeration(Status));
    try testing.expectEqual(Ftype.reg, try d.enumeration(Ftype));
    _ = try d.fixedOpaque(16);
    try testing.expectEqual(16, try d.u64_());

    // READ at offset 4, count 100: "sorry, Dave." and eof.
    const read_args = "\x00\x00\x00\x00\x00\x00\x00\x04\x00\x00\x00\x64";
    d = .init(try f.call(f.nfs.program(), @backingInt(Proc.read), handleArgs(&args, hal, read_args)));
    try testing.expectEqual(Status.ok, try d.enumeration(Status));
    try testing.expect(try d.boolean());
    _ = try d.fixedOpaque(84);
    try testing.expectEqual(12, try d.u32_());
    try testing.expect(try d.boolean());
    try testing.expectEqualStrings("sorry, Dave.", try d.opaque_(100));

    d = .init(try f.call(f.nfs.program(), @backingInt(Proc.read), handleArgs(&args, dir, read_args)));
    try testing.expectEqual(Status.isdir, try d.enumeration(Status));

    const link = (try f.lookup(root, "link")).ok;
    d = .init(try f.call(f.nfs.program(), @backingInt(Proc.readlink), handleArgs(&args, link, "")));
    try testing.expectEqual(Status.ok, try d.enumeration(Status));
    _ = try d.fixedOpaque(4 + 84);
    try testing.expectEqualStrings("hal", try d.string(any_length));

    // Garbage handles are bad; well-formed ones nobody handed out are stale.
    var bogus = hal;
    bogus[0] = 9;
    d = .init(try f.call(f.nfs.program(), @backingInt(Proc.getattr), handleArgs(&args, bogus, "")));
    try testing.expectEqual(Status.badhandle, try d.enumeration(Status));
    bogus = hal;
    // Flipping the inode's top bit, not its low byte: that could make
    // the export root's, which is always found.
    bogus[24] ^= 0x80;
    d = .init(try f.call(f.nfs.program(), @backingInt(Proc.getattr), handleArgs(&args, bogus, "")));
    try testing.expectEqual(Status.stale, try d.enumeration(Status));
}

test "READ answers exact bytes, count, and eof at the end of a file and past the reply's room" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = testing.io;
    // Over the largest transfer, by an odd count, so data needs padding.
    const size = max_transfer + 5;
    const content = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(content);
    var prng: std.Random.DefaultPrng = .init(2001);
    prng.random().bytes(content);
    try f.tmp.dir.writeFile(io, .{ .sub_path = "share/perihelion", .data = content });
    const file = (try f.lookup(try f.rootHandle(), "perihelion")).ok;
    // Room for the largest READ's reply.
    const big = try testing.allocator.alloc(u8, max_transfer + 4096);
    defer testing.allocator.free(big);
    var udp: [server.max_datagram]u8 = undefined;

    const Case = struct {
        offset: u64,
        count: u32,
        out: []u8,
        protocol: net.Protocol,
        got: usize,
        eof: bool,
    };
    // Results before the data: status, attributes, count, eof, and length.
    const header = 4 + 4 + 84 + 4 + 4 + 4;
    const cases = [_]Case{
        // Near the end, short of the count.
        .{ .offset = size - 7, .count = 100, .out = big, .protocol = .tcp, .got = 7, .eof = true },
        // Ending just short of the end.
        .{ .offset = size - 9, .count = 8, .out = big, .protocol = .tcp, .got = 8, .eof = false },
        // Zero bytes, mid-file and at the end.
        .{ .offset = 10, .count = 0, .out = big, .protocol = .tcp, .got = 0, .eof = false },
        .{ .offset = size, .count = 0, .out = big, .protocol = .tcp, .got = 0, .eof = true },
        // Past the end.
        .{ .offset = size + 1000, .count = 10, .out = big, .protocol = .tcp, .got = 0, .eof = true },
        // More than the largest transfer.
        .{ .offset = 0, .count = std.math.maxInt(u32), .out = big, .protocol = .tcp, .got = max_transfer, .eof = false },
        // More than UDP's datagram holds, and TCP's room when records are
        // bounded at 70000 bytes: whole words that fit.
        .{ .offset = 3, .count = 100_000, .out = &udp, .protocol = .udp, .got = (udp.len - 24 - header) & ~@as(usize, 3), .eof = false },
        .{ .offset = 3, .count = 100_000, .out = &f.out, .protocol = .tcp, .got = (f.out.len - 24 - header) & ~@as(usize, 3), .eof = false },
    };
    for (cases) |c| {
        @memset(c.out, 0xaa);
        var a: Args = .{};
        const e = a.start(file);
        try e.u64_(c.offset);
        try e.u32_(c.count);
        const reply = try f.callInto(f.nfs.program(), @backingInt(Proc.read), a.bytes(), c.out, c.protocol);
        try testing.expectEqual(0, std.mem.readInt(u32, reply[20..24], .big));
        var d = try expectStatus(.ok, reply[24..]);
        try testing.expect(try d.boolean());
        _ = try d.fixedOpaque(84);
        try testing.expectEqual(c.got, try d.u32_());
        try testing.expectEqual(c.eof, try d.boolean());
        const start: usize = @intCast(@min(c.offset, size));
        try testing.expectEqualSlices(u8, content[start..][0..c.got], try d.opaque_(any_length));
        // Zero padding, though the buffer held other bytes, and nothing
        // after it.
        const pad = reply[24 + header + c.got ..];
        try testing.expectEqual(xdr.padding(c.got), pad.len);
        for (pad) |b| try testing.expectEqual(0, b);
    }
}

test "a file reached through two exports keeps each one's rules" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = testing.io;
    // `other/hal` is `share/hal` too, exported read-only.
    try f.tmp.dir.createDirPath(io, "other");
    try f.tmp.dir.hardLink("share/hal", f.tmp.dir, "other/hal", io, .{});
    var other_buf: [sys.max_path]u8 = undefined;
    const other = try std.fmt.bufPrint(&other_buf, "{s}/other", .{std.fs.path.dirname(f.root).?});
    const rules = [_]exports.Rule{ f.rules[0], .{ .path = other, .client = .any, .options = .{ .read_only = true, .squash = f.rules[0].options.squash } } };
    f.table.rules = &rules;

    const hal = (try f.lookup(try f.rootHandle(), "hal")).ok;
    var args: [sys.max_path + 8]u8 = undefined;
    var w: Io.Writer = .fixed(&args);
    try xdr.Encoder.init(&w).string(other);
    var d: xdr.Decoder = .init(try f.call(f.mount.program(), 1, w.buffered()));
    try testing.expectEqual(0, try d.u32_());
    const other_root = (try d.opaque_(64))[0..fh.size].*;
    _ = (try f.lookup(other_root, "hal")).ok;

    // Writing through the read-write export's handle still works.
    var a: Args = .{};
    const e = a.start(hal);
    try e.u64_(0);
    try e.u32_(1);
    try e.enumeration(StableHow.file_sync);
    try e.opaque_("i");
    _ = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.write), a.bytes()));
}

test "read-only exports change no modes to open for owners" {
    // Root may open anything without changing modes.
    if (sys.isRoot()) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = testing.io;
    f.rules[0].options.read_only = true;
    const hal = (try f.lookup(try f.rootHandle(), "hal")).ok;
    try f.tmp.dir.setFilePermissions(io, "share/hal", .fromMode(0o000), .{});
    defer f.tmp.dir.setFilePermissions(io, "share/hal", .fromMode(0o644), .{}) catch {};
    var a: Args = .{};
    var e = a.start(hal);
    try e.u64_(0);
    try e.u32_(4);
    _ = try expectStatus(.acces, try f.call(f.nfs.program(), @backingInt(Proc.read), a.bytes()));
    e = a.start(hal);
    try e.u64_(0);
    try e.u32_(0);
    _ = try expectStatus(.acces, try f.call(f.nfs.program(), @backingInt(Proc.commit), a.bytes()));
    // ACCESS doesn't promise the owner a read either.
    e = a.start(hal);
    try e.u32_(Access.read);
    var d = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.access), a.bytes()));
    if (try d.boolean()) _ = try d.fixedOpaque(84);
    try testing.expectEqual(0, try d.u32_());

    // Read-write, the owner may.
    f.rules[0].options.read_only = false;
    e = a.start(hal);
    try e.u64_(0);
    try e.u32_(4);
    _ = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.read), a.bytes()));
}

test "hosts no rule covers get ACCES for any handle, stale or not" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.rules[0].client = try .parse("10.1.0.0/16");
    const root = try f.rootHandle();
    var stale = root;
    stale[24] ^= 0x80;
    var args: [128]u8 = undefined;
    _ = try expectStatus(.stale, try f.call(f.nfs.program(), @backingInt(Proc.getattr), handleArgs(&args, stale, "")));
    f.from = try .parse("192.0.2.66", 800);
    for ([_][fh.size]u8{ root, stale }) |h| {
        _ = try expectStatus(.acces, try f.call(f.nfs.program(), @backingInt(Proc.getattr), handleArgs(&args, h, "")));
    }
}

test "read directories, plain and plus, across several calls" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();

    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| testing.allocator.free(n);
        names.deinit(testing.allocator);
    }
    var cookie: u64 = 0;
    var verf: [8]u8 = @splat(0);
    var calls: usize = 0;
    while (true) : (calls += 1) {
        // READDIRPLUS with a small budget, forcing several calls.
        var extra: [28]u8 = undefined;
        std.mem.writeInt(u64, extra[0..8], cookie, .big);
        extra[8..16].* = verf;
        std.mem.writeInt(u32, extra[16..20], 4096, .big); // dircount
        std.mem.writeInt(u32, extra[20..24], 400, .big); // maxcount
        var args: [128]u8 = undefined;
        var d: xdr.Decoder = .init(try f.call(f.nfs.program(), @backingInt(Proc.readdirplus), handleArgs(&args, root, extra[0..24])));
        try testing.expectEqual(Status.ok, try d.enumeration(Status));
        _ = try d.boolean();
        _ = try d.fixedOpaque(84);
        verf = (try d.fixedOpaque(8))[0..8].*;
        while (try d.boolean()) {
            _ = try d.u64_();
            try names.append(testing.allocator, try testing.allocator.dupe(u8, try d.string(max_name)));
            cookie = try d.u64_();
            if (try d.boolean()) _ = try d.fixedOpaque(84);
            if (try d.boolean()) _ = try d.opaque_(64);
        }
        if (try d.boolean()) break;
    }
    try testing.expect(calls > 0);
    for ([_][]const u8{ ".", "..", "hal", "dir", "link" }) |want| {
        for (names.items) |n| {
            if (std.mem.eql(u8, n, want)) break;
        } else return error.Missing;
    }
    try testing.expectEqual(5, names.items.len);
    // Entries found by READDIRPLUS resolve without a LOOKUP.
    try testing.expect((try f.lookup(root, "dir")) == .ok);
}

test "READDIR sends one entry past dircount, and too small a maxcount is TOOSMALL" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    var a: Args = .{};

    // A dircount of 1 still makes progress, one entry a call.
    var cookie: u64 = 0;
    var verf: [8]u8 = @splat(0);
    var names: usize = 0;
    var calls: usize = 0;
    while (true) : (calls += 1) {
        try testing.expect(calls < 10);
        const e = a.start(root);
        try e.u64_(cookie);
        try e.fixedOpaque(&verf);
        try e.u32_(1); // dircount
        try e.u32_(8192); // maxcount
        var d = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.readdirplus), a.bytes()));
        _ = try d.boolean();
        _ = try d.fixedOpaque(84);
        verf = (try d.fixedOpaque(8))[0..8].*;
        var here: usize = 0;
        while (try d.boolean()) : (here += 1) {
            _ = try d.u64_();
            _ = try d.string(max_name);
            cookie = try d.u64_();
            if (try d.boolean()) _ = try d.fixedOpaque(84);
            if (try d.boolean()) _ = try d.opaque_(64);
        }
        names += here;
        if (try d.boolean()) break;
        try testing.expectEqual(1, here);
    }
    try testing.expectEqual(5, names);

    // No READDIRPLUS entry fits 256 bytes.
    const e = a.start(root);
    try e.u64_(0);
    try e.fixedOpaque(&@as([8]u8, @splat(0)));
    try e.u32_(4096);
    try e.u32_(256);
    var d = try expectStatus(.toosmall, try f.call(f.nfs.program(), @backingInt(Proc.readdirplus), a.bytes()));
    try testing.expect(try d.boolean());
    _ = try d.fixedOpaque(84);
    try testing.expectEqual(0, d.rest().len);
}

test "handles don't reach through links put mid-path" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = testing.io;
    const root = try f.rootHandle();
    const dir = (try f.lookup(root, "dir")).ok;
    const art = (try f.lookup(dir, "art")).ok;
    try f.tmp.dir.symLink(io, "art", "share/dir/soft", .{});
    const soft = (try f.lookup(dir, "soft")).ok;

    // Behind the server's back, `dir` leaves the export, and a link to
    // where it went takes its place.
    try f.tmp.dir.rename("share/dir", f.tmp.dir, "outside", io);
    try f.tmp.dir.symLink(io, "../outside", "share/dir", .{});
    var args: [128]u8 = undefined;
    for ([_][fh.size]u8{ art, soft }) |h| {
        _ = try expectStatus(.stale, try f.call(f.nfs.program(), @backingInt(Proc.getattr), handleArgs(&args, h, "")));
    }
    _ = try expectStatus(.stale, try f.call(f.nfs.program(), @backingInt(Proc.readlink), handleArgs(&args, soft, "")));
    // `dir`'s own handle is the link now: stale, as `dir` isn't a link.
    try testing.expectEqual(Status.stale, (try f.lookup(dir, "art")).err);
}

test "observers learn NFS and MOUNT errors from replies' results" {
    var ok: [4]u8 = @splat(0);
    var noent: [4]u8 = undefined;
    std.mem.writeInt(u32, &noent, @backingInt(Status.noent), .big);
    const call: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = @backingInt(Proc.getattr), .cred = .none, .verf = .none, .args = &.{} };
    const nfs = (Nfs.program(undefined)).failure.?;
    try testing.expectEqual(null, nfs(call, &ok));
    try testing.expectEqualStrings("noent", nfs(call, &noent).?);
    var null_call = call;
    null_call.proc = @backingInt(Proc.null);
    try testing.expectEqual(null, nfs(null_call, &noent));
    std.mem.writeInt(u32, &noent, 77777, .big);
    try testing.expectEqualStrings("unknown status", nfs(call, &noent).?);
}

test "a continued READDIR takes its verifier as sent or byte-reversed, as Windows sends it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    var tail: [8]u8 = undefined;
    std.mem.writeInt(u32, tail[0..4], 4096, .big);
    std.mem.writeInt(u32, tail[4..8], 4096, .big);
    var args: [128]u8 = undefined;
    const first: [16]u8 = @splat(0);
    var d: xdr.Decoder = .init(try f.call(f.nfs.program(), @backingInt(Proc.readdir), handleArgs(&args, root, &(first ++ tail[4..8].*))));
    try testing.expectEqual(Status.ok, try d.enumeration(Status));
    if (try d.boolean()) _ = try d.fixedOpaque(84);
    const verf = (try d.fixedOpaque(8))[0..8].*;
    var reversed = verf;
    std.mem.reverse(u8, &reversed);
    for ([_][8]u8{ verf, reversed }) |v| {
        var extra: [16]u8 = undefined;
        std.mem.writeInt(u64, extra[0..8], 1, .big);
        extra[8..16].* = v;
        d = .init(try f.call(f.nfs.program(), @backingInt(Proc.readdir), handleArgs(&args, root, &(extra ++ tail[4..8].*))));
        try testing.expectEqual(Status.ok, try d.enumeration(Status));
    }
}

test "a continued READDIR with a stale verifier is a bad cookie" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    var extra: [16]u8 = undefined;
    std.mem.writeInt(u64, extra[0..8], 2, .big);
    @memset(extra[8..16], 0xff);
    var tail: [8]u8 = undefined;
    std.mem.writeInt(u32, tail[0..4], 4096, .big);
    std.mem.writeInt(u32, tail[4..8], 4096, .big);
    var args: [128]u8 = undefined;
    var d: xdr.Decoder = .init(try f.call(f.nfs.program(), @backingInt(Proc.readdir), handleArgs(&args, root, &(extra ++ tail[4..8].*))));
    try testing.expectEqual(Status.bad_cookie, try d.enumeration(Status));
}

/// Builds arguments: a handle, then XDR items.
const Args = struct {
    buf: [sys.max_path + 4096]u8 = undefined,
    w: Io.Writer = undefined,

    fn start(a: *Args, h: [fh.size]u8) xdr.Encoder {
        a.w = .fixed(&a.buf);
        const e: xdr.Encoder = .init(&a.w);
        e.opaque_(&h) catch unreachable;
        return e;
    }

    fn bytes(a: *Args) []const u8 {
        return a.w.buffered();
    }
};

/// sattr3 setting only the mode, or nothing.
fn sattrMode(e: xdr.Encoder, mode: ?u32) !void {
    try e.boolean(mode != null);
    if (mode) |m| try e.u32_(m);
    for (0..3) |_| try e.boolean(false); // uid, gid, size
    try e.u32_(0); // atime: don't change
    try e.u32_(0); // mtime: don't change
}

fn expectStatus(want: Status, results: []const u8) !xdr.Decoder {
    var d: xdr.Decoder = .init(results);
    try testing.expectEqual(want, try d.enumeration(Status));
    return d;
}

/// The handle from a successful CREATE, MKDIR, SYMLINK, or MKNOD.
fn createdHandle(results: []const u8) ![fh.size]u8 {
    var d = try expectStatus(.ok, results);
    try testing.expect(try d.boolean());
    return (try d.opaque_(64))[0..fh.size].*;
}

test "procedures past COMMIT are PROC_UNAVAIL" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_]u32{ @backingInt(Proc.commit) + 1, 0xffff_ffff }) |proc| {
        const reply = try f.callWhole(f.nfs.program(), proc, "");
        try testing.expectEqual(@backingInt(rpc.AcceptStat.proc_unavail), std.mem.readInt(u32, reply[20..24], .big));
        try testing.expectEqual(24, reply.len);
    }
}

test "a request that can't act as its caller again fails" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    var a: Args = .{};
    const e = a.start(root);
    try e.string("hal");
    // Learning the file system's ID anew pauses, then resumes.
    f.files.volumes.ids.clearRetainingCapacity();
    sys.fail_next_resume = true;
    defer sys.fail_next_resume = false;
    const reply = try f.callWhole(f.nfs.program(), @backingInt(Proc.lookup), a.bytes());
    try testing.expectEqual(@backingInt(rpc.AcceptStat.system_err), std.mem.readInt(u32, reply[20..24], .big));
    try testing.expect(!sys.fail_next_resume);
    try testing.expect(sys.actingAsServer());
    // The next succeeds, from the cache.
    _ = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.lookup), a.bytes()));
}

test "a server that drops root after init serves as itself, not as its callers" {
    // Only this thread drops, by the raw call, keeping root as its saved
    // UID to come back; the C library's would drop every thread for good.
    if (builtin.os.tag != .linux or !sys.isRoot()) return error.SkipZigTest;
    const linux = std.os.linux;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    const keep = std.math.maxInt(u32);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.setresuid(keep, 65534, 0)));
    defer _ = linux.setresuid(keep, 0, keep);
    try testing.expect(!sys.isRoot());
    // Before, `Nfs.root` kept from `init` made it act as its caller,
    // which without root fails: SERVERFAULT.
    try testing.expectEqual(.ok, try f.getattr(root));
    try testing.expect(sys.actingAsServer());
}

test "the start verifier is the real clock's time" {
    const io = testing.io;
    const before = Io.Clock.real.now(io).nanoseconds;
    const verifier = startVerifier(io);
    const after = Io.Clock.real.now(io).nanoseconds;
    const at = std.mem.readInt(i64, &verifier, .big);
    try testing.expect(before <= at and at <= after);
}

test "names too long for the host are NAMETOOLONG, whatever their length" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const nfs = f.nfs.program();
    const root = try f.rootHandle();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "share/hal", .data = "" });
    const hal = (try f.lookup(root, "hal")).ok;
    var a: Args = .{};
    for ([_]usize{ max_name + 1, 2000 }) |len| {
        const long: []const u8 = &@as([2000]u8, @splat('a'));
        const name = long[0..len];

        var e = a.start(root);
        try e.string(name);
        _ = try expectStatus(.nametoolong, try f.call(nfs, @backingInt(Proc.lookup), a.bytes()));
        for ([_]Proc{ .remove, .rmdir }) |proc| {
            e = a.start(root);
            try e.string(name);
            _ = try expectStatus(.nametoolong, try f.call(nfs, @backingInt(proc), a.bytes()));
        }
        e = a.start(root);
        try e.string(name);
        try e.u32_(0);
        try sattrMode(e, 0o640);
        _ = try expectStatus(.nametoolong, try f.call(nfs, @backingInt(Proc.create), a.bytes()));
        e = a.start(root);
        try e.string(name);
        try sattrMode(e, 0o750);
        _ = try expectStatus(.nametoolong, try f.call(nfs, @backingInt(Proc.mkdir), a.bytes()));
        e = a.start(root);
        try e.string(name);
        try sattrMode(e, null);
        try e.string("hal");
        _ = try expectStatus(.nametoolong, try f.call(nfs, @backingInt(Proc.symlink), a.bytes()));
        e = a.start(root);
        try e.string(name);
        try e.u32_(@backingInt(Ftype.fifo));
        try sattrMode(e, 0o640);
        _ = try expectStatus(.nametoolong, try f.call(nfs, @backingInt(Proc.mknod), a.bytes()));
        e = a.start(root);
        try e.string("hal");
        try e.opaque_(&root);
        try e.string(name);
        _ = try expectStatus(.nametoolong, try f.call(nfs, @backingInt(Proc.rename), a.bytes()));
        e = a.start(hal);
        try e.opaque_(&root);
        try e.string(name);
        _ = try expectStatus(.nametoolong, try f.call(nfs, @backingInt(Proc.link), a.bytes()));
    }
}

test "create, write, set attributes, rename, link, and remove" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const nfs = f.nfs.program();
    const root = try f.rootHandle();
    var a: Args = .{};

    // CREATE (UNCHECKED, mode 0640), then WRITE and READ it back.
    var e = a.start(root);
    try e.string("art");
    try e.u32_(0);
    try sattrMode(e, 0o640);
    const art = try createdHandle(try f.call(nfs, @backingInt(Proc.create), a.bytes()));

    e = a.start(art);
    try e.u64_(2);
    try e.u32_(5);
    try e.u32_(0); // UNSTABLE
    try e.opaque_("perihelion");
    var d = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.write), a.bytes()));
    try testing.expect(!try d.boolean()); // no pre-op attributes
    try testing.expect(try d.boolean());
    _ = try d.fixedOpaque(84);
    try testing.expectEqual(5, try d.u32_());
    try testing.expectEqual(0, try d.u32_());
    try testing.expectEqualSlices(u8, "znfsd-t\x00", try d.fixedOpaque(8));

    // DATA_SYNC is answered FILE_SYNC; COMMIT returns the same verifier.
    e = a.start(art);
    try e.u64_(2);
    try e.u32_(5);
    try e.u32_(1);
    try e.opaque_("perihelion");
    d = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.write), a.bytes()));
    _ = try d.fixedOpaque(4 + 4 + 84 + 4);
    try testing.expectEqual(2, try d.u32_());
    e = a.start(art);
    try e.u64_(0);
    try e.u32_(0);
    d = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.commit), a.bytes()));
    _ = try d.fixedOpaque(4 + 24 + 4 + 84);
    try testing.expectEqualSlices(u8, "znfsd-t\x00", try d.fixedOpaque(8));

    var content: [16]u8 = undefined;
    const got = try f.tmp.dir.readFile(testing.io, "share/art", &content);
    try testing.expectEqualSlices(u8, "\x00\x00perih", got);
    var attr: sys.Attr = undefined;
    const art_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/art", .{f.root}, 0);
    defer testing.allocator.free(art_path);
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(art_path, &attr));
    try testing.expectEqual(0o640, attr.mode & 0o777);

    // CREATE GUARDED over it fails; EXCLUSIVE twice with one verifier succeeds.
    e = a.start(root);
    try e.string("art");
    try e.u32_(1);
    try sattrMode(e, null);
    _ = try expectStatus(.exist, try f.call(nfs, @backingInt(Proc.create), a.bytes()));
    for (0..2) |_| {
        e = a.start(root);
        try e.string("once");
        try e.u32_(2);
        try e.fixedOpaque("verifier");
        _ = try createdHandle(try f.call(nfs, @backingInt(Proc.create), a.bytes()));
    }

    // SETATTR: truncate to 3 bytes.
    e = a.start(art);
    for (0..3) |_| try e.boolean(false);
    try e.boolean(true);
    try e.u64_(3);
    try e.u32_(0);
    try e.u32_(0);
    try e.boolean(false); // no guard
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.setattr), a.bytes()));
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(art_path, &attr));
    try testing.expectEqual(3, attr.size);

    // MKDIR, move art into it, then RENAME the directory: art's handle
    // still resolves.
    e = a.start(root);
    try e.string("box");
    try sattrMode(e, 0o750);
    const box = try createdHandle(try f.call(nfs, @backingInt(Proc.mkdir), a.bytes()));
    e = a.start(root);
    try e.string("art");
    try e.opaque_(&box);
    try e.string("art");
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.rename), a.bytes()));
    e = a.start(root);
    try e.string("box");
    try e.opaque_(&root);
    try e.string("crate");
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.rename), a.bytes()));
    e = a.start(art);
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.getattr), a.bytes()));

    // LINK art as hard, SYMLINK soft to it, then REMOVE and RMDIR.
    e = a.start(art);
    try e.opaque_(&root);
    try e.string("hard");
    d = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.link), a.bytes()));
    try testing.expect(try d.boolean());
    e = a.start(root);
    try e.string("soft");
    try sattrMode(e, null);
    try e.string("crate/art");
    _ = try createdHandle(try f.call(nfs, @backingInt(Proc.symlink), a.bytes()));
    var link_buf: [64]u8 = undefined;
    try testing.expectEqualStrings("crate/art", link_buf[0..try f.tmp.dir.readLink(testing.io, "share/soft", &link_buf)]);

    e = a.start(root);
    try e.string("crate");
    _ = try expectStatus(.notempty, try f.call(nfs, @backingInt(Proc.rmdir), a.bytes()));
    e = a.start(root);
    try e.string("crate");
    _ = try expectStatus(.isdir, try f.call(nfs, @backingInt(Proc.remove), a.bytes()));
    for ([_][]const u8{ "hard", "soft" }) |name| {
        e = a.start(root);
        try e.string(name);
        _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.remove), a.bytes()));
    }
    e = a.start(box);
    try e.string("art");
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.remove), a.bytes()));
    e = a.start(root);
    try e.string("crate");
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.rmdir), a.bytes()));
    e = a.start(art);
    _ = try expectStatus(.stale, try f.call(nfs, @backingInt(Proc.getattr), a.bytes()));

    // Names can't reach elsewhere.
    e = a.start(root);
    try e.string("../skynet");
    try e.u32_(0);
    try sattrMode(e, null);
    _ = try expectStatus(.inval, try f.call(nfs, @backingInt(Proc.create), a.bytes()));
    e = a.start(root);
    try e.string("..");
    try sattrMode(e, null);
    _ = try expectStatus(.exist, try f.call(nfs, @backingInt(Proc.mkdir), a.bytes()));
}

/// The inode of `sub`, under the export's root.
fn inodeIn(f: *Fixture, sub: []const u8) !u64 {
    const p = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/{s}", .{ f.root, sub }, 0);
    defer testing.allocator.free(p);
    var a: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(p, &a));
    return a.ino;
}

/// Checks this thread synced the files with inodes `want`, in order, since
/// the last check.
fn expectSynced(want: []const u64) !void {
    try testing.expectEqualSlices(u64, want, sys.sync_log.synced());
    sys.sync_log = .{};
}

test "directory changes reach stable storage before their replies" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const nfs = f.nfs.program();
    const root = try f.rootHandle();
    const dir = (try f.lookup(root, "dir")).ok;
    const share_ino = try inodeIn(&f, ".");
    const dir_ino = try inodeIn(&f, "dir");
    var a: Args = .{};
    sys.sync_log = .{};
    defer sys.sync_log = .{};

    // CREATE flushes the new file, then its directory.
    var e = a.start(root);
    try e.string("art");
    try e.u32_(1); // GUARDED
    try sattrMode(e, null);
    _ = try createdHandle(try f.call(nfs, @backingInt(Proc.create), a.bytes()));
    try expectSynced(&.{ try inodeIn(&f, "art"), share_ino });
    // EXCLUSIVE's retransmission flushes the directory again.
    for (0..2) |i| {
        e = a.start(root);
        try e.string("once");
        try e.u32_(2);
        try e.fixedOpaque("verifier");
        _ = try createdHandle(try f.call(nfs, @backingInt(Proc.create), a.bytes()));
        if (i == 0) try expectSynced(&.{ try inodeIn(&f, "once"), share_ino }) else try expectSynced(&.{share_ino});
    }
    // UNCHECKED over an existing file flushes only its truncation.
    e = a.start(root);
    try e.string("art");
    try e.u32_(0);
    for (0..3) |_| try e.boolean(false); // mode, uid, gid
    try e.boolean(true);
    try e.u64_(0);
    try e.u32_(0);
    try e.u32_(0);
    _ = try createdHandle(try f.call(nfs, @backingInt(Proc.create), a.bytes()));
    try expectSynced(&.{try inodeIn(&f, "art")});

    // MKDIR flushes the new directory, even one its owner can't read.
    e = a.start(root);
    try e.string("box");
    try sattrMode(e, 0);
    _ = try createdHandle(try f.call(nfs, @backingInt(Proc.mkdir), a.bytes()));
    try expectSynced(&.{ try inodeIn(&f, "box"), share_ino });
    var attr: sys.Attr = undefined;
    const box_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/box", .{f.root}, 0);
    defer testing.allocator.free(box_path);
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(box_path, &attr));
    try testing.expectEqual(0, attr.mode & 0o7777);

    // SYMLINK and MKNOD flush the directory alone.
    e = a.start(root);
    try e.string("soft");
    try sattrMode(e, null);
    try e.string("art");
    _ = try createdHandle(try f.call(nfs, @backingInt(Proc.symlink), a.bytes()));
    try expectSynced(&.{share_ino});
    e = a.start(root);
    try e.string("pipe");
    try e.u32_(@backingInt(Ftype.fifo));
    try sattrMode(e, null);
    _ = try createdHandle(try f.call(nfs, @backingInt(Proc.mknod), a.bytes()));
    try expectSynced(&.{share_ino});

    // RENAME flushes one directory, or both when they differ.
    e = a.start(root);
    try e.string("art");
    try e.opaque_(&root);
    try e.string("hal9000");
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.rename), a.bytes()));
    try expectSynced(&.{share_ino});
    e = a.start(root);
    try e.string("hal9000");
    try e.opaque_(&dir);
    try e.string("hal9000");
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.rename), a.bytes()));
    try expectSynced(&.{ share_ino, dir_ino });

    // LINK flushes the new entry's directory.
    e = a.start((try f.lookup(dir, "hal9000")).ok);
    try e.opaque_(&root);
    try e.string("hard");
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.link), a.bytes()));
    try expectSynced(&.{share_ino});

    // REMOVE and RMDIR flush the directory; failures flush nothing.
    for ([_][]const u8{ "hard", "soft", "pipe" }) |name| {
        e = a.start(root);
        try e.string(name);
        _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.remove), a.bytes()));
        try expectSynced(&.{share_ino});
    }
    e = a.start(root);
    try e.string("box");
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.rmdir), a.bytes()));
    try expectSynced(&.{share_ino});
    _ = try expectStatus(.noent, try f.call(nfs, @backingInt(Proc.rmdir), a.bytes()));
    try expectSynced(&.{});

    // A failed sync answers IO, with the directory's wcc data.
    for ([_]Proc{ .remove, .mkdir }) |proc| {
        e = a.start(dir);
        try e.string("hal9000");
        if (proc == .mkdir) try sattrMode(e, null);
        sys.sync_log.fail_next = true;
        var d = try expectStatus(.io, try f.call(nfs, @backingInt(proc), a.bytes()));
        try testing.expect(try d.boolean());
        _ = try d.fixedOpaque(24);
        try testing.expect(try d.boolean());
        try testing.expect(!sys.sync_log.fail_next);
        sys.sync_log = .{};
    }
}

test "attribute changes reach stable storage before their replies" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const nfs = f.nfs.program();
    const root = try f.rootHandle();
    var a: Args = .{};
    sys.sync_log = .{};
    defer sys.sync_log = .{};
    const share_ino = try inodeIn(&f, ".");

    var e = a.start(root);
    try e.string("art");
    try e.u32_(1); // GUARDED
    try sattrMode(e, null);
    const art = try createdHandle(try f.call(nfs, @backingInt(Proc.create), a.bytes()));
    e = a.start(root);
    try e.string("box");
    try sattrMode(e, null);
    const box = try createdHandle(try f.call(nfs, @backingInt(Proc.mkdir), a.bytes()));
    e = a.start(root);
    try e.string("soft");
    try sattrMode(e, null);
    try e.string("art");
    const soft = try createdHandle(try f.call(nfs, @backingInt(Proc.symlink), a.bytes()));
    sys.sync_log = .{};

    // A file's mode, even one its owner can't open, and a directory's,
    // even one its owner can't read, flush the file or directory.
    for ([_]u32{ 0o640, 0 }) |mode| {
        e = a.start(art);
        try sattrMode(e, mode);
        try e.boolean(false); // no guard
        _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.setattr), a.bytes()));
        try expectSynced(&.{try inodeIn(&f, "art")});
    }
    for ([_]u32{ 0o750, 0o300 }) |mode| {
        e = a.start(box);
        try sattrMode(e, mode);
        try e.boolean(false);
        _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.setattr), a.bytes()));
        // Unreadable to a server that isn't root, its file system is,
        // through its directory.
        const unreadable = mode == 0o300 and std.c.geteuid() != 0;
        try expectSynced(&.{if (unreadable) share_ino else try inodeIn(&f, "box")});
    }
    // A link's times flush its file system, through its directory.
    e = a.start(soft);
    for (0..3) |_| try e.boolean(false); // mode, uid, gid
    try e.boolean(false); // size
    try e.u32_(1); // atime: now
    try e.u32_(1); // mtime: now
    try e.boolean(false);
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.setattr), a.bytes()));
    try expectSynced(&.{share_ino});

    // A failed sync answers IO, with wcc data.
    e = a.start(art);
    try sattrMode(e, 0o600);
    try e.boolean(false);
    sys.sync_log.fail_next = true;
    var d = try expectStatus(.io, try f.call(nfs, @backingInt(Proc.setattr), a.bytes()));
    try testing.expect(try d.boolean());
    _ = try d.fixedOpaque(24);
    try testing.expect(try d.boolean());
    try testing.expect(!sys.sync_log.fail_next);
}

test "SETATTR, LINK, and the owner override need only search permission on the directory" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = testing.io;
    const nfs = f.nfs.program();
    try f.tmp.dir.createDirPath(io, "share/x");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "share/x/f", .data = "data" });
    try f.tmp.dir.symLink(io, "f", "share/x/soft", .{});
    const root = try f.rootHandle();
    const x = (try f.lookup(root, "x")).ok;
    const file = (try f.lookup(x, "f")).ok;
    const soft = (try f.lookup(x, "soft")).ok;
    try f.tmp.dir.setFilePermissions(io, "share/x/f", .fromMode(0), .{});
    // Its owner may search x but not list it, as with a 0711 home.
    try f.tmp.dir.setFilePermissions(io, "share/x", .fromMode(0o300), .{});
    defer f.tmp.dir.setFilePermissions(io, "share/x", .fromMode(0o700), .{}) catch {};
    sys.sync_log = .{};
    defer sys.sync_log = .{};

    // The owner writes the file it made unreadable, by the owner override.
    var a: Args = .{};
    var e = a.start(file);
    try e.u64_(0);
    try e.u32_(1);
    try e.enumeration(StableHow.file_sync);
    try e.opaque_("D");
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.write), a.bytes()));
    // SETATTR changes the file's mode, and a link's times, synced.
    e = a.start(file);
    try sattrMode(e, 0o640);
    try e.boolean(false);
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.setattr), a.bytes()));
    e = a.start(soft);
    for (0..4) |_| try e.boolean(false); // mode, uid, gid, size
    try e.u32_(1); // atime: now
    try e.u32_(1); // mtime: now
    try e.boolean(false);
    sys.sync_log = .{};
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.setattr), a.bytes()));
    try testing.expectEqual(1, sys.sync_log.count);
    // LINK of the file into the export root.
    e = a.start(file);
    try e.opaque_(&root);
    try e.string("hard");
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.link), a.bytes()));
}

test "SETATTR and COMMIT sync a program while it runs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // only Linux refuses writers
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // A copy of busybox, which runs as `sleep` by its name.
    const program = std.Io.Dir.cwd().readFileAlloc(io, "/bin/busybox", testing.allocator, .unlimited) catch return error.SkipZigTest;
    defer testing.allocator.free(program);
    try f.tmp.dir.writeFile(io, .{ .sub_path = "share/sleep", .data = program });
    try f.tmp.dir.setFilePermissions(io, "share/sleep", .fromMode(0o755), .{});
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/sleep", .{f.root}, 0);
    defer testing.allocator.free(path);
    var child = try std.process.spawn(io, .{ .argv = &.{ path, "60" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer {
        child.kill(io);
    }
    // Running once it can't be opened for writing.
    for (0..200) |_| {
        var fd: sys.Fd = undefined;
        var a: sys.Attr = undefined;
        const e = sys.openVerified(path, .{ .ACCMODE = .WRONLY }, 0, &fd, &a);
        if (e == .TXTBSY) break;
        if (e == .SUCCESS) sys.closeFd(fd);
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.SkipZigTest;
    const h = (try f.lookup(try f.rootHandle(), "sleep")).ok;
    var a: Args = .{};
    var e = a.start(h);
    try sattrMode(e, 0o750);
    try e.boolean(false);
    _ = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.setattr), a.bytes()));
    e = a.start(h);
    try e.u64_(0);
    try e.u32_(0);
    _ = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.commit), a.bytes()));
}

test "directory changes need only write and search permission on the directory" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = testing.io;
    const nfs = f.nfs.program();
    try f.tmp.dir.createDirPath(io, "share/w");
    if (sys.isRoot()) {
        // Root reads any directory, so act as a caller who can't.
        var buf: [sys.max_path + 1]u8 = undefined;
        for ([_][]const u8{ "", "/w" }) |sub| {
            const z = try std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ f.root, sub }, 0);
            try testing.expectEqual(sys.E.SUCCESS, sys.chownIn(std.c.AT.FDCWD, z, 1000, 1000));
        }
        f.uid = 1000;
        f.gid = 1000;
    }
    const root = try f.rootHandle();
    const w = (try f.lookup(root, "w")).ok;
    // Its owner may add and remove entries but not list them.
    try f.tmp.dir.setFilePermissions(io, "share/w", .fromMode(0o300), .{});
    defer f.tmp.dir.setFilePermissions(io, "share/w", .fromMode(0o700), .{}) catch {};
    sys.sync_log = .{};
    defer sys.sync_log = .{};
    var a: Args = .{};

    var e = a.start(w);
    try e.string("f");
    try e.u32_(0); // UNCHECKED
    try sattrMode(e, 0o644);
    const file = try createdHandle(try f.call(nfs, @backingInt(Proc.create), a.bytes()));
    // The directory's sync went through, as the caller can't open it to read.
    try testing.expect(sys.sync_log.count >= 2);
    e = a.start(w);
    try e.string("d");
    try sattrMode(e, 0o755);
    _ = try createdHandle(try f.call(nfs, @backingInt(Proc.mkdir), a.bytes()));
    e = a.start(w);
    try e.string("s");
    try sattrMode(e, null);
    try e.string("f");
    _ = try createdHandle(try f.call(nfs, @backingInt(Proc.symlink), a.bytes()));
    e = a.start(file);
    try e.opaque_(&w);
    try e.string("h");
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.link), a.bytes()));
    e = a.start(w);
    try e.string("f");
    try e.opaque_(&w);
    try e.string("g");
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.rename), a.bytes()));
    for ([_][]const u8{ "g", "h", "s" }) |name| {
        e = a.start(w);
        try e.string(name);
        _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.remove), a.bytes()));
    }
    sys.sync_log = .{};
    e = a.start(w);
    try e.string("d");
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.rmdir), a.bytes()));
    try testing.expectEqual(1, sys.sync_log.count);
}

test "CREATE UNCHECKED over an existing file applies only the size" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    var a: Args = .{};
    const hal_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/hal", .{f.root}, 0);
    defer testing.allocator.free(hal_path);
    var fd: sys.Fd = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.openSafe(hal_path, .{}, 0, &fd));
    try testing.expectEqual(sys.E.SUCCESS, sys.chmodFd(fd, 0o640));
    sys.closeFd(fd);

    // Mode 0600 and size 3: the mode stays 0640.
    const e = a.start(root);
    try e.string("hal");
    try e.u32_(0);
    try e.boolean(true);
    try e.u32_(0o600);
    try e.boolean(false); // uid
    try e.boolean(false); // gid
    try e.boolean(true);
    try e.u64_(3);
    try e.u32_(0); // atime: don't change
    try e.u32_(0); // mtime: don't change
    const hal = try createdHandle(try f.call(f.nfs.program(), @backingInt(Proc.create), a.bytes()));
    try testing.expectEqualSlices(u8, &(try f.lookup(root, "hal")).ok, &hal);
    var attr: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(hal_path, &attr));
    try testing.expectEqual(0o640, attr.mode & 0o7777);
    try testing.expectEqual(3, attr.size);
}

test "CREATE UNCHECKED truncates only what the caller may write" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    var a: Args = .{};
    // A file only its owner may change, in a directory anyone may change.
    const root_path = try testing.allocator.dupeSentinel(u8, f.root, 0);
    defer testing.allocator.free(root_path);
    const hal_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/hal", .{f.root}, 0);
    defer testing.allocator.free(hal_path);
    for ([_]struct { [:0]const u8, u32 }{ .{ root_path, 0o777 }, .{ hal_path, 0o444 } }) |p| {
        var fd: sys.Fd = undefined;
        try testing.expectEqual(sys.E.SUCCESS, sys.openSafe(p[0], .{}, 0, &fd));
        try testing.expectEqual(sys.E.SUCCESS, sys.chmodFd(fd, p[1]));
        sys.closeFd(fd);
    }
    const hal = (try f.lookup(root, "hal")).ok;
    // Another user; unprivileged, the server is the owner, so only
    // libnfsd's own checks stand in the way.
    f.uid = 4242;
    f.gid = 4242;

    var e = a.start(hal);
    try e.u64_(0);
    try e.u32_(1);
    try e.u32_(2); // FILE_SYNC
    try e.opaque_("x");
    _ = try expectStatus(.acces, try f.call(f.nfs.program(), @backingInt(Proc.write), a.bytes()));

    e = a.start(root);
    try e.string("hal");
    try e.u32_(0); // UNCHECKED
    for (0..3) |_| try e.boolean(false); // mode, uid, gid
    try e.boolean(true);
    try e.u64_(0);
    try e.u32_(0); // atime: don't change
    try e.u32_(0); // mtime: don't change
    _ = try expectStatus(.acces, try f.call(f.nfs.program(), @backingInt(Proc.create), a.bytes()));

    var attr: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(hal_path, &attr));
    try testing.expectEqual(16, attr.size);
}

test "link targets as long as the host allows, and no longer" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const nfs = f.nfs.program();
    const root = try f.rootHandle();
    var a: Args = .{};
    var long: [sys.max_path + 1]u8 = @splat('d');

    // Past the host's limit: NAMETOOLONG, not garbage arguments.
    var e = a.start(root);
    try e.string("far");
    try sattrMode(e, null);
    try e.string(&long);
    _ = try expectStatus(.nametoolong, try f.call(nfs, @backingInt(Proc.symlink), a.bytes()));

    // The longest the host takes reads back whole.
    const target = long[0 .. sys.max_path - 1];
    e = a.start(root);
    try e.string("near");
    try sattrMode(e, null);
    try e.string(target);
    const near = try createdHandle(try f.call(nfs, @backingInt(Proc.symlink), a.bytes()));
    _ = a.start(near);
    var d = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.readlink), a.bytes()));
    _ = try d.fixedOpaque(4 + 84);
    try testing.expectEqualStrings(target, try d.string(sys.max_path));
}

test "maps translate callers and owners" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const me = std.c.getuid();
    const entries = [_]exports.MapEntry{
        .{ .local = .{ .uid = me }, .remote = .{ .uid = 1000 } },
        .{ .local = .{ .uid = 65534 }, .remote = null },
    };
    try f.table.maps.put(testing.allocator, "m", .{ .entries = &entries });
    defer f.table.maps.deinit(testing.allocator);
    f.rules[0].options.map = "m";
    f.uid = 1000;
    const root = try f.rootHandle();
    var a: Args = .{};

    // Client UID 1000 acts as the test user: it may create here, and sees
    // the new file as its own.
    var e = a.start(root);
    try e.string("art");
    try e.u32_(0);
    try sattrMode(e, 0o644);
    var d = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.create), a.bytes()));
    try testing.expect(try d.boolean());
    _ = try d.opaque_(64);
    try testing.expect(try d.boolean());
    _ = try d.fixedOpaque(12); // type, mode, nlink
    try testing.expectEqual(1000, try d.u32_());
    var attr: sys.Attr = undefined;
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/art", .{f.root}, 0);
    defer testing.allocator.free(path);
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(path, &attr));
    try testing.expectEqual(me, attr.uid);

    // An unmapped client acts as the anon, who may not.
    f.uid = 4242;
    e = a.start(root);
    try e.string("skynet");
    try e.u32_(0);
    try sattrMode(e, null);
    _ = try expectStatus(.acces, try f.call(f.nfs.program(), @backingInt(Proc.create), a.bytes()));
}

/// How many attribute sets in `results` show owner 4000:4001.
fn mappedOwners(results: []const u8) usize {
    const want = "\x00\x00\x0f\xa0\x00\x00\x0f\xa1";
    var count: usize = 0;
    var i: usize = 0;
    while (i + want.len <= results.len) : (i += 4) {
        if (std.mem.eql(u8, results[i..][0..want.len], want)) count += 1;
    }
    return count;
}

test "every reply maps owners, failures too" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // The client sees the files' owner, whoever runs the tests, as 4000:4001.
    var root_attr: sys.Attr = undefined;
    var root_buf: [sys.max_path + 1]u8 = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(copyZ(&root_buf, f.root), &root_attr));
    const entries = [_]exports.MapEntry{.{
        .local = .{ .uid = root_attr.uid, .gid = root_attr.gid },
        .remote = .{ .uid = 4000, .gid = 4001 },
    }};
    try f.table.maps.put(testing.allocator, "m", .{ .entries = &entries });
    defer f.table.maps.deinit(testing.allocator);
    f.rules[0].options.map = "m";
    f.uid = 4000;
    f.gid = 4001;
    const nfs = f.nfs.program();
    const root = try f.rootHandle();
    const hal = (try f.lookup(root, "hal")).ok;
    const link = (try f.lookup(root, "link")).ok;
    var a: Args = .{};

    const Case = struct { proc: Proc, sets: usize };
    const check = struct {
        fn run(fx: *Fixture, p: server.Program, c: Case, args: []const u8) !void {
            const got = mappedOwners(try fx.call(p, @backingInt(c.proc), args));
            if (got != c.sets) {
                std.debug.print("{t}: {d} mapped attribute sets, want {d}\n", .{ c.proc, got, c.sets });
                return error.TestUnexpectedResult;
            }
        }
    }.run;

    _ = a.start(root);
    try check(&f, nfs, .{ .proc = .getattr, .sets = 1 }, a.bytes());
    for ([_]struct { [fh.size]u8, []const u8, usize }{
        .{ root, "hal", 2 },
        .{ root, "skynet", 1 }, // missing: the directory's attributes
        .{ hal, "x", 1 }, // not a directory
    }) |l| {
        var e = a.start(l[0]);
        try e.string(l[1]);
        try check(&f, nfs, .{ .proc = .lookup, .sets = l[2] }, a.bytes());
    }
    var e = a.start(hal);
    try e.u32_(0x3f);
    try check(&f, nfs, .{ .proc = .access, .sets = 1 }, a.bytes());
    _ = a.start(link);
    try check(&f, nfs, .{ .proc = .readlink, .sets = 1 }, a.bytes());
    e = a.start(hal);
    try e.u64_(0);
    try e.u32_(4);
    try check(&f, nfs, .{ .proc = .read, .sets = 1 }, a.bytes());
    e = a.start(hal);
    try e.u64_(0);
    try e.u32_(1);
    try e.u32_(0);
    try e.opaque_("I");
    try check(&f, nfs, .{ .proc = .write, .sets = 1 }, a.bytes());
    e = a.start(hal);
    try sattrMode(e, null);
    try e.boolean(false);
    try check(&f, nfs, .{ .proc = .setattr, .sets = 1 }, a.bytes());
    e = a.start(hal);
    try e.u64_(0);
    try e.u32_(0);
    try check(&f, nfs, .{ .proc = .commit, .sets = 1 }, a.bytes());

    // CREATE, then again GUARDED (exists: the directory's wcc).
    for ([_]struct { u32, usize }{ .{ 0, 2 }, .{ 1, 1 } }) |c| {
        e = a.start(root);
        try e.string("art");
        try e.u32_(c[0]);
        try sattrMode(e, null);
        try check(&f, nfs, .{ .proc = .create, .sets = c[1] }, a.bytes());
    }
    e = a.start(root);
    try e.string("box");
    try sattrMode(e, null);
    try check(&f, nfs, .{ .proc = .mkdir, .sets = 2 }, a.bytes());
    e = a.start(root);
    try e.string("soft");
    try sattrMode(e, null);
    try e.string("hal");
    try check(&f, nfs, .{ .proc = .symlink, .sets = 2 }, a.bytes());
    e = a.start(hal);
    try e.opaque_(&root);
    try e.string("hard");
    try check(&f, nfs, .{ .proc = .link, .sets = 2 }, a.bytes());
    e = a.start(root);
    try e.string("art");
    try e.opaque_(&root);
    try e.string("art2");
    try check(&f, nfs, .{ .proc = .rename, .sets = 2 }, a.bytes());
    for ([_]struct { Proc, []const u8 }{ .{ .remove, "skynet" }, .{ .remove, "hard" }, .{ .rmdir, "box" } }) |c| {
        e = a.start(root);
        try e.string(c[1]);
        try check(&f, nfs, .{ .proc = c[0], .sets = 1 }, a.bytes());
    }

    e = a.start(root);
    try e.u64_(0);
    try e.fixedOpaque(&@as([8]u8, @splat(0)));
    try e.u32_(8192);
    try check(&f, nfs, .{ .proc = .readdir, .sets = 1 }, a.bytes());
    e = a.start(root);
    try e.u64_(0);
    try e.fixedOpaque(&@as([8]u8, @splat(0)));
    try e.u32_(8192);
    try e.u32_(32768);
    // The directory, then hal, dir, link, art2, and soft.
    try check(&f, nfs, .{ .proc = .readdirplus, .sets = 6 }, a.bytes());
    for ([_]Proc{ .fsstat, .fsinfo, .pathconf }) |p| {
        _ = a.start(root);
        try check(&f, nfs, .{ .proc = p, .sets = 1 }, a.bytes());
    }
}

test "FSINFO offers 1 MiB transfers, preferring 64 KiB writes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    var a: Args = .{};
    _ = a.start(root);
    var d = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.fsinfo), a.bytes()));
    if (try d.boolean()) _ = try d.fixedOpaque(84);
    try testing.expectEqual(1024 * 1024, try d.u32_()); // rtmax
    try testing.expectEqual(1024 * 1024, try d.u32_()); // rtpref
    try testing.expectEqual(4096, try d.u32_()); // rtmult
    try testing.expectEqual(1024 * 1024, try d.u32_()); // wtmax
    try testing.expectEqual(64 * 1024, try d.u32_()); // wtpref
    try testing.expectEqual(4096, try d.u32_()); // wtmult
    try testing.expectEqual(64 * 1024, try d.u32_()); // dtpref
    try testing.expectEqual(std.math.maxInt(i64), try d.u64_()); // maxfilesize
    try testing.expectEqual(0, try d.u32_()); // time_delta seconds
    try testing.expectEqual(1, try d.u32_()); // nanoseconds
    try testing.expectEqual(0x0001 | 0x0002 | 0x0008 | 0x0010, try d.u32_()); // properties
    try testing.expectEqual(0, d.rest().len);
}

test "fileids stay inodes on the export root's file system, and differ elsewhere" {
    const table: exports.Table = .{};
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var nfs: Nfs = .init(testing.allocator, &table, &files, @splat(0));
    var r: Request = undefined;
    r.n = &nfs;
    r.ctx = .{ .io = testing.io, .from = try .parse("10.1.2.3", 800), .protocol = .tcp };
    r.root_dev = 5;
    try testing.expectEqual(2, try r.fileid(5, 2));
    const b = try r.fileid(6, 2);
    const c = try r.fileid(7, 2);
    try testing.expect(b != 2 and c != 2 and b != c);
    // Distinct inodes on one other file system stay distinct.
    try testing.expect(try r.fileid(6, 3) != b);
    // Folded by the file system's stable ID, once known, not its device.
    try files.volumes.by_dev.put(testing.allocator, 6, 7);
    try testing.expectEqual(c, try r.fileid(6, 2));
    r.root_dev = null;
    try testing.expectEqual(2, try r.fileid(6, 2));
}

test "read-only exports refuse writes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.rules[0].options.read_only = true;
    const root = try f.rootHandle();
    var a: Args = .{};
    var e = a.start(root);
    try e.string("hal");
    _ = try expectStatus(.rofs, try f.call(f.nfs.program(), @backingInt(Proc.remove), a.bytes()));
    const hal = (try f.lookup(root, "hal")).ok;
    e = a.start(hal);
    try e.u64_(0);
    try e.u32_(1);
    try e.u32_(2);
    try e.opaque_("x");
    _ = try expectStatus(.rofs, try f.call(f.nfs.program(), @backingInt(Proc.write), a.bytes()));
}

test "WRITE replies carry post-op attributes but no pre-op ones, written or refused" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    const hal = (try f.lookup(root, "hal")).ok;
    var a: Args = .{};
    for ([_]bool{ false, true }) |read_only| {
        f.rules[0].options.read_only = read_only;
        const e = a.start(hal);
        try e.u64_(0);
        try e.u32_(1);
        try e.u32_(2); // FILE_SYNC
        try e.opaque_("x");
        var d = try expectStatus(if (read_only) .rofs else .ok, try f.call(f.nfs.program(), @backingInt(Proc.write), a.bytes()));
        try testing.expect(!try d.boolean());
        try testing.expect(try d.boolean());
        try testing.expectEqual(@backingInt(Ftype.reg), try d.u32_());
        _ = try d.fixedOpaque(80);
        if (!read_only) try testing.expectEqual(1, try d.u32_());
    }
}

test "access follows mode bits, squashing, and read-only exports" {
    const attr: sys.Attr = .{
        .dev = 1,
        .ino = 2,
        .mode = posix.S.IFREG | 0o640,
        .nlink = 1,
        .uid = 501,
        .gid = 20,
        .rdev = 0,
        .size = 0,
        .blocks = 0,
        .atime = .{ .sec = 0, .nsec = 0 },
        .mtime = .{ .sec = 0, .nsec = 0 },
        .ctime = .{ .sec = 0, .nsec = 0 },
        .gen = 0,
    };
    const owner: Creds = .{ .uid = 501, .gid = 20, .gids = &.{} };
    const member: Creds = .{ .uid = 502, .gid = 99, .gids = &.{20} };
    const other: Creds = .{ .uid = 666, .gid = 666, .gids = &.{} };
    const root: Creds = .{ .uid = 0, .gid = 0, .gids = &.{} };
    try testing.expect(owner.allows(attr, 6));
    try testing.expect(member.allows(attr, 4) and !member.allows(attr, 2));
    try testing.expect(!other.allows(attr, 4));
    try testing.expect(root.allows(attr, 6) and !root.allows(attr, 1));
}

/// Calls RENAME, or LINK when `from` is a file's handle and `from_name`
/// null, and returns its status.
fn moveStatus(f: *Fixture, proc: Proc, from: [fh.size]u8, from_name: ?[]const u8, to: [fh.size]u8, to_name: []const u8) !Status {
    var a: Args = .{};
    const e = a.start(from);
    if (from_name) |n| try e.string(n);
    try e.opaque_(&to);
    try e.string(to_name);
    var d: xdr.Decoder = .init(try f.call(f.nfs.program(), @backingInt(proc), a.bytes()));
    return d.enumeration(Status);
}

fn mntStatus(f: *Fixture, path: []const u8) !Status {
    var args: [sys.max_path + 8]u8 = undefined;
    var w: Io.Writer = .fixed(&args);
    try xdr.Encoder.init(&w).string(path);
    var d: xdr.Decoder = .init(try f.call(f.mount.program(), 1, w.buffered()));
    return d.enumeration(Status);
}

test "export roots can't be renamed, removed, or replaced from a parent export" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(io, "share/secret");
    try f.tmp.dir.createDirPath(io, "share/outer/inner");
    try f.tmp.dir.createDirPath(io, "share/spare");
    var paths: [3][]u8 = undefined;
    for (&paths, [_][]const u8{ "secret", "outer/inner", "ghost" }) |*p, name| {
        p.* = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ f.root, name });
    }
    defer for (paths) |p| testing.allocator.free(p);
    const options = f.rules[0].options;
    var rules = [_]exports.Rule{
        .{ .path = f.root, .client = .any, .options = options },
        .{ .path = paths[0], .client = try .parse("10.9.9.9"), .options = options },
        .{ .path = paths[1], .client = try .parse("10.9.9.9"), .options = options },
        // An export whose root doesn't exist yet.
        .{ .path = paths[2], .client = try .parse("10.9.9.9"), .options = options },
    };
    f.table = .{ .rules = &rules };
    const root = try f.rootHandle();
    const outer = (try f.lookup(root, "outer")).ok;
    const hal = (try f.lookup(root, "hal")).ok;

    try testing.expectEqual(Status.acces, try moveStatus(&f, .rename, root, "secret", root, "open"));
    try testing.expectEqual(Status.acces, try moveStatus(&f, .rename, root, "outer", root, "moved"));
    try testing.expectEqual(Status.acces, try moveStatus(&f, .rename, root, "spare", root, "secret"));
    try testing.expectEqual(Status.acces, try moveStatus(&f, .rename, root, "spare", root, "ghost"));
    try testing.expectEqual(Status.acces, try moveStatus(&f, .link, hal, null, root, "ghost"));
    var a: Args = .{};
    const e = a.start(outer);
    try e.string("inner");
    _ = try expectStatus(.acces, try f.call(f.nfs.program(), @backingInt(Proc.rmdir), a.bytes()));

    // A case-insensitive file system takes another spelling for the root.
    const root_z = try testing.allocator.dupeSentinel(u8, f.root, 0);
    defer testing.allocator.free(root_z);
    const folds = !sys.caseSensitive(root_z);
    try testing.expectEqual(if (folds) Status.acces else .noent, try moveStatus(&f, .rename, root, "SECRET", root, "open"));

    // Everything else still moves.
    try testing.expectEqual(Status.ok, try moveStatus(&f, .rename, root, "spare", root, "spared"));
    try testing.expectEqual(Status.ok, try moveStatus(&f, .link, hal, null, root, "hard"));
}

test "case-variant names reach a nested export only under its rule" {
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(io, "share/secret");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "share/secret/plans", .data = "skynet" });
    const root_z = try testing.allocator.dupeSentinel(u8, f.root, 0);
    defer testing.allocator.free(root_z);
    const folds = !sys.caseSensitive(root_z);
    // Where names fold, the rule spells the root otherwise than the disk.
    const secret = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ f.root, if (folds) "SECRET" else "secret" });
    defer testing.allocator.free(secret);
    const options = f.rules[0].options;
    var rules = [_]exports.Rule{
        .{ .path = f.root, .client = try .parse("10.1.0.0/16"), .options = options },
        .{ .path = secret, .client = try .parse("10.9.9.9"), .options = options },
    };
    f.table = .{ .rules = &rules };
    const root = try f.rootHandle();

    // LOOKUP, by either spelling.
    for ([_][]const u8{ "secret", "SECRET", "Secret" }) |name| {
        switch (try f.lookup(root, name)) {
            .ok => |h| {
                const plans = try f.lookup(h, "plans");
                try testing.expect(plans == .err and plans.err == .acces);
            },
            .err => |s| {
                try testing.expect(!folds);
                try testing.expectEqual(Status.noent, s);
            },
        }
    }

    // READDIRPLUS, whose names are the disk's.
    var a: Args = .{};
    var e = a.start(root);
    try e.u64_(0);
    try e.fixedOpaque(&@as([8]u8, @splat(0)));
    try e.u32_(8192);
    try e.u32_(8192);
    var d = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.readdirplus), a.bytes()));
    _ = try d.boolean();
    _ = try d.fixedOpaque(84);
    _ = try d.fixedOpaque(8);
    var seen = false;
    while (try d.boolean()) {
        _ = try d.u64_();
        const name = try d.string(max_name);
        _ = try d.u64_();
        if (try d.boolean()) _ = try d.fixedOpaque(84);
        if (!try d.boolean()) continue;
        const h = (try d.opaque_(64))[0..fh.size].*;
        if (!std.mem.eql(u8, name, "secret")) continue;
        seen = true;
        var args: [128]u8 = undefined;
        // Its own export's rule refuses 10.1.2.3.
        _ = try expectStatus(.acces, try f.call(f.nfs.program(), @backingInt(Proc.getattr), handleArgs(&args, h, "")));
    }
    try testing.expect(seen);

    // MNT, by the disk's spelling.
    const on_disk = try std.fmt.allocPrint(testing.allocator, "{s}/secret", .{f.root});
    defer testing.allocator.free(on_disk);
    try testing.expectEqual(Status.acces, try mntStatus(&f, on_disk));
    f.from = try .parse("10.9.9.9", 800);
    try testing.expectEqual(Status.ok, try mntStatus(&f, on_disk));
}

test "RENAME's and LINK's second handle is found as the server, then refused as the caller" {
    if (!sys.isRoot()) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = testing.io;
    try f.tmp.dir.createDirPath(io, "share/p/x");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "share/mine", .data = "" });
    var buf: [sys.max_path + 1]u8 = undefined;
    for ([_][]const u8{ "", "/p", "/p/x", "/mine" }) |s| {
        const z = try std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ f.root, s }, 0);
        try testing.expectEqual(sys.E.SUCCESS, sys.chownIn(std.c.AT.FDCWD, z, 1000, 1000));
    }
    const root = try f.rootHandle();
    const x = (try f.lookup((try f.lookup(root, "p")).ok, "x")).ok;
    // The caller can't pass through p to reach x.
    try f.tmp.dir.setFilePermissions(io, "share/p", .fromMode(0), .{});
    f.uid = 1000;
    f.gid = 1000;
    const nfs = f.nfs.program();
    var a: Args = .{};
    var e = a.start(root);
    try e.string("mine");
    try e.opaque_(&x);
    try e.string("mine");
    _ = try expectStatus(.acces, try f.call(nfs, @backingInt(Proc.rename), a.bytes()));
    const mine = (try f.lookup(root, "mine")).ok;
    e = a.start(mine);
    try e.opaque_(&x);
    try e.string("again");
    _ = try expectStatus(.acces, try f.call(nfs, @backingInt(Proc.link), a.bytes()));
}

test "a handle made up for a case-variant nested export's file finds it only under its rule" {
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest; // found by inode alone
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(io, "share/secret");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "share/secret/plans", .data = "skynet" });
    const root_z = try testing.allocator.dupeSentinel(u8, f.root, 0);
    defer testing.allocator.free(root_z);
    if (sys.caseSensitive(root_z)) return error.SkipZigTest;
    const secret = try std.fmt.allocPrint(testing.allocator, "{s}/SECRET", .{f.root});
    defer testing.allocator.free(secret);
    const options = f.rules[0].options;
    var rules = [_]exports.Rule{
        .{ .path = f.root, .client = try .parse("10.1.0.0/16"), .options = options },
        .{ .path = secret, .client = try .parse("10.9.9.9"), .options = options },
    };
    f.table = .{ .rules = &rules };
    // The parent export's ID and the volume's, from a handle it gave, with
    // the inode of a file in the nested export, whose generation is 0.
    var h = try fh.Handle.decode(&(try f.lookup(try f.rootHandle(), "hal")).ok);
    const plans = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/secret/plans", .{f.root}, 0);
    defer testing.allocator.free(plans);
    var attr: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(plans, &attr));
    h.inode = attr.ino;
    h.generation = 0;
    try testing.expectEqual(Status.stale, try f.getattr(h.encode()));
}

/// Whether this server finds files by handle through the kernel: always on
/// macOS (`fsgetpath`), on Linux with `CAP_DAC_READ_SEARCH`.
fn kernelResolves() bool {
    if (builtin.os.tag.isDarwin()) return true;
    if (builtin.os.tag != .linux) return false;
    const caps = sys.effectiveCapabilities() catch return false;
    return caps & (1 << 2) != 0;
}

/// A server restarted: the same exports, nothing cached.
const Restarted = struct {
    files: Files,
    nfs: Nfs,

    fn init(r: *Restarted, f: *Fixture) void {
        r.files = .init(testing.allocator);
        r.nfs = .init(testing.allocator, &f.table, &r.files, "znfsd-r\x00".*);
    }

    fn getattr(r: *Restarted, f: *Fixture, h: [fh.size]u8) !Status {
        var args: [128]u8 = undefined;
        var d: xdr.Decoder = .init(try f.call(r.nfs.program(), @backingInt(Proc.getattr), handleArgs(&args, h, "")));
        return d.enumeration(Status);
    }
};

/// Drops the kernel's caches of names and inodes, where it may (Linux, as
/// root with `/proc/sys` writable), so files found by handle come back
/// without their directories unless the handle carries them.
fn dropCaches() bool {
    if (builtin.os.tag != .linux) return false;
    const fd = std.c.open("/proc/sys/vm/drop_caches", .{ .ACCMODE = .WRONLY, .CLOEXEC = true });
    if (fd < 0) return false;
    defer sys.closeFd(fd);
    std.c.sync();
    return std.c.write(fd, "2", 1) == 1;
}

test "handles outlive the server, and changes made on it, but not their files" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = testing.io;
    const dir = (try f.lookup(try f.rootHandle(), "dir")).ok;
    const art = (try f.lookup(dir, "art")).ok;
    const kernel = kernelResolves();
    const found: Status = if (kernel) .ok else .stale;

    var r: Restarted = undefined;
    r.init(&f);
    defer r.files.deinit();
    try testing.expectEqual(found, try r.getattr(&f, art));
    try testing.expectEqual(found, try r.getattr(&f, dir));
    if (dropCaches()) {
        // Found through its directory, which its kernel handle carries.
        var again: Restarted = undefined;
        again.init(&f);
        defer again.files.deinit();
        try testing.expectEqual(found, try again.getattr(&f, art));
    }

    // Moved on the server into another directory: found where it went, by
    // a server that knew where it was, and one that didn't.
    try f.tmp.dir.rename("share/dir/art", f.tmp.dir, "share/art", io);
    try testing.expectEqual(found, try r.getattr(&f, art));
    try testing.expectEqual(found, try f.getattr(art));
    var fresh: Restarted = undefined;
    fresh.init(&f);
    defer fresh.files.deinit();
    try testing.expectEqual(found, try fresh.getattr(&f, art));
    if (dropCaches()) {
        // Gone from the kernel's caches, a file is found only through the
        // directory its kernel handle names, which it has left.
        var cold: Restarted = undefined;
        cold.init(&f);
        defer cold.files.deinit();
        try testing.expectEqual(Status.stale, try cold.getattr(&f, art));
        // A server that knew where it went still finds it.
        try testing.expectEqual(Status.ok, try f.getattr(art));
    }

    // Removed, then remade: another file, whatever its inode number.
    try f.tmp.dir.deleteFile(io, "share/art");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "share/art", .data = "" });
    try testing.expectEqual(Status.stale, try r.getattr(&f, art));
    try testing.expectEqual(Status.stale, try f.getattr(art));
}

test "handles to files on a file system mounted in an export outlive the server" {
    if (builtin.os.tag != .linux or !kernelResolves()) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = testing.io;
    var buf: [sys.max_path + 1]u8 = undefined;
    const point = try std.fmt.bufPrintSentinel(&buf, "{s}/dir", .{f.root}, 0);
    const linux = std.os.linux;
    if (linux.errno(linux.mount("none", point, "tmpfs", 0, 0)) != .SUCCESS) return error.SkipZigTest;
    defer _ = linux.umount2(point, linux.MNT.DETACH);
    try f.tmp.dir.writeFile(io, .{ .sub_path = "share/dir/hal", .data = "9000" });
    const dir = (try f.lookup(try f.rootHandle(), "dir")).ok;
    const hal = (try f.lookup(dir, "hal")).ok;
    try testing.expect(!std.mem.eql(u8, dir[8..16], (try f.lookup(try f.rootHandle(), "hal")).ok[8..16]));

    var r: Restarted = undefined;
    r.init(&f);
    defer r.files.deinit();
    try testing.expectEqual(Status.ok, try r.getattr(&f, hal));
    try testing.expectEqual(Status.ok, try r.getattr(&f, dir));
}

test "a connection the embedder accepted carries MOUNT and NFS" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "share");
    var buf: [sys.max_path]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = try std.fmt.allocPrint(testing.allocator, "{s}/share", .{buf[0..n]});
    defer testing.allocator.free(root);
    const rules = [_]exports.Rule{.{ .path = root, .client = .any, .options = .{ .squash = .none } }};
    const table: exports.Table = .{ .rules = &rules };
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var mounter: mount.Mount = .init(testing.allocator, &table, &files);
    defer mounter.deinit();
    var nfs: Nfs = .init(testing.allocator, &table, &files, "znfsd-t\x00".*);

    const programs = [_]server.Program{ mounter.program(), nfs.program() };
    var fds: [2]std.c.fd_t = undefined;
    try testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
    var pair: [2]net.Stream = undefined;
    for (&pair, fds) |*s, fd| s.* = .{ .socket = .{ .handle = fd, .address = .{ .ip4 = .unspecified(0) } } };
    defer pair[1].close(io);
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, server.serveConnection, .{ io, testing.allocator, &programs, pair[0], .{} });

    var cred_buf: [64]u8 = undefined;
    var cw: Io.Writer = .fixed(&cred_buf);
    const auth: rpc.AuthSys = .{ .stamp = 0, .machine_name = "perihelion", .uid = std.c.getuid(), .gid = std.c.getgid() };
    try auth.encode(.init(&cw));
    var write_buf: [1024]u8 = undefined;
    var writer = pair[1].writer(io, &write_buf);
    var read_buf: [1024]u8 = undefined;
    var reader = pair[1].reader(io, &read_buf);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(testing.allocator);
    var args_buf: [sys.max_path + 8]u8 = undefined;

    // MNT, then GETATTR on the handle it returns, over the one connection.
    var aw: Io.Writer = .fixed(&args_buf);
    try xdr.Encoder.init(&aw).string(root);
    try sendTestCall(&writer.interface, 1, mount.prog, 1, cw.buffered(), aw.buffered());
    try rpc.record.read(&reader.interface, testing.allocator, &reply, 4096);
    var d: xdr.Decoder = .init(reply.items[24..]);
    try testing.expectEqual(0, try d.u32_());
    const handle = try d.opaque_(64);

    aw = .fixed(&args_buf);
    try xdr.Encoder.init(&aw).opaque_(handle);
    try sendTestCall(&writer.interface, 2, prog, 1, cw.buffered(), aw.buffered());
    try rpc.record.read(&reader.interface, testing.allocator, &reply, 4096);
    try testing.expectEqual(2, std.mem.readInt(u32, reply.items[0..4], .big));
    try testing.expectEqual(0, std.mem.readInt(u32, reply.items[20..24], .big));
    d = .init(reply.items[24..]);
    try testing.expectEqual(0, try d.u32_()); // NFS3_OK
    try testing.expectEqual(2, try d.u32_()); // NF3DIR
}

fn sendTestCall(w: *Io.Writer, xid: u32, program: u32, proc: u32, cred: []const u8, args: []const u8) !void {
    var buf: [2048]u8 = undefined;
    var cw: Io.Writer = .fixed(&buf);
    const call: rpc.Call = .{ .xid = xid, .prog = program, .vers = 3, .proc = proc, .cred = .{ .flavor = .sys, .body = cred }, .verf = .none, .args = args };
    try call.encode(.init(&cw));
    try rpc.record.write(w, cw.buffered());
    try w.flush();
}
