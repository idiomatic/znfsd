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
/// clusters run short (docs/reference.md, Protocol, Limit: "macOS
/// clients write slowly"), so 64 KiB steers it clear.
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

/// What READ, WRITE, and truncation answer for a file that isn't regular;
/// null for one that is.
fn notRegular(mode: u32) ?Status {
    return switch (ftype(mode)) {
        .reg => null,
        .dir => .isdir,
        else => .inval,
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

/// Which callers a procedure answers, by the rule covering its file: any
/// caller the host rule admits, readers (writers too), or writers.
pub const Class = enum { any, reader, writer };

pub fn classOf(proc: Proc) Class {
    return switch (proc) {
        .null, .getattr, .access, .fsinfo, .fsstat, .pathconf => .any,
        .lookup, .read, .readlink, .readdir, .readdirplus => .reader,
        .setattr, .write, .create, .mkdir, .symlink, .mknod, .remove, .rmdir, .rename, .link, .commit => .writer,
    };
}

extern "c" fn getgroups(size: c_int, list: [*]u32) c_int;

/// This process's own identity, as the OS checks its file access, for
/// ACCESS's answers.
const Daemon = struct {
    uid: u32,
    gid: u32,
    gids_buf: [max_gids]u32,
    n: usize,

    /// Groups past these count as not held, so ACCESS may deny what the
    /// OS would allow; the operation itself is the OS's to check.
    const max_gids = 64;

    fn now() Daemon {
        var daemon: Daemon = .{ .uid = std.c.geteuid(), .gid = std.c.getegid(), .gids_buf = undefined, .n = 0 };
        const n = getgroups(max_gids, &daemon.gids_buf);
        daemon.n = if (n > 0) @intCast(n) else 0;
        return daemon;
    }

    /// Whether this process has all of `want` (bits 4, 2, 1 for read,
    /// write, execute) on a file with `attr`.
    fn allows(daemon: *const Daemon, attr: sys.Attr, want: u32) bool {
        if (daemon.uid == 0) {
            // Root may execute only what someone may.
            return want & 1 == 0 or attr.mode & 0o111 != 0 or ftype(attr.mode) == .dir;
        }
        const bits = if (attr.uid == daemon.uid)
            attr.mode >> 6
        else if (attr.gid == daemon.gid or std.mem.indexOfScalar(u32, daemon.gids_buf[0..daemon.n], attr.gid) != null)
            attr.mode >> 3
        else
            attr.mode;
        return bits & want == want;
    }
};

/// ACCESS's bits for the client UID `uid` under `options`, on a file with
/// `attr`: READ, LOOKUP, and EXECUTE for readers, and MODIFY, EXTEND, and
/// DELETE too for writers, each only as the daemon's own access allows, a
/// writer's owner override included; nothing for other callers.
fn accessFor(options: exports.Options, uid: u32, attr: sys.Attr, daemon: *const Daemon) u32 {
    if (!options.mayRead(uid)) return 0;
    const writer = options.mayWrite(uid);
    // The daemon opens a regular file it owns whatever the mode, for
    // writers, as READ and WRITE allow.
    const overrides = writer and ftype(attr.mode) == .reg and attr.uid == daemon.uid;
    const can_read = overrides or daemon.allows(attr, 4);
    const can_write = writer and (overrides or daemon.allows(attr, 2));
    const can_exec = daemon.allows(attr, 1);
    var granted: u32 = 0;
    if (can_read) granted |= Access.read;
    if (ftype(attr.mode) == .dir) {
        if (can_exec) granted |= Access.lookup;
        if (can_write) granted |= Access.modify | Access.extend | Access.delete;
    } else {
        if (can_write) granted |= Access.modify | Access.extend;
        if (can_exec) granted |= Access.execute;
    }
    return granted;
}

/// The UID and GID AUTH_NONE callers are taken as: `nobody`'s, as Linux's
/// nfsd maps them to its anonymous user (`anonuid`, 65534 by default).
pub const anonymous_id: u32 = 65534;

/// An AUTH_NONE caller, as an AUTH_SYS one.
const anonymous: rpc.AuthSys = .{ .stamp = 0, .machine_name = "", .uid = anonymous_id, .gid = anonymous_id };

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
    /// Changes whenever the server restarts, so clients know to resend
    /// unstable writes not yet committed.
    verifier: [8]u8,

    pub fn init(gpa: std.mem.Allocator, table: *const exports.Table, files: *Files, verifier: [8]u8) Nfs {
        return .{ .gpa = gpa, .table = table, .files = files, .verifier = verifier };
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

    fn handle(ptr: *anyopaque, ctx: server.Context, call: rpc.Call, results: *Io.Writer) rpc.Reply {
        const n: *Nfs = @ptrCast(@alignCast(ptr));
        // RFC 5531 §9: a procedure the program lacks is PROC_UNAVAIL.
        const proc = std.enums.fromInt(Proc, call.proc) orelse return .proc_unavail;
        if (proc == .null) return .success;
        const auth: rpc.AuthSys = switch (call.cred.flavor) {
            .sys => rpc.AuthSys.decode(call.cred.body) catch return .{ .auth_error = .badcred },
            // RFC 5531 §10.1: AUTH_NONE's body is empty.
            .none => if (call.cred.body.len == 0) anonymous else return .{ .auth_error = .badcred },
            // Nothing else can be checked.
            else => return .{ .auth_error = .tooweak },
        };
        var r: Request = .{
            .n = n,
            .table = @atomicLoad(*const exports.Table, &n.table, .acquire),
            .ctx = ctx,
            .auth = auth,
            .d = .init(call.args),
            .e = .init(results),
            .results = results,
            .class = classOf(proc),
        };
        r.dispatch(proc) catch |err| return switch (err) {
            error.Truncated, error.TooLong, error.Invalid => .garbage_args,
            error.WriteFailed, error.OutOfMemory, error.Canceled => .system_err,
        };
        return .success;
    }
};

/// A file found from a handle: where it is, what it is, and the rule
/// covering it.
const FindResult = union(enum) { found: Found, failed: Status };

const Found = struct {
    handle: fh.Handle,
    path: [:0]const u8,
    attr: sys.Attr,
    match: exports.Table.Match,
};

const Error = xdr.DecodeError || Io.Writer.Error || std.mem.Allocator.Error || Io.Cancelable;

const Request = struct {
    n: *Nfs,
    /// The export table when the request arrived.
    table: *const exports.Table,
    ctx: server.Context,
    auth: rpc.AuthSys,
    d: xdr.Decoder,
    e: xdr.Encoder,
    results: *Io.Writer,
    path_buf: [sys.max_path + 1]u8 = undefined,
    /// Which callers its procedure answers; `find` checks each file's rule.
    class: Class,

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

    fn postOp(r: *Request, a: ?sys.Attr) Error!void {
        try postOpAttr(r.e, a);
    }

    fn wccData(r: *Request, pre: ?sys.Attr, post: ?sys.Attr) Error!void {
        try wcc(r.e, pre, post);
    }

    fn status(r: *Request, s: Status) Error!void {
        try r.e.enumeration(s);
    }

    fn emptyWcc(r: *Request) Error!void {
        try r.e.boolean(false);
        try r.e.boolean(false);
    }

    /// Decodes a handle and finds its file, keeping its path in `buf`, or
    /// returns the status to report.
    fn find(r: *Request, buf: *[sys.max_path + 1]u8) Error!FindResult {
        const bytes = try r.d.opaque_(max_handle);
        // Hosts no rule covers learn nothing of handles, and cost no lookups.
        if (!r.table.admits(r.ctx.peer())) return .{ .failed = .acces };
        const h = fh.Handle.decode(bytes) catch return .{ .failed = .badhandle };
        // The handle's export must admit the caller before anything is
        // resolved, so whether its file exists (ACCES or STALE) tells
        // nothing to callers its rule refuses. One not admitting the
        // caller's host answers as one naming no export, as export IDs
        // hash paths, which would confirm guessed ones; a host its rule
        // covers is told it's exported by EXPORT anyway.
        const export_root = r.table.exportWithId(h.export_id) orelse return .{ .failed = .stale };
        const rule = r.table.match(export_root, r.ctx.peer()) orelse
            return .{ .failed = if (r.table.matchHost(export_root, r.ctx.peer()) != null) .acces else .stale };
        if (!r.allows(rule.rule)) return .{ .failed = .acces };
        var attr: sys.Attr = undefined;
        const path = r.n.files.resolve(r.ctx.io, h, r.table, buf, &attr) catch |err| switch (err) {
            error.Stale => return .{ .failed = .stale },
            error.Canceled => |e| return e,
        };
        // A path now in another export (moved on the server) isn't where
        // the handle was given; its rules aren't the handle's. The
        // handle's export admits the caller, so no match means another.
        // The same export has the same rule, which allowed the caller.
        const match = r.table.match(path, r.ctx.peer()) orelse return .{ .failed = .stale };
        if (!std.mem.eql(u8, match.path, export_root)) return .{ .failed = .stale };
        return .{ .found = .{ .handle = h, .path = path, .attr = attr, .match = match } };
    }

    /// Whether the rule for the caller's host in the export holding `path`
    /// admits the caller's UID for the procedure's class.
    fn admits(r: *const Request, path: []const u8) bool {
        const match = r.table.match(path, r.ctx.peer()) orelse return false;
        return r.allows(match.rule);
    }

    /// Whether `rule`'s UID lists admit the caller, by the procedure's class.
    fn allows(r: *const Request, rule: *const exports.Rule) bool {
        return switch (r.class) {
            .any => true,
            .reader => rule.options.mayRead(r.auth.uid),
            .writer => rule.options.mayWrite(r.auth.uid),
        };
    }

    fn getattr(r: *Request) Error!void {
        const f = switch (try r.find(&r.path_buf)) {
            .found => |f| f,
            .failed => |s| return r.status(s),
        };
        try r.status(.ok);
        try fattr(r.e, f.attr);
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
            break :parent sys.toZ(&target_buf, parent).?;
        } else join(&target_buf, dir.path, name) orelse return fail(r, .nametoolong, dir.attr);

        var attr: sys.Attr = undefined;
        var parent: sys.Parent = undefined;
        var e = parent.open(target);
        if (e != .SUCCESS) return fail(r, .fromErrno(e), dir.attr);
        defer sys.closeFd(parent.fd);
        e = sys.statAt(parent.fd, parent.name, &attr);
        if (e != .SUCCESS) return fail(r, .fromErrno(e), dir.attr);
        const root = if (dot) null else r.table.rootAt(name, attr);
        // A mount point of another file system, but an export's root: the
        // export covers its root's alone, as Linux's does without crossmnt.
        // A nested export's root is reached only under its own rule.
        const reachable = if (root) |p| r.admits(p) else files_.sameFileSystem(dir.attr, attr);
        if (!reachable) return fail(r, .acces, dir.attr);
        const h = try r.n.files.handleAt(r.ctx.io, exportId(root orelse dir.match.path), parent.fd, parent.name, attr);
        if (root) |p| target = sys.toZ(&target_buf, p).?;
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
        try r.status(.ok);
        try r.postOp(f.attr);
        try r.e.u32_(accessFor(f.match.rule.options, r.auth.uid, f.attr, &Daemon.now()) & wanted);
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
        if (notRegular(f.attr.mode)) |s| {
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
        // The owner override changes the mode, briefly: for writers only.
        var e = if (f.match.rule.options.mayWrite(r.auth.uid))
            try sys.openOwned(r.ctx.io, f.path, .{}, f.handle.inode, &fd, &now)
        else
            sys.openVerified(f.path, .{}, f.handle.inode, &fd, &now);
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
        var entries: std.ArrayList(files_.Entry) = .empty;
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
            const statted = joined != null and sys.statAt(l.fd, entry.name, &attr) == .SUCCESS;
            const root = if (statted) r.table.rootAt(entry.name, attr) else null;
            // An entry LOOKUP would refuse (a mount point of another file
            // system, but an export's root its rule admits the caller to) is
            // listed as one it can't reach.
            const reachable = statted and (if (root) |p| r.admits(p) else files_.sameFileSystem(l.dir.attr, attr));
            if (reachable) {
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
            try r.e.u64_(e.ino);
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
        const st = try r.applySattr(f, s, guard);
        var post: sys.Attr = undefined;
        const have_post = sys.lstatSafe(f.path, &post) == .SUCCESS;
        try r.status(st);
        try r.wccData(f.attr, if (have_post) post else null);
    }

    /// Checks and applies `s` to `f`'s file, as the daemon: the OS checks
    /// its own access. An owner or group other than the file's goes to the
    /// OS, which allows root any and others only a group of their own,
    /// else PERM; the file's own is nothing to do, so `cp -p` works where
    /// they match and clears no set-ID bit.
    fn applySattr(r: *Request, f: Found, s: Sattr, guard: ?sys.Timespec) Io.Cancelable!Status {
        if (guard) |g| if (g.sec != f.attr.ctime.sec or g.nsec != f.attr.ctime.nsec) return .not_sync;
        const uid: ?u32 = if (s.uid) |u| (if (u != f.attr.uid) u else null) else null;
        const gid: ?u32 = if (s.gid) |g| (if (g != f.attr.gid) g else null) else null;
        const owners = uid != null or gid != null;
        if (s.size != null) if (notRegular(f.attr.mode)) |st| return st;

        const kind = ftype(f.attr.mode);
        const more = owners or s.mode != null or s.atime != .omit or s.mtime != .omit;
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
            if (e == .SUCCESS and !more) e = syncChange(fd);
            if (e != .SUCCESS) return .fromErrno(e);
        }
        if (!more) return .ok;
        var parent: sys.Parent = undefined;
        const pe = openParent(f, &parent);
        if (pe != .ok) return pe;
        defer sys.closeFd(parent.fd);
        // Before the mode, which a change of owner may clear set-ID bits of.
        if (owners) {
            const e = sys.chownIn(parent.fd, parent.name, uid, gid);
            if (e != .SUCCESS) return .fromErrno(e);
        }
        if (s.mode) |mode| if (kind != .lnk) {
            const e = try sys.chmodInOrdered(r.ctx.io, parent.fd, parent.name, f.handle.inode, f.match.rule.options.clientMode(mode));
            if (e != .SUCCESS) return .fromErrno(e);
        };
        if (s.atime != .omit or s.mtime != .omit) {
            const e = sys.setTimesIn(parent.fd, parent.name, s.atime, s.mtime);
            if (e != .SUCCESS) return .fromErrno(e);
        }
        // RFC 1813 §4.7: the change reaches storage before the reply, as
        // Linux's server's `commit_metadata` does.
        return if (try syncChanged(r.ctx.io, f, kind, parent.fd) == .SUCCESS) .ok else .io;
    }

    /// Flushes `f`'s changed attributes to stable storage. A file is opened
    /// as COMMIT opens it, the owner override included (SETATTR's callers
    /// are writers). What can't be opened (links, devices, and FIFOs,
    /// unsafe to open, or what the daemon can't read) is flushed through
    /// `parent`'s file system.
    fn syncChanged(io: Io, f: Found, kind: Ftype, parent: sys.Fd) Io.Cancelable!sys.E {
        var fd: sys.Fd = undefined;
        var now: sys.Attr = undefined;
        var e: sys.E = undefined;
        switch (kind) {
            .reg => {
                e = try sys.openOwned(io, f.path, .{ .ACCMODE = .WRONLY }, f.handle.inode, &fd, &now);
                // A program running (`TXTBSY`) can't be opened for writing.
                if (e == .ACCES or e == .TXTBSY) e = try sys.openOwned(io, f.path, .{}, f.handle.inode, &fd, &now);
            },
            .dir => e = sys.openVerified(f.path, .{ .DIRECTORY = true }, f.handle.inode, &fd, &now),
            else => return sys.syncFileSystem(parent),
        }
        if (e == .ACCES or e == .PERM) return sys.syncFileSystem(parent);
        if (e != .SUCCESS) return e;
        defer sys.closeFd(fd);
        return sys.sync(fd);
    }

    /// A failed sync, after its change was made, as IO, whatever its
    /// error (ACCES, NOSPC, DQUOT): the change is done, but whether it
    /// reached storage isn't known.
    fn asIo(e: sys.E) sys.E {
        return if (e == .SUCCESS) .SUCCESS else .IO;
    }

    /// `sys.sync` of a file just changed, failing as IO.
    fn syncChange(fd: sys.Fd) sys.E {
        return asIo(sys.sync(fd));
    }

    /// Opens the directory holding `f`, for lookups only, so its search
    /// permission suffices, and checks the entry is still `f`; for `/`,
    /// which has none, `/` itself, its entry `.`.
    fn openParent(f: Found, p: *sys.Parent) Status {
        const e = p.open(f.path);
        if (e != .SUCCESS) return if (e == .ACCES) .acces else .stale;
        var attr: sys.Attr = undefined;
        if (sys.statAt(p.fd, p.name, &attr) != .SUCCESS or attr.ino != f.handle.inode) {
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
        // No pre-op attributes, as Linux's server sends none: the handle's
        // lookup isn't atomic with the write, so with WRITEs in flight
        // together it needn't be the file's state just before this one.
        if (notRegular(f.attr.mode)) |st| {
            try r.status(st);
            return r.wccData(null, f.attr);
        }
        const n = @min(count, data.len);
        var fd: sys.Fd = undefined;
        var post: sys.Attr = undefined;
        var e = try sys.openOwned(r.ctx.io, f.path, .{ .ACCMODE = .WRONLY }, f.handle.inode, &fd, &post);
        if (e == .SUCCESS) {
            e = sys.writeAt(fd, offset, data[0..n]);
            if (e == .SUCCESS) {
                if (stable == .unstable) sys.startWriteback(fd, offset, n) else e = sys.sync(fd);
            }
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
        // The daemon may lack read permission, so open for writing first.
        var e: sys.E = .SUCCESS;
        if (ftype(f.attr.mode) == .reg) {
            var fd: sys.Fd = undefined;
            var post: sys.Attr = undefined;
            e = try sys.openOwned(r.ctx.io, f.path, .{ .ACCMODE = .WRONLY }, f.handle.inode, &fd, &post);
            if (e == .ACCES or e == .TXTBSY) e = try sys.openOwned(r.ctx.io, f.path, .{}, f.handle.inode, &fd, &post);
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

        /// The mode a client sent, as its rule lets it be set.
        fn clientMode(w: *const Where, mode: u32) u32 {
            return w.dir.match.rule.options.clientMode(mode);
        }

        fn path(w: *const Where, buf: *[sys.max_path + 1]u8) ?[:0]const u8 {
            return join(buf, w.dir.path, w.name);
        }

        /// Flushes the directory's entries to stable storage, as RFC 1813
        /// asks of every change before its reply, else, lacking read
        /// permission there (Linux), through its file system.
        fn sync(w: *const Where) sys.E {
            var e = sys.syncDir(w.fd);
            if (e == .ACCES) e = sys.syncFileSystem(w.fd);
            return asIo(e);
        }
    };

    const WhereResult = union(enum) {
        ok: Where,
        /// The status, with the directory's attributes if it was found.
        failed: struct { status: Status, attr: ?sys.Attr },
    };

    /// A decoded diropargs3, its directory found but not yet opened.
    const Dirop = struct { found: FindResult, name: []const u8 };

    /// Decodes diropargs3 and finds its directory, into `w`'s buffer.
    fn dirop(r: *Request, w: *Where) Error!Dirop {
        const found = try r.find(&w.path_buf);
        return .{ .found = found, .name = try r.d.string(any_length) };
    }

    /// Opens a decoded diropargs3's directory for changing an entry. Called
    /// only once a call's arguments are all decoded, so a malformed call
    /// holds no descriptor when its decoding fails.
    fn where(w: *Where, op: Dirop) WhereResult {
        const name = op.name;
        const dir = switch (op.found) {
            .found => |f| f,
            .failed => |st| return .{ .failed = .{ .status = st, .attr = null } },
        };
        const fail = struct {
            fn f(st: Status, a: sys.Attr) WhereResult {
                return .{ .failed = .{ .status = st, .attr = a } };
            }
        }.f;
        if (ftype(dir.attr.mode) != .dir) return fail(.notdir, dir.attr);
        if (name.len > max_name) return fail(.nametoolong, dir.attr);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return fail(.exist, dir.attr);
        if (!validName(name)) return fail(.inval, dir.attr);
        var now: sys.Attr = undefined;
        // For lookups only, so a directory the daemon may write and search
        // but not list (0300) serves, as with Linux's server.
        const e = sys.openDirVerified(dir.path, dir.handle.inode, &w.fd, &now);
        if (e != .SUCCESS) return fail(.fromErrno(e), dir.attr);
        @memcpy(w.name_buf[0..name.len], name);
        w.name_buf[name.len] = 0;
        w.name = w.name_buf[0..name.len :0];
        w.dir = dir;
        return .{ .ok = w.* };
    }

    /// Sets any mode asked for exactly, without the umask, less what the
    /// rule clears (`clientMode`). A new entry belongs to the daemon's
    /// user, whatever owner was asked for.
    fn settle(w: *const Where, s: Sattr, kind: Ftype) sys.E {
        if (s.mode) |mode| if (kind != .lnk) return sys.chmodIn(w.fd, w.name, w.clientMode(mode));
        return .SUCCESS;
    }

    /// Replies to a successful CREATE, MKDIR, SYMLINK, or MKNOD.
    fn created(r: *Request, w: *const Where) Error!void {
        var attr: sys.Attr = undefined;
        var buf: [sys.max_path + 1]u8 = undefined;
        const have = sys.statAt(w.fd, w.name, &attr) == .SUCCESS;
        try r.status(.ok);
        if (have) {
            // A new entry may be an export root all the same, if the root
            // was made on the server since `takesRootsPlace` looked.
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
        const op = try r.dirop(&w);
        const how = try CreateHow.decode(&r.d);
        const result = where(&w, op);
        switch (result) {
            .failed => |failed| return r.whereFailed(failed),
            .ok => {},
        }
        defer w.close();
        // As RENAME and LINK onto it are refused.
        if (r.takesRootsPlace(&w)) return r.made(&w, .ACCES);
        switch (how) {
            .unchecked => |s| {
                const e = createNew(&w, s);
                return r.made(&w, if (e == .EXIST) try r.truncateExisting(&w, s.size) else e);
            },
            .guarded => |s| return r.made(&w, createNew(&w, s)),
            .exclusive => |verf| return r.createExclusive(&w, verf),
        }
    }

    /// Truncates the existing regular file UNCHECKED names to `size`, if
    /// given, as WRITE would, the owner override included; the rest of its
    /// attributes stay, as with Linux's server.
    fn truncateExisting(r: *Request, w: *const Where, size: ?u64) Io.Cancelable!sys.E {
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
        var buf: [sys.max_path + 1]u8 = undefined;
        const path = w.path(&buf) orelse return .NAMETOOLONG;
        var fd: sys.Fd = undefined;
        var now: sys.Attr = undefined;
        e = try sys.openOwned(r.ctx.io, path, .{ .ACCMODE = .WRONLY }, existing.ino, &fd, &now);
        if (e != .SUCCESS) return e;
        defer sys.closeFd(fd);
        e = sys.truncateFd(fd, to);
        return if (e == .SUCCESS) syncChange(fd) else e;
    }

    /// Creates a new regular file, applies `s`, and flushes the file and
    /// its directory.
    fn createNew(w: *const Where, s: Sattr) sys.E {
        var fd: sys.Fd = undefined;
        var e = sys.createIn(w.fd, w.name, if (s.mode) |m| w.clientMode(m) else 0o600, &fd);
        if (e != .SUCCESS) return e;
        e = settleFile(w, fd, s);
        if (e == .SUCCESS) e = syncChange(fd);
        sys.closeFd(fd);
        return synced(w, e);
    }

    /// Applies `s` to the regular file just created at `fd`.
    fn settleFile(w: *const Where, fd: sys.Fd, s: Sattr) sys.E {
        var e: sys.E = .SUCCESS;
        if (s.size) |size| e = sys.truncateFd(fd, size);
        if (e == .SUCCESS) e = settle(w, s, .reg);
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
                return r.made(w, w.sync());
            }
        }
        if (e == .SUCCESS) {
            e = sys.setTimesFd(fd, .{ .at = atime }, .{ .at = mtime });
            if (e == .SUCCESS) e = syncChange(fd);
            sys.closeFd(fd);
            if (e == .SUCCESS) e = w.sync();
        }
        return r.made(w, e);
    }

    fn mkdir(r: *Request) Error!void {
        var w: Where = undefined;
        const op = try r.dirop(&w);
        const s = try decodeSattr(&r.d);
        const result = where(&w, op);
        switch (result) {
            .failed => |failed| return r.whereFailed(failed),
            .ok => {},
        }
        defer w.close();
        // As RENAME and LINK onto it are refused.
        if (r.takesRootsPlace(&w)) return r.made(&w, .ACCES);
        // Made readable by its owner (the daemon) until `settle` sets the
        // mode asked for, so it opens to be flushed whatever that mode is.
        var e = sys.mkdirIn(w.fd, w.name, if (s.mode) |m| w.clientMode(m) | 0o700 else 0o755);
        if (e != .SUCCESS) return r.made(&w, e);
        var fd: sys.Fd = undefined;
        e = sys.openDirIn(w.fd, w.name, &fd);
        if (e != .SUCCESS) return r.made(&w, e);
        e = settle(&w, s, .dir);
        if (e == .SUCCESS) e = syncChange(fd);
        sys.closeFd(fd);
        if (e == .SUCCESS) e = w.sync();
        return r.made(&w, e);
    }

    fn symlink(r: *Request) Error!void {
        var w: Where = undefined;
        const op = try r.dirop(&w);
        const s = try decodeSattr(&r.d);
        // Any length decodes, so a target too long for the host is
        // NAMETOOLONG, not garbage.
        const t = try r.d.string(any_length);
        const result = where(&w, op);
        switch (result) {
            .failed => |failed| return r.whereFailed(failed),
            .ok => {},
        }
        defer w.close();
        // As RENAME and LINK onto it are refused.
        if (r.takesRootsPlace(&w)) return r.made(&w, .ACCES);
        if (t.len > sys.max_path) return r.made(&w, .NAMETOOLONG);
        var target_buf: [sys.max_path + 1]u8 = undefined;
        const target = sys.toZ(&target_buf, t).?;
        var e = sys.symlinkIn(target, w.fd, w.name);
        if (e == .SUCCESS) e = settle(&w, s, .lnk);
        // A link can't be opened to flush; the directory's sync carries it.
        if (e == .SUCCESS) e = w.sync();
        return r.made(&w, e);
    }

    /// MKNOD, whose kind is in its arguments.
    fn mknod(r: *Request) Error!void {
        var w: Where = undefined;
        const op = try r.dirop(&w);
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
        const result = where(&w, op);
        switch (result) {
            .failed => |failed| return r.whereFailed(failed),
            .ok => {},
        }
        defer w.close();
        // As RENAME and LINK onto it are refused.
        if (r.takesRootsPlace(&w)) return r.made(&w, .ACCES);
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
        var e = sys.mknodIn(w.fd, w.name, format | w.clientMode(s.mode orelse 0o644), sys.makeDev(major, minor));
        if (e == .SUCCESS) e = settle(&w, s, k);
        // Opening a device or FIFO can have effects, so the directory's
        // sync carries the new node.
        if (e == .SUCCESS) e = w.sync();
        return r.made(&w, e);
    }

    /// Whether what CREATE, MKDIR, SYMLINK, or MKNOD would make at `w`
    /// takes a missing export root's place, so a parent export's writer
    /// can't make it. Its missing ancestors may be made, as what's made
    /// is empty, and the root then can't be made in them.
    fn takesRootsPlace(r: *const Request, w: *const Where) bool {
        return r.table.takesRootsPlace(w.dir.attr, w.name, null);
    }

    /// Replies to a CREATE, MKDIR, SYMLINK, or MKNOD that ended in `e`.
    fn made(r: *Request, w: *const Where, e: sys.E) Error!void {
        if (e != .SUCCESS) {
            try r.status(.fromErrno(e));
            return r.wccData(w.dir.attr, w.post());
        }
        return r.created(w);
    }

    /// `e`, or once a change to `w`'s directory succeeded, its sync's.
    fn synced(w: *const Where, e: sys.E) sys.E {
        return if (e == .SUCCESS) w.sync() else e;
    }

    fn remove(r: *Request) Error!void {
        var w: Where = undefined;
        switch (where(&w, try r.dirop(&w))) {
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
        else
            .fromErrno(synced(&w, sys.unlinkIn(w.fd, w.name)));
        try r.status(st);
        try r.wccData(w.dir.attr, w.post());
    }

    fn rmdir(r: *Request) Error!void {
        var w: Where = undefined;
        switch (where(&w, try r.dirop(&w))) {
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
        else
            .fromErrno(synced(&w, sys.rmdirIn(w.fd, w.name)));
        try r.status(st);
        try r.wccData(w.dir.attr, w.post());
    }

    fn rename(r: *Request) Error!void {
        var from: Where = undefined;
        const from_op = try r.dirop(&from);
        var to: Where = undefined;
        const to_op = try r.dirop(&to);
        const from_result = where(&from, from_op);
        const to_result = where(&to, to_op);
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

        var source: sys.Attr = undefined;
        var existing: sys.Attr = undefined;
        var e = sys.statAt(from.fd, from.name, &source);
        const have_existing = sys.statAt(to.fd, to.name, &existing) == .SUCCESS;
        var st: Status = if (!std.mem.eql(u8, from.dir.match.path, to.dir.match.path))
            .xdev
        else if (e != .SUCCESS)
            .fromErrno(e)
        else if (r.table.holdsRoot(from.name, source) or
            r.table.takesRootsPath(to.dir.attr, to.name, if (have_existing) existing else null))
            // As Linux answers for a root that's a mount point.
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
                // Best-effort, as the rename is done: a path not moved is
                // found again by lookup, and the syncs below must run.
                const cached = if (ftype(source.mode) == .dir)
                    r.n.files.moveDir(r.ctx.io, h, old, new)
                else
                    r.n.files.remember(r.ctx.io, h, new);
                cached catch |err| switch (err) {
                    error.OutOfMemory => {},
                    error.Canceled => |c| return c,
                };
            };
            // Both directories, the target's only when it's another.
            e = from.sync();
            if (e == .SUCCESS and (from.dir.attr.dev != to.dir.attr.dev or from.dir.attr.ino != to.dir.attr.ino)) e = to.sync();
            st = .fromErrno(e);
        }
        try r.status(st);
        try r.wccData(from.dir.attr, from.post());
        try r.wccData(to.dir.attr, to.post());
    }

    fn link(r: *Request) Error!void {
        const found = try r.find(&r.path_buf);
        var w: Where = undefined;
        const result = where(&w, try r.dirop(&w));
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
            var parent: sys.Parent = undefined;
            st = openParent(f, &parent);
            if (st == .ok) {
                // The new entry's directory only: the file may be a device,
                // a FIFO, or unreadable, none safely opened to flush its
                // link count, which a journaling file system commits with
                // the entry (inferred).
                st = .fromErrno(synced(&w, sys.linkIn(parent.fd, parent.name, w.fd, w.name)));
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

/// wcc_data: attributes before (size and times) and after a change.
fn wcc(e: xdr.Encoder, pre: ?sys.Attr, post: ?sys.Attr) Error!void {
    try e.boolean(pre != null);
    if (pre) |a| {
        try e.u64_(a.size);
        try time(e, a.mtime);
        try time(e, a.ctime);
    }
    try postOpAttr(e, post);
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

fn time(e: xdr.Encoder, t: sys.Timespec) Error!void {
    try e.u32_(@truncate(@as(u64, @bitCast(t.sec))));
    try e.u32_(t.nsec);
}

/// fattr3: 84 bytes; owners as stored, and the inode as the fileid.
fn fattr(e: xdr.Encoder, a: sys.Attr) Error!void {
    try e.enumeration(ftype(a.mode));
    try e.u32_(a.mode & 0o7777);
    try e.u32_(a.nlink);
    try e.u32_(a.uid);
    try e.u32_(a.gid);
    try e.u64_(a.size);
    try e.u64_(a.blocks * 512);
    const major, const minor = sys.devParts(a.rdev);
    try e.u32_(major);
    try e.u32_(minor);
    try e.u64_(a.dev);
    try e.u64_(a.ino);
    try time(e, a.atime);
    try time(e, a.mtime);
    try time(e, a.ctime);
}

fn postOpAttr(e: xdr.Encoder, attr: ?sys.Attr) Error!void {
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
    uid: u32,
    gid: u32,
    /// Credentials sent instead of AUTH_SYS as `uid` and `gid`.
    cred: ?rpc.OpaqueAuth = null,

    fn init(f: *Fixture) !void {
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "share/dir");
        try tmp.dir.writeFile(io, .{ .sub_path = "share/hal", .data = "I'm sorry, Dave." });
        try tmp.dir.writeFile(io, .{ .sub_path = "share/dir/art", .data = "" });
        try tmp.dir.symLink(io, "hal", "share/link", .{});
        var buf: [sys.max_path]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buf);
        const root = try std.fmt.allocPrint(testing.allocator, "{s}/share", .{buf[0..n]});
        errdefer testing.allocator.free(root);
        const from: net.IpAddress = try .parse("10.1.2.3", 800);
        f.* = .{
            .tmp = tmp,
            .root = root,
            // Every caller writes, unless a test says otherwise.
            .rules = .{.{ .path = root, .client = .any, .options = .{ .writers = .all } }},
            // These point into the fixture, so are set below.
            .table = undefined,
            .files = .init(testing.allocator),
            .nfs = undefined,
            .mount = undefined,
            .from = from,
            .uid = std.c.getuid(),
            .gid = std.c.getgid(),
        };
        f.table = .{ .rules = &f.rules };
        f.nfs = .init(testing.allocator, &f.table, &f.files, "znfsd-t\x00".*);
        f.mount = .init(testing.allocator, &f.table, &f.files);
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
            .cred = f.cred orelse .{ .flavor = .sys, .body = cw.buffered() },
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
        return mntHandle(f, f.root);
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
        return f.getattrBy(f.nfs.program(), h);
    }

    /// GETATTR's status from the NFS program `p`.
    fn getattrBy(f: *Fixture, p: server.Program, h: [fh.size]u8) !Status {
        var args: [128]u8 = undefined;
        var d: xdr.Decoder = .init(try f.call(p, @backingInt(Proc.getattr), handleArgs(&args, h, "")));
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
    const rules = [_]exports.Rule{ f.rules[0], .{ .path = other, .client = .any, .options = .{ .readers = .all } } };
    f.table.rules = &rules;

    const hal = (try f.lookup(try f.rootHandle(), "hal")).ok;
    _ = (try f.lookup(try mntHandle(&f, other), "hal")).ok;

    // Writing through the read-write export's handle still works.
    var a: Args = .{};
    const e = a.start(hal);
    try e.u64_(0);
    try e.u32_(1);
    try e.enumeration(StableHow.file_sync);
    try e.opaque_("i");
    _ = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.write), a.bytes()));
}

test "the owner override is for writers only" {
    // Root may open anything without changing modes.
    if (sys.isRoot()) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = testing.io;
    f.rules[0].options = .{ .readers = .all };
    const hal = (try f.lookup(try f.rootHandle(), "hal")).ok;
    try f.tmp.dir.setFilePermissions(io, "share/hal", .fromMode(0o000), .{});
    defer f.tmp.dir.setFilePermissions(io, "share/hal", .fromMode(0o644), .{}) catch {};
    var a: Args = .{};
    var e = a.start(hal);
    try e.u64_(0);
    try e.u32_(4);
    _ = try expectStatus(.acces, try f.call(f.nfs.program(), @backingInt(Proc.read), a.bytes()));
    // ACCESS doesn't promise a reader a read either.
    e = a.start(hal);
    try e.u32_(Access.read);
    var d = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.access), a.bytes()));
    if (try d.boolean()) _ = try d.fixedOpaque(84);
    try testing.expectEqual(0, try d.u32_());
    // The mode is as it was.
    var attr: sys.Attr = undefined;
    var z: [sys.max_path + 1]u8 = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(try std.fmt.bufPrintSentinel(&z, "{s}/hal", .{f.root}, 0), &attr));
    try testing.expectEqual(0, attr.mode & 0o7777);

    // A writer reads and writes the daemon's file, by the override.
    f.rules[0].options.writers = .{ .list = &.{f.uid} };
    e = a.start(hal);
    try e.u64_(0);
    try e.u32_(4);
    _ = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.read), a.bytes()));
    e = a.start(hal);
    try e.u64_(0);
    try e.u32_(1);
    try e.enumeration(StableHow.file_sync);
    try e.opaque_("i");
    _ = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.write), a.bytes()));
    e = a.start(hal);
    try e.u32_(Access.read | Access.modify);
    d = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.access), a.bytes()));
    if (try d.boolean()) _ = try d.fixedOpaque(84);
    try testing.expectEqual(Access.read | Access.modify, try d.u32_());
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(try std.fmt.bufPrintSentinel(&z, "{s}/hal", .{f.root}, 0), &attr));
    try testing.expectEqual(0, attr.mode & 0o7777);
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

