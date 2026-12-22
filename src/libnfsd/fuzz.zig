//! Fuzz tests: untrusted bytes through TCP record marking, through
//! `server.serveConnection`, and through `server.dispatch` to every
//! program, each message to be answered or dropped without crashing,
//! leaking, or logging an error; and replies to the server's own calls.
//! `zig build test` runs fixed pseudorandom inputs; `zig build test
//! --fuzz` searches.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const testing = std.testing;
const Smith = testing.Smith;
const rpc = @import("rpc.zig");
const xdr = @import("xdr.zig");
const server = @import("server.zig");
const exports = @import("exports.zig");
const fh = @import("fh.zig");
const sys = @import("sys.zig");
const Files = @import("files.zig").Files;
const nfs = @import("nfs.zig");
const mount = @import("mount.zig");
const portmap = @import("portmap.zig");

/// Inputs each test runs without `--fuzz`, from a fixed seed.
const smoke_inputs = 300;

/// An `Io` for the server under test, whose own allocations aren't
/// `testing.allocator`'s. The fuzzer checks that for leaks after each
/// input, but `Io.Threaded` frees a group's task just after waking its
/// awaiter (`Group.Task.start`), so a call's task can outlive the input.
fn serverIo() Io.Threaded {
    return .init(std.heap.c_allocator, .{});
}

/// Runs `testOne` on fixed pseudorandom inputs, then fuzzes it.
fn fuzz(context: anytype, comptime testOne: fn (@TypeOf(context), *Smith) anyerror!void) !void {
    var prng: std.Random.DefaultPrng = .init(0x9000);
    var input: [16384]u8 = undefined;
    for (0..smoke_inputs) |_| {
        const len = prng.random().uintLessThan(usize, input.len);
        prng.random().bytes(input[0..len]);
        var smith: Smith = .{ .in = input[0..len] };
        try testOne(context, &smith);
    }
    try testing.fuzz(context, testOne, .{});
}

test "fuzz record marking" {
    try fuzz({}, recordOne);
}

fn recordOne(_: void, smith: *Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const max = pick(smith, 129);
    var reader: Io.Reader = .fixed(bytes(smith, &buf));
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(testing.allocator);
    while (true) {
        rpc.record.read(&reader, testing.allocator, &message, max) catch break;
        try testing.expect(message.items.len <= max);
    }
}

test "fuzz replies" {
    try fuzz({}, replyOne);
}

/// A datagram where the server awaits a reply to its own call (a
/// portmapper's), at times with the awaited XID and an
/// accepted SUCCESS header, then decoded as the portmapper client decodes
/// GETPORT's port and SET's and UNSET's answer.
fn replyOne(_: void, smith: *Smith) anyerror!void {
    var buf: [128]u8 = undefined;
    const xid = word(smith);
    const message = bytes(smith, &buf);
    if (message.len >= 4 and !rarely(smith, 4)) std.mem.writeInt(u32, message[0..4], xid, .big);
    if (message.len >= 24 and !rarely(smith, 4)) message[4..24].* = .{ 0, 0, 0, 1 } ++ @as([16]u8, @splat(0));
    switch (rpc.decodeReply(message, xid)) {
        .other => try testing.expect(message.len < 24 or std.mem.readInt(u32, message[0..4], .big) != xid),
        .failed => try testing.expect(message.len >= 24),
        .results => |results| {
            try testing.expectEqual(message.len - 24, results.len);
            var d: xdr.Decoder = .init(results);
            _ = d.u32_() catch {};
            d = .init(results);
            _ = d.boolean() catch {};
        },
    }
}

test "fuzz connection" {
    testing.log_level = .err; // refused records are logged as warnings
    var threaded = serverIo();
    defer threaded.deinit();
    try fuzz(threaded.io(), connectionOne);
}

/// Echoes procedure 1's arguments; answers others empty.
fn echo(_: *anyopaque, _: server.Context, call: rpc.Call, results: *Io.Writer) rpc.Reply {
    if (call.proc == 1) results.writeAll(call.args) catch return .system_err;
    return .success;
}

/// Serves one connection a stream of records split into fragments at
/// random, some lying about their lengths, some cut short, from a peer
/// that may share an address with no other; once it closes, the pool must
/// hold nothing.
fn connectionOne(io: Io, smith: *Smith) anyerror!void {
    var ptr: u8 = 0;
    const programs = [_]server.Program{.{ .prog = 400000, .low = 1, .high = 1, .ptr = &ptr, .handle = echo }};
    // Records past the kept buffers' 4 KiB, and a pool that makes calls
    // wait for each other.
    var pool: server.Pool = .{ .max_bytes = 8 * 1024, .max_bytes_per_address = 4 * 1024 };
    const options: server.ConnectionOptions = .{ .max_record = 16 * 1024, .max_calls = 1 + pick(smith, 4), .pool = &pool };
    const addresses = [_]net.IpAddress{ .{ .ip4 = .unspecified(0) }, from, .{ .ip6 = .{ .bytes = .{ 0x20, 0x01, 0x0d, 0xb8 } ++ @as([12]u8, @splat(1)), .port = 9 } } };
    var fds: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPair;
    var pair: [2]net.Stream = undefined;
    for (&pair, fds) |*s, fd| s.* = .{ .socket = .{ .handle = fd, .address = addresses[pick(smith, addresses.len)] } };
    defer pair[1].close(io);

    var served = try io.concurrent(server.serveConnection, .{ io, testing.allocator, &programs, pair[0], options });
    defer served.cancel(io) catch {};
    var drained = try io.concurrent(drain, .{ io, pair[1] });
    defer drained.cancel(io);

    var write_buf: [1024]u8 = undefined;
    var writer = pair[1].writer(io, &write_buf);
    var stream_buf: [96 * 1024]u8 = undefined;
    var sw: Io.Writer = .fixed(&stream_buf);
    for (0..pick(smith, 6) + 1) |_| writeRecord(smith, &sw) catch break;
    // At times, the peer stops mid-record.
    const sent = if (rarely(smith, 4)) pick(smith, sw.end + 1) else sw.end;
    writer.interface.writeAll(stream_buf[0..sent]) catch {};
    writer.interface.flush() catch {};
    pair[1].shutdown(io, .send) catch {};

    try served.await(io);
    drained.await(io);
    try testing.expectEqual(0, pool.held);
    try testing.expectEqual(0, pool.waiting);
    try testing.expectEqual(0, pool.open);
    try testing.expectEqual(0, pool.peers.count());
}

