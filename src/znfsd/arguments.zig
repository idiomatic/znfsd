//! `serve`'s export arguments (`PATH[:OPTIONS[:CLIENTS]]`) and groups
//! (`GROUP:CLIENT[,CLIENT ...]`), parsed and checked into the export
//! table, which nothing changes after.

const std = @import("std");
const Io = std.Io;
const libnfsd = @import("libnfsd");
const exports = libnfsd.exports;
const users = @import("users.zig");

pub const Error = error{
    /// No PATH before the first unescaped `:`.
    NoPath,
    UnknownOption,
    BadUids,
    /// A user name no user has; `Context.missing` names it.
    UnknownUser,
    BadClient,
    /// A host name or `*.domain`, which nothing matches yet.
    NeedsName,
    BadGroup,
    OutOfMemory,
};

/// What's wrong with an argument, for its error message.
pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.NoPath => "no PATH before the first `:` (escape a `:` in PATH as `\\:`)",
        error.UnknownOption => "an option isn't writers=[ID[+ID ...]|*] or readers=[ID[+ID ...]|*]",
        error.BadUids => "a UID list isn't IDs (UIDs or user names) joined by `+`, `*`, or nothing",
        error.UnknownUser => "no user has a name it lists",
        error.BadClient => "a client isn't a CIDR, @GROUP, or *",
        error.NeedsName => "host names and *.domain clients aren't matched yet; give a CIDR",
        error.BadGroup => "not GROUP:CLIENT[,CLIENT ...]",
        error.OutOfMemory => "out of memory",
    };
}

/// A client as written, and its canonical key: two rules for one path
/// whose keys match would be one rule given twice.
pub const Member = struct {
    client: exports.Client,
    key: []const u8,
};

pub const Export = struct {
    /// As given, not yet canonical.
    path: []const u8,
    options: exports.Options,
    clients: []const Member,
};

/// What export arguments are read against: the daemon's user, the default
/// writer, and the user database names are looked up in, once, at start.
pub const Context = struct {
    /// The UID `serve` runs as (`--run-as`'s, else its own).
    own_uid: u32,
    db: users.Database,
    /// The last name the database found no user for.
    missing: []const u8 = "",

    fn names(c: *Context) exports.Uids.Names {
        return .{ .ptr = c, .lookup = lookup };
    }

    fn lookup(ptr: *anyopaque, name: []const u8) ?u32 {
        const c: *Context = @ptrCast(@alignCast(ptr));
        return c.db.uidOf(c.db.ptr, name) orelse {
            c.missing = name;
            return null;
        };
    }
};

/// Parses one export argument. `:` in PATH is escaped as `\:`; CLIENTS,
/// the last field, needs no escaping, so IPv6 addresses work as written.
/// Without `writers=`, the daemon's user writes; without `readers=`, no
/// one else reads.
pub fn parseExport(arena: std.mem.Allocator, text: []const u8, context: *Context) Error!Export {
    var path: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len and text[i + 1] == ':') {
            try path.append(arena, ':');
            i += 1;
        } else if (text[i] == ':') {
            break;
        } else {
            try path.append(arena, text[i]);
        }
    }
    if (path.items.len == 0) return error.NoPath;
    const own = try arena.dupe(u32, &.{context.own_uid});
    var result: Export = .{ .path = path.items, .options = .{ .writers = .{ .list = own } }, .clients = &.{.{ .client = .any, .key = "*" }} };
    if (i == text.len) return result;

    const rest = text[i + 1 ..];
    const colon = std.mem.indexOfScalar(u8, rest, ':');
    var words = std.mem.tokenizeScalar(u8, rest[0 .. colon orelse rest.len], ',');
    while (words.next()) |word| try applyOption(arena, &result.options, word, context);

    if (colon) |c| {
        var clients: std.ArrayList(Member) = .empty;
        var it = std.mem.tokenizeScalar(u8, rest[c + 1 ..], ',');
        while (it.next()) |client| try clients.append(arena, try member(arena, client));
        if (clients.items.len > 0) result.clients = clients.items;
    }
    return result;
}

