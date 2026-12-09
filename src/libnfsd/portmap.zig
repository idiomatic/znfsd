//! Portmapper version 2 (RFC 1833, section 3): a server for hosts without
//! one, run by `service.Portmapper`, and a client for probing and
//! registering with an existing one.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const rpc = @import("rpc.zig");
const xdr = @import("xdr.zig");
const server = @import("server.zig");

pub const prog: u32 = 100000;
pub const vers: u32 = 2;
pub const port: u16 = 111;

/// Where launchd listens to start macOS's on-demand `rpcbind`.
const macos_tickle_socket = "/var/run/portmap.socket";

pub const Proc = enum(u32) {
    null = 0,
    set = 1,
    unset = 2,
    getport = 3,
    dump = 4,
    callit = 5,
    _,
};

/// IPPROTO_TCP and IPPROTO_UDP.
pub const Prot = enum(u32) {
    tcp = 6,
    udp = 17,
    _,
};

pub const Mapping = struct {
    prog: u32,
    vers: u32,
    prot: Prot,
    port: u32,

    pub fn decode(d: *xdr.Decoder) xdr.DecodeError!Mapping {
        return .{
            .prog = try d.u32_(),
            .vers = try d.u32_(),
            .prot = try d.enumeration(Prot),
            .port = try d.u32_(),
        };
    }

    pub fn encode(m: Mapping, e: xdr.Encoder) xdr.Encoder.Error!void {
        try e.u32_(m.prog);
        try e.u32_(m.vers);
        try e.enumeration(m.prot);
        try e.u32_(m.port);
    }
};

/// Who registered a mapping, as Linux's `rpcbind` tells (its
/// `is_localroot`): a loopback caller from a reserved port, where only root
/// can bind one, is the superuser; any other loopback caller is unknown.
pub const Owner = enum {
    superuser,
    unknown,

    /// The owner of a call from `address`, or null if it may not change
    /// the table at all, not being local.
    pub fn of(address: net.IpAddress, reserved: ReservedPorts) ?Owner {
        if (!isLocal(address)) return null;
        return switch (reserved) {
            .root_only => if (address.getPort() < reserved_ports_end) .superuser else .unknown,
            .any_user => .unknown,
        };
    }
};

/// Who can bind a reserved port that loopback calls come from.
pub const ReservedPorts = enum {
    /// Only root, as on Linux by default.
    root_only,
    /// Any user: macOS (10.14+) lets any user bind one on a wildcard
    /// address, and its datagrams to loopback leave from loopback.
    any_user,

    /// This host's.
    pub const host: ReservedPorts = if (builtin.os.tag.isDarwin()) .any_user else .root_only;
};

/// Ports below this are reserved.
const reserved_ports_end = 1024;
/// The lowest reserved port `Client.initReserved` takes, as `bindresvport`.
const reserved_ports_low = 512;

/// Reserved ports `Client.initReserved` skips, as libtirpc's
/// `bindresvport` does, lest it hold one a host service binds later; bit
/// `p - 512` stands for port `p`.
pub const ReservedSkips = std.bit_set.Static(reserved_ports_end - reserved_ports_low);

/// Where libtirpc reads the reserved ports `bindresvport` skips.
pub const reserved_skips_path = "/etc/bindresvport.blacklist";

/// Skipped where `reserved_skips_path` doesn't exist: ports commonly
/// assigned to host services (rsh's and syslog's 514, RIP's 520, DHCPv6's
/// 546 and 547, IPMI's 623, IPP's 631, LDAPS's 636, ASF's 664, Kerberos's
/// 749 and 750, rsync's 873, IMAPS's 993, POP3S's 995), after the list
/// distributions ship in it.
pub const default_reserved_skips = [_]u16{ 514, 520, 546, 547, 623, 631, 636, 664, 749, 750, 873, 993, 995 };

/// The ports to skip: those `reserved_skips_path` lists, one per line,
/// `#` starting a comment, as libtirpc reads it; else the defaults.
pub fn reservedSkips(io: Io) ReservedSkips {
    var buf: [16 * 1024]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, reserved_skips_path, &buf) catch return parseReservedSkips(null);
    return parseReservedSkips(text);
}