/// A call, or bytes, as one record of up to four fragments, their lengths
/// at times wrong.
fn writeRecord(smith: *Smith, w: *Io.Writer) !void {
    var args: [20 * 1024]u8 = undefined;
    const arg_len = switch (pick(smith, 3)) {
        0 => pick(smith, 64),
        1 => pick(smith, 8 * 1024),
        else => pick(smith, args.len),
    };
    smith.bytes(args[0..arg_len]);
    var message_buf: [21 * 1024]u8 = undefined;
    var mw: Io.Writer = .fixed(&message_buf);
    const message = if (rarely(smith, 4)) args[0..arg_len] else message: {
        const call: rpc.Call = .{ .xid = word(smith), .prog = 400000, .vers = 1, .proc = @intCast(pick(smith, 3)), .cred = .none, .verf = .none, .args = args[0..arg_len] };
        try call.encode(.init(&mw));
        break :message mw.buffered();
    };
    const fragments = pick(smith, 4) + 1;
    var at: usize = 0;
    for (0..fragments) |i| {
        const last = i + 1 == fragments;
        const len = if (last) message.len - at else pick(smith, message.len - at + 1);
        const told: u32 = if (rarely(smith, 16)) word(smith) & ~rpc.record.last_fragment else @intCast(len);
        const flag: u32 = if (last != rarely(smith, 16)) rpc.record.last_fragment else 0;
        try w.writeInt(u32, told | flag, .big);
        try w.writeAll(message[at..][0..len]);
        at += len;
    }
}

/// Reads replies until the server closes the connection.
fn drain(io: Io, stream: net.Stream) void {
    var buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &buf);
    _ = reader.interface.discardRemaining() catch {};
}

test "fuzz dispatch" {
    // Reply buffers as the servers size them, reused across inputs.
    const out = try std.heap.page_allocator.alloc(u8, 1024 * 1024 + 4096);
    defer std.heap.page_allocator.free(out);
    var threaded = serverIo();
    defer threaded.deinit();
    try fuzz(Dispatch{ .io = threaded.io(), .out = out }, dispatchOne);
}

/// What every input of `fuzz dispatch` shares.
const Dispatch = struct {
    /// Serves the calls.
    io: Io,
    out: []u8,
};