/// Applies one `OPTION` word, as libnfsd parses it, names looked up in
/// `context`'s database.
fn applyOption(arena: std.mem.Allocator, o: *exports.Options, word: []const u8, context: *Context) Error!void {
    o.apply(arena, word, context.names()) catch |err| return switch (err) {
        error.UnknownOption => error.UnknownOption,
        error.BadUids => error.BadUids,
        error.UnknownUser => error.UnknownUser,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn member(arena: std.mem.Allocator, text: []const u8) Error!Member {
    const client = exports.Client.parse(text) catch return error.BadClient;
    if (client.needsName()) return error.NeedsName;
    var w: Io.Writer.Allocating = .init(arena);
    client.format(&w.writer) catch return error.OutOfMemory;
    return .{ .client = client, .key = w.written() };
}

pub const Group = struct {
    name: []const u8,
    members: []const Member,
};

/// Parses `GROUP:CLIENT[,CLIENT ...]`; `--group` repeats, one group's
/// arguments merging.
pub fn parseGroup(arena: std.mem.Allocator, text: []const u8) Error!Group {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.BadGroup;
    if (colon == 0) return error.BadGroup;
    var members: std.ArrayList(Member) = .empty;
    var it = std.mem.tokenizeScalar(u8, text[colon + 1 ..], ',');
    while (it.next()) |client| try members.append(arena, try member(arena, client));
    if (members.items.len == 0) return error.BadGroup;
    return .{ .name = text[0..colon], .members = members.items };
}

/// The export table `serve`'s `--group` and export arguments give, each
/// export's PATH made canonical, and each group holding the members of
/// the groups it holds, so matching needn't go through them; null, each
/// problem reported to `err` as `znfsd: ARGUMENT: why`, or for groups in
/// a cycle, `znfsd: group GROUP @GROUP: why`, if any argument is wrong.
/// Everything is allocated with `arena`, which outlives the table.
pub fn table(
    arena: std.mem.Allocator,
    group_args: []const []const u8,
    export_args: []const []const u8,
    context: *Context,
    err: *Io.Writer,
) (Io.Writer.Error || error{OutOfMemory})!?*const exports.Table {
    var ok = true;
    const t = try arena.create(exports.Table);
    t.* = .{};

    var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(exports.Client)) = .empty;
    for (group_args) |text| {
        const g = parseGroup(arena, text) catch |e| {
            try err.print("znfsd: --group {s}: {s}\n", .{ text, describe(e) });
            ok = false;
            continue;
        };
        const entry = try groups.getOrPut(arena, g.name);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        for (g.members) |m| try entry.value_ptr.append(arena, m.client);
    }
    // Groups named by groups, once every group is known.
    for (group_args) |text| {
        const g = parseGroup(arena, text) catch continue;
        for (g.members) |m| if (m.client == .group and !groups.contains(m.client.group)) {
            try err.print("znfsd: --group {s}: {s} names no group; give it with --group {s}:CLIENT[,CLIENT ...]\n", .{ text, m.key, m.client.group });
            ok = false;
        };
    }
    for (groups.keys(), groups.values()) |name, members| try t.groups.put(arena, name, members.items);
    for (try t.check(arena)) |problem| if (problem.what == .group_cycle) {
        try err.print("znfsd: {s}\n", .{problem.message});
        ok = false;
    };
    if (ok) t.groups = try flatten(arena, t.groups);

    var rules: std.ArrayList(exports.Rule) = .empty;
    // Each rule's key, `PATH CLIENT`, and the argument giving it first.
    var firsts: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (export_args) |text| {
        const parsed = parseExport(arena, text, context) catch |e| {
            if (e == error.UnknownUser) {
                try err.print("znfsd: {s}: no user is named {s}\n", .{ text, context.missing });
            } else {
                try err.print("znfsd: {s}: {s}\n", .{ text, describe(e) });
            }
            ok = false;
            continue;
        };
        const path_buf = try arena.create([libnfsd.sys.max_path]u8);
        var path: []const u8 = undefined;
        const resolved = libnfsd.sys.canonical(parsed.path, path_buf, &path);
        if (resolved != .SUCCESS) {
            try err.print("znfsd: {s}: {s} can't be reached: {t}\n", .{ text, parsed.path, resolved });
            ok = false;
            continue;
        }
        for (parsed.clients) |c| {
            if (c.client == .group and !t.groups.contains(c.client.group)) {
                try err.print("znfsd: {s}: {s} names no group; give it with --group {s}:CLIENT[,CLIENT ...]\n", .{ text, c.key, c.client.group });
                ok = false;
                continue;
            }
            const key = try std.fmt.allocPrint(arena, "{s} {s}", .{ path, c.key });
            const first = try firsts.getOrPut(arena, key);
            if (first.found_existing) {
                try err.print("znfsd: {s}: a second rule for {s}; the first is in {s}\n", .{ text, key, first.value_ptr.* });
                ok = false;
                continue;
            }
            first.value_ptr.* = text;
            try rules.append(arena, .{ .path = path, .client = c.client, .options = parsed.options });
        }
    }
    t.rules = rules.items;
    return if (ok) t else null;
}

/// `groups` with each group's members those it holds through groups too,
/// each group's taken once, so no member is a group; `groups` must name
/// only groups it has, in no cycle.
fn flatten(arena: std.mem.Allocator, groups: exports.Groups) std.mem.Allocator.Error!exports.Groups {
    var flat: exports.Groups = .empty;
    var it = groups.iterator();
    while (it.next()) |g| {
        var members: std.ArrayList(exports.Client) = .empty;
        var taken: std.StringHashMapUnmanaged(void) = .empty;
        try gather(arena, groups, g.key_ptr.*, &taken, &members);
        try flat.put(arena, g.key_ptr.*, members.items);
    }
    return flat;
}

fn gather(
    arena: std.mem.Allocator,
    groups: exports.Groups,
    name: []const u8,
    taken: *std.StringHashMapUnmanaged(void),
    members: *std.ArrayList(exports.Client),
) std.mem.Allocator.Error!void {
    if ((try taken.getOrPut(arena, name)).found_existing) return;
    for (groups.get(name).?) |m| switch (m) {
        .group => |inner| try gather(arena, groups, inner, taken, members),
        else => try members.append(arena, m),
    };
}

/// Writes each rule of `t` as resolved, `znfsd: PATH CLIENT: writers
/// LIST; readers LIST`, each UID beside its name in `db` where it has
/// one, so neither a default nor a name surprises.
pub fn writeRules(w: *Io.Writer, t: *const exports.Table, db: users.Database) Io.Writer.Error!void {
    for (t.rules) |r| {
        try w.print("znfsd: {s} {f}: writers ", .{ r.path, r.client });
        try writeUids(w, r.options.writers, db);
        try w.writeAll("; readers ");
        try writeUids(w, r.options.readers, db);
        try w.writeByte('\n');
    }
}

fn writeUids(w: *Io.Writer, uids: exports.Uids, db: users.Database) Io.Writer.Error!void {
    const list = switch (uids) {
        .all => return w.writeAll("all"),
        .list => |l| l,
    };
    if (list.len == 0) return w.writeAll("none");
    for (list, 0..) |uid, i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("{d}", .{uid});
        if (db.nameOf(db.ptr, uid)) |name| try w.print(" ({s})", .{name});
    }
}

