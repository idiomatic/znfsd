//! Export rules: which clients may mount which paths, and how.

const std = @import("std");
const net = std.Io.net;
const rpc = @import("rpc.zig");
const sys = @import("sys.zig");

/// Client UIDs (AUTH_SYS): all, or those listed, perhaps none.
pub const Uids = union(enum) {
    all,
    list: []const u32,

    pub const none: Uids = .{ .list = &.{} };

    pub const ParseError = error{
        /// Not `*`, nothing, or IDs joined by `+`; or, with no `Names`
        /// given, an ID that isn't a UID.
        BadUids,
        /// A name `Names` found no user for.
        UnknownUser,
    };

    /// User names' UIDs, from the embedder's user database: libnfsd has
    /// none. `lookup` returns null for a name no user has.
    pub const Names = struct {
        ptr: *anyopaque,
        lookup: *const fn (ptr: *anyopaque, name: []const u8) ?u32,
    };

    /// Parses nothing (none) or `ID[+ID ...]`, the list in `arena`, where
    /// an ID is `*` (all, whatever else is listed), a UID (digits only),
    /// or any other word a user name, looked up in `names`, and with none
    /// given, refused. Every ID is checked, `*` or not.
    pub fn parse(arena: std.mem.Allocator, text: []const u8, names: ?Names) (ParseError || std.mem.Allocator.Error)!Uids {
        if (text.len == 0) return none;
        const list = try arena.alloc(u32, std.mem.countScalar(u8, text, '+') + 1);
        var all = false;
        var it = std.mem.splitScalar(u8, text, '+');
        for (list) |*u| {
            const word = it.next().?;
            if (word.len == 0) return error.BadUids;
            if (std.mem.eql(u8, word, "*")) {
                all = true;
                u.* = 0;
                continue;
            }
            u.* = if (isUid(word))
                // Digits only: no sign, no `_`, no base prefix.
                std.fmt.parseInt(u32, word, 10) catch return error.BadUids
            else if (names) |n|
                n.lookup(n.ptr, word) orelse return error.UnknownUser
            else
                return error.BadUids;
        }
        return if (all) .all else .{ .list = list };
    }

    fn isUid(word: []const u8) bool {
        for (word) |ch| if (!std.ascii.isDigit(ch)) return false;
        return true;
    }

    pub fn has(u: Uids, uid: u32) bool {
        return switch (u) {
            .all => true,
            .list => |l| std.mem.indexOfScalar(u32, l, uid) != null,
        };
    }
};

/// How a rule exports its path: which client UIDs may change it, and
/// which may read it. A writer reads too. Both default to none, so a rule
/// shares nothing until its lists say.
pub const Options = struct {
    writers: Uids = .none,
    readers: Uids = .none,
    /// Which lists an `apply` has given: the first replaces the list's
    /// default, and a repeat adds to it, as repeating a list lifts more
    /// restrictions rather than undoing the earlier.
    given: struct { writers: bool = false, readers: bool = false } = .{},
    /// Whether modes clients set keep set-UID and set-GID (`setid`).
    setid: bool = false,
    /// Admits calls from any source port, not only reserved ones (below
    /// 1024), as Linux's `insecure`: for clients whose users aren't root.
    insecure: bool = false,

    pub const ParseError = error{UnknownOption} || Uids.ParseError;

    /// Applies one `OPTION` word (`writers=...`, `readers=...`, `setid`,
    /// `insecure`), lists in `arena`, names looked up in `names`
    /// (`Uids.parse`); a list given before is added to (`*` making it all,
    /// nothing adding nothing).
    pub fn apply(o: *Options, arena: std.mem.Allocator, word: []const u8, names: ?Uids.Names) (ParseError || std.mem.Allocator.Error)!void {
        if (std.mem.eql(u8, word, "setid")) {
            o.setid = true;
        } else if (std.mem.eql(u8, word, "insecure")) {
            o.insecure = true;
        } else if (std.mem.startsWith(u8, word, "writers=")) {
            try give(arena, &o.writers, &o.given.writers, try .parse(arena, word["writers=".len..], names));
        } else if (std.mem.startsWith(u8, word, "readers=")) {
            try give(arena, &o.readers, &o.given.readers, try .parse(arena, word["readers=".len..], names));
        } else {
            return error.UnknownOption;
        }
    }

    fn give(arena: std.mem.Allocator, list: *Uids, given: *bool, parsed: Uids) std.mem.Allocator.Error!void {
        list.* = if (!given.*) parsed else switch (list.*) {
            .all => .all,
            .list => |earlier| switch (parsed) {
                .all => .all,
                .list => |more| .{ .list = try std.mem.concat(arena, u32, &.{ earlier, more }) },
            },
        };
        given.* = true;
    }

    /// Whether the client UID `uid` may read: a reader or a writer.
    pub fn mayRead(o: Options, uid: u32) bool {
        return o.readers.has(uid) or o.writers.has(uid);
    }

    pub fn mayWrite(o: Options, uid: u32) bool {
        return o.writers.has(uid);
    }

    /// The permission bits of a mode a client sets: set-UID and set-GID
    /// cleared unless `setid`, the sticky bit kept.
    pub fn clientMode(o: Options, mode: u32) u32 {
        return mode & @as(u32, if (o.setid) 0o7777 else 0o1777);
    }
};

