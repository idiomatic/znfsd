//! Export rules: which clients may mount which paths, and how.

const std = @import("std");
const net = std.Io.net;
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

    /// Writes `*`, nothing, or `UID[+UID ...]`, as `parse` reads it.
    pub fn format(u: Uids, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (u) {
            .all => try w.writeByte('*'),
            .list => |l| for (l, 0..) |uid, i| {
                if (i > 0) try w.writeByte('+');
                try w.print("{d}", .{uid});
            },
        }
    }
};

/// How a rule exports its path: which client UIDs may change it, and
/// which may read it. A writer reads too. Both default to none, so a rule
/// shares nothing until its lists say.
pub const Options = struct {
    writers: Uids = .none,
    readers: Uids = .none,

    pub const ParseError = error{UnknownOption} || Uids.ParseError;

    /// Applies one `OPTION` word (`writers=...`, `readers=...`), lists in
    /// `arena`, names looked up in `names` (`Uids.parse`).
    pub fn apply(o: *Options, arena: std.mem.Allocator, word: []const u8, names: ?Uids.Names) (ParseError || std.mem.Allocator.Error)!void {
        if (std.mem.startsWith(u8, word, "writers=")) {
            o.writers = try .parse(arena, word["writers=".len..], names);
        } else if (std.mem.startsWith(u8, word, "readers=")) {
            o.readers = try .parse(arena, word["readers=".len..], names);
        } else {
            return error.UnknownOption;
        }
    }

    /// Whether the client UID `uid` may read: a reader or a writer.
    pub fn mayRead(o: Options, uid: u32) bool {
        return o.readers.has(uid) or o.writers.has(uid);
    }

    pub fn mayWrite(o: Options, uid: u32) bool {
        return o.writers.has(uid);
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
    /// through `groups`, and through the groups they hold.
    fn matches(c: Client, peer: net.IpAddress, name: ?[]const u8, groups: *const Groups) bool {
        return switch (c) {
            .any => true,
            .cidr => |r| r.contains(peer),
            .host => |h| if (name) |n| std.ascii.eqlIgnoreCase(trimDot(n), trimDot(h)) else false,
            .domain => |d| if (name) |n| std.ascii.endsWithIgnoreCase(trimDot(n), d) else false,
            .group => |g| groupMatches(g, peer, name, groups, groups.count()),
        };
    }

    /// Whether `peer` matches a member of group `g`, or of a group it
    /// holds, at most `depth` groups further down: a chain longer than
    /// there are groups repeats one, so this ends even where groups hold
    /// one another in a cycle, which `Table.check` reports.
    fn groupMatches(g: []const u8, peer: net.IpAddress, name: ?[]const u8, groups: *const Groups, depth: usize) bool {
        for (groups.get(g) orelse &.{}) |member| switch (member) {
            .group => |inner| if (depth > 0 and groupMatches(inner, peer, name, groups, depth - 1)) return true,
            else => if (member.matches(peer, name, groups)) return true,
        };
        return false;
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

/// Groups by name (without `@`); members may be groups, which matching
/// goes through.
pub const Groups = std.StringHashMapUnmanaged([]const Client);

/// Export rules and the groups they name.
pub const Table = struct {
    rules: []const Rule = &.{},
    groups: Groups = .empty,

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
    /// then groups. Messages, and scratch, in `arena`. A rule's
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
            } else if (r.client == .group and !t.groups.contains(r.client.group)) {
                try problems.append(arena, try .init(arena, .unknown_group, at, null, "export {s} {s}: names no group", .{ r.path, key }));
            }
            const first = firsts.getOrPutAssumeCapacity(.{ .path = r.path, .client = key });
            if (first.found_existing) {
                try problems.append(arena, try .init(arena, .repeated_rule, at, .{ .rule = first.value_ptr.* }, "export {s} {s}: a second rule for it", .{ r.path, key }));
            } else first.value_ptr.* = i;
        }
        var groups = t.groups.iterator();
        while (groups.next()) |g| for (g.value_ptr.*, 0..) |c, i| {
            const at: Problem.Place = .{ .member = .{ .group = g.key_ptr.*, .index = i } };
            const key = try clientKey(arena, c);
            if (c == .group and !t.groups.contains(c.group)) {
                try problems.append(arena, try .init(arena, .unknown_group, at, null, "group {s} {s}: names no group", .{ g.key_ptr.*, key }));
            } else if (c.needsName()) {
                try problems.append(arena, try .init(arena, .needs_name, at, null, "group {s} {s}: host names aren't matched yet", .{ g.key_ptr.*, key }));
            }
        };
        var cycles: Cycles = .{ .table = t, .arena = arena, .problems = &problems };
        groups = t.groups.iterator();
        while (groups.next()) |g| try cycles.visit(g.key_ptr.*);
        return problems.items;
    }

    /// Finds groups holding one another in a cycle, depth first, each
    /// group visited once.
    const Cycles = struct {
        table: *const Table,
        arena: std.mem.Allocator,
        problems: *std.ArrayList(Problem),
        /// Groups visited, and whether their visit is done.
        seen: std.StringHashMapUnmanaged(bool) = .empty,
        /// The groups being visited, each holding the next.
        path: std.ArrayList([]const u8) = .empty,

        fn visit(c: *Cycles, name: []const u8) std.mem.Allocator.Error!void {
            if (c.seen.contains(name)) return;
            try c.seen.put(c.arena, name, false);
            try c.path.append(c.arena, name);
            for (c.table.groups.get(name).?, 0..) |member, i| {
                if (member != .group or !c.table.groups.contains(member.group)) continue;
                const inner = member.group;
                if (c.seen.get(inner)) |done| {
                    if (!done) try c.report(name, i, inner);
                    continue;
                }
                try c.visit(inner);
            }
            _ = c.path.pop();
            try c.seen.put(c.arena, name, true);
        }

        /// Reports `group`'s member `index`, `@inner`, closing a cycle
        /// from `inner`, on the path, to `group`.
        fn report(c: *Cycles, group: []const u8, index: usize, inner: []const u8) std.mem.Allocator.Error!void {
            var start: usize = 0;
            while (!std.mem.eql(u8, c.path.items[start], inner)) start += 1;
            var w: std.Io.Writer.Allocating = .init(c.arena);
            w.writer.print("group {s} @{s}: groups hold one another in a cycle: ", .{ group, inner }) catch return error.OutOfMemory;
            for (c.path.items[start..]) |g| w.writer.print("@{s} holds ", .{g}) catch return error.OutOfMemory;
            w.writer.print("@{s}", .{inner}) catch return error.OutOfMemory;
            try c.problems.append(c.arena, .{
                .what = .group_cycle,
                .at = .{ .member = .{ .group = group, .index = index } },
                .first = null,
                .message = w.written(),
            });
        }
    };
};