/// `reservedSkips`' parsing of the file's `text`, or of no file.
pub fn parseReservedSkips(text: ?[]const u8) ReservedSkips {
    var skips: ReservedSkips = .empty;
    const file = text orelse {
        for (default_reserved_skips) |p| skips.set(p - reserved_ports_low);
        return skips;
    };
    var lines = std.mem.tokenizeAny(u8, file, "\r\n");
    while (lines.next()) |line| {
        const content = line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len];
        const trimmed = std.mem.trim(u8, content, " \t");
        const p = std.fmt.parseInt(u16, trimmed, 10) catch continue;
        if (p >= reserved_ports_low and p < reserved_ports_end) skips.set(p - reserved_ports_low);
    }
    return skips;
}

/// The portmapper's table and RPC program; `service.Portmapper` serves it.
pub const Server = struct {
    gpa: std.mem.Allocator,
    /// Who can call from a reserved port, so whether one is the superuser.
    reserved_ports: ReservedPorts = .host,
    mutex: Io.Mutex = .init,
    mappings: std.ArrayList(Entry) = .empty,

    /// Mappings held at most; SET past them answers false. A full table's
    /// DUMP takes 20 KiB.
    pub const max_mappings = 1024;
    /// Of `max_mappings`, those only the superuser may take, so other
    /// local users can't fill the table against it.
    pub const superuser_reserve = 64;

    const Entry = struct {
        mapping: Mapping,
        owner: Owner,
    };

    pub fn init(gpa: std.mem.Allocator) Server {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Server) void {
        s.mappings.deinit(s.gpa);
    }

    pub fn program(s: *Server) server.Program {
        return .{ .prog = prog, .low = vers, .high = vers, .ptr = s, .handle = handle, .reply_bound = replyBound };
    }

    /// Adds a mapping for `owner` unless one for its program, version, and
    /// protocol exists, whoever's, as `rpcbind` refuses, or the table is
    /// full for `owner`; returns whether it was added.
    pub fn set(s: *Server, io: Io, m: Mapping, owner: Owner) error{ OutOfMemory, Canceled }!bool {
        try s.mutex.lock(io);
        defer s.mutex.unlock(io);
        for (s.mappings.items) |existing| {
            const e = existing.mapping;
            if (e.prog == m.prog and e.vers == m.vers and e.prot == m.prot) return false;
        }
        const room: usize = switch (owner) {
            .superuser => max_mappings,
            .unknown => max_mappings - superuser_reserve,
        };
        if (s.mappings.items.len >= room) return false;
        try s.mappings.append(s.gpa, .{ .mapping = m, .owner = owner });
        return true;
    }

    /// Removes every mapping for a program and version, unless one isn't
    /// `owner`'s and `owner` isn't the superuser, as `rpcbind`'s
    /// `map_unset` refuses; returns whether any was removed.
    pub fn unset(s: *Server, io: Io, program_: u32, version: u32, owner: Owner) Io.Cancelable!bool {
        try s.mutex.lock(io);
        defer s.mutex.unlock(io);
        if (owner != .superuser) for (s.mappings.items) |entry| {
            const m = entry.mapping;
            if (m.prog == program_ and m.vers == version and entry.owner != owner) return false;
        };
        var removed = false;
        var i: usize = 0;
        while (i < s.mappings.items.len) {
            const m = s.mappings.items[i].mapping;
            if (m.prog == program_ and m.vers == version) {
                _ = s.mappings.swapRemove(i);
                removed = true;
            } else i += 1;
        }
        return removed;
    }

    /// The port for a program, version, and protocol, or 0.
    pub fn getport(s: *Server, io: Io, program_: u32, version: u32, prot: Prot) Io.Cancelable!u32 {
        try s.mutex.lock(io);
        defer s.mutex.unlock(io);
        for (s.mappings.items) |entry| {
            const m = entry.mapping;
            if (m.prog == program_ and m.vers == version and m.prot == prot) return m.port;
        }
        return 0;
    }

    /// The owner of the mapping for a program, version, and protocol.
    pub fn ownerOf(s: *Server, io: Io, program_: u32, version: u32, prot: Prot) Io.Cancelable!?Owner {
        try s.mutex.lock(io);
        defer s.mutex.unlock(io);
        for (s.mappings.items) |entry| {
            const m = entry.mapping;
            if (m.prog == program_ and m.vers == version and m.prot == prot) return entry.owner;
        }
        return null;
    }

    /// Bytes of a full table's DUMP: each mapping after a `true`, then a
    /// `false`.
    pub const max_dump = max_mappings * 20 + 4;

    /// The most bytes of results each procedure writes, so a TCP call
    /// reserves no more than its reply needs.
    fn replyBound(_: *anyopaque, call: rpc.Call) usize {
        return switch (@as(Proc, @fromBackingInt(@intCast(call.proc)))) {
            .null, .callit, _ => 0,
            .set, .unset, .getport => 4,
            .dump => max_dump,
        };
    }

    fn handle(ptr: *anyopaque, ctx: server.Context, call: rpc.Call, results: *Io.Writer) rpc.Reply {
        const s: *Server = @ptrCast(@alignCast(ptr));
        return s.handleCall(ctx, call, results) catch |err| switch (err) {
            error.Truncated, error.TooLong, error.Invalid => .garbage_args,
            error.WriteFailed, error.OutOfMemory, error.Canceled => .system_err,
        };
    }

    fn handleCall(s: *Server, ctx: server.Context, call: rpc.Call, results: *Io.Writer) !rpc.Reply {
        const e: xdr.Encoder = .init(results);
        var d: xdr.Decoder = .init(call.args);
        switch (@as(Proc, @fromBackingInt(@intCast(call.proc)))) {
            .null => {},
            .set => {
                const m: Mapping = try .decode(&d);
                const owner = Owner.of(ctx.from, s.reserved_ports);
                try e.boolean(owner != null and try s.set(ctx.io, m, owner.?));
            },
            .unset => {
                const m: Mapping = try .decode(&d);
                const owner = Owner.of(ctx.from, s.reserved_ports);
                try e.boolean(owner != null and try s.unset(ctx.io, m.prog, m.vers, owner.?));
            },
            .getport => {
                const m: Mapping = try .decode(&d);
                try e.u32_(try s.getport(ctx.io, m.prog, m.vers, m.prot));
            },
            .dump => {
                // A datagram's source can be forged, and a full table's
                // DUMP is hundreds of times its call, so over UDP only
                // loopback gets one; others ask over TCP, as `rpcinfo -p`
                // does.
                if (ctx.protocol == .udp and !isLocal(ctx.from)) return .none;
                try s.mutex.lock(ctx.io);
                defer s.mutex.unlock(ctx.io);
                for (s.mappings.items) |entry| {
                    try e.boolean(true);
                    try entry.mapping.encode(e);
                }
                try e.boolean(false);
            },
            .callit, _ => return .proc_unavail,
        }
        return .success;
    }
};