/// Which clients a rule covers: a CIDR (an address being a /32 or
/// /128), or `*`.
pub const Client = union(enum) {
    cidr: Cidr,
    any,

    pub const ParseError = error{BadClient};

    pub fn parse(text: []const u8) ParseError!Client {
        if (std.mem.eql(u8, text, "*")) return .any;
        if (std.mem.indexOfScalar(u8, text, '/') != null) return .{ .cidr = try .parse(text) };
        const address = net.IpAddress.parse(text, 0) catch return error.BadClient;
        return .{ .cidr = try .of(address, if (address == .ip4) 32 else 128) };
    }

    /// Writes the client as written in a rule.
    pub fn format(c: Client, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (c) {
            .any => try w.writeByte('*'),
            .cidr => |r| try r.format(w),
        }
    }

    /// How specific a match is: higher wins. Longer prefixes beat
    /// shorter ones, and any CIDR beats `*`.
    fn rank(c: Client) u32 {
        return switch (c) {
            .cidr => |r| 1 + @as(u32, r.prefix),
            .any => 0,
        };
    }

    /// `*` covers every peer but the host itself (loopback, or another
    /// of its addresses, `Peer.local`), so a rule admits the server's own
    /// processes only by naming them.
    fn matches(c: Client, peer: Peer) bool {
        return switch (c) {
            .any => !peer.local and !rpc.isLoopback(peer.address),
            .cidr => |r| r.contains(peer.address),
        };
    }
};

/// Who calls, as export rules see it.
pub const Peer = struct {
    /// Its address and source port.
    address: net.IpAddress,
    /// Whether it's the host itself, from any of its addresses, as the
    /// server tells (`server.Context.local`); loopback counts either way.
    local: bool,
};

/// Whether `peer` calls from a reserved port (`rpc.reserved_ports_end`),
/// which a rule without `insecure` requires. Port 0, an adopted
/// connection's unspecified address, counts as reserved, as the embedder
/// vouches for it.
pub fn fromReservedPort(peer: net.IpAddress) bool {
    return peer.getPort() < rpc.reserved_ports_end;
}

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

/// A stable ID for an export, carried in its file handles.
pub fn exportId(path: []const u8) u32 {
    return std.hash.Fnv1a_32.hash(path);
}

/// An export: a canonical path, the clients it covers, and how.
pub const Rule = struct {
    path: []const u8,
    client: Client,
    options: Options,

    /// Whether the rule takes calls from `peer`'s source port.
    fn admitsPort(r: *const Rule, peer: Peer) bool {
        return r.options.insecure or fromReservedPort(peer.address);
    }
};

