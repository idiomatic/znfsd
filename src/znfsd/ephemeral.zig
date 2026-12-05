//! `serve`'s ephemeral exports (`PATH[:OPTIONS[:CLIENTS]]`), groups
//! (`GROUP:CLIENT[,CLIENT ...]`), and maps (`MAP:LOCAL=[REMOTE,...]`), as
//! the config file's entries, so they're keyed as stored ones are.

const std = @import("std");
const libnfsd = @import("libnfsd");
const exports = libnfsd.exports;
const config = @import("config.zig");

pub const Error = error{
    BadExport,
    BadGroup,
    BadMap,
    UnknownOption,
    BadClient,
    OutOfMemory,
};

pub const Export = struct {
    path: []const u8,
    options: exports.Options,
    clients: []const config.Member,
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
    if (path.items.len == 0) return error.BadExport;
    var result: Export = .{ .path = path.items, .options = .{}, .clients = &.{.{ .client = .any, .key = "*" }} };
    if (i == text.len) return result;

    const rest = text[i + 1 ..];
    const colon = std.mem.indexOfScalar(u8, rest, ':');
    const options = rest[0 .. colon orelse rest.len];
    var words = std.mem.tokenizeScalar(u8, options, ',');
    while (words.next()) |word| try result.options.apply(word);

    if (colon) |c| {
        var clients: std.ArrayList(config.Member) = .empty;
        var it = std.mem.tokenizeScalar(u8, rest[c + 1 ..], ',');
        while (it.next()) |client| {
            const parsed: exports.Client = try .parse(client);
            if (parsed.needsName()) return error.BadClient;
            try clients.append(arena, .{ .client = parsed, .key = try config.clientKey(arena, client) });
        }
        if (clients.items.len > 0) result.clients = clients.items;
    }
    return result;
}

/// Parses `GROUP:CLIENT[,CLIENT ...]`; `--group` repeats, its lines for
/// one group merging as the config file's do.
pub fn parseGroup(arena: std.mem.Allocator, text: []const u8) Error!config.Group {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.BadGroup;
    if (colon == 0) return error.BadGroup;
    var members: std.ArrayList(config.Member) = .empty;
    var it = std.mem.tokenizeScalar(u8, text[colon + 1 ..], ',');
    while (it.next()) |client| {
        const c: exports.Client = try .parse(client);
        if (c == .group) return error.BadGroup;
        if (c.needsName()) return error.BadClient;
        try members.append(arena, .{ .client = c, .key = try config.clientKey(arena, client) });
    }
    if (members.items.len == 0) return error.BadGroup;
    return .{ .name = text[0..colon], .members = members };
}

/// Parses `MAP:LOCAL=[REMOTE[,REMOTE ...]]`; names in LOCAL are looked up
/// now, and no REMOTE makes LOCAL the map's anon.
pub fn parseMap(arena: std.mem.Allocator, text: []const u8) Error!config.MapLine {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.BadMap;
    if (colon == 0) return error.BadMap;
    const rest = text[colon + 1 ..];
    const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return error.BadMap;
    const local = config.resolveLocal(rest[0..eq]) catch return error.BadMap;
    var remotes: std.ArrayList(exports.Ids) = .empty;
    var it = std.mem.tokenizeScalar(u8, rest[eq + 1 ..], ',');
    while (it.next()) |r| try remotes.append(arena, config.remote(local, r) catch return error.BadMap);
    return .{ .name = text[0..colon], .local = local, .remotes = remotes };
}

const testing = std.testing;

test "exports: path only, options, clients, and escapes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = try parseExport(arena, "/srv/media");
    try testing.expectEqualStrings("/srv/media", plain.path);
    try testing.expect(!plain.options.read_only);
    try testing.expectEqual(exports.Client.any, plain.clients[0].client);

    const full = try parseExport(arena, "/srv/home/art:rw,map=art:@lab,fd00::/8");
    try testing.expectEqualStrings("art", full.options.map.?);
    try testing.expectEqual(2, full.clients.len);
    try testing.expectEqualStrings("lab", full.clients[0].client.group);
    try testing.expectEqual(8, full.clients[1].client.cidr.prefix);
    try testing.expectEqualStrings("fd00::/8", full.clients[1].key);

    const escaped = try parseExport(arena, "/a\\:b:ro");
    try testing.expectEqualStrings("/a:b", escaped.path);
    try testing.expect(escaped.options.read_only);

    const default_options = try parseExport(arena, "/srv::10.0.0.0/8");
    try testing.expect(!default_options.options.read_only);
    try testing.expectEqual(1, default_options.clients.len);

    try testing.expectError(error.UnknownOption, parseExport(arena, "/srv:async"));
    try testing.expectError(error.BadExport, parseExport(arena, ":ro"));
}

test "maps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const m = try parseMap(arena, "art:501:20=1000,1001:100");
    try testing.expectEqualStrings("art", m.name);
    try testing.expectEqual(2, m.remotes.items.len);
    try testing.expectEqual(1001, m.remotes.items[1].uid.?);
    const anon = try parseMap(arena, "art:65534=");
    try testing.expectEqual(0, anon.remotes.items.len);
    try testing.expectError(error.BadMap, parseMap(arena, "art:501=:100"));
    try testing.expectError(error.BadMap, parseMap(arena, "art:skynet-nobody-knows=1"));
}

test "groups" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const g = try parseGroup(arena_state.allocator(), "lab:10.1.0.0/16,::ffff:10.2.0.1");
    try testing.expectEqualStrings("lab", g.name);
    try testing.expectEqual(2, g.members.items.len);
    try testing.expectEqualStrings("10.2.0.1", g.members.items[1].key);
    try testing.expectError(error.BadGroup, parseGroup(arena_state.allocator(), "lab"));
    try testing.expectError(error.BadGroup, parseGroup(arena_state.allocator(), "lab:@ops"));
}