test "observers learn NFS errors from replies' results" {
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

    // A failed sync answers IO, whatever its error, with the directory's
    // wcc data: the directory's sync (REMOVE, SYMLINK) or the new file's
    // (MKDIR, CREATE).
    for ([_]Proc{ .remove, .mkdir, .symlink, .create }) |proc| {
        e = a.start(dir);
        try e.string(if (proc == .remove or proc == .mkdir) "hal9000" else "new");
        switch (proc) {
            .mkdir, .symlink => try sattrMode(e, null),
            else => {
                try e.u32_(1); // GUARDED
                try sattrMode(e, null);
            },
        }
        if (proc == .symlink) try e.string("art");
        sys.sync_log.fail_next = .NOSPC;
        var d = try expectStatus(.io, try f.call(nfs, @backingInt(proc), a.bytes()));
        try testing.expect(try d.boolean());
        _ = try d.fixedOpaque(24);
        try testing.expect(try d.boolean());
        try testing.expectEqual(null, sys.sync_log.fail_next);
        sys.sync_log = .{};
        if (proc == .symlink) {
            e = a.start(dir);
            try e.string("new");
            _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.remove), a.bytes()));
        }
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
    // Readable last, so the fixture's directory can be deleted.
    for ([_]u32{ 0o300, 0o750 }) |mode| {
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

    // A failed sync answers IO, whatever its error, with wcc data: of a
    // mode, or of a size alone.
    for ([_]bool{ false, true }) |size| {
        e = a.start(art);
        if (size) {
            for (0..3) |_| try e.boolean(false); // mode, uid, gid
            try e.boolean(true);
            try e.u64_(0);
            try e.u32_(0);
            try e.u32_(0);
        } else try sattrMode(e, 0o600);
        try e.boolean(false);
        sys.sync_log.fail_next = .NOSPC;
        var d = try expectStatus(.io, try f.call(nfs, @backingInt(Proc.setattr), a.bytes()));
        try testing.expect(try d.boolean());
        _ = try d.fixedOpaque(24);
        try testing.expect(try d.boolean());
        try testing.expectEqual(null, sys.sync_log.fail_next);
    }
}