/// Export rules.
pub const Table = struct {
    rules: []const Rule = &.{},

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

    /// Whether any rule covers `peer`, its source port included, for
    /// services that name no path.
    pub fn admits(t: *const Table, peer: Peer) bool {
        for (t.rules) |*r| if (r.client.matches(peer) and r.admitsPort(peer)) return true;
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
    /// specific matching client wins whole, refusing `peer`'s source port
    /// unless reserved or the rule is `insecure`.
    pub fn match(t: *const Table, path: []const u8, peer: Peer) ?Match {
        const m = t.matchHost(path, peer) orelse return null;
        if (!m.rule.admitsPort(peer)) return null;
        return m;
    }

    /// `match` by `peer`'s address alone, whatever its source port, for
    /// what tells only which exports a host has (MOUNT's EXPORT).
    pub fn matchHost(t: *const Table, path: []const u8, peer: Peer) ?Match {
        const p = t.exportOf(path) orelse return null;
        var best: ?*const Rule = null;
        for (t.rules) |*r| {
            if (!std.mem.eql(u8, r.path, p) or !r.client.matches(peer)) continue;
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

    /// Whether `path` may lie in an export admitting `peer`, its source
    /// port included: it begins, by whole components, with such an
    /// export's path, each component equal ignoring ASCII case, as a
    /// case-insensitive file system reaches a root by other spellings;
    /// bytes past ASCII compared exactly, as Unicode's folding would admit
    /// names outside the export. Touches no file system, so a path it
    /// refuses is never looked up.
    pub fn mayHold(t: *const Table, path: []const u8, peer: Peer) bool {
        for (t.rules) |*r| {
            if (r.client.matches(peer) and r.admitsPort(peer) and mayBegin(path, r.path)) return true;
        }
        return false;
    }

    /// `mayHold` by `peer`'s address alone, whatever its source port, for
    /// MOUNT's procedures that go by address (UMNT).
    pub fn mayHoldHost(t: *const Table, path: []const u8, peer: Peer) bool {
        for (t.rules) |*r| {
            if (r.client.matches(peer) and mayBegin(path, r.path)) return true;
        }
        return false;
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
            if (r.path.len > sys.max_path) continue;
            if (takesPlace(r.path, r.path.len, dir_attr, name, existing)) return true;
        }
        return false;
    }

    /// `takesRootsPlace` for the root's place or any directory's on the
    /// way to it, for RENAME, whose directory could bring the root in
    /// beneath it: the root is missing, or `existing` is that directory.
    pub fn takesRootsPath(t: *const Table, dir_attr: sys.Attr, name: []const u8, existing: ?sys.Attr) bool {
        for (t.rules) |r| {
            if (r.path.len > sys.max_path) continue;
            var end: usize = 0;
            while (end < r.path.len) {
                end = std.mem.indexOfScalarPos(u8, r.path, end + 1, '/') orelse r.path.len;
                if (takesPlace(r.path, end, dir_attr, name, existing)) return true;
            }
        }
        return false;
    }

    /// Whether `name` in the directory with `dir_attr` is the place of
    /// `root[0..end]`, a component of it, while `root` is missing or
    /// `existing` is that place, so would hold or be the root.
    fn takesPlace(root: []const u8, end: usize, dir_attr: sys.Attr, name: []const u8, existing: ?sys.Attr) bool {
        const place = root[0..end];
        if (!mayNameSame(std.fs.path.basename(place), name)) return false;
        const parent = std.fs.path.dirname(place) orelse return false;
        if (!sameFile(parent, dir_attr)) return false;
        var attr: sys.Attr = undefined;
        if (!statPath(root, &attr)) return true;
        const e = existing orelse return false;
        return sameFile(place, e);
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
            var attr: sys.Attr = undefined;
            if (sys.lstatSafe(sys.toZ(&z, out[0..joined]).?, &attr) != .SUCCESS) {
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
    /// `Problem.What`); empty if nothing is, else in rule order. Messages,
    /// and scratch, in `arena`. A rule's path is canonicalized to check
    /// it, so this stats each one that exists.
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
            const key = try clientKey(arena, r.client);
            if (r.path.len == 0 or r.path[0] != '/') {
                try problems.append(arena, try .init(arena, .relative_path, i, null, "export {s} {s}: not an absolute path", .{ r.path, key }));
            } else if (!isCanonical(r.path)) {
                try problems.append(arena, try .init(arena, .noncanonical_path, i, null, "export {s} {s}: not canonical, as it reaches a link, `.`, or `..`", .{ r.path, key }));
            }
            const first = firsts.getOrPutAssumeCapacity(.{ .path = r.path, .client = key });
            if (first.found_existing) {
                try problems.append(arena, try .init(arena, .repeated_rule, i, first.value_ptr.*, "export {s} {s}: a second rule for it", .{ r.path, key }));
            } else first.value_ptr.* = i;
        }
        return problems.items;
    }
};

/// Something `Table.check` found wrong with a table.
pub const Problem = struct {
    what: What,
    /// The rule at fault, an index into `Table.rules`.
    at: usize,
    /// For a repeat, the first of its kind.
    first: ?usize,
    /// What's wrong, naming `at` as `export PATH CLIENT`.
    message: []const u8,

    pub const What = enum {
        /// A rule's path isn't absolute.
        relative_path,
        /// A rule's path exists, but isn't as `sys.canonical` spells it,
        /// so requests, which are canonical, never reach it.
        noncanonical_path,
        /// A second rule for one path and client (by `Client.format`'s
        /// form), of which matching takes only the first.
        repeated_rule,
    };

    fn init(arena: std.mem.Allocator, what: What, at: usize, first: ?usize, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!Problem {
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
    return sys.lstatSafe(sys.toZ(&z, path) orelse return false, attr) == .SUCCESS;
}

/// Whether `path` begins, by whole components, with `prefix`, each equal
/// ignoring ASCII case alone (`mayHold`).
fn mayBegin(path: []const u8, prefix: []const u8) bool {
    var want_parts = std.mem.tokenizeScalar(u8, prefix, '/');
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (want_parts.next()) |want| {
        const got = parts.next() orelse return false;
        if (!std.ascii.eqlIgnoreCase(want, got)) return false;
    }
    return true;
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

/// A peer at `text` that isn't the host, from reserved port 0.
fn remote(text: []const u8) Peer {
    return .{ .address = ip(text), .local = false };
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

    const table: Table = .{
        .rules = &.{
            .{ .path = real, .client = try .parse("10.0.0.0/8"), .options = .{} },
            .{ .path = "srv", .client = .any, .options = .{} },
            .{ .path = alias, .client = .any, .options = .{} },
            // 10.1.2.3/8 is 10.0.0.0/8, written otherwise.
            .{ .path = real, .client = .{ .cidr = .{ .address = ip("10.1.2.3"), .prefix = 8 } }, .options = .{} },
            // Missing paths can't be canonicalized, so aren't held to it.
            .{ .path = "/nonexistent/hal9000", .client = .any, .options = .{} },
        },
    };
    const problems = try table.check(arena);
    const want = [_]struct { Problem.What, usize, ?usize }{
        .{ .relative_path, 1, null },
        .{ .noncanonical_path, 2, null },
        .{ .repeated_rule, 3, 0 },
    };
    try testing.expectEqual(want.len, problems.len);
    for (want, problems) |w, p| {
        try testing.expectEqual(w[0], p.what);
        try testing.expectEqual(w[1], p.at);
        try testing.expectEqual(w[2], p.first);
    }
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "export {s} 10.0.0.0/8: a second rule for it", .{real}),
        problems[2].message,
    );

    // A table keeping to them has none.
    const good: Table = .{ .rules = &.{.{ .path = real, .client = .any, .options = .{} }} };
    try testing.expectEqual(0, (try good.check(arena)).len);
}

test "parse clients" {
    try testing.expectEqual(Client.any, try Client.parse("*"));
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
    // Nothing but a CIDR, an address, or `*`: no host names, domains, or
    // groups.
    for ([_][]const u8{ "", "@", "@lab", "hal", "hal.example.com", "*.example.com", "*.", "**", "10.0.0" }) |bad| {
        try testing.expectError(error.BadClient, Client.parse(bad));
    }
}

test "format clients as written" {
    var buf: [64]u8 = undefined;
    for ([_][]const u8{ "*", "10.1.0.0/16", "192.168.64.4", "fd00::/8" }) |text| {
        var w: std.Io.Writer = .fixed(&buf);
        try (try Client.parse(text)).format(&w);
        try testing.expectEqualStrings(text, w.buffered());
    }
}

test "options: UID lists" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // By default, no writers and no readers: nothing shared.
    var o: Options = .{};
    for ([_]u32{ 0, 501, 4242 }) |uid| try testing.expect(!o.mayWrite(uid) and !o.mayRead(uid));

    try o.apply(arena, "writers=501+1000", null);
    try o.apply(arena, "readers=2001", null);
    try testing.expect(o.mayWrite(501) and o.mayWrite(1000));
    try testing.expect(!o.mayWrite(2001) and !o.mayWrite(0));
    // A writer reads too; others only if listed.
    try testing.expect(o.mayRead(501) and o.mayRead(2001));
    try testing.expect(!o.mayRead(0) and !o.mayRead(4242));

    // A repeat adds to the list, `*` making it all, and nothing adds
    // nothing.
    try o.apply(arena, "readers=0", null);
    try o.apply(arena, "readers=", null);
    try testing.expect(o.readers.has(0) and o.readers.has(2001) and !o.readers.has(1));
    try o.apply(arena, "writers=*", null);
    try o.apply(arena, "writers=", null);
    try o.apply(arena, "writers=7", null);
    try testing.expect(o.mayWrite(0) and o.mayWrite(4242) and o.mayRead(4242));
    // Nothing is none.
    o = .{};
    try o.apply(arena, "writers=", null);
    try o.apply(arena, "readers=", null);
    try testing.expect(!o.mayWrite(0) and !o.mayRead(0));

    // Names are the embedder's: without a database, refused.
    for ([_][]const u8{ "readers=+1", "writers=1+", "writers=1++2", "writers=hal", "writers=-1", "writers=4294967296", "writers=0x10", "readers=1_0", "readers=*+", "readers=*+hal" }) |bad| {
        try testing.expectError(error.BadUids, o.apply(arena, bad, null));
    }
    // `*` among IDs is all, whatever else is listed.
    for ([_][]const u8{ "readers=*+1", "readers=1+*", "readers=*+*" }) |all| {
        try o.apply(arena, all, null);
        try testing.expectEqual(Uids.all, o.readers);
    }
    for ([_][]const u8{ "rw", "ro", "squash=all", "map=art", "async" }) |gone| {
        try testing.expectError(error.UnknownOption, o.apply(arena, gone, null));
    }
    try testing.expectEqualSlices(u32, &.{ 501, 1000, 4294967295 }, (try Uids.parse(arena, "501+1000+4294967295", null)).list);
    try testing.expectEqual(0, (try Uids.parse(arena, "", null)).list.len);
}

test "a repeated list adds to the first, which replaces a default" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A default, as znfsd's (the daemon's user), replaced by the first.
    var o: Options = .{ .writers = .{ .list = &.{1000} } };
    try o.apply(arena, "writers=501", null);
    try o.apply(arena, "writers=502", null);
    try testing.expect(o.mayWrite(501) and o.mayWrite(502) and !o.mayWrite(1000));
    // An empty first replaces the default with none; a later list adds.
    o = .{ .writers = .{ .list = &.{1000} } };
    try o.apply(arena, "writers=", null);
    try testing.expect(!o.mayWrite(1000));
    try o.apply(arena, "writers=501", null);
    try testing.expect(o.mayWrite(501) and !o.mayWrite(1000));
}

