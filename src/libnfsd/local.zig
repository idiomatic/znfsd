//! Whether a peer is the host itself: from loopback, the connection's own
//! address, or an address of the host's interfaces. A process on the host
//! calls from whichever of its addresses it reached, so `*`, which leaves
//! out loopback, must leave these out too (`exports.Peer.local`).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const exports = @import("exports.zig");
const rpc = @import("rpc.zig");

/// The most interface addresses kept; past them, the rest go unread
/// (a `Limit:` in docs/reference.md).
pub const max_addresses = 1024;

/// The least time between two reads of the host's addresses, so peers
/// that aren't the host, each a miss, can't make the server read them
/// more often.
pub const refresh_ns = std.time.ns_per_s;

/// Whether `peer` is the host itself: loopback, `own` (the connection's
/// local address, when known), or an address of the host's interfaces
/// (`Addresses.process`). An unspecified address, an adopted connection's,
/// isn't.
pub fn isLocal(io: Io, peer: net.IpAddress, own: ?net.IpAddress) bool {
    if (rpc.isLoopback(peer)) return true;
    if (isUnspecified(peer)) return false;
    if (own) |o| if (same(o, peer)) return true;
    return Addresses.process.has(io, peer);
}

/// The local address of the connected socket `handle`, or null where it
/// has none an export rule could name (another family, or an error).
pub fn socketAddress(handle: posix.socket_t) ?net.IpAddress {
    var storage: Io.Threaded.PosixAddress = undefined;
    var len: posix.socklen_t = @sizeOf(Io.Threaded.PosixAddress);
    if (std.c.getsockname(handle, &storage.any, &len) != 0) return null;
    return ipOf(&storage.any);
}

/// The host's interfaces' addresses, as last read: at the first `has`,
/// then again on a miss, at most once per `refresh_ns`.
pub const Addresses = struct {
    mutex: Io.Mutex = .init,
    list: [max_addresses]net.IpAddress = undefined,
    len: usize = 0,
    /// When last read, in awake-clock nanoseconds; null before the first.
    read_at: ?i96 = null,

    /// The process's own, which connections consult.
    pub var process: Addresses = .{};

    /// Whether `address` is one of the host's, rereading them on a miss
    /// if they're older than `refresh_ns`.
    pub fn has(a: *Addresses, io: Io, address: net.IpAddress) bool {
        a.mutex.lockUncancelable(io);
        defer a.mutex.unlock(io);
        if (a.read_at != null and a.holds(address)) return true;
        const now = Io.Timestamp.now(io, .awake).nanoseconds;
        if (a.read_at) |at| if (now - at < refresh_ns) return false;
        a.read();
        a.read_at = now;
        return a.holds(address);
    }

    fn holds(a: *const Addresses, address: net.IpAddress) bool {
        for (a.list[0..a.len]) |o| if (same(o, address)) return true;
        return false;
    }

    /// Rereads the interfaces' addresses; on failure, keeps the last.
    fn read(a: *Addresses) void {
        var first: ?*Ifaddrs = null;
        if (getifaddrs(&first) != 0) return;
        defer freeifaddrs(first);
        a.len = 0;
        var it = first;
        while (it) |ifa| : (it = ifa.next) {
            if (a.len == a.list.len) break;
            const sa = ifa.addr orelse continue;
            a.list[a.len] = ipOf(sa) orelse continue;
            a.len += 1;
        }
    }
};

/// `struct ifaddrs`, laid out alike in glibc, musl, and macOS.
const Ifaddrs = extern struct {
    next: ?*Ifaddrs,
    name: [*:0]const u8,
    flags: c_uint,
    addr: ?*const posix.sockaddr,
    netmask: ?*const posix.sockaddr,
    dstaddr: ?*const posix.sockaddr,
    data: ?*anyopaque,
};
extern "c" fn getifaddrs(out: *?*Ifaddrs) c_int;
extern "c" fn freeifaddrs(ifa: ?*Ifaddrs) void;

/// An IPv4 or IPv6 socket address as an `IpAddress`, a link-local one's
/// scope in its interface; null for other families.
fn ipOf(sa: *const posix.sockaddr) ?net.IpAddress {
    var storage: Io.Threaded.PosixAddress = undefined;
    switch (sa.family) {
        posix.AF.INET => storage.in = @as(*const posix.sockaddr.in, @ptrCast(@alignCast(sa))).*,
        posix.AF.INET6 => storage.in6 = @as(*const posix.sockaddr.in6, @ptrCast(@alignCast(sa))).*,
        else => return null,
    }
    var address = Io.Threaded.addressFromPosix(&storage);
    if (builtin.os.tag.isDarwin()) unembedScope(&address);
    return address;
}

/// macOS's kernel keeps a link-local address's scope in its third and
/// fourth bytes (KAME's embedded form), as `getifaddrs` reports it; moves
/// it to the interface, as `accept` reports peers.
fn unembedScope(address: *net.IpAddress) void {
    const a = switch (address.*) {
        .ip4 => return,
        .ip6 => |*a| a,
    };
    if (!isLinkLocal(a.bytes)) return;
    const scope = std.mem.readInt(u16, a.bytes[2..4], .big);
    if (scope == 0) return;
    if (a.interface.isNone()) a.interface = .{ .index = scope };
    a.bytes[2] = 0;
    a.bytes[3] = 0;
}