test "set-ID bits clients send are cleared, unless the rule keeps them" {
    // docs/reference.md, Identity and access, Set-ID bits
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const nfs = f.nfs.program();
    const root = try f.rootHandle();
    var a: Args = .{};
    var buf: [sys.max_path + 1]u8 = undefined;
    for ([_]bool{ false, true }) |setid| {
        f.rules[0].options.setid = setid;
        const kept: u32 = if (setid) 0o6000 else 0;
        const names: [3][]const u8 = if (setid) .{ "f1", "d1", "p1" } else .{ "f0", "d0", "p0" };

        // CREATE, MKDIR, and MKNOD with set-ID bits, and MKDIR sticky.
        var e = a.start(root);
        try e.string(names[0]);
        try e.u32_(1); // GUARDED
        try sattrMode(e, 0o6755);
        const file = try createdHandle(try f.call(nfs, @backingInt(Proc.create), a.bytes()));
        e = a.start(root);
        try e.string(names[1]);
        // Set-GID alone, as macOS drops a directory's set-UID.
        try sattrMode(e, 0o3755);
        _ = try createdHandle(try f.call(nfs, @backingInt(Proc.mkdir), a.bytes()));
        e = a.start(root);
        try e.string(names[2]);
        try e.u32_(@backingInt(Ftype.fifo));
        try sattrMode(e, 0o6644);
        _ = try createdHandle(try f.call(nfs, @backingInt(Proc.mknod), a.bytes()));

        var attr: sys.Attr = undefined;
        const modes = [_]u32{ 0o755 | kept, 0o1755 | (kept & 0o2000), 0o644 | kept };
        for (names, modes) |name, want| {
            const path = try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ f.root, name }, 0);
            try testing.expectEqual(sys.E.SUCCESS, sys.lstat(path, &attr));
            try testing.expectEqual(want, attr.mode & 0o7777);
        }

        // SETATTR of a mode: the file is made plain first.
        e = a.start(file);
        try sattrMode(e, 0o644);
        try e.boolean(false);
        _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.setattr), a.bytes()));
        e = a.start(file);
        try sattrMode(e, 0o6711);
        try e.boolean(false);
        _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.setattr), a.bytes()));
        const path = try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ f.root, names[0] }, 0);
        try testing.expectEqual(sys.E.SUCCESS, sys.lstat(path, &attr));
        try testing.expectEqual(0o711 | kept, attr.mode & 0o7777);
    }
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

    // A writer writes the daemon's file it made unreadable, by the owner
    // override.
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