test "options: names, looked up in the embedder's database; digits a UID" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Db = struct {
        fn lookup(_: *anyopaque, name: []const u8) ?u32 {
            if (std.mem.eql(u8, name, "art")) return 501;
            // A name of digits would be taken as a UID, never looked up.
            if (std.mem.eql(u8, name, "1000")) return 7;
            return null;
        }
    };
    var unused: u8 = 0;
    const names: Uids.Names = .{ .ptr = &unused, .lookup = Db.lookup };
    try testing.expectEqualSlices(u32, &.{ 501, 1000, 2 }, (try Uids.parse(arena, "art+1000+2", names)).list);
    try testing.expectError(error.UnknownUser, Uids.parse(arena, "art+skynet", names));
    try testing.expectError(error.BadUids, Uids.parse(arena, "art+", names));
    try testing.expectError(error.BadUids, Uids.parse(arena, "4294967296", names));
    try testing.expectEqual(Uids.all, try Uids.parse(arena, "*", names));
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
    // Each rule's readers name it, as its only reader.
    const rules = [_]Rule{
        .{ .path = "/srv", .client = .any, .options = .{ .readers = .{ .list = &.{1} } } },
        .{ .path = "/srv", .client = try .parse("10.1.0.0/16"), .options = .{ .readers = .{ .list = &.{2} } } },
        .{ .path = "/srv", .client = try .parse("10.1.2.0/24"), .options = .{ .readers = .{ .list = &.{3} } } },
        .{ .path = "/srv", .client = try .parse("10.1.2.3"), .options = .{ .readers = .{ .list = &.{4} } } },
        .{ .path = "/srv", .client = try .parse("0.0.0.0/0"), .options = .{ .readers = .{ .list = &.{5} } } },
        .{ .path = "/srv/home", .client = try .parse("10.0.0.0/8"), .options = .{ .writers = .all } },
    };
    const t: Table = .{ .rules = &rules };
    const which = struct {
        fn f(m: ?Table.Match) u32 {
            return m.?.rule.options.readers.list[0];
        }
    }.f;

    // The longest prefix wins, an address longest of all, and `*` last,
    // even after a /0.
    try testing.expectEqual(1, which(t.match("/srv", remote("fd00::1"))));
    try testing.expectEqual(5, which(t.match("/srv", remote("192.168.1.1"))));
    try testing.expectEqual(2, which(t.match("/srv", remote("10.1.9.9"))));
    try testing.expectEqual(3, which(t.match("/srv/media", remote("10.1.2.4"))));
    try testing.expectEqual(4, which(t.match("/srv/media", remote("::ffff:10.1.2.3"))));

    // /srv/home is its own export: its rules alone apply there.
    const home = t.match("/srv/home/art", remote("10.1.2.3")).?;
    try testing.expectEqualStrings("/srv/home", home.path);
    try testing.expect(home.rule.options.mayWrite(4242));
    try testing.expectEqual(null, t.match("/srv/home", remote("192.168.1.1")));
    try testing.expectEqual(null, t.match("/srvx", remote("10.1.2.3")));
    try testing.expectEqual(null, t.match("/etc", remote("10.1.2.3")));
}

