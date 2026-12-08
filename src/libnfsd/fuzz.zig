//! Fuzz tests: untrusted bytes through TCP record marking, through
//! `server.serveConnection`, and through `server.dispatch` to every
//! program, each message to be answered or dropped without crashing,
//! leaking, or logging an error; replies to the server's own calls; and
//! Linux's mount points. `zig build test` runs fixed pseudorandom inputs;
//! `zig build test --fuzz` searches. znfsd's state file has its own, in
//! [state.zig](../znfsd/state.zig).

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
const nlm = @import("nlm.zig");
const nsm = @import("nsm.zig");
const portmap = @import("portmap.zig");
const Locks = @import("locks.zig").Locks;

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
/// portmapper's, or SM_NOTIFY's), at times with the awaited XID and an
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

test "fuzz mount points" {
    try fuzz({}, mountPointOne);
}

/// Linux's mount points, which USB volume labels and FUSE mounts let
/// others name: any text unescapes without failing, and a path escaped as
/// `/proc/self/mountinfo` escapes it reads back as itself.
fn mountPointOne(_: void, smith: *Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const text = bytes(smith, &buf);
    const raw = try sys.unescapeMountPoint(testing.allocator, text);
    defer testing.allocator.free(raw);
    try testing.expect(raw.len <= text.len);

    // The kernel's `seq_path` escapes ` \t\n\\` as `\ooo`; paths hold no NUL.
    for (text) |*b| if (b.* == 0) {
        b.* = '/';
    };
    var escaped: [256 * 4]u8 = undefined;
    var w: Io.Writer = .fixed(&escaped);
    for (text) |b| switch (b) {
        ' ', '\t', '\n', '\\' => try w.print("\\{o:0>3}", .{b}),
        else => try w.writeByte(b),
    };
    const back = try sys.unescapeMountPoint(testing.allocator, w.buffered());
    defer testing.allocator.free(back);
    try testing.expectEqualStrings(text, back);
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
    /// Serves the calls (NLM's callbacks, at times).
    io: Io,
    out: []u8,
};

/// Programs as a daemon serves them, over a fresh export.
const Fixture = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    rules: [1]exports.Rule,
    map_entries: [2]exports.MapEntry,
    table: exports.Table,
    files: Files,
    nfs: nfs.Nfs,
    mount: mount.Mount,
    locks: Locks,
    nsm: nsm.Nsm,
    nlm: nlm.Nlm,
    portmap: portmap.Server,
    programs: [5]server.Program,
    /// The server's.
    io: Io,
    /// File handles seen in replies, to use in later calls.
    handles: [16][fh.size]u8,
    handle_count: usize,
    /// Handles claiming the export but naming what's outside it: its
    /// inode and generation, and on Linux its kernel handle.
    forged: [2][fh.size]u8,
    forged_count: usize,

    /// Exports with options from `smith`: read-only at times, any squash,
    /// and at times a map.
    fn init(f: *Fixture, io: Io, smith: *Smith) !void {
        const gpa = testing.allocator;
        f.tmp = testing.tmpDir(.{});
        errdefer f.tmp.cleanup();
        try f.tmp.dir.createDirPath(io, "share/dir");
        try f.tmp.dir.writeFile(io, .{ .sub_path = "share/hal", .data = "I'm sorry, Dave." });
        try f.tmp.dir.symLink(io, "hal", "share/link", .{});
        // Beside the export, what no reply may show.
        try f.tmp.dir.createDirPath(io, "outside");
        try f.tmp.dir.writeFile(io, .{ .sub_path = "outside/" ++ secret_name, .data = secret });
        try f.tmp.dir.symLink(io, "../outside", "share/escape", .{});
        var buf: [sys.max_path]u8 = undefined;
        const n = try f.tmp.dir.realPath(io, &buf);
        f.root = try std.fmt.allocPrint(gpa, "{s}/share", .{buf[0..n]});
        const squashes = [_]exports.Squash{ .none, .root, .all };
        f.rules = .{.{ .path = f.root, .client = .any, .options = .{
            .read_only = rarely(smith, 4),
            .squash = squashes[pick(smith, squashes.len)],
            .map = if (rarely(smith, 2)) "m" else null,
        } }};
        f.table = .{ .rules = &f.rules };
        f.map_entries = .{
            .{ .local = .{ .uid = std.c.getuid(), .gid = std.c.getgid() }, .remote = .{ .uid = 1000, .gid = 1000 } },
            .{ .local = .{ .uid = 65534 }, .remote = null },
        };
        try f.table.maps.put(gpa, "m", .{ .entries = &f.map_entries });
        f.files = .init(gpa);
        f.nfs = .init(gpa, &f.table, &f.files, "znfsd-f\x00".*);
        f.mount = .init(gpa, &f.table, &f.files);
        f.locks = .init(gpa);
        f.nsm = .init(gpa, 1);
        f.nlm = .init(gpa, &f.nfs, &f.locks, &f.nsm);
        f.portmap = .init(gpa);
        f.programs = .{ f.nfs.program(), f.mount.program(), f.nlm.program(), f.nsm.program(), f.portmap.program() };
        f.io = io;
        f.handle_count = 0;
        f.forged_count = 0;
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
        f.nlm.deinit(f.io);
        f.nsm.deinit();
        f.locks.deinit();
        f.mount.deinit();
        f.files.deinit();
        f.table.maps.deinit(testing.allocator);
        testing.allocator.free(f.root);
        f.tmp.cleanup();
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
        const marker = [_]u8{ 0, 0, 0, fh.size, fh.format_version };
        var i: usize = 0;
        while (std.mem.findPos(u8, reply, i, &marker)) |at| {
            if (at + 4 + fh.size > reply.len) break;
            if (f.handle_count < f.handles.len) {
                f.handles[f.handle_count] = reply[at + 4 ..][0..fh.size].*;
                f.handle_count += 1;
            }
            i = at + 4 + fh.size;
        }
    }
};

