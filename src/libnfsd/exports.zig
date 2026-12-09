//! Export rules: which clients may mount which paths, and how.

const std = @import("std");
const net = std.Io.net;
const sys = @import("sys.zig");

/// Which callers act as the anon: root (the default), all, or none.
pub const Squash = enum { root, all, none };

/// How a rule exports its path.
pub const Options = struct {
    /// Refuses every change, and the owner override.
    read_only: bool = false,
    squash: Squash = .root,
    /// Name of a map, or null for none.
    map: ?[]const u8 = null,

    pub const ParseError = error{UnknownOption};

    /// Applies one `OPTION` word (`rw`, `ro`, `squash=...`, `map=NAME`).
    pub fn apply(o: *Options, word: []const u8) ParseError!void {
        if (std.mem.eql(u8, word, "rw")) {
            o.read_only = false;
        } else if (std.mem.eql(u8, word, "ro")) {
            o.read_only = true;
        } else if (std.mem.startsWith(u8, word, "squash=")) {
            o.squash = std.meta.stringToEnum(Squash, word["squash=".len..]) orelse return error.UnknownOption;
        } else if (std.mem.startsWith(u8, word, "map=") and word.len > "map=".len) {
            o.map = word["map=".len..];
        } else {
            return error.UnknownOption;
        }
    }
};

/// Which clients a rule covers.
pub const Client = union(enum) {
    host: []const u8,
    /// `*.example.com`, stored as `.example.com`.
    domain: []const u8,
    cidr: Cidr,
    group: []const u8,
    any,

    pub const ParseError = error{BadClient};

    pub fn parse(text: []const u8) ParseError!Client {
        if (text.len == 0) return error.BadClient;
        if (std.mem.eql(u8, text, "*")) return .any;
        if (text[0] == '@') {
            if (text.len == 1) return error.BadClient;
            return .{ .group = text[1..] };
        }
        if (std.mem.startsWith(u8, text, "*.")) {
            if (text.len == 2) return error.BadClient;
            return .{ .domain = text[1..] };
        }
        if (std.mem.indexOfScalar(u8, text, '/') != null) return .{ .cidr = try .parse(text) };
        if (net.IpAddress.parse(text, 0)) |address| {
            return .{ .cidr = try .of(address, if (address == .ip4) 32 else 128) };
        } else |_| {}
        return .{ .host = text };
    }

    /// Whether matching needs the peer's name, which isn't resolved yet,
    /// so such a rule never matches.
    pub fn needsName(c: Client) bool {
        return c == .host or c == .domain;
    }

    /// Writes the client as written in a rule.
    pub fn format(c: Client, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (c) {
            .any => try w.writeByte('*'),
            .host => |h| try w.writeAll(h),
            .domain => |d| try w.print("*{s}", .{d}),
            .group => |g| try w.print("@{s}", .{g}),
            .cidr => |r| try r.format(w),
        }
    }

    /// How specific a match is: higher wins. Exact hosts beat CIDRs,
    /// longer prefixes and suffixes beat shorter ones, then groups, then `*`.
    fn rank(c: Client) u32 {
        return switch (c) {
            .host => 4 << 16,
            .cidr => |r| if (r.prefix == r.bits()) 4 << 16 else (3 << 16) + @as(u32, r.prefix),
            .domain => |d| (2 << 16) + @as(u32, @intCast(d.len)),
            .group => 1 << 16,
            .any => 0,
        };
    }

    /// Whether `peer`, whose name is `name` when known, matches. Groups match
    /// through `groups`; group members can't be groups.
    fn matches(c: Client, peer: net.IpAddress, name: ?[]const u8, groups: *const Groups) bool {
        return switch (c) {
            .any => true,
            .cidr => |r| r.contains(peer),
            .host => |h| if (name) |n| std.ascii.eqlIgnoreCase(trimDot(n), trimDot(h)) else false,
            .domain => |d| if (name) |n| std.ascii.endsWithIgnoreCase(trimDot(n), d) else false,
            .group => |g| for (groups.get(g) orelse &.{}) |member| {
                if (member != .group and member.matches(peer, name, groups)) break true;
            } else false,
        };
    }
};