fn isLinkLocal(bytes: [16]u8) bool {
    return bytes[0] == 0xfe and bytes[1] & 0xc0 == 0x80;
}

fn isUnspecified(address: net.IpAddress) bool {
    return switch (exports.normalize(address)) {
        .ip4 => |a| std.mem.allEqual(u8, &a.bytes, 0),
        .ip6 => |a| std.mem.allEqual(u8, &a.bytes, 0),
    };
}

/// Whether `a` and `b` are one address, whatever their ports: IPv4-mapped
/// as IPv4, and link-local ones on one interface, where both name one.
fn same(a: net.IpAddress, b: net.IpAddress) bool {
    return switch (exports.normalize(a)) {
        .ip4 => |x| switch (exports.normalize(b)) {
            .ip4 => |y| std.mem.eql(u8, &x.bytes, &y.bytes),
            .ip6 => false,
        },
        .ip6 => |x| switch (exports.normalize(b)) {
            .ip4 => false,
            .ip6 => |y| std.mem.eql(u8, &x.bytes, &y.bytes) and
                (!isLinkLocal(x.bytes) or x.interface.isNone() or y.interface.isNone() or
                    x.interface.index == y.interface.index),
        },
    };
}

const testing = std.testing;

fn testAddress(text: []const u8) net.IpAddress {
    return net.IpAddress.parse(text, 0) catch unreachable;
}

test "one address whatever its port, IPv4-mapped as IPv4, link-local by interface" {
    try testing.expect(same(try .parse("10.1.2.3", 800), try .parse("::ffff:10.1.2.3", 2049)));
    try testing.expect(!same(testAddress("10.1.2.3"), testAddress("10.1.2.4")));
    try testing.expect(!same(testAddress("::1"), testAddress("0.0.0.1")));
    var on1: net.IpAddress = testAddress("fe80::1");
    on1.ip6.interface = .{ .index = 1 };
    var on2 = on1;
    on2.ip6.interface = .{ .index = 2 };
    try testing.expect(same(on1, on1));
    try testing.expect(!same(on1, on2));
    // A scope unknown on either side matches, as counting a peer local
    // only narrows what it reaches.
    try testing.expect(same(on1, testAddress("fe80::1")));
    // Scopes apply only to link-local addresses.
    var global1 = testAddress("2001:db8::1");
    global1.ip6.interface = .{ .index = 1 };
    var global2 = global1;
    global2.ip6.interface = .{ .index = 2 };
    try testing.expect(same(global1, global2));
}

test "macOS's embedded scope moves to the interface" {
    var embedded = testAddress("fe80:1::1");
    unembedScope(&embedded);
    try testing.expectEqual(1, embedded.ip6.interface.index);
    try testing.expect(same(embedded, testAddress("fe80::1")));
    var plain = testAddress("2001:db8:1::1");
    unembedScope(&plain);
    try testing.expect(plain.ip6.interface.isNone());
    try testing.expectEqual(0xb8, plain.ip6.bytes[3]);
}

// docs/reference.md, Exports, `*`: "every address but the host's own";
// and The host's addresses.
test "loopback, the connection's own address, and the host's interfaces' are local" {
    const io = testing.io;
    try testing.expect(isLocal(io, try .parse("127.0.0.1", 900), null));
    try testing.expect(isLocal(io, try .parse("::ffff:127.0.0.2", 900), null));
    try testing.expect(isLocal(io, try .parse("::1", 900), null));
    try testing.expect(!isLocal(io, try .parse("0.0.0.0", 0), null));
    // 192.0.2.0/24 is for documentation, so no host has it.
    try testing.expect(!isLocal(io, try .parse("192.0.2.66", 900), null));
    try testing.expect(isLocal(io, try .parse("192.0.2.66", 900), try .parse("192.0.2.66", 2049)));
    // lo0's link-local address on macOS, as `getifaddrs` gives it, its
    // scope embedded, on lo0 alone.
    if (builtin.os.tag.isDarwin()) {
        const lo0 = try net.IpAddress.resolve(io, "fe80::1%lo0", 900);
        try testing.expect(Addresses.process.has(io, lo0));
        var elsewhere = lo0;
        elsewhere.ip6.interface = .{ .index = lo0.ip6.interface.index + 1000 };
        try testing.expect(!Addresses.process.has(io, elsewhere));
    }
    // The address the host routes from, as its interfaces have it.
    const source = routeSource(io) orelse return error.SkipZigTest;
    try testing.expect(isLocal(io, source, null));
}

/// The address the host would send from toward a documentation address,
/// learned by connecting a UDP socket, which sends nothing; null without
/// a route.
fn routeSource(io: Io) ?net.IpAddress {
    const far: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 9 } };
    const s = far.connect(io, .{ .mode = .dgram, .protocol = .udp }) catch return null;
    defer s.close(io);
    var address = s.socket.address;
    address.setPort(0);
    return if (rpc.isLoopback(address) or isUnspecified(address)) null else address;
}
