//! `serve`'s export arguments (`PATH[:OPTIONS[:CLIENTS]]`) and groups
//! (`GROUP:CLIENT[,CLIENT ...]`), parsed and checked into the export
//! table, which nothing changes after.

const std = @import("std");
const Io = std.Io;
const libnfsd = @import("libnfsd");
const exports = libnfsd.exports;

pub const Error = error{
    /// No PATH before the first unescaped `:`.
    NoPath,
    UnknownOption,
    BadUids,
    BadClient,
    /// A host name or `*.domain`, which nothing matches yet.
    NeedsName,
    BadGroup,
    NestedGroup,
    OutOfMemory,
};

/// What's wrong with an argument, for its error message.
pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.NoPath => "no PATH before the first `:` (escape a `:` in PATH as `\\:`)",
        error.UnknownOption => "an option isn't writers=UID[+UID ...]|* or readers=UID[+UID ...]|*",
        error.BadUids => "a UID list isn't UIDs joined by `+`, or `*`",
        error.BadClient => "a client isn't a CIDR, @GROUP, or *",
        error.NeedsName => "host names and *.domain clients aren't matched yet; give a CIDR",
        error.BadGroup => "not GROUP:CLIENT[,CLIENT ...]",
        error.NestedGroup => "a group can't hold a group",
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

/// Parses one export argument. `:` in PATH is escaped as `\:`; CLIENTS,
/// the last field, needs no escaping, so IPv6 addresses work as written.
pub fn parseExport(arena: std.mem.Allocator, text: []const u8) Error!Export {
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
    var result: Export = .{ .path = path.items, .options = .{}, .clients = &.{.{ .client = .any, .key = "*" }} };
    if (i == text.len) return result;

    const rest = text[i + 1 ..];
    const colon = std.mem.indexOfScalar(u8, rest, ':');
    var words = std.mem.tokenizeScalar(u8, rest[0 .. colon orelse rest.len], ',');
    while (words.next()) |word| try applyOption(arena, &result.options, word);

    if (colon) |c| {
        var clients: std.ArrayList(Member) = .empty;
        var it = std.mem.tokenizeScalar(u8, rest[c + 1 ..], ',');
        while (it.next()) |client| try clients.append(arena, try member(arena, client));
        if (clients.items.len > 0) result.clients = clients.items;
    }
    return result;
}