test "a table admits only peers some rule covers" {
    const rules = [_]Rule{.{ .path = "/srv", .client = try .parse("10.1.0.0/16"), .options = .{} }};
    const t: Table = .{ .rules = &rules };
    try testing.expect(t.admits(remote("10.1.2.3")));
    try testing.expect(!t.admits(remote("192.168.1.1")));
}

// docs/reference.md, Exports, Reserved ports; Rule matching.
test "rules take calls only from reserved ports unless insecure, and * leaves out loopback" {
    var insecure: Options = .{};
    try insecure.apply(testing.allocator, "insecure", null);
    try testing.expect(insecure.insecure);
    const rules = [_]Rule{
        .{ .path = "/srv", .client = .any, .options = .{} },
        .{ .path = "/srv", .client = try .parse("10.1.0.0/16"), .options = insecure },
        .{ .path = "/home", .client = .any, .options = .{} },
        .{ .path = "/home", .client = try .parse("127.0.0.1"), .options = .{} },
        .{ .path = "/home", .client = try .parse("::1"), .options = insecure },
    };
    const t: Table = .{ .rules = &rules };
    const at = struct {
        fn f(text: []const u8, port: u16) Peer {
            return .{ .address = net.IpAddress.parse(text, port) catch unreachable, .local = false };
        }
    }.f;

    // From a reserved port, `*` admits; from any other, refused, as a
    // stranger is, unless the rule is `insecure`.
    try testing.expect(t.match("/srv/a", at("192.0.2.1", 1023)) != null);
    try testing.expect(t.admits(at("192.0.2.1", 1023)));
    try testing.expectEqual(null, t.match("/srv/a", at("192.0.2.1", 1024)));
    try testing.expectEqual(null, t.match("/home", at("192.0.2.1", 50000)));
    try testing.expect(!t.admits(at("192.0.2.1", 50000)));
    try testing.expect(t.match("/srv", at("10.1.2.3", 50000)) != null);
    try testing.expect(t.admits(at("::ffff:10.1.2.3", 50000)));
    // The most specific rule decides, its port check included: a host its
    // `insecure` rule covers is still refused elsewhere from such a port.
    try testing.expectEqual(null, t.match("/home", at("10.1.2.3", 50000)));

    // Loopback only by name: `*` leaves it out, IPv4-mapped too.
    try testing.expectEqual(null, t.match("/srv", at("127.0.0.1", 800)));
    try testing.expectEqual(null, t.match("/srv", at("127.9.9.9", 800)));
    try testing.expectEqual(null, t.match("/srv", at("::ffff:127.0.0.1", 800)));
    try testing.expectEqual(null, t.match("/srv", at("::1", 800)));
    try testing.expect(t.match("/home", at("127.0.0.1", 800)) != null);
    try testing.expectEqual(null, t.match("/home", at("127.0.0.1", 50000)));
    try testing.expect(t.match("/home", at("::1", 50000)) != null);
    try testing.expectEqual(null, t.match("/home", at("127.0.0.2", 800)));
    // A CIDR holding loopback admits it, as named.
    const wide = [_]Rule{.{ .path = "/srv", .client = try .parse("0.0.0.0/0"), .options = .{} }};
    try testing.expect((Table{ .rules = &wide }).match("/srv", at("127.0.0.1", 800)) != null);
}