/// Programs as a daemon serves them, over a fresh export.
const Fixture = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    /// `root`'s `dir`, at times an export of its own, nested; or, so
    /// nested, `art` or `art/dir`, missing.
    nested: []const u8,
    nested_buf: [sys.max_path]u8,
    /// Whether `nested` is an export whose root is missing, which no call
    /// may make.
    nested_missing: bool,
    rules: [2]exports.Rule,
    /// The rules' UID lists.
    uids: [3]u32,
    table: exports.Table,
    /// Admits the setup's calls, which find the handles.
    setup_rules: [2]exports.Rule,
    setup_table: exports.Table,
    files: Files,
    nfs: nfs.Nfs,
    mount: mount.Mount,
    portmap: portmap.Server,
    programs: [3]server.Program,
    /// The server's.
    io: Io,
    /// File handles seen in replies, to use in later calls.
    handles: [16][fh.size]u8,
    handle_count: usize,
    /// Handles claiming the export but naming what's outside it: its
    /// inode and generation, and on Linux its kernel handle.
    forged: [2][fh.size]u8,
    forged_count: usize,
    /// Whether the export's root was made set-GID, as its parent is, so
    /// that directories made in it are too.
    inherits_setgid: bool,

    /// Exports with UID lists from `smith`: no writers, all, or the
    /// caller's UID or another's, and readers likewise.
    fn init(f: *Fixture, io: Io, smith: *Smith) !void {
        const gpa = testing.allocator;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "share/dir");
        var share: sys.Attr = undefined;
        if (sys.statAt(tmp.dir.handle, "share", &share) != .SUCCESS) return error.Stat;
        try tmp.dir.writeFile(io, .{ .sub_path = "share/hal", .data = "I'm sorry, Dave." });
        try tmp.dir.symLink(io, "hal", "share/link", .{});
        // Beside the export, what no reply may show.
        try tmp.dir.createDirPath(io, "outside");
        try tmp.dir.writeFile(io, .{ .sub_path = "outside/" ++ secret_name, .data = secret });
        try tmp.dir.symLink(io, "../outside", "share/escape", .{});
        var buf: [sys.max_path]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buf);
        const root = try std.fmt.allocPrint(gpa, "{s}/share", .{buf[0..n]});
        errdefer gpa.free(root);
        f.* = .{
            .tmp = tmp,
            .root = root,
            .nested = undefined,
            .nested_buf = undefined,
            .nested_missing = false,
            // These point into the fixture, so are set below.
            .rules = undefined,
            .table = undefined,
            .setup_rules = undefined,
            .setup_table = undefined,
            .nfs = undefined,
            .mount = undefined,
            .programs = undefined,
            // AUTH_NONE's nobody among them.
            .uids = .{ std.c.getuid(), 1000, nfs.anonymous_id },
            .files = .init(gpa),
            .portmap = .init(gpa),
            .io = io,
            .handles = undefined,
            .handle_count = 0,
            .forged = undefined,
            .forged_count = 0,
            .inherits_setgid = share.mode & std.posix.S.ISGID != 0,
        };
        f.nested = try std.fmt.bufPrint(&f.nested_buf, "{s}/dir", .{root});
        // Mostly the caller's loopback address named, as `*` leaves it
        // out; at times a second rule, for `dir` nested (or a missing root
        // in or past its place) or for the export again with another
        // client.
        const first = pickClient(smith);
        f.rules[0] = .{ .path = f.root, .client = try .parse(clients[first]), .options = pickOptions(f, smith) };
        var count: usize = 1;
        switch (pick(smith, 4)) {
            0, 1 => {},
            2 => {
                const missing = [_][]const u8{ "art", "art/dir" };
                const at = pick(smith, missing.len + 2);
                if (at < missing.len) {
                    f.nested = try std.fmt.bufPrint(&f.nested_buf, "{s}/{s}", .{ root, missing[at] });
                    f.nested_missing = true;
                }
                f.rules[1] = .{ .path = f.nested, .client = try .parse(clients[pickClient(smith)]), .options = pickOptions(f, smith) };
                count = 2;
            },
            else => {
                const second = pick(smith, clients.len);
                if (second != first) {
                    f.rules[1] = .{ .path = f.root, .client = try .parse(clients[second]), .options = pickOptions(f, smith) };
                    count = 2;
                }
            },
        }
        f.table = .{ .rules = f.rules[0..count] };
        for (f.setup_rules[0..count], f.rules[0..count]) |*s, r| {
            s.* = .{ .path = r.path, .client = try .parse("127.0.0.1"), .options = .{ .writers = .all, .readers = .all } };
        }
        f.setup_table = .{ .rules = f.setup_rules[0..count] };
        f.nfs = .init(gpa, &f.setup_table, &f.files, "znfsd-f\x00".*);
        f.mount = .init(gpa, &f.setup_table, &f.files);
        f.programs = .{ f.nfs.program(), f.mount.program(), f.portmap.program() };
    }

    /// Options with UID lists from `smith`, at times `setid` or
    /// `insecure`.
    fn pickOptions(f: *const Fixture, smith: *Smith) exports.Options {
        return .{
            .writers = pickUids(f, smith, .{ .list = &.{} }),
            .readers = pickUids(f, smith, .all),
            .setid = rarely(smith, 4),
            .insecure = rarely(smith, 4),
        };
    }

    /// A UID list: mostly `usual`, else all, none, or one of `uids`.
    fn pickUids(f: *const Fixture, smith: *Smith, usual: exports.Uids) exports.Uids {
        return switch (pick(smith, 5)) {
            0, 1 => usual,
            2 => .all,
            3 => .{ .list = &.{} },
            else => .{ .list = f.uids[pick(smith, f.uids.len)..][0..1] },
        };
    }

    /// Forges handles to what's outside the export from its root's,
    /// `handles[0]`.
    fn forge(f: *Fixture) !void {
        const io = f.io;
        var outside = try f.tmp.dir.openDir(io, "outside", .{});
        defer outside.close(io);
        const targets = [_]struct { dir: Io.Dir, name: [:0]const u8 }{
            .{ .dir = f.tmp.dir, .name = "outside" },
            .{ .dir = outside, .name = secret_name },
        };
        for (targets) |t| {
            var path_buf: [sys.max_path]u8 = undefined;
            const n = try t.dir.realPath(io, &path_buf);
            const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/{s}", .{ path_buf[0..n], t.name }, 0);
            defer testing.allocator.free(path);
            var attr: sys.Attr = undefined;
            if (sys.lstat(path, &attr) != .SUCCESS) return error.Lstat;
            var h = try fh.Handle.decode(&f.handles[0]);
            h.inode = attr.ino;
            h.generation = attr.gen;
            h.kernel = null;
            var k: sys.KernelHandle = undefined;
            if (sys.kernelHandle(t.dir.handle, t.name, &k)) h.kernel = k;
            f.forged[f.forged_count] = h.encode();
            f.forged_count += 1;
        }
    }

    fn deinit(f: *Fixture) void {
        f.portmap.deinit();
        f.mount.deinit();
        f.files.deinit();
        testing.allocator.free(f.root);
        // Whatever the rule, as a client may have locked a directory.
        makeRemovable(f.io, f.tmp.dir, "share");
        f.tmp.cleanup();
    }

    /// Serves the table under test, once the setup has its handles.
    fn useTable(f: *Fixture) void {
        f.nfs.setTable(&f.table);
        f.mount.setTable(&f.table);
    }

    /// Panics unless an `OK` reply was the caller's to get: MNT's handle
    /// only for an export whose rule admits `peer`, by address and source
    /// port; an NFS procedure only on a handle whose export's rule admits
    /// `peer` and the caller's UID for its class; and each handle a reply
    /// holds only in an export admitting `peer` and the UID as a reader.
    fn checkAdmission(f: *const Fixture, peer: exports.Peer, message: []const u8, reply: []const u8) void {
        const call = switch (rpc.decodeCall(message)) {
            .call => |call| call,
            else => return,
        };
        const results = switch (rpc.decodeReply(reply, call.xid)) {
            .results => |results| results,
            else => return,
        };
        if (results.len < 4 or std.mem.readInt(u32, results[0..4], .big) != 0) return;
        // The table being served: the setup's, then the one under test.
        const table = f.nfs.table;
        if (call.prog == mount.prog and call.proc == @backingInt(mount.Proc.mnt)) {
            var d: xdr.Decoder = .init(results[4..]);
            const h = fh.Handle.decode(d.opaque_(fh.size) catch &.{}) catch
                std.debug.panic("MNT answered OK without a handle: {x}", .{reply});
            const path = table.exportWithId(h.export_id) orelse
                std.debug.panic("MNT's handle names no export: {x}", .{reply});
            if (admitting(table, path, peer) == null) std.debug.panic("MNT of {s} answered OK to {f}, which its rules refuse: {x}", .{ path, peer.address, message });
            return;
        }
        if (call.prog != nfs.prog or call.vers != nfs.vers or call.proc == 0) return;
        const proc = std.enums.fromInt(nfs.Proc, call.proc) orelse return;
        const uid = switch (call.cred.flavor) {
            .sys => (rpc.AuthSys.decode(call.cred.body) catch return).uid,
            .none => nfs.anonymous_id,
            else => std.debug.panic("NFS answered OK under flavor {d}: {x}", .{ @backingInt(call.cred.flavor), message }),
        };
        var d: xdr.Decoder = .init(call.args);
        const h = fh.Handle.decode(d.opaque_(fh.size) catch &.{}) catch
            std.debug.panic("NFS answered OK without a handle: {x}", .{message});
        const path = table.exportWithId(h.export_id) orelse
            std.debug.panic("NFS answered OK on a handle of no export: {x}", .{message});
        const rule = (admitting(table, path, peer) orelse
            std.debug.panic("NFS answered OK in {s} to {f}, which its rules refuse: {x}", .{ path, peer.address, message }));
        const allowed = switch (needOf(proc)) {
            .host => true,
            .reader => reads(rule.options, uid),
            .writer => lists(rule.options.writers, uid),
        };
        if (!allowed) std.debug.panic("NFS {t} answered OK in {s} to UID {d}, which its rule refuses: {x}", .{ proc, path, uid, message });
        // READ's and READLINK's data are the client's to choose.
        if (proc == .read or proc == .readlink) return;
        var handles: Handles = .{ .reply = results };
        while (handles.next()) |held| {
            const found = fh.Handle.decode(held) catch continue;
            // An unknown export's ID is bytes that look like a handle.
            const other = table.exportWithId(found.export_id) orelse continue;
            const m = admitting(table, other, peer) orelse
                std.debug.panic("NFS {t} gave {f} a handle in {s}, which its rules refuse: {x}", .{ proc, peer.address, other, reply });
            if (!reads(m.options, uid)) std.debug.panic("NFS {t} gave UID {d} a handle in {s}, which its rule refuses: {x}", .{ proc, uid, other, reply });
        }
    }

    /// What each procedure needs past the host rule, as docs/reference.md's
    /// Identity and access, Procedures, gives it: written apart from
    /// `nfs.classOf` and `Options`, so a procedure the server misclasses
    /// fails here.
    const Need = enum { host, reader, writer };

    fn needOf(proc: nfs.Proc) Need {
        return switch (proc) {
            .null => .host,
            .getattr => .host,
            .access => .host,
            .fsinfo => .host,
            .fsstat => .host,
            .pathconf => .host,
            .lookup => .reader,
            .read => .reader,
            .readlink => .reader,
            .readdir => .reader,
            .readdirplus => .reader,
            .setattr => .writer,
            .write => .writer,
            .create => .writer,
            .mkdir => .writer,
            .symlink => .writer,
            .mknod => .writer,
            .remove => .writer,
            .rmdir => .writer,
            .rename => .writer,
            .link => .writer,
            .commit => .writer,
        };
    }

    /// Whether `uids` holds `uid`.
    fn lists(uids: exports.Uids, uid: u32) bool {
        return switch (uids) {
            .all => true,
            .list => |l| std.mem.indexOfScalar(u32, l, uid) != null,
        };
    }

    /// Whether `options` let `uid` read: a reader, or a writer.
    fn reads(options: exports.Options, uid: u32) bool {
        return lists(options.readers, uid) or lists(options.writers, uid);
    }

    /// Panics if a file in the export has set-UID or set-GID when no rule
    /// gives `setid`, as each mode clients set has them cleared.
    fn checkSetId(f: *Fixture) !void {
        for (f.table.rules) |r| if (r.options.setid) return;
        // A directory that hands its set-GID down gives it to new ones.
        if (f.inherits_setgid) return;
        try noSetId(f.io, f.tmp.dir, "share", 0);
    }

    /// Panics if a nested export's missing root was made, or a link or file
    /// in its place: a parent export's writer may make its missing
    /// ancestors, empty, but nothing in its place, nor move a directory
    /// onto the way to it.
    fn checkMissingRoot(f: *const Fixture) void {
        if (!f.nested_missing) return;
        // As a client may have made a directory on the way unsearchable.
        makeRemovable(f.io, f.tmp.dir, "share");
        var z: [sys.max_path + 1]u8 = undefined;
        var attr: sys.Attr = undefined;
        switch (sys.lstat(sys.toZ(&z, f.nested).?, &attr)) {
            .NOENT, .NOTDIR => {},
            else => std.debug.panic("a call made {s}, a missing export root", .{f.nested}),
        }
    }

    /// Panics if an MNT or UMNT looked something up (`opened`) of a path
    /// in no export admitting `peer` (MNT: by address and source port;
    /// UMNT: by address alone), by its components as named, ASCII letters
    /// compared ignoring case and other bytes exactly. Worked out apart
    /// from `exports.Table.mayHold`.
    fn checkUnlooked(f: *const Fixture, peer: exports.Peer, message: []const u8, opened: usize) void {
        if (opened == 0) return;
        const call = switch (rpc.decodeCall(message)) {
            .call => |call| call,
            else => return,
        };
        if (call.prog != mount.prog) return;
        const by_port = switch (std.enums.fromInt(mount.Proc, call.proc) orelse return) {
            .mnt => true,
            .umnt => false,
            else => return,
        };
        var d: xdr.Decoder = .init(call.args);
        const path = d.string(mount.max_path) catch return;
        var buf: [mount.max_path]u8 = undefined;
        const named = lexical(path, &buf) orelse
            std.debug.panic("MOUNT looked up {s}, which climbs above /: {x}", .{ path, message });
        for (f.nfs.table.rules) |*r| {
            if (rankOf(r, peer) == null) continue;
            if (by_port and !(r.options.insecure or peer.address.getPort() < 1024)) continue;
            if (beginsWith(named, r.path)) return;
        }
        std.debug.panic("MOUNT procedure {d} looked up {s}, in no export admitting {f}: {x}", .{ call.proc, path, peer.address, message });
    }

    /// Whether `message` is an NFS READLINK call.
    fn isReadlink(message: []const u8) bool {
        const call = switch (rpc.decodeCall(message)) {
            .call => |call| call,
            else => return false,
        };
        return call.prog == nfs.prog and call.vers == nfs.vers and call.proc == @backingInt(nfs.Proc.readlink);
    }

    /// Whether `message` is an NFS call whose first argument is a forged
    /// handle.
    fn isForged(f: *const Fixture, message: []const u8) bool {
        const call = switch (rpc.decodeCall(message)) {
            .call => |call| call,
            else => return false,
        };
        if (call.prog != nfs.prog or call.vers != nfs.vers or call.proc == 0) return false;
        var d: xdr.Decoder = .init(call.args);
        const h = d.opaque_(fh.size) catch return false;
        for (f.forged[0..f.forged_count]) |*forged| if (std.mem.eql(u8, h, forged)) return true;
        return false;
    }

    /// Keeps the file handles in a reply: opaques of handle size whose
    /// first byte is the format version.
    fn harvest(f: *Fixture, reply: []const u8) void {
        var handles: Handles = .{ .reply = reply };
        while (handles.next()) |h| {
            if (f.handle_count == f.handles.len) break;
            f.handles[f.handle_count] = h.*;
            f.handle_count += 1;
        }
    }
};