pub const Cidr = struct {
    address: net.IpAddress,
    prefix: u8,

    pub fn parse(text: []const u8) Client.ParseError!Cidr {
        const slash = std.mem.indexOfScalar(u8, text, '/') orelse return error.BadClient;
        const address = net.IpAddress.parse(text[0..slash], 0) catch return error.BadClient;
        const prefix = std.fmt.parseInt(u8, text[slash + 1 ..], 10) catch return error.BadClient;
        return .of(address, prefix);
    }

    /// The range of `prefix` bits from `address`, its host bits cleared,
    /// so one range has one form; an IPv4-mapped one becomes IPv4, its
    /// prefix counting only the IPv4 bits.
    fn of(address: net.IpAddress, prefix: u8) Client.ParseError!Cidr {
        const plain = normalize(address);
        const mapped = address == .ip6 and plain == .ip4;
        if (mapped and prefix < 96) return error.BadClient;
        var c: Cidr = .{ .address = plain, .prefix = if (mapped) prefix - 96 else prefix };
        if (c.prefix > c.bits()) return error.BadClient;
        const bytes: []u8 = switch (c.address) {
            .ip4 => |*a| &a.bytes,
            .ip6 => |*a| &a.bytes,
        };
        const whole = c.prefix / 8;
        if (whole < bytes.len) {
            const rest: u3 = @intCast(c.prefix % 8);
            bytes[whole] &= ~(@as(u8, 0xff) >> rest);
            @memset(bytes[whole + 1 ..], 0);
        }
        return c;
    }

    /// Writes `ADDRESS/PREFIX`, or the bare address for a single host.
    pub fn format(c: Cidr, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (c.address) {
            .ip4 => |a| try w.print("{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }),
            .ip6 => |a| {
                var buf: [64]u8 = undefined;
                var aw: std.Io.Writer = .fixed(&buf);
                try a.format(&aw);
                // `Ip6Address.format` writes `[ADDRESS]:PORT`.
                const text = aw.buffered();
                const end = std.mem.lastIndexOfScalar(u8, text, ']') orelse text.len;
                try w.writeAll(std.mem.trimStart(u8, text[0..end], "["));
            },
        }
        if (c.prefix != c.bits()) try w.print("/{d}", .{c.prefix});
    }

    fn bits(c: Cidr) u8 {
        return if (c.address == .ip4) 32 else 128;
    }

    pub fn contains(c: Cidr, peer: net.IpAddress) bool {
        const a = bytesOf(&c.address);
        const p = normalize(peer);
        const b = bytesOf(&p);
        if (a.len != b.len) return false;
        const whole = c.prefix / 8;
        if (!std.mem.eql(u8, a[0..whole], b[0..whole])) return false;
        const rest: u3 = @intCast(c.prefix % 8);
        if (rest == 0) return true;
        const mask = ~(@as(u8, 0xff) >> rest);
        return a[whole] & mask == b[whole] & mask;
    }
};

fn bytesOf(address: *const net.IpAddress) []const u8 {
    return switch (address.*) {
        .ip4 => |*a| &a.bytes,
        .ip6 => |*a| &a.bytes,
    };
}

/// IPv4-mapped IPv6 addresses, as a dual-stack socket reports IPv4 peers,
/// become plain IPv4.
pub fn normalize(address: net.IpAddress) net.IpAddress {
    return switch (address) {
        .ip4 => address,
        .ip6 => |a| if (net.Ip4Address.fromIp6(a)) |v4| .{ .ip4 = v4 } else address,
    };
}

fn trimDot(name: []const u8) []const u8 {
    return std.mem.trimEnd(u8, name, ".");
}

/// A stable ID for an export, carried in its file handles.
pub fn exportId(path: []const u8) u32 {
    return std.hash.Fnv1a_32.hash(path);
}

/// An export: a canonical path, the clients it covers, and how.
pub const Rule = struct {
    path: []const u8,
    client: Client,
    options: Options,
};

/// Groups by name (without `@`); members can't be groups.
pub const Groups = std.StringHashMapUnmanaged([]const Client);

/// A UID, a GID, or both, as written `[UID][:GID]`.
pub const Ids = struct {
    uid: ?u32 = null,
    gid: ?u32 = null,

    pub fn parse(text: []const u8) error{BadId}!Ids {
        const colon = std.mem.indexOfScalar(u8, text, ':');
        const uid_text = text[0 .. colon orelse text.len];
        const gid_text = if (colon) |c| text[c + 1 ..] else "";
        const ids: Ids = .{
            .uid = if (uid_text.len > 0) std.fmt.parseInt(u32, uid_text, 10) catch return error.BadId else null,
            .gid = if (gid_text.len > 0) std.fmt.parseInt(u32, gid_text, 10) catch return error.BadId else null,
        };
        if (ids.uid == null and ids.gid == null) return error.BadId;
        return ids;
    }

    pub fn format(ids: Ids, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (ids.uid) |u| try w.print("{d}", .{u});
        if (ids.gid) |g| try w.print(":{d}", .{g});
    }
};

/// One map entry: client IDs that act as a host ID, or, with no remote
/// IDs, the map's anon.
pub const MapEntry = struct {
    local: Ids,
    remote: ?Ids,

    /// Whether the entry maps an ID: the anon, one local has; else a UID
    /// to a UID, or a GID to a GID.
    pub fn mapsSomething(e: MapEntry) bool {
        const r = e.remote orelse return e.local.uid != null or e.local.gid != null;
        return (r.uid != null and e.local.uid != null) or (r.gid != null and e.local.gid != null);
    }
};

/// Translates client IDs to host IDs, UIDs and GIDs independently.
pub const Map = struct {
    entries: []const MapEntry,

    /// The host ID for a client UID: its mapping, else the anon's, else itself.
    pub fn localUid(m: Map, uid: u32) u32 {
        for (m.entries) |e| if (e.remote) |r| if (r.uid == uid) if (e.local.uid) |l| return l;
        return m.anonUid() orelse uid;
    }

    pub fn localGid(m: Map, gid: u32) u32 {
        for (m.entries) |e| if (e.remote) |r| if (r.gid == gid) if (e.local.gid) |l| return l;
        return m.anonGid() orelse gid;
    }

    /// The client ID to show for a host UID: the first client UID mapped to
    /// it, else itself.
    pub fn remoteUid(m: Map, uid: u32) u32 {
        for (m.entries) |e| if (e.local.uid == uid) if (e.remote) |r| if (r.uid) |ru| return ru;
        return uid;
    }

    pub fn remoteGid(m: Map, gid: u32) u32 {
        for (m.entries) |e| if (e.local.gid == gid) if (e.remote) |r| if (r.gid) |rg| return rg;
        return gid;
    }

    pub fn anonUid(m: Map) ?u32 {
        for (m.entries) |e| if (e.remote == null) if (e.local.uid) |u| return u;
        return null;
    }

    pub fn anonGid(m: Map) ?u32 {
        for (m.entries) |e| if (e.remote == null) if (e.local.gid) |g| return g;
        return null;
    }
};

/// Maps by name, as `Options.map` names them.
pub const Maps = std.StringHashMapUnmanaged(Map);

/// Export rules and the groups and maps they name.
pub const Table = struct {
    rules: []const Rule = &.{},
    groups: Groups = .empty,
    maps: Maps = .empty,

    /// Distinct exported paths, in rule order.
    pub fn paths(t: *const Table, arena: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (t.rules) |r| {
            for (out.items) |p| {
                if (std.mem.eql(u8, p, r.path)) break;
            } else try out.append(arena, r.path);
        }
        return out.items;
    }

    /// Whether any rule covers `peer`, for services that name no path.
    pub fn admits(t: *const Table, peer: net.IpAddress, name: ?[]const u8) bool {
        for (t.rules) |r| if (r.client.matches(peer, name, &t.groups)) return true;
        return false;
    }

    /// The export holding `path`: the longest exported path containing it.
    pub fn exportOf(t: *const Table, path: []const u8) ?[]const u8 {
        var export_path: ?[]const u8 = null;
        for (t.rules) |r| {
            if (contains(r.path, path) and (export_path == null or r.path.len > export_path.?.len)) {
                export_path = r.path;
            }
        }
        return export_path;
    }

    /// The export whose ID is `id`, by path.
    pub fn exportWithId(t: *const Table, id: u32) ?[]const u8 {
        for (t.rules) |r| if (exportId(r.path) == id) return r.path;
        return null;
    }

    pub const Match = struct {
        /// The export containing the requested path.
        path: []const u8,
        rule: *const Rule,
    };

    /// The rule for `peer` mounting or reaching `path`: the export is the
    /// longest exported path containing `path`, and within it the most
    /// specific matching client wins whole.
    pub fn match(t: *const Table, path: []const u8, peer: net.IpAddress, name: ?[]const u8) ?Match {
        const p = t.exportOf(path) orelse return null;
        var best: ?*const Rule = null;
        for (t.rules) |*r| {
            if (!std.mem.eql(u8, r.path, p) or !r.client.matches(peer, name, &t.groups)) continue;
            if (best == null or r.client.rank() > best.?.client.rank()) best = r;
        }
        return .{ .path = p, .rule = best orelse return null };
    }

    // Export roots by identity. Rules name roots by path, but a file system
    // that folds case or normalizes names reaches one by other spellings
    // too, so these compare device and inode, read fresh on each call (a
    // root can be made or replaced at any time). Names filter first, so
    // stats are rare: an entry may be a root only if `mayNameSame`.

    /// The path of the export whose root is the directory with `attr`,
    /// reached by the name `name`, as the rule spells it.
    pub fn rootAt(t: *const Table, name: []const u8, attr: sys.Attr) ?[]const u8 {
        if (attr.mode & std.posix.S.IFMT != std.posix.S.IFDIR) return null;
        for (t.rules) |r| {
            if (r.path.len > sys.max_path or !mayNameSame(std.fs.path.basename(r.path), name)) continue;
            if (sameFile(r.path, attr)) return r.path;
        }
        return null;
    }

    /// Whether the directory with `attr`, reached by `name`, is an export
    /// root or holds one, so moving or removing it would move an export.
    pub fn holdsRoot(t: *const Table, name: []const u8, attr: sys.Attr) bool {
        if (attr.mode & std.posix.S.IFMT != std.posix.S.IFDIR) return false;
        for (t.rules) |r| {
            if (r.path.len > sys.max_path) continue;
            var end: usize = 0;
            while (end < r.path.len) {
                const start = end + 1;
                end = std.mem.indexOfScalarPos(u8, r.path, start, '/') orelse r.path.len;
                if (end == start or !mayNameSame(r.path[start..end], name)) continue;
                if (sameFile(r.path[0..end], attr)) return true;
            }
        }
        return false;
    }

    /// Whether an entry named `name` in the directory with `dir_attr`
    /// would take an export root's place: the root is missing there, or is
    /// `existing`. Conservative: a root that can't be read counts.
    pub fn takesRootsPlace(t: *const Table, dir_attr: sys.Attr, name: []const u8, existing: ?sys.Attr) bool {
        for (t.rules) |r| {
            if (r.path.len > sys.max_path or !mayNameSame(std.fs.path.basename(r.path), name)) continue;
            const parent = std.fs.path.dirname(r.path) orelse continue;
            if (!sameFile(parent, dir_attr)) continue;
            var root: sys.Attr = undefined;
            if (!statPath(r.path, &root)) return true;
            if (existing) |e| if (root.dev == e.dev and root.ino == e.ino) return true;
        }
        return false;
    }

    /// Respells `path`'s components that are export roots, found by
    /// identity, as their rules spell them, into `out`; components past
    /// one that can't be read stay as written.
    pub fn respell(t: *const Table, path: []const u8, out: *[sys.max_path]u8) []const u8 {
        if (path.len == 0 or path[0] != '/') return path;
        var len: usize = 0;
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (len + 1 + part.len >= out.len) return path;
            out[len] = '/';
            @memcpy(out[len + 1 ..][0..part.len], part);
            const joined = len + 1 + part.len;
            var z: [sys.max_path + 1]u8 = undefined;
            @memcpy(z[0..joined], out[0..joined]);
            z[joined] = 0;
            var attr: sys.Attr = undefined;
            if (sys.lstatSafe(z[0..joined :0], &attr) != .SUCCESS) {
                const rest = path[parts.index..];
                if (joined + rest.len > out.len) return path;
                @memcpy(out[joined..][0..rest.len], rest);
                return std.mem.trimEnd(u8, out[0 .. joined + rest.len], "/");
            }
            const root = t.rootAt(part, attr) orelse {
                len = joined;
                continue;
            };
            @memcpy(out[0..root.len], root);
            len = root.len;
        }
        if (len == 0) return "/";
        return out[0..len];
    }

    /// What's wrong with the table, as libnfsd assumes a table holds (see
    /// `Problem.What`); empty if nothing is. Rules come first, in order,
    /// then groups and maps. Messages, and scratch, in `arena`. A rule's
    /// path is canonicalized to check it, so this stats each one that
    /// exists.
    pub fn check(t: *const Table, arena: std.mem.Allocator) std.mem.Allocator.Error![]const Problem {
        var problems: std.ArrayList(Problem) = .empty;
        const RuleKey = struct { path: []const u8, client: []const u8 };
        var firsts: std.HashMapUnmanaged(RuleKey, usize, struct {
            pub fn hash(_: @This(), k: RuleKey) u64 {
                var h: std.hash.Wyhash = .init(0);
                h.update(k.path);
                h.update("\x00");
                h.update(k.client);
                return h.final();
            }
            pub fn eql(_: @This(), a: RuleKey, b: RuleKey) bool {
                return std.mem.eql(u8, a.path, b.path) and std.mem.eql(u8, a.client, b.client);
            }
        }, std.hash_map.default_max_load_percentage) = .empty;
        try firsts.ensureTotalCapacity(arena, @intCast(t.rules.len));
        for (t.rules, 0..) |r, i| {
            const at: Problem.Place = .{ .rule = i };
            const key = try clientKey(arena, r.client);
            if (r.path.len == 0 or r.path[0] != '/') {
                try problems.append(arena, try .init(arena, .relative_path, at, null, "export {s} {s}: not an absolute path", .{ r.path, key }));
            } else if (!isCanonical(r.path)) {
                try problems.append(arena, try .init(arena, .noncanonical_path, at, null, "export {s} {s}: not canonical, as it reaches a link, `.`, or `..`", .{ r.path, key }));
            }
            if (r.client.needsName()) {
                try problems.append(arena, try .init(arena, .needs_name, at, null, "export {s} {s}: host names aren't matched yet", .{ r.path, key }));
            }
            const first = firsts.getOrPutAssumeCapacity(.{ .path = r.path, .client = key });
            if (first.found_existing) {
                try problems.append(arena, try .init(arena, .repeated_rule, at, .{ .rule = first.value_ptr.* }, "export {s} {s}: a second rule for it", .{ r.path, key }));
            } else first.value_ptr.* = i;
            if (r.options.map) |m| if (!t.maps.contains(m)) {
                try problems.append(arena, try .init(arena, .unknown_map, at, null, "export {s} {s}: map={s} names no map", .{ r.path, key, m }));
            };
        }
        var groups = t.groups.iterator();
        while (groups.next()) |g| for (g.value_ptr.*, 0..) |c, i| {
            const at: Problem.Place = .{ .member = .{ .group = g.key_ptr.*, .index = i } };
            const key = try clientKey(arena, c);
            if (c == .group) {
                try problems.append(arena, try .init(arena, .nested_group, at, null, "group {s} {s}: groups can't contain groups", .{ g.key_ptr.*, key }));
            } else if (c.needsName()) {
                try problems.append(arena, try .init(arena, .needs_name, at, null, "group {s} {s}: host names aren't matched yet", .{ g.key_ptr.*, key }));
            }
        };
        // Each map's first entry for each remote ID, null the anon's.
        var remotes: std.AutoHashMapUnmanaged(?Ids, usize) = .empty;
        var maps = t.maps.iterator();
        while (maps.next()) |m| for (m.value_ptr.entries, 0..) |e, i| {
            if (i == 0) {
                remotes.clearRetainingCapacity();
                try remotes.ensureTotalCapacity(arena, @intCast(m.value_ptr.entries.len));
            }
            const at: Problem.Place = .{ .entry = .{ .map = m.key_ptr.*, .index = i } };
            if (!e.mapsSomething()) if (e.remote) |r| {
                try problems.append(arena, try .init(arena, .maps_nothing, at, null, "map {s} {f} {f}: maps nothing; pair UIDs with UIDs and GIDs with GIDs", .{ m.key_ptr.*, e.local, r }));
            } else {
                try problems.append(arena, try .init(arena, .maps_nothing, at, null, "map {s}: an anon with no local ID", .{m.key_ptr.*}));
            };
            const earlier = remotes.getOrPutAssumeCapacity(e.remote);
            if (!earlier.found_existing) {
                earlier.value_ptr.* = i;
                continue;
            }
            const first: Problem.Place = .{ .entry = .{ .map = m.key_ptr.*, .index = earlier.value_ptr.* } };
            if (e.remote) |r| {
                try problems.append(arena, try .init(arena, .repeated_remote, at, first, "map {s}: maps {f} a second time", .{ m.key_ptr.*, r }));
            } else {
                try problems.append(arena, try .init(arena, .repeated_anon, at, first, "map {s}: a second anon", .{m.key_ptr.*}));
            }
        };
        return problems.items;
    }
};