/// Only local callers may change the table.
fn isLocal(address: net.IpAddress) bool {
    return switch (address) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| a.isLoopBack() or if (net.Ip4Address.fromIp6(a)) |v4| v4.bytes[0] == 127 else false,
    };
}

/// A client of a portmapper, over UDP.
pub const Client = struct {
    io: Io,
    socket: net.Socket,
    address: net.IpAddress,
    timeout: Io.Clock.Duration,

    pub const Error = net.IpAddress.BindError || net.Socket.SendError || error{ NoPortmapper, BadReply };

    /// Opens a client of the portmapper at `address`, usually the local one,
    /// bound to loopback if `address` is, so no other host's datagrams
    /// reach it.
    pub fn init(io: Io, address: net.IpAddress, timeout: Io.Clock.Duration) net.IpAddress.BindError!Client {
        return .{
            .io = io,
            .socket = try localFor(address, 0).bind(io, .{ .mode = .dgram, .protocol = .udp }),
            .address = address,
            .timeout = timeout,
        };
    }

    /// Opens a client from a reserved port, as `bindresvport` picks one
    /// (512 to 1023, skipping `skips`), so a portmapper takes its
    /// registrations as the superuser's; needs root. Fails with
    /// `AddressInUse` if every reserved port is taken or skipped.
    pub fn initReserved(io: Io, address: net.IpAddress, timeout: Io.Clock.Duration, skips: *const ReservedSkips) net.IpAddress.BindError!Client {
        const count = reserved_ports_end - reserved_ports_low;
        var start: u16 = undefined;
        io.random(std.mem.asBytes(&start));
        for (0..count) |i| {
            const local_port: u16 = @intCast(reserved_ports_low + (start + i) % count);
            if (skips.isSet(local_port - reserved_ports_low)) continue;
            const socket = localFor(address, local_port).bind(io, .{ .mode = .dgram, .protocol = .udp }) catch |err| switch (err) {
                error.AddressInUse => continue,
                else => |e| return e,
            };
            return .{ .io = io, .socket = socket, .address = address, .timeout = timeout };
        }
        return error.AddressInUse;
    }

    /// Where a client of `address` binds: loopback, of `address`'s family,
    /// if it's local; else the unspecified address.
    fn localFor(address: net.IpAddress, local_port: u16) net.IpAddress {
        return switch (address) {
            .ip4 => .{ .ip4 = if (isLocal(address)) .loopback(local_port) else .unspecified(local_port) },
            .ip6 => |a| .{ .ip6 = if (a.isLoopBack())
                .loopback(local_port)
            else if (isLocal(address))
                .fromIp4(.loopback(local_port))
            else
                .unspecified(local_port) },
        };
    }

    pub fn deinit(c: *Client) void {
        c.socket.close(c.io);
    }

    /// Whether a portmapper answers.
    pub fn ping(c: *Client) Error!void {
        var reply: [64]u8 = undefined;
        _ = try c.call(.null, null, &reply);
    }

    pub fn set(c: *Client, m: Mapping) Error!bool {
        return c.boolCall(.set, m);
    }

    pub fn unset(c: *Client, program_: u32, version: u32) Error!bool {
        return c.boolCall(.unset, .{ .prog = program_, .vers = version, .prot = .tcp, .port = 0 });
    }

    pub fn getport(c: *Client, program_: u32, version: u32, prot: Prot) Error!u32 {
        var reply: [64]u8 = undefined;
        var d: xdr.Decoder = .init(try c.call(.getport, .{ .prog = program_, .vers = version, .prot = prot, .port = 0 }, &reply));
        return d.u32_() catch error.BadReply;
    }

    fn boolCall(c: *Client, proc: Proc, m: Mapping) Error!bool {
        var reply: [64]u8 = undefined;
        var d: xdr.Decoder = .init(try c.call(proc, m, &reply));
        return d.boolean() catch error.BadReply;
    }

    /// Sends a call and returns its results, retrying once on timeout.
    /// Only a reply from the portmapper's address, to a random XID,
    /// counts, so another host can't forge one.
    fn call(c: *Client, proc: Proc, args: ?Mapping, reply_buf: []u8) Error![]const u8 {
        var xid: u32 = undefined;
        c.io.random(std.mem.asBytes(&xid));
        var args_buf: [16]u8 = undefined;
        var args_w: Io.Writer = .fixed(&args_buf);
        if (args) |m| m.encode(.init(&args_w)) catch unreachable;
        var call_buf: [64]u8 = undefined;
        var call_w: Io.Writer = .fixed(&call_buf);
        const message: rpc.Call = .{
            .xid = xid,
            .prog = prog,
            .vers = vers,
            .proc = @backingInt(proc),
            .cred = .none,
            .verf = .none,
            .args = args_w.buffered(),
        };
        message.encode(.init(&call_w)) catch unreachable;

        for (0..2) |_| {
            try c.socket.send(c.io, &c.address, call_w.buffered());
            // One deadline per attempt, so stray datagrams can't extend it.
            const deadline: Io.Timeout = .{ .deadline = .fromNow(c.io, c.timeout) };
            while (true) {
                const in = c.socket.receiveTimeout(c.io, reply_buf, deadline) catch |err| switch (err) {
                    error.Timeout => break,
                    error.Canceled => return error.Canceled,
                    else => return error.NoPortmapper,
                };
                if (!in.from.eql(&c.address)) continue;
                switch (rpc.decodeReply(in.data, xid)) {
                    .other => continue,
                    .failed => return error.BadReply,
                    .results => |results| return results,
                }
            }
        }
        return error.NoPortmapper;
    }
};