/// The rule admitting `peer` to the export at `path`, if one does: of
/// the rules for `path` covering `peer`'s address, the most specific (a
/// longer prefix, any CIDR before `*`, which leaves out loopback and the
/// host's own addresses), if it takes `peer`'s source port. Worked out
/// apart from `exports.Table`, so an error there can't hide one in the
/// server.
fn admitting(table: *const exports.Table, path: []const u8, peer: exports.Peer) ?*const exports.Rule {
    var best: ?*const exports.Rule = null;
    var best_rank: u32 = 0;
    for (table.rules) |*r| {
        if (!std.mem.eql(u8, r.path, path)) continue;
        const rank = rankOf(r, peer) orelse continue;
        if (best == null or rank > best_rank) {
            best = r;
            best_rank = rank;
        }
    }
    const rule = best orelse return null;
    return if (rule.options.insecure or peer.address.getPort() < 1024) rule else null;
}

/// How specific `r`'s client is, if it covers `peer`'s address, whatever
/// its port: a CIDR's prefix length plus one, `*` 0.
fn rankOf(r: *const exports.Rule, peer: exports.Peer) ?u32 {
    // IPv4-mapped addresses as IPv4.
    var address: [16]u8 = undefined;
    const plain: []const u8 = switch (peer.address) {
        .ip4 => |a| a.bytes[0..],
        .ip6 => |a| if (std.mem.eql(u8, a.bytes[0..12], &(@as([10]u8, @splat(0)) ++ [_]u8{ 0xff, 0xff }))) a.bytes[12..] else a.bytes[0..],
    };
    @memcpy(address[0..plain.len], plain);
    const ip = address[0..plain.len];
    const loopback = if (ip.len == 4) ip[0] == 127 else std.mem.eql(u8, ip, &(@as([15]u8, @splat(0)) ++ [_]u8{1}));
    return switch (r.client) {
        .any => if (loopback or peer.local) null else 0,
        .cidr => |c| rank: {
            const want: []const u8 = switch (c.address) {
                .ip4 => c.address.ip4.bytes[0..],
                .ip6 => c.address.ip6.bytes[0..],
            };
            if (want.len != ip.len) return null;
            for (0..c.prefix) |bit| {
                const mask = @as(u8, 0x80) >> @intCast(bit % 8);
                if (want[bit / 8] & mask != ip[bit / 8] & mask) return null;
            }
            break :rank 1 + @as(u32, c.prefix);
        },
    };
}