/// Applies one `OPTION` word, as libnfsd parses it.
fn applyOption(arena: std.mem.Allocator, o: *exports.Options, word: []const u8) Error!void {
    o.apply(arena, word) catch |err| return switch (err) {
        error.UnknownOption => error.UnknownOption,
        error.BadUids => error.BadUids,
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
    while (it.next()) |client| {
        const m = try member(arena, client);
        if (m.client == .group) return error.NestedGroup;
        try members.append(arena, m);
    }
    if (members.items.len == 0) return error.BadGroup;
    return .{ .name = text[0..colon], .members = members.items };
}

/// The export table `serve`'s `--group` and export arguments give, each
/// export's PATH made canonical; null, each problem reported to `err` as
/// `znfsd: ARGUMENT: why`, if any argument is wrong. Everything is
/// allocated with `arena`, which outlives the table.
pub fn table(
    arena: std.mem.Allocator,
    group_args: []const []const u8,
    export_args: []const []const u8,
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
    for (groups.keys(), groups.values()) |name, members| try t.groups.put(arena, name, members.items);

    var rules: std.ArrayList(exports.Rule) = .empty;
    // Each rule's key, `PATH CLIENT`, and the argument giving it first.
    var firsts: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (export_args) |text| {
        const parsed = parseExport(arena, text) catch |e| {
            try err.print("znfsd: {s}: {s}\n", .{ text, describe(e) });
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

const testing = std.testing;

test "exports: path only, options, clients, and escapes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // By default, read-only to all.
    const plain = try parseExport(arena, "/srv/media");
    try testing.expectEqualStrings("/srv/media", plain.path);
    try testing.expectEqual(0, plain.options.writers.list.len);
    try testing.expect(plain.options.readers == .all);
    try testing.expectEqual(exports.Client.any, plain.clients[0].client);

    const full = try parseExport(arena, "/srv/home/art:writers=501+1000,readers=*:@lab,fd00::/8");
    try testing.expectEqualSlices(u32, &.{ 501, 1000 }, full.options.writers.list);
    try testing.expect(full.options.readers == .all);
    try testing.expectEqual(2, full.clients.len);
    try testing.expectEqualStrings("lab", full.clients[0].client.group);
    try testing.expectEqual(8, full.clients[1].client.cidr.prefix);
    try testing.expectEqualStrings("fd00::/8", full.clients[1].key);

    const escaped = try parseExport(arena, "/a\\:b:writers=*,readers=0");
    try testing.expectEqualStrings("/a:b", escaped.path);
    try testing.expect(escaped.options.writers == .all);
    try testing.expectEqualSlices(u32, &.{0}, escaped.options.readers.list);

    const default_options = try parseExport(arena, "/srv::10.0.0.1/8");
    try testing.expectEqual(1, default_options.clients.len);
    try testing.expectEqualStrings("10.0.0.0/8", default_options.clients[0].key);

    try testing.expectError(error.NoPath, parseExport(arena, ":writers=1"));
    try testing.expectError(error.NeedsName, parseExport(arena, "/srv::hal"));
    try testing.expectError(error.NeedsName, parseExport(arena, "/srv::*.example.com"));
    try testing.expectError(error.BadClient, parseExport(arena, "/srv::10.0.0.0/33"));
}

test "options: writers and readers only, as UIDs joined by + or *" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualSlices(u32, &.{ 0, 4294967295 }, (try parseExport(arena, "/srv:writers=0+4294967295")).options.writers.list);
    for ([_][]const u8{ "+", "1+", "1++2", "4294967296", "-1", "art", "*+1" }) |bad| {
        try testing.expectError(error.BadUids, parseExport(arena, try std.fmt.allocPrint(arena, "/srv:readers={s}", .{bad})));
    }
    // The removed options, and others, are unknown.
    for ([_][]const u8{ "rw", "ro", "squash=root", "map=art", "writer=1", "async" }) |word| {
        try testing.expectError(error.UnknownOption, parseExport(arena, try std.fmt.allocPrint(arena, "/srv:{s}", .{word})));
    }
    try testing.expectError(error.BadUids, parseExport(arena, "/srv:writers="));
    // A later word for one list replaces an earlier one.
    const o = (try parseExport(arena, "/srv:readers=1,readers=2")).options;
    try testing.expectEqualSlices(u32, &.{2}, o.readers.list);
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
    try testing.expectError(error.NestedGroup, parseGroup(arena, "lab:@ops"));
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

    // A path through `..`, made canonical; groups merging by name.
    const roundabout = try std.fmt.allocPrint(arena, "{s}/a/..:writers=501:@lab,10.0.0.0/8", .{dir});
    const t = (try table(arena, &.{ "lab:10.1.0.0/16", "lab:10.2.0.0/16" }, &.{roundabout}, &out.writer)).?;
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
    try testing.expectEqual(null, try table(arena, &.{"lab"}, &.{ first, again, missing, no_group, "/srv:ro" }, &out.writer));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena,
        \\znfsd: --group lab: not GROUP:CLIENT[,CLIENT ...]
        \\znfsd: {s}: a second rule for {s} 10.0.0.1; the first is in {s}
        \\znfsd: {s}: {s} can't be reached: NOENT
        \\znfsd: {s}: @ops names no group; give it with --group ops:CLIENT[,CLIENT ...]
        \\znfsd: /srv:ro: an option isn't writers=UID[+UID ...]|* or readers=UID[+UID ...]|*
        \\
    , .{ again, dir, first, missing, missing, no_group }), out.written());
}