test "SETATTR and LINK of an exported / reach the OS, as of any export root" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const nfs = f.nfs.program();
    f.rules[0].path = "/";
    const root = try mntHandle(&f, "/");
    var attr: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat("/", &attr));

    // Its own mode, set again, so nothing changes: a user's server is
    // refused by the OS; root's succeeds; either is ROFS where `/` is
    // read-only (macOS's sealed system volume), as the OS may check that
    // first.
    var a: Args = .{};
    var e = a.start(root);
    try sattrMode(e, attr.mode & 0o7777);
    try e.boolean(false); // no guard
    var d: xdr.Decoder = .init(try f.call(nfs, @backingInt(Proc.setattr), a.bytes()));
    const st = try d.enumeration(Status);
    if (std.c.geteuid() == 0)
        try testing.expect(st == .ok or st == .rofs)
    else
        try testing.expect(st == .perm or st == .rofs);

    // LINK of `/`, a directory, is ISDIR, as of any.
    e = a.start(root);
    try e.opaque_(&root);
    try e.string("hal9000");
    _ = try expectStatus(.isdir, try f.call(nfs, @backingInt(Proc.link), a.bytes()));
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
    // Root reads any directory.
    if (sys.isRoot()) return error.SkipZigTest;
    try f.tmp.dir.createDirPath(io, "share/w");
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
    // The directory's sync went through, as the daemon can't open it to read.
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
    try testing.expectEqual(0, std.c.fchmod(fd, 0o640));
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