/// Absolute `path` with `.` and `..` taken by name, or null if it's
/// relative or `..` climbs above `/`; `out` as long as `path` holds it.
fn lexical(path: []const u8, out: []u8) ?[]const u8 {
    if (path.len == 0 or path[0] != '/') return null;
    var len: usize = 0;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (len == 0) return null;
            while (out[len - 1] != '/') len -= 1;
            len -= 1;
            continue;
        }
        out[len] = '/';
        @memcpy(out[len + 1 ..][0..part.len], part);
        len += 1 + part.len;
    }
    return if (len == 0) "/" else out[0..len];
}

/// Whether `path` begins with `prefix`'s whole components, ASCII letters
/// compared ignoring case and other bytes exactly.
fn beginsWith(path: []const u8, prefix: []const u8) bool {
    var want = std.mem.tokenizeScalar(u8, prefix, '/');
    var got = std.mem.tokenizeScalar(u8, path, '/');
    while (want.next()) |w| {
        const g = got.next() orelse return false;
        if (w.len != g.len) return false;
        for (w, g) |a, b| if (foldAscii(a) != foldAscii(b)) return false;
    }
    return true;
}

fn foldAscii(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + ('a' - 'A') else c;
}

/// The file handles in a reply: opaques of handle size whose first byte
/// is the format version.
const Handles = struct {
    reply: []const u8,
    at: usize = 0,

    fn next(hs: *Handles) ?*const [fh.size]u8 {
        const marker = [_]u8{ 0, 0, 0, fh.size, fh.format_version };
        const at = std.mem.findPos(u8, hs.reply, hs.at, &marker) orelse return null;
        if (at + 4 + fh.size > hs.reply.len) return null;
        hs.at = at + 4 + fh.size;
        return hs.reply[at + 4 ..][0..fh.size];
    }
};

/// Panics if `name` in `dir`, or anything under it, has set-UID or
/// set-GID, following no link (`sys.statAt`). Directories a client made
/// unreadable are made readable to search them.
fn noSetId(io: Io, dir: Io.Dir, name: [:0]const u8, depth: usize) !void {
    var attr: sys.Attr = undefined;
    if (sys.statAt(dir.handle, name, &attr) != .SUCCESS) return;
    if (attr.mode & (std.posix.S.ISUID | std.posix.S.ISGID) != 0) std.debug.panic("{s} has mode {o}, though no rule gives setid", .{ name, attr.mode });
    if (attr.mode & std.posix.S.IFMT != std.posix.S.IFDIR or depth == 8) return;
    if (sys.chmodIn(dir.handle, name, attr.mode | 0o700) != .SUCCESS) return error.Chmod;
    var sub = try dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
    defer sub.close(io);
    var it = sub.iterate();
    while (try it.next(io)) |entry| {
        var name_buf: [256]u8 = undefined;
        const entry_name = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{entry.name}, 0) catch continue;
        try noSetId(io, sub, entry_name, depth + 1);
    }
}