// docs/reference.md, Exports, `*`: "every address but the host's own".
test "* leaves out the host's own addresses, which a rule must name" {
    const rules = [_]Rule{
        .{ .path = "/srv", .client = .any, .options = .{} },
        .{ .path = "/home", .client = .any, .options = .{} },
        .{ .path = "/home", .client = try .parse("192.168.1.0/24"), .options = .{} },
        .{ .path = "/lan", .client = try .parse("fe80::/10"), .options = .{} },
    };
    const t: Table = .{ .rules = &rules };
    const own = struct {
        fn f(text: []const u8) Peer {
            return .{ .address = net.IpAddress.parse(text, 900) catch unreachable, .local = true };
        }
    }.f;
    // The host calling from its LAN or link-local address, from a
    // reserved port, as macOS lets any user bind one.
    try testing.expectEqual(null, t.match("/srv", own("192.168.1.5")));
    try testing.expectEqual(null, t.matchHost("/srv", own("fe80::1")));
    try testing.expect(!t.mayHold("/srv", own("::ffff:192.168.1.5")));
    try testing.expect(t.match("/srv", remote("192.168.1.5")) != null);
    // A CIDR covering it admits it, as one covering loopback does.
    try testing.expect(t.match("/home", own("192.168.1.5")) != null);
    try testing.expect(t.admits(own("192.168.1.5")));
    try testing.expect(t.match("/lan", own("fe80::1")) != null);
    try testing.expect(!t.admits(own("10.0.0.1")));
}

test "mayHold compares ASCII ignoring case, other bytes exactly" {
    // docs/reference.md, Exports, MNT
    const rules = [_]Rule{
        .{ .path = "/tmp/x/share", .client = .any, .options = .{} },
        .{ .path = "/tmp/x/caf\u{e9}", .client = .any, .options = .{} },
    };
    const t: Table = .{ .rules = &rules };
    const peer = remote("10.0.0.1");
    try testing.expect(t.mayHold("/TMP/x/Share/a", peer));
    try testing.expect(t.mayHold("/tmp/x/caf\u{e9}/a", peer));
    try testing.expect(!t.mayHold("/tmp/x/\u{f1}/deeper", peer));
    try testing.expect(!t.mayHold("/tmp/x/CAF\u{c9}", peer));
    try testing.expect(!t.mayHold("/tmp/x/cafe\u{301}", peer));
}

test "paths contain subpaths by whole components" {
    try testing.expect(contains("/srv", "/srv"));
    try testing.expect(contains("/srv/", "/srv/a"));
    try testing.expect(contains("/", "/etc"));
    try testing.expect(!contains("/srv", "/srvx"));
}