test "CREATE UNCHECKED truncates for writers, by the owner override" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    var a: Args = .{};
    const hal_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/hal", .{f.root}, 0);
    defer testing.allocator.free(hal_path);
    var fd: sys.Fd = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.openSafe(hal_path, .{}, 0, &fd));
    try testing.expectEqual(0, std.c.fchmod(fd, 0o444));
    sys.closeFd(fd);
    const writer = f.uid;
    f.rules[0].options.writers = .{ .list = &.{writer} };

    const create = struct {
        fn args(b: *Args, dir: [fh.size]u8, size: u64) ![]const u8 {
            const e = b.start(dir);
            try e.string("hal");
            try e.u32_(0); // UNCHECKED
            for (0..3) |_| try e.boolean(false); // mode, uid, gid
            try e.boolean(true);
            try e.u64_(size);
            try e.u32_(0); // atime: don't change
            try e.u32_(0); // mtime: don't change
            return b.bytes();
        }
    }.args;
    // Another client UID, a reader only, may not.
    f.uid = writer +% 1;
    _ = try expectStatus(.acces, try f.call(f.nfs.program(), @backingInt(Proc.create), try create(&a, root, 0)));
    var attr: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(hal_path, &attr));
    try testing.expectEqual(16, attr.size);

    // The writer truncates the daemon's read-only file, its mode kept.
    f.uid = writer;
    _ = try createdHandle(try f.call(f.nfs.program(), @backingInt(Proc.create), try create(&a, root, 3)));
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(hal_path, &attr));
    try testing.expectEqual(3, attr.size);
    try testing.expectEqual(0o444, attr.mode & 0o7777);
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

test "SETATTR's owner changes go to the OS: root's give files away, a user's only its groups, the file's own nothing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    const hal = (try f.lookup(root, "hal")).ok;
    const hal_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/hal", .{f.root}, 0);
    defer testing.allocator.free(hal_path);
    var before: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(hal_path, &before));

    const set = struct {
        fn args(b: *Args, h: [fh.size]u8, uid: ?u32, gid: ?u32) ![]const u8 {
            const e = b.start(h);
            try e.boolean(true); // mode
            try e.u32_(0o600);
            try e.boolean(uid != null);
            if (uid) |u| try e.u32_(u);
            try e.boolean(gid != null);
            if (gid) |g| try e.u32_(g);
            try e.boolean(false); // size
            try e.u32_(0); // atime: don't change
            try e.u32_(0); // mtime: don't change
            try e.boolean(false); // guard
            return b.bytes();
        }
    }.args;
    var a: Args = .{};
    var after: sys.Attr = undefined;
    // The file's own, as `cp -p` sends it: the mode changes, the owner
    // stays.
    _ = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.setattr), try set(&a, hal, before.uid, before.gid)));
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(hal_path, &after));
    try testing.expectEqual(0o600, after.mode & 0o7777);
    try testing.expectEqual(before.uid, after.uid);
    try testing.expectEqual(before.gid, after.gid);

    if (std.c.geteuid() == 0) {
        // Root gives the file away, as the OS allows it.
        _ = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.setattr), try set(&a, hal, 4242, 4243)));
        try testing.expectEqual(sys.E.SUCCESS, sys.lstat(hal_path, &after));
        try testing.expectEqual(4242, after.uid);
        try testing.expectEqual(4243, after.gid);
    } else {
        // Another owner, or a group the daemon isn't in: the OS's EPERM,
        // and nothing changes, not even the mode asked for with it.
        var held: [64]u32 = undefined;
        const n: usize = @intCast(@max(0, getgroups(held.len, &held)));
        var outsider: u32 = 3999999999;
        while (outsider == std.c.getegid() or std.mem.indexOfScalar(u32, held[0..n], outsider) != null) outsider -= 1;
        // A mode other than the 0600 each call asks for, which must stay.
        try testing.expectEqual(0, std.c.chmod(hal_path, 0o644));
        try testing.expectEqual(sys.E.SUCCESS, sys.lstat(hal_path, &after));
        for ([_]struct { ?u32, ?u32 }{
            .{ before.uid +% 1, null },
            .{ null, outsider },
            .{ before.uid +% 1, before.gid },
            .{ 0, 0 },
        }) |c| {
            _ = try expectStatus(.perm, try f.call(f.nfs.program(), @backingInt(Proc.setattr), try set(&a, hal, c[0], c[1])));
            var now: sys.Attr = undefined;
            try testing.expectEqual(sys.E.SUCCESS, sys.lstat(hal_path, &now));
            try testing.expectEqual(after.mode, now.mode);
            try testing.expectEqual(before.gid, now.gid);
        }
        // A group of its own: changed.
        const own = for (held[0..n]) |g| {
            if (g != before.gid) break g;
        } else null;
        if (own) |g| {
            _ = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.setattr), try set(&a, hal, null, g)));
            try testing.expectEqual(sys.E.SUCCESS, sys.lstat(hal_path, &after));
            try testing.expectEqual(g, after.gid);
            try testing.expectEqual(before.uid, after.uid);
        }
    }

    // New files belong to the daemon, whatever owner CREATE asks for.
    const e = a.start(root);
    try e.string("art");
    try e.u32_(0); // UNCHECKED
    try e.boolean(true);
    try e.u32_(0o640);
    try e.boolean(true);
    try e.u32_(before.uid +% 1);
    try e.boolean(true);
    try e.u32_(before.gid +% 1);
    try e.boolean(false); // size
    try e.u32_(0);
    try e.u32_(0);
    _ = try createdHandle(try f.call(f.nfs.program(), @backingInt(Proc.create), a.bytes()));
    const art_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/art", .{f.root}, 0);
    defer testing.allocator.free(art_path);
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat(art_path, &after));
    try testing.expectEqual(std.c.geteuid(), after.uid);
    try testing.expectEqual(0o640, after.mode & 0o7777);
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

/// A directory, the name in it of a mount point of another file system,
/// and that mount point's path, reachable without privilege: `/` and
/// `proc` on Linux, `/System/Volumes` and `Preboot` on macOS (not `Data`,
/// which shares its volume group's device); null where they aren't on
/// two file systems.
fn mountPointBeneath() ?struct { parent: [:0]const u8, name: []const u8, point: [:0]const u8 } {
    const parent: [:0]const u8, const name: []const u8, const point: [:0]const u8 = switch (builtin.os.tag) {
        .linux => .{ "/", "proc", "/proc" },
        .macos => .{ "/System/Volumes", "Preboot", "/System/Volumes/Preboot" },
        else => return null,
    };
    var a: sys.Attr = undefined;
    var b: sys.Attr = undefined;
    if (sys.lstat(parent, &a) != .SUCCESS or sys.lstat(point, &b) != .SUCCESS) return null;
    if (files_.sameFileSystem(a, b)) return null;
    return .{ .parent = parent, .name = name, .point = point };
}

/// MNT's handle for `path`.
fn mntHandle(f: *Fixture, path: []const u8) ![fh.size]u8 {
    var args: [sys.max_path + 8]u8 = undefined;
    var w: Io.Writer = .fixed(&args);
    try xdr.Encoder.init(&w).string(path);
    var d: xdr.Decoder = .init(try f.call(f.mount.program(), 1, w.buffered()));
    try testing.expectEqual(0, try d.u32_());
    return (try d.opaque_(64))[0..fh.size].*;
}

const Listed = struct { attributes: bool, handle: bool };

/// Lists `dir` whole by READDIRPLUS, or READDIR if not `plus`, and
/// returns whether `name` was listed, and for READDIRPLUS whether with
/// attributes and a handle.
fn listed(f: *Fixture, dir: [fh.size]u8, name: []const u8, plus: bool) !?Listed {
    var cookie: u64 = 0;
    var verf: [8]u8 = @splat(0);
    var found: ?Listed = null;
    while (true) {
        var a: Args = .{};
        const e = a.start(dir);
        try e.u64_(cookie);
        try e.fixedOpaque(&verf);
        if (plus) try e.u32_(32768); // dircount
        try e.u32_(32768); // maxcount, or READDIR's count
        const proc: Proc = if (plus) .readdirplus else .readdir;
        var d = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(proc), a.bytes()));
        if (try d.boolean()) _ = try d.fixedOpaque(84);
        verf = (try d.fixedOpaque(8))[0..8].*;
        while (try d.boolean()) {
            _ = try d.u64_();
            const here = std.mem.eql(u8, try d.string(max_name), name);
            cookie = try d.u64_();
            var attributes = false;
            var handle = false;
            if (plus) {
                attributes = try d.boolean();
                if (attributes) _ = try d.fixedOpaque(84);
                handle = try d.boolean();
                if (handle) _ = try d.opaque_(64);
            }
            if (here) found = .{ .attributes = attributes, .handle = handle };
        }
        if (try d.boolean()) return found;
    }
}