/// Makes `name` in `dir`, and every directory under it, searchable,
/// readable, and writable, following no link, so the tree can be
/// deleted.
fn makeRemovable(io: Io, dir: Io.Dir, name: [:0]const u8) void {
    var attr: sys.Attr = undefined;
    if (sys.statAt(dir.handle, name, &attr) != .SUCCESS) return;
    if (attr.mode & std.posix.S.IFMT != std.posix.S.IFDIR) return;
    if (sys.chmodIn(dir.handle, name, attr.mode | 0o700) != .SUCCESS) return;
    var sub = dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer sub.close(io);
    var it = sub.iterate();
    while (it.next(io) catch return) |entry| {
        if (entry.kind != .directory and entry.kind != .unknown) continue;
        var name_buf: [256]u8 = undefined;
        const entry_name = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{entry.name}, 0) catch continue;
        makeRemovable(io, sub, entry_name);
    }
}

/// Clients rules name: the caller's address mostly, else ranges that do
/// or don't hold it, `*` (which leaves loopback out), and IPv6 ones.
const clients = [_][]const u8{
    "127.0.0.1",
    "127.0.0.0/8",
    "::ffff:127.0.0.1",
    "*",
    "10.0.0.0/8",
    "::1",
    "0.0.0.0/0",
    "2001:db8::/32",
};

fn pickClient(smith: *Smith) usize {
    return if (rarely(smith, 2)) pick(smith, clients.len) else 0;
}

/// Where calls come from: mostly `from`, else the same address from an
/// unreserved port or IPv4-mapped, another host's, IPv6 loopback, or an
/// adopted connection's unspecified address; and at times, any of them
/// as the host itself (`pickPeer`).
const peers = [_]net.IpAddress{
    from,
    .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 40000 } },
    .{ .ip6 = .fromIp4(.{ .bytes = .{ 127, 0, 0, 1 }, .port = 700 }) },
    .{ .ip6 = .fromIp4(.{ .bytes = .{ 127, 0, 0, 1 }, .port = 1024 }) },
    .{ .ip4 = .{ .bytes = .{ 10, 1, 2, 3 }, .port = 1023 } },
    .{ .ip4 = .{ .bytes = .{ 10, 1, 2, 3 }, .port = 2049 } },
    .{ .ip6 = .loopback(9) },
    .{ .ip6 = .{ .bytes = .{ 0x20, 0x01, 0x0d, 0xb8 } ++ @as([12]u8, @splat(1)), .port = 9 } },
    .{ .ip4 = .unspecified(0) },
};

fn pickPeer(smith: *Smith) exports.Peer {
    return .{
        .address = if (rarely(smith, 2)) peers[pick(smith, peers.len)] else from,
        .local = rarely(smith, 4),
    };
}

/// A path MNT or UMNT may name: the export, inside it, through its links,
/// outside it, or spelled otherwise, past ASCII among them.
fn mntPath(f: *const Fixture, smith: *Smith, buf: []u8) ![]const u8 {
    const parent = std.fs.path.dirname(f.root).?;
    return switch (pick(smith, 19)) {
        16 => std.fmt.bufPrint(buf, "{s}/sh\u{e2}re/dir", .{parent}),
        17 => std.fmt.bufPrint(buf, "{s}/\u{f1}/deeper", .{parent}),
        18 => std.fmt.bufPrint(buf, "{s}/d\u{ed}r", .{f.root}),
        0 => f.root,
        1 => f.nested,
        2 => std.fmt.bufPrint(buf, "{s}/link", .{f.root}),
        3 => std.fmt.bufPrint(buf, "{s}/escape", .{f.root}),
        4 => std.fmt.bufPrint(buf, "{s}/escape/" ++ secret_name, .{f.root}),
        5 => std.fmt.bufPrint(buf, "{s}/..", .{f.root}),
        6 => std.fmt.bufPrint(buf, "{s}/../outside", .{f.root}),
        7 => std.fmt.bufPrint(buf, "{s}//", .{f.root}),
        8 => std.fmt.bufPrint(buf, "/{s}/./dir", .{f.root}),
        9 => std.fmt.bufPrint(buf, "{s}/dir/../..", .{f.root}),
        10 => std.fmt.bufPrint(buf, "{s}/hal", .{f.root}),
        11 => std.fmt.bufPrint(buf, "{s}/SHARE/DIR", .{parent}),
        12 => std.fmt.bufPrint(buf, "{s}/outside", .{parent}),
        13 => "/",
        14 => parent,
        else => std.fmt.bufPrint(buf, "{s}/dir/../../outside/" ++ secret_name, .{f.root}),
    };
}

/// A file outside the export, whose name and contents no reply may hold.
const secret_name = "skynet-plans-for-judgment-day";
const secret = "Judgment Day is inevitable.";

/// The caller's address.
const from: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 9 } };

fn dispatchOne(d: Dispatch, smith: *Smith) anyerror!void {
    const out = d.out;
    var f: Fixture = undefined;
    try f.init(d.io, smith);
    defer f.deinit();

    // Mount the export and look up its entries, for real handles.
    var cred_buf: [64]u8 = undefined;
    var cw: Io.Writer = .fixed(&cred_buf);
    const auth: rpc.AuthSys = .{ .stamp = 0, .machine_name = "hal", .uid = std.c.getuid(), .gid = std.c.getgid() };
    try auth.encode(.init(&cw));
    const cred: rpc.OpaqueAuth = .{ .flavor = .sys, .body = cw.buffered() };
    var args: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&args);
    try xdr.Encoder.init(&w).string(f.root);
    send(&f, .tcp, out, mount.prog, mount.vers, @backingInt(mount.Proc.mnt), cred, w.buffered());
    if (f.handle_count > 0) try f.forge();
    if (f.handle_count > 0) for ([_][]const u8{ "hal", "dir", "link" }) |name| {
        w = .fixed(&args);
        const e: xdr.Encoder = .init(&w);
        try e.opaque_(&f.handles[0]);
        try e.string(name);
        send(&f, .tcp, out, nfs.prog, nfs.vers, 3, cred, w.buffered());
    };
    f.useTable();
    const free_fd = try lowestFreeFd();

    for (0..pick(smith, 8) + 1) |_| {
        const protocol: net.Protocol = if (rarely(smith, 2)) .udp else .tcp;
        const peer = pickPeer(smith);
        var message: [2048]u8 = undefined;
        const n = if (rarely(smith, 4)) bytes(smith, message[0..512]).len else try build(&f, smith, &message);
        sendFrom(&f, protocol, peer, out, message[0..n]);
    }
    // Every call closes what it opens, whatever its arguments.
    if (try lowestFreeFd() != free_fd) @panic("a call left a descriptor open");
    try f.checkSetId();
    f.checkMissingRoot();
}