/// Something `Table.check` found wrong with a table.
pub const Problem = struct {
    what: What,
    /// The rule or group member at fault.
    at: Place,
    /// For a repeat, the first of its kind.
    first: ?Place,
    /// What's wrong, naming `at` as `export PATH CLIENT` or
    /// `group GROUP CLIENT`.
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
        /// A rule's client, or a group's member, names a group the table
        /// lacks, which matches no one.
        unknown_group,
        /// A group's member is a group holding it, directly or through
        /// others, which matching goes around only as deep as there are
        /// groups.
        group_cycle,
        /// A second rule for one path and client (by `Client.format`'s
        /// form), of which matching takes only the first.
        repeated_rule,
    };

    pub const Place = union(enum) {
        /// An index into `Table.rules`.
        rule: usize,
        member: struct { group: []const u8, index: usize },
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
            .{ .path = real, .client = try .parse("10.0.0.0/8"), .options = .{} },
            .{ .path = "srv", .client = .any, .options = .{} },
            .{ .path = alias, .client = .any, .options = .{} },
            .{ .path = real, .client = .{ .host = "hal" }, .options = .{} },
            // 10.1.2.3/8 is 10.0.0.0/8, written otherwise.
            .{ .path = real, .client = .{ .cidr = .{ .address = ip("10.1.2.3"), .prefix = 8 } }, .options = .{} },
            // Missing paths can't be canonicalized, so aren't held to it.
            .{ .path = "/nonexistent/hal9000", .client = .any, .options = .{} },
        },
    };
    try table.groups.put(arena, "lab", &.{ try .parse("10.0.0.1"), try .parse("@ops"), try .parse("*.example.com") });
    const problems = try table.check(arena);
    const want = [_]struct { Problem.What, Problem.Place, ?Problem.Place }{
        .{ .relative_path, .{ .rule = 1 }, null },
        .{ .noncanonical_path, .{ .rule = 2 }, null },
        .{ .needs_name, .{ .rule = 3 }, null },
        .{ .repeated_rule, .{ .rule = 4 }, .{ .rule = 0 } },
        .{ .unknown_group, .{ .member = .{ .group = "lab", .index = 1 } }, null },
        .{ .needs_name, .{ .member = .{ .group = "lab", .index = 2 } }, null },
    };
    try testing.expectEqual(want.len, problems.len);
    for (want, problems) |w, p| {
        try testing.expectEqual(w[0], p.what);
        try testing.expect(placeEql(w[1], p.at));
        try testing.expectEqual(w[2] == null, p.first == null);
        if (w[2]) |f| try testing.expect(placeEql(f, p.first.?));
    }
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "export {s} 10.0.0.0/8: a second rule for it", .{real}),
        problems[3].message,
    );

    // A table keeping to them has none.
    const good: Table = .{ .rules = &.{.{ .path = real, .client = .any, .options = .{} }} };
    try testing.expectEqual(0, (try good.check(arena)).len);

    // A rule naming a group the table lacks.
    const no_group: Table = .{ .rules = &.{.{ .path = real, .client = try .parse("@ops"), .options = .{} }} };
    const missing = try no_group.check(arena);
    try testing.expectEqual(1, missing.len);
    try testing.expectEqual(.unknown_group, missing[0].what);
}