test "a mount point of another file system inside an export is listed, not reached, unless exported" {
    const pair = mountPointBeneath() orelse return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const options = f.rules[0].options;
    var rules = [_]exports.Rule{
        .{ .path = pair.parent, .client = .any, .options = options },
        .{ .path = pair.point, .client = try .parse("10.9.9.9"), .options = options },
    };
    // Only the parent's export.
    f.table = .{ .rules = rules[0..1] };
    const parent = try mntHandle(&f, pair.parent);
    try testing.expectEqual(Status.acces, (try f.lookup(parent, pair.name)).err);
    try testing.expectEqual(Status.acces, try mntStatus(&f, pair.point));
    // Listed: READDIR by name, READDIRPLUS without attributes or handle.
    try testing.expect(try listed(&f, parent, pair.name, false) != null);
    const plus = (try listed(&f, parent, pair.name, true)).?;
    try testing.expect(!plus.attributes and !plus.handle);

    // Exported itself, it's reached under its own rule: this host's.
    rules[1].client = .any;
    f.table = .{ .rules = &rules };
    const point = (try f.lookup(parent, pair.name)).ok;
    try testing.expectEqual(Status.ok, try f.getattr(point));
    try testing.expectEqual(exportId(pair.point), (try fh.Handle.decode(&point)).export_id);
    try testing.expectEqual(Status.ok, try mntStatus(&f, pair.point));
    const shown = (try listed(&f, parent, pair.name, true)).?;
    try testing.expect(shown.attributes and shown.handle);
}

test "WRITE replies carry post-op attributes but no pre-op ones, written or refused" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    const hal = (try f.lookup(root, "hal")).ok;
    const dir = (try f.lookup(root, "dir")).ok;
    var a: Args = .{};
    // A file written, and a directory refused.
    for ([_]struct { [fh.size]u8, Status, Ftype }{ .{ hal, .ok, .reg }, .{ dir, .isdir, .dir } }) |c| {
        const e = a.start(c[0]);
        try e.u64_(0);
        try e.u32_(1);
        try e.u32_(2); // FILE_SYNC
        try e.opaque_("x");
        var d = try expectStatus(c[1], try f.call(f.nfs.program(), @backingInt(Proc.write), a.bytes()));
        try testing.expect(!try d.boolean());
        try testing.expect(try d.boolean());
        try testing.expectEqual(@backingInt(c[2]), try d.u32_());
        _ = try d.fixedOpaque(80);
        if (c[1] == .ok) try testing.expectEqual(1, try d.u32_());
    }
}

test "AUTH_NONE is nobody (65534): admitted as the lists admit it; other flavors too weak" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    var a: Args = .{};
    f.cred = .none;
    // Any admitted caller: GETATTR, whatever the lists.
    f.rules[0].options = .{};
    _ = a.start(root);
    _ = try expectStatus(.ok, try f.call(f.nfs.program(), @backingInt(Proc.getattr), a.bytes()));
    // A reader where readers hold 65534, or `*`; else ACCES.
    for ([_]struct { exports.Uids, Status }{
        .{ .{ .list = &.{anonymous_id} }, .ok },
        .{ .all, .ok },
        .{ .{ .list = &.{ 0, 4242 } }, .acces },
    }) |c| {
        f.rules[0].options = .{ .readers = c[0] };
        const e = a.start(root);
        try e.string("hal");
        _ = try expectStatus(c[1], try f.call(f.nfs.program(), @backingInt(Proc.lookup), a.bytes()));
    }
    // A writer only where writers hold it.
    f.rules[0].options = .{ .readers = .all, .writers = .{ .list = &.{anonymous_id} } };
    {
        const e = a.start(root);
        try e.string("by-nobody");
        try e.u32_(0); // UNCHECKED
        for (0..6) |_| try e.boolean(false); // no attributes
        _ = try createdHandle(try f.call(f.nfs.program(), @backingInt(Proc.create), a.bytes()));
    }

    // AUTH_NONE's body is empty, else AUTH_BADCRED; other flavors are
    // AUTH_TOOWEAK, AUTH_DH and RPCSEC_GSS included.
    for ([_]struct { rpc.OpaqueAuth, rpc.AuthStat }{
        .{ .{ .flavor = .none, .body = "skynet\x00\x00" }, .badcred },
        .{ .{ .flavor = .dh, .body = "" }, .tooweak },
        .{ .{ .flavor = .rpcsec_gss, .body = "" }, .tooweak },
        .{ .{ .flavor = @fromBackingInt(4242), .body = "" }, .tooweak },
    }) |c| {
        f.cred = c[0];
        _ = a.start(root);
        const reply = try f.callWhole(f.nfs.program(), @backingInt(Proc.getattr), a.bytes());
        try testing.expectEqual(1, std.mem.readInt(u32, reply[8..12], .big)); // MSG_DENIED
        try testing.expectEqual(1, std.mem.readInt(u32, reply[12..16], .big)); // AUTH_ERROR
        try testing.expectEqual(@backingInt(c[1]), std.mem.readInt(u32, reply[16..20], .big));
    }
}