/// Something `Table.check` found wrong with a table.
pub const Problem = struct {
    what: What,
    /// The rule, group member, or map entry at fault.
    at: Place,
    /// For a repeat, the first of its kind.
    first: ?Place,
    /// What's wrong, naming `at` as the config file would write it.
    message: []const u8,

    pub const What = enum {
        /// A rule's path isn't absolute.
        relative_path,
        /// A rule's path exists, but isn't as `sys.canonical` spells it,
        /// so requests, which are canonical, never reach it.
        noncanonical_path,
        /// A rule's client, or a group's member, is a host name or
        /// `*.domain`, which nothing matches until names are resolved.
        needs_name,
        /// A rule names a map the table lacks, so IDs would pass through.
        unknown_map,
        /// A group's member is a group, which matching skips.
        nested_group,
        /// A second rule for one path and client (by `Client.format`'s
        /// form), of which matching takes only the first.
        repeated_rule,
        /// A map's second anon, which the first hides.
        repeated_anon,
        /// A map's second entry for one remote ID, which the first hides.
        repeated_remote,
        /// A map entry that maps no ID: local has none, or the remote has
        /// no UID where local has one, nor GID likewise.
        maps_nothing,
    };

    pub const Place = union(enum) {
        /// An index into `Table.rules`.
        rule: usize,
        member: struct { group: []const u8, index: usize },
        entry: struct { map: []const u8, index: usize },
    };

    fn init(arena: std.mem.Allocator, what: What, at: Place, first: ?Place, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!Problem {
        return .{ .what = what, .at = at, .first = first, .message = try std.fmt.allocPrint(arena, fmt, args) };
    }
};

/// A client as a key, one however it was written: `Client.format`'s form,
/// a CIDR's host bits cleared.
fn clientKey(arena: std.mem.Allocator, c: Client) std.mem.Allocator.Error![]const u8 {
    const canonical: Client = switch (c) {
        .cidr => |r| .{ .cidr = Cidr.of(r.address, r.prefix) catch r },
        else => c,
    };
    return std.fmt.allocPrint(arena, "{f}", .{canonical});
}

/// Whether `path` is as `sys.canonical` spells it, or doesn't resolve.
fn isCanonical(path: []const u8) bool {
    var buf: [sys.max_path]u8 = undefined;
    var resolved: []const u8 = undefined;
    if (sys.canonical(path, &buf, &resolved) != .SUCCESS) return true;
    return std.mem.eql(u8, resolved, path);
}

/// Whether `path`, reached without following links, is the file `attr`
/// describes.
fn sameFile(path: []const u8, attr: sys.Attr) bool {
    var now: sys.Attr = undefined;
    return statPath(path, &now) and now.dev == attr.dev and now.ino == attr.ino;
}

/// Stats `path` without following links; false if it can't be read.
fn statPath(path: []const u8, attr: *sys.Attr) bool {
    var z: [sys.max_path + 1]u8 = undefined;
    if (path.len > sys.max_path) return false;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    return sys.lstatSafe(z[0..path.len :0], attr) == .SUCCESS;
}

/// Whether some file system may take `a` and `b` for one name: equal
/// ignoring ASCII case, or either not ASCII, since Unicode case folding
/// and normalization equate different bytes. Never false when they may.
fn mayNameSame(a: []const u8, b: []const u8) bool {
    if (!isAscii(a) or !isAscii(b)) return true;
    return std.ascii.eqlIgnoreCase(a, b);
}

fn isAscii(s: []const u8) bool {
    for (s) |ch| if (ch >= 0x80) return false;
    return true;
}

/// Whether `path` is `root` or lies beneath it, by whole components.
pub fn contains(root: []const u8, path: []const u8) bool {
    const r = std.mem.trimEnd(u8, root, "/");
    if (!std.mem.startsWith(u8, path, r)) return false;
    return path.len == r.len or path[r.len] == '/';
}

const testing = std.testing;

fn ip(text: []const u8) net.IpAddress {
    return net.IpAddress.parse(text, 0) catch unreachable;
}

test "check finds what libnfsd assumes a table doesn't hold" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.symLink(io, "real", "alias", .{});
    var buf: [sys.max_path]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const real = try std.fmt.allocPrint(arena, "{s}/real", .{root});
    const alias = try std.fmt.allocPrint(arena, "{s}/alias", .{root});

    var table: Table = .{
        .rules = &.{
            .{ .path = real, .client = try .parse("10.0.0.0/8"), .options = .{ .map = "ops" } },
            .{ .path = "srv", .client = .any, .options = .{} },
            .{ .path = alias, .client = .any, .options = .{} },
            .{ .path = real, .client = .{ .host = "hal" }, .options = .{} },
            .{ .path = real, .client = .any, .options = .{ .map = "skynet" } },
            // 10.1.2.3/8 is 10.0.0.0/8, written otherwise.
            .{ .path = real, .client = .{ .cidr = .{ .address = ip("10.1.2.3"), .prefix = 8 } }, .options = .{} },
            // Missing paths can't be canonicalized, so aren't held to it.
            .{ .path = "/nonexistent/hal9000", .client = .any, .options = .{} },
        },
    };
    try table.groups.put(arena, "lab", &.{ try .parse("10.0.0.1"), try .parse("@ops"), try .parse("*.example.com") });
    try table.maps.put(arena, "ops", .{ .entries = &.{
        .{ .local = .{ .uid = 501 }, .remote = .{ .uid = 1000 } },
        .{ .local = .{ .uid = 502 }, .remote = .{ .uid = 1000 } },
        .{ .local = .{ .uid = 65534 }, .remote = null },
        .{ .local = .{ .uid = 65533 }, .remote = null },
        .{ .local = .{ .uid = 503 }, .remote = .{ .gid = 100 } },
    } });
    const problems = try table.check(arena);
    const want = [_]struct { Problem.What, Problem.Place, ?Problem.Place }{
        .{ .relative_path, .{ .rule = 1 }, null },
        .{ .noncanonical_path, .{ .rule = 2 }, null },
        .{ .needs_name, .{ .rule = 3 }, null },
        .{ .unknown_map, .{ .rule = 4 }, null },
        .{ .repeated_rule, .{ .rule = 5 }, .{ .rule = 0 } },
        .{ .nested_group, .{ .member = .{ .group = "lab", .index = 1 } }, null },
        .{ .needs_name, .{ .member = .{ .group = "lab", .index = 2 } }, null },
        .{ .repeated_remote, .{ .entry = .{ .map = "ops", .index = 1 } }, .{ .entry = .{ .map = "ops", .index = 0 } } },
        .{ .repeated_anon, .{ .entry = .{ .map = "ops", .index = 3 } }, .{ .entry = .{ .map = "ops", .index = 2 } } },
        .{ .maps_nothing, .{ .entry = .{ .map = "ops", .index = 4 } }, null },
    };
    try testing.expectEqual(want.len, problems.len);
    for (want, problems) |w, p| {
        try testing.expectEqual(w[0], p.what);
        try testing.expect(placeEql(w[1], p.at));
        try testing.expectEqual(w[2] == null, p.first == null);
        if (w[2]) |f| try testing.expect(placeEql(f, p.first.?));
    }
    try testing.expectEqualStrings("map ops: maps 1000 a second time", problems[7].message);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "export {s} 10.0.0.0/8: a second rule for it", .{real}),
        problems[4].message,
    );

    // A table keeping to them has none.
    const good: Table = .{ .rules = &.{.{ .path = real, .client = .any, .options = .{} }} };
    try testing.expectEqual(0, (try good.check(arena)).len);
}