test "check allows groups in groups, and names the groups of each cycle" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // lab holds ops, which holds dev: nested, no cycle.
    var nested: Table = .{};
    try nested.groups.put(arena, "lab", &.{ try .parse("10.0.0.1"), try .parse("@ops") });
    try nested.groups.put(arena, "ops", &.{try .parse("@dev")});
    try nested.groups.put(arena, "dev", &.{try .parse("10.2.0.0/16")});
    try testing.expectEqual(0, (try nested.check(arena)).len);

    // a holds b holds c holds a; and d holds itself.
    var cyclic: Table = .{};
    try cyclic.groups.put(arena, "a", &.{try .parse("@b")});
    try cyclic.groups.put(arena, "b", &.{ try .parse("10.0.0.1"), try .parse("@c") });
    try cyclic.groups.put(arena, "c", &.{try .parse("@a")});
    try cyclic.groups.put(arena, "d", &.{try .parse("@d")});
    const problems = try cyclic.check(arena);
    try testing.expectEqual(2, problems.len);
    var seen_abc = false;
    var seen_d = false;
    for (problems) |p| {
        try testing.expectEqual(.group_cycle, p.what);
        if (std.mem.eql(u8, p.at.member.group, "d")) {
            try testing.expectEqualStrings("group d @d: groups hold one another in a cycle: @d holds @d", p.message);
            seen_d = true;
        } else {
            // Whichever group the search began at, the cycle names all three.
            for ([_][]const u8{ "@a", "@b", "@c" }) |g| try testing.expect(std.mem.indexOf(u8, p.message, g) != null);
            seen_abc = true;
        }
    }
    try testing.expect(seen_abc and seen_d);
}