const testing = std.testing;

/// A user database for tests: art (501) and hal (1000).
const TestDb = struct {
    const users_ = [_]struct { []const u8, u32 }{ .{ "art", 501 }, .{ "hal", 1000 } };
    var unused: u8 = 0;

    fn database() users.Database {
        return .{ .ptr = &unused, .uidOf = uidOf, .nameOf = nameOf };
    }

    fn uidOf(_: *anyopaque, name: []const u8) ?u32 {
        for (users_) |u| if (std.mem.eql(u8, u[0], name)) return u[1];
        return null;
    }

    fn nameOf(_: *anyopaque, uid: u32) ?[]const u8 {
        for (users_) |u| if (u[1] == uid) return u[0];
        return null;
    }

    /// A context whose daemon runs as `own_uid`.
    fn context(own_uid: u32) Context {
        return .{ .own_uid = own_uid, .db = database() };
    }
};

test "exports: path only, options, clients, and escapes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c = TestDb.context(4242);

    // By default, the daemon's user writes, and no one else reads.
    const plain = try parseExport(arena, "/srv/media", &c);
    try testing.expectEqualStrings("/srv/media", plain.path);
    try testing.expectEqualSlices(u32, &.{4242}, plain.options.writers.list);
    try testing.expectEqual(0, plain.options.readers.list.len);
    try testing.expectEqual(exports.Client.any, plain.clients[0].client);

    const full = try parseExport(arena, "/srv/home/art:writers=501+1000,readers=*:@lab,fd00::/8", &c);
    try testing.expectEqualSlices(u32, &.{ 501, 1000 }, full.options.writers.list);
    try testing.expect(full.options.readers == .all);
    try testing.expectEqual(2, full.clients.len);
    try testing.expectEqualStrings("lab", full.clients[0].client.group);
    try testing.expectEqual(8, full.clients[1].client.cidr.prefix);
    try testing.expectEqualStrings("fd00::/8", full.clients[1].key);

    const escaped = try parseExport(arena, "/a\\:b:writers=*,readers=0", &c);
    try testing.expectEqualStrings("/a:b", escaped.path);
    try testing.expect(escaped.options.writers == .all);
    try testing.expectEqualSlices(u32, &.{0}, escaped.options.readers.list);

    const default_options = try parseExport(arena, "/srv::10.0.0.1/8", &c);
    try testing.expectEqual(1, default_options.clients.len);
    try testing.expectEqualStrings("10.0.0.0/8", default_options.clients[0].key);
    try testing.expectEqualSlices(u32, &.{4242}, default_options.options.writers.list);

    // Readers given, writers still the default.
    const readers_only = try parseExport(arena, "/srv:readers=501", &c);
    try testing.expectEqualSlices(u32, &.{4242}, readers_only.options.writers.list);
    try testing.expectEqualSlices(u32, &.{501}, readers_only.options.readers.list);

    try testing.expectError(error.NoPath, parseExport(arena, ":writers=1", &c));
    try testing.expectError(error.NeedsName, parseExport(arena, "/srv::hal", &c));
    try testing.expectError(error.NeedsName, parseExport(arena, "/srv::*.example.com", &c));
    try testing.expectError(error.BadClient, parseExport(arena, "/srv::10.0.0.0/33", &c));
}