fn placeEql(a: Problem.Place, b: Problem.Place) bool {
    return switch (a) {
        .rule => |i| b == .rule and b.rule == i,
        .member => |m| b == .member and std.mem.eql(u8, m.group, b.member.group) and m.index == b.member.index,
        .entry => |e| b == .entry and std.mem.eql(u8, e.map, b.entry.map) and e.index == b.entry.index,
    };
}

test "parse clients" {
    try testing.expectEqual(Client.any, try Client.parse("*"));
    try testing.expectEqualStrings("lab", (try Client.parse("@lab")).group);
    try testing.expectEqualStrings(".example.com", (try Client.parse("*.example.com")).domain);
    try testing.expectEqualStrings("hal.example.com", (try Client.parse("hal.example.com")).host);
    try testing.expectEqual(16, (try Client.parse("10.1.0.0/16")).cidr.prefix);
    try testing.expectEqual(8, (try Client.parse("fd00::/8")).cidr.prefix);
    try testing.expectEqual(32, (try Client.parse("192.168.64.4")).cidr.prefix);
    try testing.expectError(error.BadClient, Client.parse("10.0.0.0/33"));
    try testing.expectEqual(32, (try Client.parse("::ffff:10.1.2.3")).cidr.prefix);
    try testing.expectEqual(8, (try Client.parse("::ffff:10.0.0.0/104")).cidr.prefix);
    // Host bits are cleared, so a range has one form.
    try testing.expectEqualDeep(try Client.parse("10.0.0.0/8"), try Client.parse("10.1.2.3/8"));
    try testing.expectEqualDeep(try Client.parse("192.168.64.0/20"), try Client.parse("192.168.79.255/20"));
    try testing.expectEqualDeep(try Client.parse("fd00::/8"), try Client.parse("fd12:3456::1/8"));
    try testing.expectEqualDeep(try Client.parse("10.0.0.0/8"), try Client.parse("::ffff:10.9.9.9/104"));
    try testing.expectEqualDeep(try Client.parse("0.0.0.0/0"), try Client.parse("10.9.9.9/0"));
    try testing.expectError(error.BadClient, Client.parse("::ffff:10.0.0.0/80"));
    try testing.expectError(error.BadClient, Client.parse("::ffff:10.0.0.0/129"));
    try testing.expectError(error.BadClient, Client.parse("@"));
    try testing.expectError(error.BadClient, Client.parse(""));
}

