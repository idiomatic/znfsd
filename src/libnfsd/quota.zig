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

/// The peer an address written as text (`nsm.addressText`) counts as.
pub fn peerOfText(text: []const u8) ?Peer {
    return peerOf(net.IpAddress.parse(text, 0) catch return null);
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

    /// As held once `more` are taken.
    pub fn plus(h: Held, more: usize) Held {
        return .{ .peer = h.peer + more, .site = h.site + more };
    }
};

/// Counts of what each peer and site holds, without zeros.
pub const Tally = struct {
    peers: std.AutoHashMapUnmanaged(Peer, usize) = .empty,
    sites: std.AutoHashMapUnmanaged(Site, usize) = .empty,

    pub fn deinit(t: *Tally, gpa: std.mem.Allocator) void {
        t.peers.deinit(gpa);
        t.sites.deinit(gpa);
    }

    /// Makes room for one more peer and site, so `add` can't fail.
    pub fn ensureUnusedCapacity(t: *Tally, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
        try t.peers.ensureUnusedCapacity(gpa, 1);
        try t.sites.ensureUnusedCapacity(gpa, 1);
    }

    /// Counts `n` more held from `address` (as `nsm.addressText` writes
    /// it), after `ensureUnusedCapacity` if it held none.
    pub fn add(t: *Tally, address: []const u8, n: usize) void {
        const a = net.IpAddress.parse(address, 0) catch return;
        if (peerOf(a)) |p| {
            const gop = t.peers.getOrPutAssumeCapacity(p);
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + n else n;
        }
        if (siteOf(a)) |s| {
            const gop = t.sites.getOrPutAssumeCapacity(s);
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + n else n;
        }
    }

    /// Counts `n` fewer held from `address`.
    pub fn remove(t: *Tally, address: []const u8, n: usize) void {
        if (n == 0) return;
        const a = net.IpAddress.parse(address, 0) catch return;
        if (peerOf(a)) |p| {
            const entry = t.peers.getEntry(p).?;
            entry.value_ptr.* -= n;
            if (entry.value_ptr.* == 0) t.peers.removeByPtr(entry.key_ptr);
        }
        if (siteOf(a)) |s| {
            const entry = t.sites.getEntry(s).?;
            entry.value_ptr.* -= n;
            if (entry.value_ptr.* == 0) t.sites.removeByPtr(entry.key_ptr);
        }
    }

    /// What `address`'s peer and site hold, or null for an unspecified
    /// address, which counts in none.
    pub fn held(t: *const Tally, address: []const u8) ?Held {
        const a = net.IpAddress.parse(address, 0) catch return null;
        const p = peerOf(a) orelse return null;
        return .{
            .peer = t.peers.get(p) orelse 0,
            .site = if (siteOf(a)) |s| t.sites.get(s) orelse 0 else 0,
        };
    }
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
    try testing.expectEqual(peerOf(testAddress("2001:db8::1")), peerOfText("2001:db8::2"));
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

    var t: Tally = .{};
    defer t.deinit(testing.allocator);
    for ([_][]const u8{ "2001:db8:1::1", "2001:db8:1:2::1", "10.0.0.1" }) |a| {
        try t.ensureUnusedCapacity(testing.allocator);
        t.add(a, 2);
    }
    try testing.expectEqual(Held{ .peer = 2, .site = 4 }, t.held("2001:db8:1:2::9").?);
    try testing.expectEqual(Held{ .peer = 0, .site = 4 }, t.held("2001:db8:1:3::9").?);
    try testing.expectEqual(Held{ .peer = 2, .site = 0 }, t.held("10.0.0.1").?);
    try testing.expectEqual(null, t.held("::"));
    t.remove("2001:db8:1::1", 2);
    t.remove("2001:db8:1:2::1", 2);
    t.remove("10.0.0.1", 2);
    try testing.expectEqual(0, t.peers.count() + t.sites.count());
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