test "options: writers and readers only, as IDs joined by +, *, or nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c = TestDb.context(4242);
    try testing.expectEqualSlices(u32, &.{ 0, 4294967295 }, (try parseExport(arena, "/srv:writers=0+4294967295", &c)).options.writers.list);
    for ([_][]const u8{ "+", "1+", "1++2", "4294967296", "*+", "art+" }) |bad| {
        try testing.expectError(error.BadUids, parseExport(arena, try std.fmt.allocPrint(arena, "/srv:readers={s}", .{bad}), &c));
    }
    // The removed options, and others, are unknown.
    for ([_][]const u8{ "rw", "ro", "squash=root", "map=art", "writer=1", "async" }) |word| {
        try testing.expectError(error.UnknownOption, parseExport(arena, try std.fmt.allocPrint(arena, "/srv:{s}", .{word}), &c));
    }
    // Nothing is none, even writers.
    const empty = (try parseExport(arena, "/srv:writers=,readers=", &c)).options;
    try testing.expectEqual(0, empty.writers.list.len);
    try testing.expectEqual(0, empty.readers.list.len);
    // `*` among IDs is all.
    try testing.expectEqual(exports.Uids.all, (try parseExport(arena, "/srv:writers=*+501,readers=art+*", &c)).options.writers);
    // A later word for one list replaces an earlier one.
    const o = (try parseExport(arena, "/srv:readers=1,readers=2", &c)).options;
    try testing.expectEqualSlices(u32, &.{2}, o.readers.list);
}