/// The lowest descriptor free now, as the next open gets it.
fn lowestFreeFd() !sys.Fd {
    var fd: sys.Fd = undefined;
    if (sys.openDirSafe("/", &fd) != .SUCCESS) return error.Open;
    sys.closeFd(fd);
    return fd;
}

/// Builds a call from parts: a program and version it serves (mostly), a
/// procedure, credentials, and arguments of handles, names, numbers, and
/// bytes.
fn build(f: *Fixture, smith: *Smith, buf: []u8) !usize {
    const program = f.programs[pick(smith, f.programs.len)];
    const version = if (rarely(smith, 8))
        word(smith)
    else
        program.low + @as(u32, @intCast(pick(smith, program.high - program.low + 1)));
    // MOUNT's few procedures mostly, MNT and UMNT taking paths.
    const proc: u32 = @intCast(pick(smith, if (program.prog == mount.prog and !rarely(smith, 4)) 6 else 32));
    var cred_buf: [rpc.max_auth_bytes]u8 = undefined;
    const cred: rpc.OpaqueAuth = switch (pick(smith, 4)) {
        0 => .none,
        1, 2 => sys: {
            var auth: rpc.AuthSys = .{
                .stamp = 0,
                .machine_name = "skynet",
                .uid = switch (pick(smith, 5)) {
                    0, 1 => std.c.getuid(),
                    2 => 0,
                    3 => 1000,
                    else => word(smith),
                },
                .gid = std.c.getgid(),
            };
            var gids: [rpc.AuthSys.max_gids]u32 = undefined;
            const n = pick(smith, gids.len + 1);
            for (gids[0..n]) |*g| g.* = word(smith);
            try auth.setGids(gids[0..n]);
            var cw: Io.Writer = .fixed(&cred_buf);
            try auth.encode(.init(&cw));
            break :sys .{ .flavor = .sys, .body = cw.buffered() };
        },
        else => .{ .flavor = @fromBackingInt(@intCast(pick(smith, 8))), .body = bytes(smith, cred_buf[0..64]) },
    };

    var args_buf: [1536]u8 = undefined;
    var aw: Io.Writer = .fixed(&args_buf);
    const e: xdr.Encoder = .init(&aw);
    const takes_path = program.prog == mount.prog and (proc == @backingInt(mount.Proc.mnt) or proc == @backingInt(mount.Proc.umnt));
    // Arguments shaped as the procedure takes them mostly, then at times
    // parts of any kind after.
    var shaped = true;
    if (takes_path and !rarely(smith, 4)) {
        var path_buf: [sys.max_path]u8 = undefined;
        try e.string(try mntPath(f, smith, &path_buf));
    } else if (program.prog == nfs.prog and !rarely(smith, 4)) {
        try nfsArgs(f, smith, e, proc);
    } else {
        shaped = false;
        // Most NFS arguments start with a file handle.
        if (!rarely(smith, 4)) try handle(f, smith, e);
    }
    for (0..if (shaped and !rarely(smith, 4)) 0 else pick(smith, 9)) |_| {
        switch (pick(smith, 5)) {
            0 => try handle(f, smith, e),
            1 => try entryName(smith, e),
            2 => try e.u32_(word(smith)),
            3 => try e.u64_(smith.value(u64)),
            else => {
                var buf_: [64]u8 = undefined;
                try aw.writeAll(bytes(smith, &buf_));
            },
        }
    }

    var mw: Io.Writer = .fixed(buf);
    const call: rpc.Call = .{
        .xid = word(smith),
        .prog = program.prog,
        .vers = version,
        .proc = proc,
        .cred = cred,
        .verf = .none,
        .args = aw.buffered(),
    };
    try call.encode(.init(&mw));
    return mw.end;
}

/// NFS arguments as `proc` takes them, from handles, names, attributes
/// to set, and numbers mostly small.
fn nfsArgs(f: *Fixture, smith: *Smith, e: xdr.Encoder, proc: u32) !void {
    try handle(f, smith, e);
    switch (std.enums.fromInt(nfs.Proc, proc) orelse return) {
        .null, .getattr, .readlink, .fsstat, .fsinfo, .pathconf => {},
        .access => try e.u32_(word(smith) & 0x3f),
        .setattr => {
            try sattr(smith, e);
            // The guard: mostly none.
            try e.boolean(rarely(smith, 4));
            if (rarely(smith, 4)) for (0..2) |_| try e.u32_(word(smith));
        },
        .lookup, .remove, .rmdir => try entryName(smith, e),
        .read, .commit => {
            try e.u64_(small(smith));
            try e.u32_(@truncate(small(smith)));
        },
        .write => {
            try e.u64_(small(smith));
            var data: [64]u8 = undefined;
            const n = bytes(smith, &data);
            try e.u32_(@intCast(n.len));
            try e.u32_(@intCast(pick(smith, 3))); // stable_how
            try e.opaque_(n);
        },
        .create => {
            try entryName(smith, e);
            const how = pick(smith, 3); // UNCHECKED, GUARDED, EXCLUSIVE
            try e.u32_(@intCast(how));
            if (how == 2) try e.u64_(smith.value(u64)) else try sattr(smith, e);
        },
        .mkdir => {
            try entryName(smith, e);
            try sattr(smith, e);
        },
        .symlink => {
            try entryName(smith, e);
            try sattr(smith, e);
            const targets = [_][]const u8{ "hal", "../outside", "/", "dir/hal", "escape/" ++ secret_name };
            try e.string(targets[pick(smith, targets.len)]);
        },
        .mknod => {
            try entryName(smith, e);
            const kind: u32 = @intCast(pick(smith, 8)); // ftype3, 0 none
            try e.u32_(kind);
            switch (kind) {
                3, 4 => {
                    try sattr(smith, e);
                    try e.u32_(word(smith));
                    try e.u32_(word(smith));
                },
                6, 7 => try sattr(smith, e),
                else => {},
            }
        },
        .rename => {
            try entryName(smith, e);
            try handle(f, smith, e);
            try entryName(smith, e);
        },
        .link => {
            try handle(f, smith, e);
            try entryName(smith, e);
        },
        .readdir, .readdirplus => {
            try e.u64_(small(smith)); // cookie
            try e.fixedOpaque(&(if (rarely(smith, 4)) @as([8]u8, @bitCast(smith.value(u64))) else @as([8]u8, @splat(0))));
            if (std.enums.fromInt(nfs.Proc, proc).? == .readdirplus) try e.u32_(@truncate(small(smith)));
            try e.u32_(@truncate(small(smith)));
        },
    }
}