/// Asks launchd to start macOS's on-demand `rpcbind`; returns whether it
/// was asked. A no-op elsewhere.
pub fn wakeMacos(io: Io) bool {
    if (builtin.os.tag != .macos) return false;
    const address = net.UnixAddress.init(macos_tickle_socket) catch return false;
    const stream = address.connect(io) catch return false;
    stream.close(io);
    return true;
}

const testing = std.testing;

test "serve and use a portmapper on loopback" {
    const io = testing.io;
    var pmap: Server = .init(testing.allocator);
    defer pmap.deinit();
    const programs = [_]server.Program{pmap.program()};

    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    const udp = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer udp.close(io);
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, server.serveUdp, .{ io, testing.allocator, &programs, udp, null });

    var client: Client = try .init(io, udp.address, .{ .raw = .fromSeconds(2), .clock = .awake });
    defer client.deinit();
    try client.ping();

    const nfs: Mapping = .{ .prog = 100003, .vers = 3, .prot = .tcp, .port = 2049 };
    try testing.expect(try client.set(nfs));
    try testing.expect(!try client.set(nfs));
    try testing.expect(try client.set(.{ .prog = 100003, .vers = 3, .prot = .udp, .port = 2049 }));
    try testing.expectEqual(2049, try client.getport(100003, 3, .tcp));
    try testing.expectEqual(0, try client.getport(100005, 3, .tcp));
    try testing.expect(try client.unset(100003, 3));
    try testing.expectEqual(0, try client.getport(100003, 3, .udp));
    try testing.expect(!try client.unset(100003, 3));
}