test "options: user names, looked up as their UIDs; digits a UID; an unknown name named" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c = TestDb.context(4242);
    const o = (try parseExport(arena, "/srv:writers=art,readers=hal+501+7", &c)).options;
    try testing.expectEqualSlices(u32, &.{501}, o.writers.list);
    try testing.expectEqualSlices(u32, &.{ 1000, 501, 7 }, o.readers.list);
    // Digits only are a UID, whatever names the database holds; others
    // a name, a sign included.
    try testing.expectEqualSlices(u32, &.{1000}, (try parseExport(arena, "/srv:writers=1000", &c)).options.writers.list);
    try testing.expectError(error.UnknownUser, parseExport(arena, "/srv:readers=-1", &c));
    try testing.expectEqualStrings("-1", c.missing);
    try testing.expectError(error.UnknownUser, parseExport(arena, "/srv:readers=art+skynet+hal", &c));
    try testing.expectEqualStrings("skynet", c.missing);
}

test "groups" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const g = try parseGroup(arena, "lab:10.1.0.0/16,::ffff:10.2.0.1");
    try testing.expectEqualStrings("lab", g.name);
    try testing.expectEqual(2, g.members.len);
    try testing.expectEqualStrings("10.2.0.1", g.members[1].key);
    try testing.expectError(error.BadGroup, parseGroup(arena, "lab"));
    try testing.expectError(error.BadGroup, parseGroup(arena, ":10.0.0.0/8"));
    try testing.expectError(error.BadGroup, parseGroup(arena, "lab:"));
    // Groups hold groups.
    try testing.expectEqualStrings("ops", (try parseGroup(arena, "lab:@ops")).members[0].client.group);
    try testing.expectError(error.NeedsName, parseGroup(arena, "lab:hal"));
}

test "the table: canonical paths, merged groups, and every bad argument named" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDir(io, "a", .default_dir);
    var out: Io.Writer.Allocating = .init(arena);
    var c = TestDb.context(4242);

    // A path through `..`, made canonical; groups merging by name.
    const roundabout = try std.fmt.allocPrint(arena, "{s}/a/..:writers=501:@lab,10.0.0.0/8", .{dir});
    const t = (try table(arena, &.{ "lab:10.1.0.0/16", "lab:10.2.0.0/16" }, &.{roundabout}, &c, &out.writer)).?;
    try testing.expectEqualStrings("", out.written());
    try testing.expectEqual(2, t.rules.len);
    try testing.expectEqualStrings(dir, t.rules[0].path);
    try testing.expectEqualStrings("lab", t.rules[0].client.group);
    try testing.expectEqualSlices(u32, &.{501}, t.rules[0].options.writers.list);
    try testing.expectEqual(2, t.groups.get("lab").?.len);
    try testing.expectEqual(0, (try t.check(arena)).len);

    // Each problem named by its argument, the earlier one for a repeat.
    const first = try std.fmt.allocPrint(arena, "{s}:writers=1:10.0.0.1", .{dir});
    const again = try std.fmt.allocPrint(arena, "{s}/a/..::10.0.0.1/32", .{dir});
    const missing = try std.fmt.allocPrint(arena, "{s}/skynet", .{dir});
    const no_group = try std.fmt.allocPrint(arena, "{s}::@ops", .{dir});
    const no_user = try std.fmt.allocPrint(arena, "{s}:readers=art+skynet:10.9.0.0/16", .{dir});
    try testing.expectEqual(null, try table(arena, &.{"lab"}, &.{ first, again, missing, no_group, "/srv:ro", no_user }, &c, &out.writer));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena,
        \\znfsd: --group lab: not GROUP:CLIENT[,CLIENT ...]
        \\znfsd: {s}: a second rule for {s} 10.0.0.1; the first is in {s}
        \\znfsd: {s}: {s} can't be reached: NOENT
        \\znfsd: {s}: @ops names no group; give it with --group ops:CLIENT[,CLIENT ...]
        \\znfsd: /srv:ro: an option isn't writers=[ID[+ID ...]|*] or readers=[ID[+ID ...]|*]
        \\znfsd: {s}: no user is named skynet
        \\
    , .{ again, dir, first, missing, missing, no_group, no_user }), out.written());
}