/// Attributes to set (`sattr3`): mostly a mode, set-ID bits among them,
/// at times an owner, size, or times.
fn sattr(smith: *Smith, e: xdr.Encoder) !void {
    const modes = [_]u32{ 0o644, 0o4755, 0o2755, 0o6777, 0o1777, 0o7777, 0o755, 0 };
    try e.boolean(!rarely(smith, 4));
    try e.u32_(modes[pick(smith, modes.len)]);
    for (0..2) |_| {
        const owner = rarely(smith, 8);
        try e.boolean(owner);
        if (owner) try e.u32_(switch (pick(smith, 3)) {
            0 => std.c.getuid(),
            1 => 0,
            else => word(smith),
        });
    }
    const size = rarely(smith, 4);
    try e.boolean(size);
    if (size) try e.u64_(small(smith));
    for (0..2) |_| {
        const how: u32 = @intCast(pick(smith, 3)); // don't change, server's time, client's
        try e.u32_(how);
        if (how == 2) for (0..2) |_| try e.u32_(word(smith));
    }
}

/// A name likely to mean something in the export, or not.
fn entryName(smith: *Smith, e: xdr.Encoder) !void {
    const names = [_][]const u8{ "hal", "dir", "link", "escape", "art", ".", "..", "", "dir/hal", "../outside", "perihelion", "DIR", "Dir" };
    try e.string(names[pick(smith, names.len)]);
}

/// Mostly a small number (an offset, a count), at times any.
fn small(smith: *Smith) u64 {
    const v = smith.value(u64);
    return if (rarely(smith, 8)) v else v % 70000;
}

/// A handle from a reply, at times with bytes changed, or a forged one.
fn handle(f: *Fixture, smith: *Smith, e: xdr.Encoder) !void {
    if (f.handle_count == 0) return;
    if (rarely(smith, 8)) return e.opaque_(&f.forged[pick(smith, f.forged_count)]);
    var h = f.handles[pick(smith, f.handle_count)];
    if (rarely(smith, 4)) for (0..pick(smith, 4) + 1) |_| {
        h[pick(smith, h.len)] = @truncate(smith.value(u64));
    };
    try e.opaque_(&h);
}

/// Whether `reply` answers `call` with `NFS3_OK`.
fn nfsOk(call: []const u8, reply: []const u8) bool {
    const xid = std.mem.readInt(u32, call[0..4], .big);
    return switch (rpc.decodeReply(reply, xid)) {
        .results => |results| results.len >= 4 and std.mem.readInt(u32, results[0..4], .big) == 0,
        else => false,
    };
}

// Choices from whole `u64`s by plain arithmetic: replayed inputs give
// Smith eight bytes per value, and narrower types or ranges turn most of
// them into minimums, so fixed inputs would hardly vary.

fn pick(smith: *Smith, n: usize) usize {
    return @intCast(smith.value(u64) % n);
}

/// True one time in `n`, and never once input runs out (Smith then gives
/// zeros).
fn rarely(smith: *Smith, n: u64) bool {
    return smith.value(u64) % n == n - 1;
}

fn word(smith: *Smith) u32 {
    return @truncate(smith.value(u64));
}

fn bytes(smith: *Smith, buf: []u8) []u8 {
    const out = buf[0..pick(smith, buf.len + 1)];
    smith.bytes(out);
    return out;
}

fn send(f: *Fixture, protocol: net.Protocol, out: []u8, prog: u32, vers: u32, proc: u32, cred: rpc.OpaqueAuth, args: []const u8) void {
    var buf: [2048]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    const call: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = proc, .cred = cred, .verf = .none, .args = args };
    call.encode(.init(&w)) catch unreachable;
    sendRaw(f, protocol, out, w.buffered());
}

fn sendRaw(f: *Fixture, protocol: net.Protocol, out: []u8, message: []const u8) void {
    sendFrom(f, protocol, .{ .address = from, .local = false }, out, message);
}

fn sendFrom(f: *Fixture, protocol: net.Protocol, peer: exports.Peer, out: []u8, message: []const u8) void {
    const size: usize = if (protocol == .udp) server.max_datagram else out.len;
    const ctx: server.Context = .{ .io = f.io, .from = peer.address, .local = peer.local, .protocol = protocol };
    // Dispatch runs the call on this thread, which counts its lookups.
    sys.parents_opened = 0;
    const replied = server.dispatch(&f.programs, ctx, message, out[0..size]);
    f.checkUnlooked(peer, message, sys.parents_opened);
    const reply = replied orelse return;
    // READLINK answers with a target a client wrote, which may name the
    // secret (SYMLINK's `escape/` target); only its contents never leak.
    const leaks: []const []const u8 = if (Fixture.isReadlink(message)) &.{secret} else &.{ secret, secret_name };
    for (leaks) |s| if (std.mem.find(u8, reply, s) != null) {
        std.debug.panic("a reply holds {s}, from outside the export: {x}", .{ s, reply });
    };
    if (f.isForged(message) and nfsOk(message, reply)) {
        std.debug.panic("a handle to outside the export was answered OK: {x}", .{reply});
    }
    f.checkAdmission(peer, message, reply);
    f.harvest(reply);
}