test "the table holds at most max_mappings, the last few the superuser's" {
    var s: Server = .init(testing.allocator);
    defer s.deinit();
    const others = Server.max_mappings - Server.superuser_reserve;
    for (0..others) |i| {
        try testing.expect(try s.set(testing.io, .{ .prog = 400000 + @as(u32, @intCast(i)), .vers = 1, .prot = .udp, .port = 1 }, .unknown));
    }
    try testing.expect(!try s.set(testing.io, .{ .prog = 300000, .vers = 1, .prot = .udp, .port = 1 }, .unknown));
    for (others..Server.max_mappings) |i| {
        try testing.expect(try s.set(testing.io, .{ .prog = 400000 + @as(u32, @intCast(i)), .vers = 1, .prot = .udp, .port = 1 }, .superuser));
    }
    try testing.expect(!try s.set(testing.io, .{ .prog = 300000, .vers = 1, .prot = .udp, .port = 1 }, .superuser));
    try testing.expect(try s.unset(testing.io, 400000, 1, .unknown));
    try testing.expect(try s.set(testing.io, .{ .prog = 300000, .vers = 1, .prot = .udp, .port = 1 }, .superuser));
}

test "only local callers change the table, from a reserved port as the superuser" {
    try testing.expect(isLocal(.{ .ip4 = .loopback(0) }));
    try testing.expect(isLocal(.{ .ip6 = .loopback(0) }));
    try testing.expect(isLocal(.{ .ip6 = .fromIp4(.loopback(0)) }));
    try testing.expect(!isLocal(try .parse("192.168.64.4", 0)));
    try testing.expect(!isLocal(try .parse("fd00::1", 0)));
    try testing.expectEqual(.superuser, Owner.of(.{ .ip4 = .loopback(1023) }, .root_only));
    try testing.expectEqual(.superuser, Owner.of(.{ .ip6 = .loopback(600) }, .root_only));
    try testing.expectEqual(.unknown, Owner.of(.{ .ip4 = .loopback(1024) }, .root_only));
    try testing.expectEqual(.unknown, Owner.of(.{ .ip6 = .fromIp4(.loopback(40000)) }, .root_only));
    try testing.expectEqual(null, Owner.of(try .parse("192.168.64.4", 600), .root_only));
    // Where any user binds them, a reserved port proves nothing.
    try testing.expectEqual(.unknown, Owner.of(.{ .ip4 = .loopback(1023) }, .any_user));
    try testing.expectEqual(null, Owner.of(try .parse("192.168.64.4", 600), .any_user));
}