test "groups in groups: flattened, a member naming no group named, and cycles named" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var out: Io.Writer.Allocating = .init(arena);
    var c = TestDb.context(4242);
    const lab = try std.fmt.allocPrint(arena, "{s}::@lab", .{dir});

    // lab holds ops twice over (directly and through dev), and dev: each
    // member once, none a group.
    const t = (try table(arena, &.{ "lab:10.1.0.0/16,@ops,@dev", "ops:10.2.0.0/16", "dev:@ops,10.3.0.1" }, &.{lab}, &c, &out.writer)).?;
    try testing.expectEqualStrings("", out.written());
    const members = t.groups.get("lab").?;
    try testing.expectEqual(3, members.len);
    for (members) |m| try testing.expect(m == .cidr);
    try testing.expectEqual(0, (try t.check(arena)).len);
    const peer = try Io.net.IpAddress.parse("10.3.0.1", 0);
    try testing.expect(t.match(dir, peer, null) != null);

    // A member naming no group, and a cycle, each exit 2 naming it.
    try testing.expectEqual(null, try table(arena, &.{ "lab:@ops", "ops:@lab", "dev:@skynet" }, &.{lab}, &c, &out.writer));
    const text = out.written();
    try testing.expect(std.mem.indexOf(u8, text, "znfsd: --group dev:@skynet: @skynet names no group; give it with --group skynet:CLIENT[,CLIENT ...]\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "groups hold one another in a cycle: ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "@lab holds @ops") != null or std.mem.indexOf(u8, text, "@ops holds @lab") != null);
    try testing.expectEqual(2, std.mem.count(u8, text, "\n"));
}

test "no exports: an empty table" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    var c = TestDb.context(4242);
    const t = (try table(arena, &.{}, &.{}, &c, &out.writer)).?;
    try testing.expectEqual(0, t.rules.len);
    try testing.expectEqualStrings("", out.written());
}

test "each rule logged as resolved: defaults, names beside UIDs, all, and none" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var out: Io.Writer.Allocating = .init(arena);
    var c = TestDb.context(501);
    const args = [_][]const u8{
        try std.fmt.allocPrint(arena, "{s}::10.0.0.1/8", .{dir}),
        try std.fmt.allocPrint(arena, "{s}:writers=hal+7,readers=*:@lab", .{dir}),
        try std.fmt.allocPrint(arena, "{s}:writers=", .{dir}),
    };
    const t = (try table(arena, &.{"lab:fd00::/8"}, &args, &c, &out.writer)).?;
    try testing.expectEqualStrings("", out.written());
    try writeRules(&out.writer, t, c.db);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena,
        \\znfsd: {0s} 10.0.0.0/8: writers 501 (art); readers none
        \\znfsd: {0s} @lab: writers 1000 (hal), 7; readers all
        \\znfsd: {0s} *: writers none; readers none
        \\
    , .{dir}), out.written());
}