/// A file outside the export, whose name and contents no reply may hold.
const secret_name = "skynet-plans-for-judgment-day";
const secret = "Judgment Day is inevitable.";

/// A caller on a host whose portmapper nobody answers, so callbacks go
/// nowhere.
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
    send(&f, .tcp, out, mount.prog, 3, 1, cred, w.buffered());
    if (f.handle_count > 0) try f.forge();
    if (f.handle_count > 0) for ([_][]const u8{ "hal", "dir", "link" }) |name| {
        w = .fixed(&args);
        const e: xdr.Encoder = .init(&w);
        try e.opaque_(&f.handles[0]);
        try e.string(name);
        send(&f, .tcp, out, nfs.prog, nfs.vers, 3, cred, w.buffered());
    };

    for (0..pick(smith, 8) + 1) |_| {
        const protocol: net.Protocol = if (rarely(smith, 2)) .udp else .tcp;
        var message: [2048]u8 = undefined;
        const n = if (rarely(smith, 4)) bytes(smith, message[0..512]).len else try build(&f, smith, &message);
        sendRaw(&f, protocol, out, message[0..n]);
    }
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
    const proc: u32 = @intCast(pick(smith, 32));
    var cred_buf: [rpc.max_auth_bytes]u8 = undefined;
    const cred: rpc.OpaqueAuth = switch (pick(smith, 4)) {
        0 => .none,
        1, 2 => sys: {
            var auth: rpc.AuthSys = .{
                .stamp = 0,
                .machine_name = "skynet",
                .uid = switch (pick(smith, 4)) {
                    0, 1 => std.c.getuid(),
                    2 => 0,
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
    // Most NFS and NLM arguments start with a file handle.
    if (!rarely(smith, 4)) try handle(f, smith, e);
    for (0..pick(smith, 9)) |_| {
        switch (pick(smith, 5)) {
            0 => try handle(f, smith, e),
            1 => {
                const names = [_][]const u8{ "hal", "dir", "link", "escape", "art", ".", "..", "", "dir/hal", "../outside", "perihelion" };
                try e.string(names[pick(smith, names.len)]);
            },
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
    // NLM's `_MSG` procedures answer by calling back, waiting for the
    // caller's portmapper; skip them rather than wait.
    switch (rpc.decodeCall(message)) {
        .call => |call| if (call.prog == nlm.prog and call.proc >= 6 and call.proc <= 9) return,
        else => {},
    }
    const size: usize = if (protocol == .udp) server.max_datagram else out.len;
    const ctx: server.Context = .{ .io = f.io, .from = from, .protocol = protocol };
    const reply = server.dispatch(&f.programs, ctx, message, out[0..size]) orelse return;
    for ([_][]const u8{ secret, secret_name }) |s| if (std.mem.find(u8, reply, s) != null) {
        std.debug.panic("a reply holds {s}, from outside the export: {x}", .{ s, reply });
    };
    if (f.isForged(message) and nfsOk(message, reply)) {
        std.debug.panic("a handle to outside the export was answered OK: {x}", .{reply});
    }
    f.harvest(reply);
}