test "procedures answer by class: any admitted caller, readers, or writers" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.rootHandle();
    const hal = (try f.lookup(root, "hal")).ok;
    const link = (try f.lookup(root, "link")).ok;
    const writer: u32 = 501;
    const reader: u32 = 2001;
    const stranger: u32 = 4242;
    f.rules[0].options = .{ .writers = .{ .list = &.{writer} }, .readers = .{ .list = &.{reader} } };

    const Call = struct { proc: Proc, class: Class };
    const calls = [_]Call{
        .{ .proc = .getattr, .class = .any },
        .{ .proc = .access, .class = .any },
        .{ .proc = .fsstat, .class = .any },
        .{ .proc = .fsinfo, .class = .any },
        .{ .proc = .pathconf, .class = .any },
        .{ .proc = .lookup, .class = .reader },
        .{ .proc = .read, .class = .reader },
        .{ .proc = .readlink, .class = .reader },
        .{ .proc = .readdir, .class = .reader },
        .{ .proc = .readdirplus, .class = .reader },
        .{ .proc = .setattr, .class = .writer },
        .{ .proc = .write, .class = .writer },
        .{ .proc = .create, .class = .writer },
        .{ .proc = .mkdir, .class = .writer },
        .{ .proc = .symlink, .class = .writer },
        .{ .proc = .mknod, .class = .writer },
        .{ .proc = .link, .class = .writer },
        .{ .proc = .rename, .class = .writer },
        .{ .proc = .remove, .class = .writer },
        .{ .proc = .rmdir, .class = .writer },
        .{ .proc = .commit, .class = .writer },
    };
    // Every procedure but NULL is listed.
    try testing.expectEqual(@typeInfo(Proc).@"enum".field_names.len - 1, calls.len);
    for (calls) |c| try testing.expectEqual(c.class, classOf(c.proc));

    for ([_]u32{ stranger, reader, writer }) |uid| {
        f.uid = uid;
        for (calls) |c| {
            var a: Args = .{};
            // Arguments with which each succeeds, given its class.
            const e = a.start(switch (c.proc) {
                .read, .write, .setattr, .commit, .link => hal,
                .readlink => link,
                else => root,
            });
            switch (c.proc) {
                .null, .getattr, .fsstat, .fsinfo, .pathconf, .readlink => {},
                .access => try e.u32_(0x3f),
                .lookup => try e.string("hal"),
                .read, .commit => {
                    try e.u64_(0);
                    try e.u32_(4);
                },
                .readdir, .readdirplus => {
                    try e.u64_(0);
                    try e.fixedOpaque(&@as([8]u8, @splat(0)));
                    if (c.proc == .readdirplus) try e.u32_(8192);
                    try e.u32_(8192);
                },
                .setattr => {
                    try sattrMode(e, 0o644);
                    try e.boolean(false);
                },
                .write => {
                    try e.u64_(0);
                    try e.u32_(1);
                    try e.enumeration(StableHow.file_sync);
                    try e.opaque_("I");
                },
                .create => {
                    try e.string("c");
                    try e.u32_(0);
                    try sattrMode(e, null);
                },
                .mkdir => {
                    try e.string("d");
                    try sattrMode(e, null);
                },
                .symlink => {
                    try e.string("s");
                    try sattrMode(e, null);
                    try e.string("hal");
                },
                .mknod => {
                    try e.string("p");
                    try e.enumeration(Ftype.fifo);
                    try sattrMode(e, 0o644);
                },
                .link => {
                    try e.opaque_(&root);
                    try e.string("h");
                },
                .rename => {
                    try e.string("c");
                    try e.opaque_(&root);
                    try e.string("c2");
                },
                // What the writer made above.
                .remove => try e.string("c2"),
                .rmdir => try e.string("d"),
            }
            const allowed = switch (c.class) {
                .any => true,
                .reader => uid != stranger,
                .writer => uid == writer,
            };
            var d: xdr.Decoder = .init(try f.call(f.nfs.program(), @backingInt(c.proc), a.bytes()));
            const got = try d.enumeration(Status);
            if (got != if (allowed) Status.ok else .acces) {
                std.debug.print("{t} as {d}: {t}\n", .{ c.proc, uid, got });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "ACCESS grants by UID list, as far as the daemon's own access goes" {
    // A daemon neither root nor in the files' group, so mode bits decide.
    var daemon: Daemon = .{ .uid = 600, .gid = 77, .gids_buf = undefined, .n = 0 };
    const attr = struct {
        fn of(mode: u32, uid: u32) sys.Attr {
            return .{
                .dev = 1,
                .ino = 2,
                .mode = mode,
                .nlink = 1,
                .uid = uid,
                .gid = 20,
                .rdev = 0,
                .size = 0,
                .blocks = 0,
                .atime = .{ .sec = 0, .nsec = 0 },
                .mtime = .{ .sec = 0, .nsec = 0 },
                .ctime = .{ .sec = 0, .nsec = 0 },
                .gen = 0,
            };
        }
    }.of;
    const options: exports.Options = .{ .writers = .{ .list = &.{501} }, .readers = .{ .list = &.{2001} } };
    const file = attr(posix.S.IFREG | 0o755, 600);
    const dir = attr(posix.S.IFDIR | 0o755, 600);

    // Others get nothing; readers read, look up, and execute; writers
    // modify, extend, and delete too.
    try testing.expectEqual(0, accessFor(options, 4242, file, &daemon));
    try testing.expectEqual(0, accessFor(options, 4242, dir, &daemon));
    try testing.expectEqual(Access.read | Access.execute, accessFor(options, 2001, file, &daemon));
    try testing.expectEqual(Access.read | Access.lookup, accessFor(options, 2001, dir, &daemon));
    try testing.expectEqual(Access.read | Access.modify | Access.extend | Access.execute, accessFor(options, 501, file, &daemon));
    try testing.expectEqual(Access.read | Access.lookup | Access.modify | Access.extend | Access.delete, accessFor(options, 501, dir, &daemon));

    // The daemon's own access limits them: a file it can't execute, a
    // directory it can't write, and another's file it can only read.
    try testing.expectEqual(Access.read | Access.modify | Access.extend, accessFor(options, 501, attr(posix.S.IFREG | 0o644, 600), &daemon));
    try testing.expectEqual(Access.read | Access.lookup, accessFor(options, 501, attr(posix.S.IFDIR | 0o555, 600), &daemon));
    try testing.expectEqual(Access.read, accessFor(options, 501, attr(posix.S.IFREG | 0o644, 601), &daemon));
    // The owner override: a writer may read and write the daemon's own
    // file whatever its mode; a reader may not.
    try testing.expectEqual(Access.read | Access.modify | Access.extend, accessFor(options, 501, attr(posix.S.IFREG, 600), &daemon));
    try testing.expectEqual(0, accessFor(options, 2001, attr(posix.S.IFREG, 600), &daemon));
    // The daemon's groups count.
    const grouped = attr(posix.S.IFREG | 0o040, 601);
    try testing.expectEqual(0, accessFor(options, 2001, grouped, &daemon));
    daemon.gids_buf[0] = 20;
    daemon.n = 1;
    try testing.expectEqual(Access.read, accessFor(options, 2001, grouped, &daemon));
    // Root executes only what someone may.
    daemon.uid = 0;
    try testing.expectEqual(Access.read | Access.modify | Access.extend, accessFor(options, 501, attr(posix.S.IFREG | 0o600, 501), &daemon));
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

test "a rename the path cache can't record still answers by its own result" {
    // docs/reference.md, File handles, Last-known paths (kept as memory allows); docs/reference.md, Protocol, Directory changes
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(io, "share/dir/sub");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "share/hal", .data = "9000" });
    const root = try f.rootHandle();
    _ = (try f.lookup(root, "dir")).ok;
    _ = (try f.lookup(root, "hal")).ok;
    const gpa = f.files.gpa;
    defer f.files.gpa = gpa;
    var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    f.files.gpa = failing.allocator();
    try testing.expectEqual(Status.ok, try moveStatus(&f, .rename, root, "dir", root, "moved"));
    try testing.expectEqual(Status.ok, try moveStatus(&f, .rename, root, "hal", root, "hal9000"));
    try testing.expect(failing.has_induced_failure);
    f.files.gpa = gpa;
    // Found again by lookup.
    _ = (try f.lookup(root, "moved")).ok;
    _ = (try f.lookup(root, "hal9000")).ok;
}

test "export roots can't be renamed, removed, or replaced from a parent export" {
    // docs/reference.md, Exports, Export roots
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(io, "share/secret");
    try f.tmp.dir.createDirPath(io, "share/outer/inner");
    // What would be served under `deep/er`'s rule, renamed into place.
    try f.tmp.dir.createDirPath(io, "share/spare/er");
    try f.tmp.dir.createDirPath(io, "share/hollow");
    var paths: [5][]u8 = undefined;
    for (&paths, [_][]const u8{ "secret", "outer/inner", "ghost", "deep/er", "hollow/root" }) |*p, name| {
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
        // Exports beneath a missing directory, and an empty one.
        .{ .path = paths[3], .client = try .parse("10.9.9.9"), .options = options },
        .{ .path = paths[4], .client = try .parse("10.9.9.9"), .options = options },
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

    // Nothing is made in a missing root's place, by any spelling it may
    // take (ignoring case on any file system, as for RENAME and LINK),
    // and the parent's other names are made as ever.
    const nfs = f.nfs.program();
    for ([_][]const u8{ "ghost", "GHOST", "spirit" }) |name| {
        const want: Status = if (std.mem.eql(u8, name, "spirit")) .ok else .acces;
        for ([_]Proc{ .create, .mkdir, .symlink, .mknod }) |proc| {
            var c: Args = .{};
            const ce = c.start(root);
            try ce.string(name);
            switch (proc) {
                .create => {
                    try ce.u32_(0);
                    try sattrMode(ce, 0o640);
                },
                .mkdir => try sattrMode(ce, 0o750),
                .symlink => {
                    try sattrMode(ce, null);
                    try ce.string("hal");
                },
                .mknod => {
                    try ce.u32_(@backingInt(Ftype.fifo));
                    try sattrMode(ce, 0o640);
                },
                else => unreachable,
            }
            var d: xdr.Decoder = .init(try f.call(nfs, @backingInt(proc), c.bytes()));
            try testing.expectEqual(want, try d.enumeration(Status));
            var made_buf: [32]u8 = undefined;
            if (want == .ok) try f.tmp.dir.deleteTree(io, try std.fmt.bufPrint(&made_buf, "share/{s}", .{name}));
        }
    }
    var gone: sys.Attr = undefined;
    var z: [sys.max_path + 1]u8 = undefined;
    try testing.expectEqual(sys.E.NOENT, sys.lstat(try std.fmt.bufPrintSentinel(&z, "{s}", .{paths[2]}, 0), &gone));

    // No directory is renamed to where a missing root's would hold it,
    // missing or empty, nor over one holding a root; making an empty
    // one there is harmless, as the root can't then be made in it.
    try testing.expectEqual(Status.acces, try moveStatus(&f, .rename, root, "spare", root, "deep"));
    try testing.expectEqual(Status.acces, try moveStatus(&f, .rename, root, "spare", root, "hollow"));
    try testing.expectEqual(Status.acces, try moveStatus(&f, .rename, root, "spare", root, "outer"));
    var m: Args = .{};
    const me = m.start(root);
    try me.string("deep");
    try sattrMode(me, 0o750);
    _ = try expectStatus(.ok, try f.call(nfs, @backingInt(Proc.mkdir), m.bytes()));
    try testing.expectEqual(Status.acces, try moveStatus(&f, .rename, root, "spare", root, "deep"));
    const deep = (try f.lookup(root, "deep")).ok;
    var n: Args = .{};
    const ne = n.start(deep);
    try ne.string("er");
    try sattrMode(ne, 0o750);
    _ = try expectStatus(.acces, try f.call(nfs, @backingInt(Proc.mkdir), n.bytes()));

    // Everything else still moves.
    try testing.expectEqual(Status.ok, try moveStatus(&f, .rename, root, "spare", root, "spared"));
    try testing.expectEqual(Status.ok, try moveStatus(&f, .link, hal, null, root, "hard"));
}

test "case-variant names reach a nested export only under its rule" {
    // docs/reference.md, Exports, Nested exports; docs/reference.md, Exports, Handles refused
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

    // LOOKUP, by either spelling, refused under the nested rule, which
    // doesn't admit 10.1.2.3.
    for ([_][]const u8{ "secret", "SECRET", "Secret" }) |name| {
        const want: Status = if (folds or std.mem.eql(u8, name, "secret")) .acces else .noent;
        try testing.expectEqual(want, (try f.lookup(root, name)).err);
    }
    // READDIRPLUS, whose names are the disk's, lists it as an entry it
    // can't reach.
    try testing.expectEqual(Listed{ .attributes = false, .handle = false }, (try listed(&f, root, "secret", true)).?);

    // Its own handles, as 10.9.9.9 has them, answer STALE to 10.1.2.3,
    // made-up ones too, as for an export ID naming no export, so ACCES
    // and STALE tell nothing of which paths other hosts have exported.
    f.from = try .parse("10.9.9.9", 800);
    const on_disk = try std.fmt.allocPrint(testing.allocator, "{s}/secret", .{f.root});
    defer testing.allocator.free(on_disk);
    const nested = try mntHandle(&f, on_disk);
    const plans = (try f.lookup(nested, "plans")).ok;
    var made_up = try fh.Handle.decode(&plans);
    made_up.inode +%= 7777;
    try testing.expectEqual(Status.stale, try f.getattr(made_up.encode()));
    f.from = try .parse("10.1.2.3", 800);
    var unexported = made_up;
    unexported.export_id = exportId("/znfsd/nowhere");
    for ([_][fh.size]u8{ nested, plans, made_up.encode(), unexported.encode() }) |h| {
        try testing.expectEqual(Status.stale, try f.getattr(h));
    }

    // MNT, by the disk's spelling.
    try testing.expectEqual(Status.acces, try mntStatus(&f, on_disk));
    f.from = try .parse("10.9.9.9", 800);
    try testing.expectEqual(Status.ok, try mntStatus(&f, on_disk));
}

test "a nested export's root is reached only by its own rule's readers" {
    // docs/reference.md, Exports, Nested exports
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const dir_path = try std.fmt.allocPrint(testing.allocator, "{s}/dir", .{f.root});
    defer testing.allocator.free(dir_path);
    var rules = [_]exports.Rule{
        f.rules[0],
        // Every host, but another UID alone.
        .{ .path = dir_path, .client = .any, .options = .{ .readers = .{ .list = &.{f.uid +% 1} } } },
    };
    f.table = .{ .rules = &rules };
    const root = try f.rootHandle();
    try testing.expectEqual(Status.acces, (try f.lookup(root, "dir")).err);
    try testing.expectEqual(Listed{ .attributes = false, .handle = false }, (try listed(&f, root, "dir", true)).?);
    // Its reader reaches it.
    f.uid +%= 1;
    _ = (try f.lookup(root, "dir")).ok;
    try testing.expectEqual(Listed{ .attributes = true, .handle = true }, (try listed(&f, root, "dir", true)).?);
}

test "RENAME's and LINK's second handle needs a writer under its own rule" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = testing.io;
    try f.tmp.dir.createDirPath(io, "share/ro");
    const ro_path = try std.fmt.allocPrint(testing.allocator, "{s}/ro", .{f.root});
    defer testing.allocator.free(ro_path);
    var rules = [_]exports.Rule{
        f.rules[0],
        // A nested export every UID reads and none writes.
        .{ .path = ro_path, .client = .any, .options = .{ .readers = .all } },
    };
    f.table = .{ .rules = &rules };
    const root = try f.rootHandle();
    const ro = (try f.lookup(root, "ro")).ok;
    const hal = (try f.lookup(root, "hal")).ok;
    try testing.expectEqual(Status.acces, try moveStatus(&f, .rename, root, "hal", ro, "hal"));
    try testing.expectEqual(Status.acces, try moveStatus(&f, .link, hal, null, ro, "hal"));
    // Within the writable export, both work.
    try testing.expectEqual(Status.ok, try moveStatus(&f, .link, hal, null, root, "hard"));
    try testing.expectEqual(Status.ok, try moveStatus(&f, .rename, root, "hard", root, "soft"));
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
/// macOS (`fsgetpath`), on Linux with `CAP_DAC_READ_SEARCH` permitted.
fn kernelResolves() bool {
    if (builtin.os.tag.isDarwin()) return true;
    if (builtin.os.tag != .linux) return false;
    const caps = threadCapabilities(.permitted) catch return false;
    return caps & (1 << 2) != 0;
}

/// On Linux, one of this thread's capability sets, from `/proc`.
fn threadCapabilities(set: enum { permitted, effective }) !u64 {
    const linux = std.os.linux;
    const rc = linux.open("/proc/thread-self/status", .{}, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Unexpected;
    const fd: sys.Fd = @intCast(rc);
    defer sys.closeFd(fd);
    var buf: [4096]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return error.Unexpected;
    const key = switch (set) {
        .permitted => "\nCapPrm:\t",
        .effective => "\nCapEff:\t",
    };
    const i = std.mem.indexOf(u8, buf[0..n], key) orelse return error.Unexpected;
    const start = i + key.len;
    const end = std.mem.indexOfScalarPos(u8, buf[0..n], start, '\n') orelse return error.Unexpected;
    return std.fmt.parseInt(u64, buf[start..end], 16);
}

test "CAP_DAC_READ_SEARCH reads nothing past modes: readers get what modes allow" {
    // docs/reference.md, File handles, Kernel resolution
    if (builtin.os.tag != .linux or std.c.geteuid() == 0 or !kernelResolves()) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = testing.io;
    // Readers, not writers, so no owner override.
    f.rules[0].options = .{ .readers = .all };
    try f.tmp.dir.writeFile(io, .{ .sub_path = "share/secret", .data = "plans" });
    try f.tmp.dir.setFilePermissions(io, "share/secret", .fromMode(0), .{});
    try f.tmp.dir.setFilePermissions(io, "share/dir", .fromMode(0), .{});
    defer f.tmp.dir.setFilePermissions(io, "share/dir", .fromMode(0o700), .{}) catch {};
    const root = try f.rootHandle();
    const secret = (try f.lookup(root, "secret")).ok;
    const dir = (try f.lookup(root, "dir")).ok;
    var args: [128]u8 = undefined;
    var read_args: [12]u8 = undefined;
    std.mem.writeInt(u64, read_args[0..8], 0, .big);
    std.mem.writeInt(u32, read_args[8..12], 5, .big);
    _ = try expectStatus(.acces, try f.call(f.nfs.program(), @backingInt(Proc.read), handleArgs(&args, secret, &read_args)));
    const listing = @as([16]u8, @splat(0)) ++ [_]u8{ 0, 0, 0x10, 0 };
    _ = try expectStatus(.acces, try f.call(f.nfs.program(), @backingInt(Proc.readdir), handleArgs(&args, dir, &listing)));
    try testing.expectEqual(Status.acces, (try f.lookup(dir, "art")).err);
    // A server restarted still finds the files by handle.
    var r: Restarted = undefined;
    r.init(&f);
    defer r.files.deinit();
    try testing.expectEqual(Status.ok, try r.getattr(&f, secret));
    // Permitted, but not effective, before and after.
    try testing.expectEqual(0, try threadCapabilities(.effective) & (1 << 2));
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
        return f.getattrBy(r.nfs.program(), h);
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

test "a file system mounted in an export is refused, and its handles, exported, outlive the server" {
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
    try testing.expectEqual(Status.acces, (try f.lookup(try f.rootHandle(), "dir")).err);
    // A bind mount of the export's own file system is another mount.
    var bind_buf: [sys.max_path + 1]u8 = undefined;
    const bind = try std.fmt.bufPrintSentinel(&bind_buf, "{s}/spare", .{f.root}, 0);
    try f.tmp.dir.createDirPath(io, "share/spare");
    var root_buf: [sys.max_path + 1]u8 = undefined;
    const root_z = try std.fmt.bufPrintSentinel(&root_buf, "{s}", .{f.root}, 0);
    if (linux.errno(linux.mount(root_z, bind, null, linux.MS.BIND, 0)) == .SUCCESS) {
        defer _ = linux.umount2(bind, linux.MNT.DETACH);
        try testing.expectEqual(Status.acces, (try f.lookup(try f.rootHandle(), "spare")).err);
    }

    var rules = [_]exports.Rule{ f.rules[0], .{ .path = point, .client = .any, .options = f.rules[0].options } };
    f.table = .{ .rules = &rules };
    const dir = (try f.lookup(try f.rootHandle(), "dir")).ok;
    const hal = (try f.lookup(dir, "hal")).ok;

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
    const rules = [_]exports.Rule{.{ .path = root, .client = .any, .options = .{ .writers = .all } }};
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

// docs/reference.md, Exports, `*`: "every address but the host's own".
test "the host calling one of its other addresses gets no * export, only one naming it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "any");
    try tmp.dir.createDirPath(io, "named");
    var buf: [sys.max_path]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const any = try std.fmt.allocPrint(testing.allocator, "{s}/any", .{buf[0..n]});
    defer testing.allocator.free(any);
    const named = try std.fmt.allocPrint(testing.allocator, "{s}/named", .{buf[0..n]});
    defer testing.allocator.free(named);

    // The audit's proof on macOS: lo0's own link-local address, which a
    // default `::` bind serves, kept off the LAN, where a firewall would
    // ask the user; elsewhere, the address the host routes from (a
    // container's). Bound alone, on a port the OS picks, and the rules
    // share nothing, as MNT checks no UIDs.
    const own: net.IpAddress = if (builtin.os.tag.isDarwin())
        try .resolve(io, "fe80::1%lo0", 0)
    else own: {
        // Learned by connecting a UDP socket toward a documentation
        // address, which sends nothing.
        const far: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 9 } };
        const s = far.connect(io, .{ .mode = .dgram, .protocol = .udp }) catch return error.SkipZigTest;
        defer s.close(io);
        var source = s.socket.address;
        source.setPort(0);
        if (rpc.isLoopback(source) or source.ip4.bytes[0] == 0) return error.SkipZigTest;
        break :own source;
    };
    var listener = own.listen(io, .{}) catch return error.SkipZigTest;
    defer listener.deinit(io);
    const client = try std.fmt.allocPrint(testing.allocator, "{f}", .{exports.Cidr{ .address = own, .prefix = if (own == .ip4) 32 else 128 }});
    defer testing.allocator.free(client);
    // From a reserved port where the test may bind one (on macOS,
    // anyone; on Linux, root), as in the proof; else `insecure`.
    const caller = try connectFromReserved(listener.socket.address);
    defer caller.stream.close(io);
    const options: exports.Options = .{ .insecure = !caller.reserved };
    const rules = [_]exports.Rule{
        .{ .path = any, .client = .any, .options = options },
        .{ .path = named, .client = try .parse(client), .options = options },
    };
    const table: exports.Table = .{ .rules = &rules };
    var files: Files = .init(testing.allocator);
    defer files.deinit();
    var mounter: mount.Mount = .init(testing.allocator, &table, &files);
    defer mounter.deinit();
    const programs = [_]server.Program{mounter.program()};
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, server.serveTcp, .{ io, testing.allocator, &programs, &listener, .{} });

    var cred_buf: [64]u8 = undefined;
    var cw: Io.Writer = .fixed(&cred_buf);
    const auth: rpc.AuthSys = .{ .stamp = 0, .machine_name = "skynet", .uid = 0, .gid = 0 };
    try auth.encode(.init(&cw));
    var write_buf: [1024]u8 = undefined;
    var writer = caller.stream.writer(io, &write_buf);
    var read_buf: [1024]u8 = undefined;
    var reader = caller.stream.reader(io, &read_buf);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(testing.allocator);
    for ([_][]const u8{ any, named }, [_]u32{ 13, 0 }, 1..) |path, want, xid| {
        var args_buf: [sys.max_path + 8]u8 = undefined;
        var aw: Io.Writer = .fixed(&args_buf);
        try xdr.Encoder.init(&aw).string(path);
        try sendTestCall(&writer.interface, @intCast(xid), mount.prog, 1, cw.buffered(), aw.buffered());
        try rpc.record.read(&reader.interface, testing.allocator, &reply, 4096);
        // MNT3ERR_ACCES for `*`, MNT3_OK for the rule naming it.
        try testing.expectEqual(want, std.mem.readInt(u32, reply.items[24..28], .big));
    }
}

/// A TCP connection to `to` from the wildcard address, from a reserved
/// port if one binds, else from one the OS picks.
fn connectFromReserved(to: net.IpAddress) !struct { stream: net.Stream, reserved: bool } {
    const family: c_uint = if (to == .ip4) std.c.AF.INET else std.c.AF.INET6;
    const fd = std.c.socket(family, std.c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = std.c.close(fd);
    var reserved = false;
    for (600..1024) |port| {
        var from: net.IpAddress = if (to == .ip4) .{ .ip4 = .unspecified(@intCast(port)) } else .{ .ip6 = .unspecified(@intCast(port)) };
        var storage: Io.Threaded.PosixAddress = undefined;
        const len = Io.Threaded.addressToPosix(&from, &storage);
        if (std.c.bind(fd, &storage.any, len) == 0) {
            reserved = true;
            break;
        }
    }
    var storage: Io.Threaded.PosixAddress = undefined;
    const len = Io.Threaded.addressToPosix(&to, &storage);
    if (std.c.connect(fd, &storage.any, len) != 0) return error.ConnectFailed;
    return .{ .stream = .{ .socket = .{ .handle = fd, .address = to } }, .reserved = reserved };
}

fn sendTestCall(w: *Io.Writer, xid: u32, program: u32, proc: u32, cred: []const u8, args: []const u8) !void {
    var buf: [2048]u8 = undefined;
    var cw: Io.Writer = .fixed(&buf);
    const call: rpc.Call = .{ .xid = xid, .prog = program, .vers = 3, .proc = proc, .cred = .{ .flavor = .sys, .body = cred }, .verf = .none, .args = args };
    try call.encode(.init(&cw));
    try rpc.record.write(w, cw.buffered());
    try w.flush();
}

/// The lowest descriptor free now, as the next open gets it.
fn lowestFreeFd() !sys.Fd {
    var fd: sys.Fd = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.openDirSafe("/", &fd));
    sys.closeFd(fd);
    return fd;
}

test "calls cut off after their directory and name leave no descriptor open" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const nfs = f.nfs.program();
    const root = try f.rootHandle();
    const before = try lowestFreeFd();
    var a: Args = .{};
    for ([_]Proc{ .create, .mkdir, .symlink, .mknod, .rename }) |proc| {
        // The directory and name alone; RENAME's source alone.
        const e = a.start(root);
        try e.string("cut");
        const reply = try f.callWhole(nfs, @backingInt(proc), a.bytes());
        // GARBAGE_ARGS, accept_stat 4.
        try testing.expectEqual(4, std.mem.readInt(u32, reply[20..24], .big));
        try testing.expectEqual(before, try lowestFreeFd());
    }
    // RENAME whose target's directory is cut off after its handle.
    const e = a.start(root);
    try e.string("hal");
    try e.opaque_(&root);
    _ = try f.callWhole(nfs, @backingInt(Proc.rename), a.bytes());
    try testing.expectEqual(before, try lowestFreeFd());
}