test "groups match through the groups they hold, and cycles end" {
    var groups: Groups = .empty;
    defer groups.deinit(testing.allocator);
    try groups.put(testing.allocator, "lab", &.{ try Client.parse("10.1.0.0/16"), try Client.parse("@ops") });
    try groups.put(testing.allocator, "ops", &.{try Client.parse("@dev")});
    try groups.put(testing.allocator, "dev", &.{try Client.parse("10.3.0.0/16")});
    // A cycle, which check refuses, still ends.
    try groups.put(testing.allocator, "loop", &.{ try Client.parse("@loop2"), try Client.parse("10.9.0.1") });
    try groups.put(testing.allocator, "loop2", &.{try Client.parse("@loop")});
    const rules = [_]Rule{
        .{ .path = "/srv", .client = try .parse("@lab"), .options = .{ .readers = .{ .list = &.{2} } } },
        .{ .path = "/srv", .client = try .parse("@loop2"), .options = .{ .readers = .{ .list = &.{3} } } },
        .{ .path = "/srv", .client = .any, .options = .{ .readers = .{ .list = &.{1} } } },
    };
    const t: Table = .{ .rules = &rules, .groups = groups };
    // Through ops to dev, two groups down, `@GROUP` outranking `*`.
    try testing.expectEqual(2, t.match("/srv", ip("10.3.4.5"), null).?.rule.options.readers.list[0]);
    try testing.expectEqual(2, t.match("/srv", ip("10.1.4.5"), null).?.rule.options.readers.list[0]);
    try testing.expectEqual(3, t.match("/srv", ip("10.9.0.1"), null).?.rule.options.readers.list[0]);
    try testing.expectEqual(1, t.match("/srv", ip("10.4.0.1"), null).?.rule.options.readers.list[0]);
}

fn placeEql(a: Problem.Place, b: Problem.Place) bool {
    return switch (a) {
        .rule => |i| b == .rule and b.rule == i,
        .member => |m| b == .member and std.mem.eql(u8, m.group, b.member.group) and m.index == b.member.index,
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

    try o.apply(arena, "writers=*", null);
    try testing.expect(o.mayWrite(0) and o.mayWrite(4242) and o.mayRead(4242));
    try o.apply(arena, "readers=0", null);
    try testing.expect(o.readers.has(0) and !o.readers.has(1));
    // Nothing is none.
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

    var buf: [64]u8 = undefined;
    for ([_][]const u8{ "*", "", "0", "501+1000+4294967295" }) |text| {
        var w: std.Io.Writer = .fixed(&buf);
        try (try Uids.parse(arena, text, null)).format(&w);
        try testing.expectEqualStrings(text, w.buffered());
    }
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
    var groups: Groups = .empty;
    defer groups.deinit(testing.allocator);
    try groups.put(testing.allocator, "lab", &.{try Client.parse("10.1.0.0/16")});
    // Each rule's readers name it, as its only reader.
    const rules = [_]Rule{
        .{ .path = "/srv", .client = .any, .options = .{ .readers = .{ .list = &.{1} } } },
        .{ .path = "/srv", .client = try .parse("@lab"), .options = .{ .readers = .{ .list = &.{2} } } },
        .{ .path = "/srv", .client = try .parse("10.1.2.0/24"), .options = .{ .readers = .{ .list = &.{3} } } },
        .{ .path = "/srv", .client = try .parse("hal.example.com"), .options = .{ .readers = .{ .list = &.{4} } } },
        .{ .path = "/srv", .client = try .parse("*.example.com"), .options = .{ .readers = .{ .list = &.{5} } } },
        .{ .path = "/srv/home", .client = try .parse("10.0.0.0/8"), .options = .{ .writers = .all } },
    };
    const t: Table = .{ .rules = &rules, .groups = groups };
    const which = struct {
        fn f(m: ?Table.Match) u32 {
            return m.?.rule.options.readers.list[0];
        }
    }.f;

    try testing.expectEqual(1, which(t.match("/srv", ip("192.168.1.1"), null)));
    try testing.expectEqual(2, which(t.match("/srv", ip("10.1.9.9"), null)));
    try testing.expectEqual(3, which(t.match("/srv/media", ip("10.1.2.3"), null)));
    try testing.expectEqual(4, which(t.match("/srv", ip("10.1.2.3"), "HAL.example.com.")));
    try testing.expectEqual(5, which(t.match("/srv", ip("192.168.1.1"), "perihelion.example.com")));

    // /srv/home is its own export: its rules alone apply there.
    const home = t.match("/srv/home/art", ip("10.1.2.3"), null).?;
    try testing.expectEqualStrings("/srv/home", home.path);
    try testing.expect(home.rule.options.mayWrite(4242));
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

test "paths contain subpaths by whole components" {
    try testing.expect(contains("/srv", "/srv"));
    try testing.expect(contains("/srv/", "/srv/a"));
    try testing.expect(contains("/", "/etc"));
    try testing.expect(!contains("/srv", "/srvx"));
}