test "format clients as written" {
    var buf: [64]u8 = undefined;
    for ([_][]const u8{ "*", "@lab", "*.example.com", "hal", "10.1.0.0/16", "192.168.64.4", "fd00::/8" }) |text| {
        var w: std.Io.Writer = .fixed(&buf);
        try (try Client.parse(text)).format(&w);
        try testing.expectEqualStrings(text, w.buffered());
    }
}

test "options" {
    var o: Options = .{};
    try o.apply("ro");
    try o.apply("squash=all");
    try o.apply("map=art");
    try testing.expect(o.read_only);
    try testing.expectEqual(Squash.all, o.squash);
    try testing.expectEqualStrings("art", o.map.?);
    try testing.expectError(error.UnknownOption, o.apply("squash=skynet"));
    try testing.expectError(error.UnknownOption, o.apply("async"));
}

test "CIDRs contain addresses, including IPv4-mapped ones" {
    const c = try Cidr.parse("10.1.0.0/16");
    try testing.expect(c.contains(ip("10.1.200.3")));
    try testing.expect(!c.contains(ip("10.2.0.1")));
    try testing.expect(c.contains(ip("::ffff:10.1.0.9")));
    const odd = try Cidr.parse("192.168.64.0/20");
    try testing.expect(odd.contains(ip("192.168.79.255")));
    try testing.expect(!odd.contains(ip("192.168.80.0")));
    try testing.expect((try Cidr.parse("fd00::/8")).contains(ip("fd12::1")));
    try testing.expect(!(try Cidr.parse("fd00::/8")).contains(ip("10.0.0.1")));
    const mapped = (try Client.parse("::ffff:10.1.2.3")).cidr;
    try testing.expect(mapped.contains(ip("10.1.2.3")));
    try testing.expect(mapped.contains(ip("::ffff:10.1.2.3")));
    try testing.expect(!mapped.contains(ip("10.1.2.4")));
    try testing.expect((try Cidr.parse("::ffff:10.1.0.0/112")).contains(ip("10.1.9.9")));
}

