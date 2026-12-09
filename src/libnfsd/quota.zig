//! Limits on what client addresses may hold, so neither one address nor a
//! few can take it all.

const std = @import("std");
const net = std.Io.net;

/// An address as limits count it: IPv4 (IPv4-mapped too) whole, IPv6 by
/// its /64, which one subscriber typically holds.
pub const Peer = [16]u8;

/// The peer `address` counts as, or null for an unspecified one, as
/// embedders give for other address families.
pub fn peerOf(address: net.IpAddress) ?Peer {
    var key: Peer = @splat(0);
    switch (address) {
        .ip4 => |a| {
            if (std.mem.allEqual(u8, &a.bytes, 0)) return null;
            key[10..12].* = .{ 0xff, 0xff };
            key[12..].* = a.bytes;
        },
        .ip6 => |a| {
            if (net.Ip4Address.fromIp6(a)) |v4| return peerOf(.{ .ip4 = v4 });
            if (std.mem.allEqual(u8, &a.bytes, 0)) return null;
            key[0..8].* = a.bytes[0..8].*;
        },
    }
    return key;
}

/// An IPv6 /48, which one subscriber may hold: the largest end-site
/// assignment RIPE recommends, and what Hurricane Electric's free tunnels
/// give. Its /64s together hold at most `site_share` peers' limits, so
/// one subscriber can't fill a total, nor its reserve, with /64s.
pub const Site = [6]u8;

/// How many peers' limits a site's peers share.
pub const site_share = 4;

/// The site `address` counts in, or null for IPv4 (IPv4-mapped too) and
/// an unspecified address, which count only as peers.
pub fn siteOf(address: net.IpAddress) ?Site {
    return switch (address) {
        .ip4 => null,
        .ip6 => |a| if (net.Ip4Address.fromIp6(a) != null or std.mem.allEqual(u8, &a.bytes, 0)) null else a.bytes[0..6].*,
    };
}

/// How many a peer holds, and its site.
pub const Held = struct {
    peer: usize,
    site: usize = 0,
};

/// How many of something may be held, per peer and in all.
pub const Limits = struct {
    /// By any one peer.
    per_address: usize,
    /// In all.
    total: usize,
    /// The last of `total`, kept for peers holding fewer than
    /// `reserve_each`, so the few that fill the rest can't shut out the
    /// many that hold little.
    reserve: usize,
    reserve_each: usize,

    /// Whether a peer holding `held` may take one more while `count` are
    /// held in all. An unspecified peer (null) counts in no peer's limit,
    /// and gets none of the reserve.
    pub fn admits(l: Limits, count: usize, held: ?usize) bool {
        return l.admitsHeld(count, if (held) |h| .{ .peer = h } else null);
    }

    /// As `admits`, also limiting the peer's site to `site_share` peers'
    /// worth, the reserve's share included.
    pub fn admitsHeld(l: Limits, count: usize, held: ?Held) bool {
        if (count >= l.total) return false;
        const shared = count + l.reserve < l.total;
        const h = held orelse return shared;
        if (h.peer >= l.per_address or h.site >= l.per_address * site_share) return false;
        return shared or (h.peer < l.reserve_each and h.site < l.reserve_each * site_share);
    }
};

const testing = std.testing;

fn testAddress(text: []const u8) net.IpAddress {
    return net.IpAddress.parse(text, 0) catch unreachable;
}

test "peers count IPv4 whole, IPv6 by /64, and unspecified addresses not at all" {
    try testing.expectEqual(peerOf(testAddress("10.0.0.1")), peerOf(testAddress("::ffff:10.0.0.1")));
    try testing.expect(!std.meta.eql(peerOf(testAddress("10.0.0.1")), peerOf(testAddress("10.0.0.2"))));
    try testing.expectEqual(peerOf(testAddress("2001:db8::1")), peerOf(testAddress("2001:db8::ffff:1")));
    try testing.expect(!std.meta.eql(peerOf(testAddress("2001:db8::1")), peerOf(testAddress("2001:db8:0:1::1"))));
    try testing.expectEqual(null, peerOf(testAddress("0.0.0.0")));
    try testing.expectEqual(null, peerOf(testAddress("::")));
}

test "sites are IPv6 /48s; IPv4 has none" {
    try testing.expectEqual(siteOf(testAddress("2001:db8:1::1")), siteOf(testAddress("2001:db8:1:ffff::1")));
    try testing.expect(!std.meta.eql(siteOf(testAddress("2001:db8:1::1")), siteOf(testAddress("2001:db8:2::1"))));
    try testing.expectEqual(null, siteOf(testAddress("10.0.0.1")));
    try testing.expectEqual(null, siteOf(testAddress("::ffff:10.0.0.1")));
    try testing.expectEqual(null, siteOf(testAddress("::")));
}

test "a site's peers share a few peers' limits, and of the reserve" {
    const l: Limits = .{ .per_address = 4, .total = 100, .reserve = 20, .reserve_each = 2 };
    try testing.expect(l.admitsHeld(0, .{ .peer = 3, .site = 15 }));
    try testing.expect(!l.admitsHeld(0, .{ .peer = 0, .site = 16 }));
    // In the reserve, a site holding under four peers' `reserve_each`.
    try testing.expect(l.admitsHeld(80, .{ .peer = 1, .site = 7 }));
    try testing.expect(!l.admitsHeld(80, .{ .peer = 0, .site = 8 }));
}

test "the reserve goes to peers holding little" {
    const l: Limits = .{ .per_address = 4, .total = 10, .reserve = 3, .reserve_each = 2 };
    try testing.expect(l.admits(0, 0));
    try testing.expect(!l.admits(3, 4));
    // Seven held: only the reserve is left.
    try testing.expect(l.admits(6, 3));
    try testing.expect(!l.admits(7, 3));
    try testing.expect(!l.admits(7, 2));
    try testing.expect(l.admits(7, 1));
    try testing.expect(l.admits(9, 0));
    try testing.expect(!l.admits(10, 0));
    // Unspecified peers have no limit of their own, and no reserve.
    try testing.expect(l.admits(6, null));
    try testing.expect(!l.admits(7, null));
}