test "other local users can't unset or replace the superuser's mappings" {
    const io = testing.io;
    var s: Server = .init(testing.allocator);
    defer s.deinit();
    // As on Linux, whatever the host.
    s.reserved_ports = .root_only;
    const programs = [_]server.Program{s.program()};
    const root: net.IpAddress = .{ .ip4 = .loopback(700) };
    const skynet: net.IpAddress = .{ .ip4 = .loopback(40000) };
    const nfs: Mapping = .{ .prog = 100003, .vers = 3, .prot = .tcp, .port = 2049 };
    try testing.expect(try change(&programs, root, .set, nfs));
    try testing.expectEqual(.superuser, try s.ownerOf(io, 100003, 3, .tcp));
    // Neither unset nor set over by an unprivileged port.
    try testing.expect(!try change(&programs, skynet, .unset, nfs));
    try testing.expect(!try change(&programs, skynet, .set, .{ .prog = 100003, .vers = 3, .prot = .tcp, .port = 6666 }));
    try testing.expectEqual(2049, try s.getport(io, 100003, 3, .tcp));
    // Unknown owners unset their own; the superuser anyone's.
    const art: Mapping = .{ .prog = 400000, .vers = 1, .prot = .udp, .port = 4000 };
    try testing.expect(try change(&programs, skynet, .set, art));
    try testing.expectEqual(.unknown, try s.ownerOf(io, 400000, 1, .udp));
    try testing.expect(try change(&programs, skynet, .unset, art));
    try testing.expect(try change(&programs, skynet, .set, art));
    try testing.expect(try change(&programs, root, .unset, art));
    try testing.expect(try change(&programs, root, .unset, nfs));
    try testing.expectEqual(0, try s.getport(io, 100003, 3, .tcp));
}

/// Calls SET or UNSET on `programs` from `from`; returns its answer.
fn change(programs: []const server.Program, from: net.IpAddress, proc: Proc, m: Mapping) !bool {
    var args_buf: [16]u8 = undefined;
    var args: Io.Writer = .fixed(&args_buf);
    try m.encode(.init(&args));
    var call_buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&call_buf);
    const call: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = @backingInt(proc), .cred = .none, .verf = .none, .args = args.buffered() };
    try call.encode(.init(&w));
    var out: [128]u8 = undefined;
    const ctx: server.Context = .{ .io = testing.io, .from = from, .protocol = .udp };
    const reply = server.dispatch(programs, ctx, w.buffered(), &out).?;
    return std.mem.readInt(u32, reply[24..28], .big) == 1;
}

test "on macOS, where any user binds a reserved port, no caller is the superuser" {
    const io = testing.io;
    var s: Server = .init(testing.allocator);
    defer s.deinit();
    const programs = [_]server.Program{s.program()};
    const nfs: Mapping = .{ .prog = 100003, .vers = 3, .prot = .tcp, .port = 2049 };
    try testing.expect(try change(&programs, .{ .ip4 = .loopback(700) }, .set, nfs));
    const mac = builtin.os.tag.isDarwin();
    try testing.expectEqual(if (mac) Owner.unknown else Owner.superuser, (try s.ownerOf(io, 100003, 3, .tcp)).?);
}

test "DUMP over UDP answers only loopback" {
    var s: Server = .init(testing.allocator);
    defer s.deinit();
    const programs = [_]server.Program{s.program()};
    try testing.expect(try s.set(testing.io, .{ .prog = 100003, .vers = 3, .prot = .udp, .port = 2049 }, .superuser));
    var call_buf: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&call_buf);
    const call: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = @backingInt(Proc.dump), .cred = .none, .verf = .none, .args = &.{} };
    try call.encode(.init(&w));
    var out: [128]u8 = undefined;
    const skynet = try net.IpAddress.parse("192.168.64.66", 111);
    for ([_]net.IpAddress{ .{ .ip4 = .loopback(700) }, skynet, skynet }, [_]net.Protocol{ .udp, .udp, .tcp }, [_]bool{ true, false, true }) |from, protocol, answered| {
        const ctx: server.Context = .{ .io = testing.io, .from = from, .protocol = protocol };
        const reply = server.dispatch(&programs, ctx, w.buffered(), &out);
        try testing.expectEqual(answered, reply != null);
        if (reply) |r| try testing.expectEqual(24 + 24, r.len);
    }
}