test "the most specific client wins, whole" {
    var groups: Groups = .empty;
    defer groups.deinit(testing.allocator);
    try groups.put(testing.allocator, "lab", &.{try Client.parse("10.1.0.0/16")});
    const rules = [_]Rule{
        .{ .path = "/srv", .client = .any, .options = .{ .read_only = true } },
        .{ .path = "/srv", .client = try .parse("@lab"), .options = .{ .squash = .all } },
        .{ .path = "/srv", .client = try .parse("10.1.2.0/24"), .options = .{ .squash = .none } },
        .{ .path = "/srv", .client = try .parse("hal.example.com"), .options = .{ .map = "art" } },
        .{ .path = "/srv", .client = try .parse("*.example.com"), .options = .{ .read_only = true, .squash = .none } },
        .{ .path = "/srv/home", .client = try .parse("10.0.0.0/8"), .options = .{} },
    };
    const t: Table = .{ .rules = &rules, .groups = groups };

    try testing.expect(t.match("/srv", ip("192.168.1.1"), null).?.rule.options.read_only);
    try testing.expectEqual(Squash.all, t.match("/srv", ip("10.1.9.9"), null).?.rule.options.squash);
    try testing.expectEqual(Squash.none, t.match("/srv/media", ip("10.1.2.3"), null).?.rule.options.squash);
    try testing.expectEqualStrings("art", t.match("/srv", ip("10.1.2.3"), "HAL.example.com.").?.rule.options.map.?);
    try testing.expectEqual(Squash.none, t.match("/srv", ip("192.168.1.1"), "perihelion.example.com").?.rule.options.squash);

    // /srv/home is its own export: its rules alone apply there.
    const home = t.match("/srv/home/art", ip("10.1.2.3"), null).?;
    try testing.expectEqualStrings("/srv/home", home.path);
    try testing.expect(!home.rule.options.read_only);
    try testing.expectEqual(null, t.match("/srv/home", ip("192.168.1.1"), null));
    try testing.expectEqual(null, t.match("/srvx", ip("10.1.2.3"), null));
    try testing.expectEqual(null, t.match("/etc", ip("10.1.2.3"), null));
}

test "a table admits only peers some rule covers" {
    const rules = [_]Rule{.{ .path = "/srv", .client = try .parse("10.1.0.0/16"), .options = .{} }};
    const t: Table = .{ .rules = &rules };
    try testing.expect(t.admits(ip("10.1.2.3"), null));
    try testing.expect(!t.admits(ip("192.168.1.1"), null));
}

test "maps translate UIDs and GIDs independently, with anon" {
    const entries = [_]MapEntry{
        .{ .local = .{ .uid = 501 }, .remote = .{ .uid = 1000 } },
        .{ .local = .{ .uid = 501 }, .remote = .{ .uid = 1001 } },
        .{ .local = .{ .gid = 20 }, .remote = .{ .gid = 100 } },
        .{ .local = .{ .uid = 600, .gid = 60 }, .remote = .{ .uid = 2000, .gid = 200 } },
    };
    const m: Map = .{ .entries = &entries };
    try testing.expectEqual(501, m.localUid(1001));
    try testing.expectEqual(1000, m.remoteUid(501));
    try testing.expectEqual(20, m.localGid(100));
    try testing.expectEqual(60, m.localGid(200));
    try testing.expectEqual(4242, m.localUid(4242)); // no anon: passes through
    try testing.expectEqual(77, m.remoteUid(77));

    const with_anon = entries ++ [_]MapEntry{.{ .local = .{ .uid = 65534 }, .remote = null }};
    const a: Map = .{ .entries = &with_anon };
    try testing.expectEqual(65534, a.localUid(4242));
    try testing.expectEqual(4242, a.localGid(4242)); // the anon sets no GID
    try testing.expectEqual(65534, a.anonUid().?);
}

test "IDs as written" {
    try testing.expectEqual(Ids{ .uid = 501 }, try Ids.parse("501"));
    try testing.expectEqual(Ids{ .gid = 20 }, try Ids.parse(":20"));
    try testing.expectEqual(Ids{ .uid = 501, .gid = 20 }, try Ids.parse("501:20"));
    try testing.expectError(error.BadId, Ids.parse(":"));
    try testing.expectError(error.BadId, Ids.parse("art"));
}

test "paths contain subpaths by whole components" {
    try testing.expect(contains("/srv", "/srv"));
    try testing.expect(contains("/srv/", "/srv/a"));
    try testing.expect(contains("/", "/etc"));
    try testing.expect(!contains("/srv", "/srvx"));
}