test "CALLIT is unavailable, so the portmapper relays no calls" {
    var s: Server = .init(testing.allocator);
    defer s.deinit();
    const programs = [_]server.Program{s.program()};
    try testing.expect(try s.set(testing.io, .{ .prog = 100003, .vers = 3, .prot = .udp, .port = 2049 }, .superuser));
    // CALLIT's arguments: program, version, procedure, and its arguments.
    const args = "\x00\x01\x86\xa3\x00\x00\x00\x03\x00\x00\x00\x00\x00\x00\x00\x00";
    var call_buf: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&call_buf);
    const call: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = @backingInt(Proc.callit), .cred = .none, .verf = .none, .args = args };
    try call.encode(.init(&w));
    var out: [128]u8 = undefined;
    for ([_]net.Protocol{ .udp, .tcp }) |protocol| {
        const ctx: server.Context = .{ .io = testing.io, .from = .{ .ip4 = .loopback(700) }, .protocol = protocol };
        const reply = server.dispatch(&programs, ctx, w.buffered(), &out).?;
        try testing.expectEqual(@backingInt(rpc.AcceptStat.proc_unavail), std.mem.readInt(u32, reply[20..24], .big));
    }
}

test "replies get only the room they need, a full table's DUMP included" {
    var s: Server = .init(testing.allocator);
    defer s.deinit();
    const programs = [_]server.Program{s.program()};
    for (0..Server.max_mappings) |i| {
        try testing.expect(try s.set(testing.io, .{ .prog = 400000 + @as(u32, @intCast(i)), .vers = 1, .prot = .udp, .port = 1 }, .superuser));
    }
    const max_record = 64 * 1024;
    var args_buf: [16]u8 = undefined;
    var args: Io.Writer = .fixed(&args_buf);
    try Mapping.encode(.{ .prog = 400000, .vers = 1, .prot = .udp, .port = 0 }, .init(&args));
    var out: [max_record]u8 = undefined;
    for ([_]Proc{ .null, .getport, .dump, .set, .unset }, [_]usize{ 0, 4, Server.max_dump, 4, 4 }) |proc, results| {
        var call_buf: [64]u8 = undefined;
        var w: Io.Writer = .fixed(&call_buf);
        const call: rpc.Call = .{ .xid = 1, .prog = prog, .vers = vers, .proc = @backingInt(proc), .cred = .none, .verf = .none, .args = if (proc == .null or proc == .dump) &.{} else args.buffered() };
        try call.encode(.init(&w));
        const room = server.replyRoom(&programs, w.buffered(), max_record);
        try testing.expectEqual(@max(server.max_status_reply, 24 + results), room);
        // What each writes fits the room it's given.
        const ctx: server.Context = .{ .io = testing.io, .from = .{ .ip4 = .loopback(700) }, .protocol = .tcp };
        const reply = server.dispatch(&programs, ctx, w.buffered(), out[0..room]).?;
        try testing.expectEqual(0, std.mem.readInt(u32, reply[20..24], .big));
        try testing.expectEqual(24 + results, reply.len);
    }
}

test "no portmapper times out" {
    const io = testing.io;
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    // A bound socket that never answers.
    const silent = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer silent.close(io);
    var client: Client = try .init(io, silent.address, .{ .raw = .fromMilliseconds(50), .clock = .awake });
    defer client.deinit();
    try testing.expectError(error.NoPortmapper, client.ping());
}

test "GETPORT replies count only from the portmapper" {
    const io = testing.io;
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    const pmap = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer pmap.close(io);
    const skynet = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer skynet.close(io);
    const Peer = struct {
        fn run(io_: Io, p: net.Socket, s: net.Socket) void {
            var buf: [512]u8 = undefined;
            const in = p.receive(io_, &buf) catch return;
            var answer: [28]u8 = undefined;
            @memcpy(answer[0..4], in.data[0..4]);
            @memcpy(answer[4..24], &(.{ 0, 0, 0, 1 } ++ @as([16]u8, @splat(0))));
            // A forged reply from elsewhere first, then the real one.
            std.mem.writeInt(u32, answer[24..28], 6666, .big);
            s.send(io_, &in.from, &answer) catch return;
            std.mem.writeInt(u32, answer[24..28], 2049, .big);
            p.send(io_, &in.from, &answer) catch return;
        }
    };
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, Peer.run, .{ io, pmap, skynet });
    var client: Client = try .init(io, pmap.address, .{ .raw = .fromSeconds(2), .clock = .awake });
    defer client.deinit();
    try testing.expectEqual(2049, try client.getport(100021, 4, .udp));
}

test "stray datagrams don't hold a call past its timeout" {
    const io = testing.io;
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    const silent = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer silent.close(io);
    const stray = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer stray.close(io);
    var client: Client = try .init(io, silent.address, .{ .raw = .fromMilliseconds(200), .clock = .awake });
    defer client.deinit();
    const Stray = struct {
        /// A datagram every 30 ms for 3 s, each of which used to restart
        /// the call's timeout.
        fn run(io_: Io, s: net.Socket, to: net.IpAddress) void {
            for (0..100) |_| {
                s.send(io_, &to, "skynet") catch return;
                io_.sleep(.fromMilliseconds(30), .awake) catch return;
            }
        }
    };
    var to: net.IpAddress = loopback;
    to.setPort(client.socket.address.getPort());
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, Stray.run, .{ io, stray, to });
    const start: Io.Clock.Timestamp = .now(io, .awake);
    try testing.expectError(error.NoPortmapper, client.ping());
    // Two attempts of 200 ms each, with room for a slow host.
    try testing.expect(start.durationTo(.now(io, .awake)).raw.toMilliseconds() < 1500);
}

test "a client of a local portmapper binds loopback, of its family" {
    const io = testing.io;
    var v4: Client = try .init(io, .{ .ip4 = .loopback(111) }, .{ .raw = .fromMilliseconds(50), .clock = .awake });
    defer v4.deinit();
    try testing.expect(v4.socket.address.ip4.eql(.loopback(v4.socket.address.getPort())));
    var v6: Client = Client.init(io, .{ .ip6 = .loopback(111) }, .{ .raw = .fromMilliseconds(50), .clock = .awake }) catch |err| switch (err) {
        // A host without IPv6.
        error.AddressUnavailable, error.AddressFamilyUnsupported => return,
        else => |e| return e,
    };
    defer v6.deinit();
    try testing.expect(v6.socket.address.ip6.isLoopBack());
    try testing.expectEqual(Client.localFor(.{ .ip6 = .fromIp4(.loopback(111)) }, 0).ip6, net.Ip6Address.fromIp4(.loopback(0)));
    try testing.expectEqual(Client.localFor(try .parse("192.168.64.4", 111), 0).ip4, net.Ip4Address.unspecified(0));
}

test "reserved ports skip the blacklist's, or by default those of host services" {
    var skips = parseReservedSkips(null);
    for (default_reserved_skips) |p| try testing.expect(skips.isSet(p - reserved_ports_low));
    try testing.expectEqual(default_reserved_skips.len, skips.count());
    skips = parseReservedSkips("# comment\n600\n 601 # IPP\n\n70000\n100\nart\n1023\r\n");
    try testing.expectEqual(3, skips.count());
    for ([_]u16{ 600, 601, 1023 }) |p| try testing.expect(skips.isSet(p - reserved_ports_low));
    // Every port skipped: none to take.
    try testing.expectError(error.AddressInUse, Client.initReserved(testing.io, .{ .ip4 = .loopback(111) }, .{ .raw = .fromMilliseconds(50), .clock = .awake }, &.full));
}

test "a reserved client binds loopback on a port not skipped" {
    const io = testing.io;
    // Only root binds one on loopback, macOS's users only on a wildcard.
    if (std.c.geteuid() != 0) return error.SkipZigTest;
    var skips: ReservedSkips = .full;
    // Two ports, lest another process hold one.
    skips.unset(731 - reserved_ports_low);
    skips.unset(732 - reserved_ports_low);
    var client = Client.initReserved(io, .{ .ip4 = .loopback(111) }, .{ .raw = .fromMilliseconds(50), .clock = .awake }, &skips) catch |err| switch (err) {
        error.AddressInUse => return error.SkipZigTest,
        else => |e| return e,
    };
    defer client.deinit();
    const local = client.socket.address;
    try testing.expect(local.getPort() == 731 or local.getPort() == 732);
    try testing.expect(local.ip4.eql(.loopback(local.getPort())));
}
