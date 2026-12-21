//! `serve`'s export arguments (`PATH[:OPTIONS[:CLIENTS]]`), parsed and
//! checked into the export table, which nothing changes after.

const std = @import("std");
const Io = std.Io;
const libnfsd = @import("libnfsd");
const exports = libnfsd.exports;
const users = @import("users.zig");

const Error = error{
    /// No PATH before the first unescaped `:`.
    NoPath,
    UnknownOption,
    BadUids,
    /// A user name no user has; `Context.missing` names it.
    UnknownUser,
    BadClient,
    OutOfMemory,
};

/// Reports what's wrong with the argument `text` to `w`, as `znfsd:
/// ARGUMENT: why`; a user name no user has is `context.missing`.
fn report(w: *Io.Writer, text: []const u8, err: Error, context: *const Context) Io.Writer.Error!void {
    try w.print("znfsd: {s}: ", .{text});
    try switch (err) {
        error.NoPath => w.writeAll("no PATH before the first `:` (escape a `:` in PATH as `\\:`)"),
        error.UnknownOption => w.writeAll("an option isn't writers=[ID[+ID ...]|*], readers=[ID[+ID ...]|*], setid, or insecure"),
        error.BadUids => w.writeAll("a UID list isn't IDs (UIDs or user names) joined by `+`, `*`, or nothing"),
        error.UnknownUser => w.print("no user is named {s}", .{context.missing}),
        error.BadClient => w.writeAll("a client isn't a CIDR, an address, or *"),
        error.OutOfMemory => w.writeAll("out of memory"),
    };
    try w.writeByte('\n');
}

/// A client as written, and its canonical key: two rules for one path
/// whose keys match would be one rule given twice.
const Member = struct {
    client: exports.Client,
    key: []const u8,
};

const Export = struct {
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
fn parseExport(arena: std.mem.Allocator, text: []const u8, context: *Context) Error!Export {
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
    while (words.next()) |word| try result.options.apply(arena, word, context.names());

    if (colon) |c| {
        var clients: std.ArrayList(Member) = .empty;
        var it = std.mem.tokenizeScalar(u8, rest[c + 1 ..], ',');
        while (it.next()) |client| try clients.append(arena, try member(arena, client));
        if (clients.items.len > 0) result.clients = clients.items;
    }
    return result;
}

fn member(arena: std.mem.Allocator, text: []const u8) Error!Member {
    const client = exports.Client.parse(text) catch return error.BadClient;
    var w: Io.Writer.Allocating = .init(arena);
    client.format(&w.writer) catch return error.OutOfMemory;
    return .{ .client = client, .key = w.written() };
}

/// The export table `serve`'s export arguments give, each export's PATH
/// made canonical; null, each problem reported to `err` as `znfsd:
/// ARGUMENT: why`, if any argument is wrong. Everything is allocated with
/// `arena`, which outlives the table.
pub fn table(
    arena: std.mem.Allocator,
    export_args: []const []const u8,
    context: *Context,
    err: *Io.Writer,
) (Io.Writer.Error || error{OutOfMemory})!?*const exports.Table {
    var ok = true;
    const t = try arena.create(exports.Table);
    t.* = .{};

    var rules: std.ArrayList(exports.Rule) = .empty;
    // Each rule's key, `PATH CLIENT`, and the argument giving it first.
    var firsts: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (export_args) |text| {
        const parsed = parseExport(arena, text, context) catch |e| {
            try report(err, text, e, context);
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

/// Writes each rule of `t` as resolved, `znfsd: PATH CLIENT: writers
/// LIST; readers LIST`, then `; setid` and `; insecure` if given, each UID beside its name
/// in `db` where it has one, so neither a default nor a name surprises; a
/// rule letting every host write (`*`, `0.0.0.0/0`, or `::/0`, with
/// writers) is followed by a warning, as any host can claim a writer's UID.
pub fn writeRules(w: *Io.Writer, t: *const exports.Table, db: users.Database) Io.Writer.Error!void {
    for (t.rules) |r| {
        try w.print("znfsd: {s} {f}: writers ", .{ r.path, r.client });
        try writeUids(w, r.options.writers, db);
        try w.writeAll("; readers ");
        try writeUids(w, r.options.readers, db);
        if (r.options.setid) try w.writeAll("; setid");
        if (r.options.insecure) try w.writeAll("; insecure");
        try w.writeByte('\n');
        if (hasWriters(r.options.writers)) if (everyHost(r.client)) |who| {
            try w.print("znfsd: warning: {s}: {s} may write as a writer's UID; give its clients as CIDRs or addresses\n", .{ r.path, who });
        };
    }
}

/// Which hosts `client` admits, if it's every one, or every one of an
/// address family (a zero-length prefix): `*` leaves out the server's
/// own addresses, and a CIDR doesn't.
fn everyHost(client: exports.Client) ?[]const u8 {
    return switch (client) {
        .any => "every host but this one",
        .cidr => |c| if (c.prefix != 0) null else switch (c.address) {
            .ip4 => "every IPv4 host, this one included,",
            .ip6 => "every IPv6 host, this one included,",
        },
    };
}

fn hasWriters(writers: exports.Uids) bool {
    return switch (writers) {
        .all => true,
        .list => |l| l.len > 0,
    };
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

    const full = try parseExport(arena, "/srv/home/art:writers=501+1000,readers=*:*,fd00::/8", &c);
    try testing.expectEqualSlices(u32, &.{ 501, 1000 }, full.options.writers.list);
    try testing.expect(full.options.readers == .all);
    try testing.expectEqual(2, full.clients.len);
    try testing.expectEqual(exports.Client.any, full.clients[0].client);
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
    // Clients are CIDRs, addresses, or `*`, and nothing else.
    for ([_][]const u8{ "/srv::hal", "/srv::*.example.com", "/srv::@lab", "/srv::10.0.0.0/33" }) |bad| {
        try testing.expectError(error.BadClient, parseExport(arena, bad, &c));
    }
}

test "options: writers and readers, as IDs joined by +, *, or nothing, and setid" {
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
    // A later word for one list adds to the earlier one
    // (docs/reference.md, Identity and access, UID lists).
    const o = (try parseExport(arena, "/srv:readers=1,readers=2", &c)).options;
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, o.readers.list);
    // `setid` alone, off unless given
    // (docs/reference.md, Identity and access, Set-ID bits).
    try testing.expect(!o.setid);
    try testing.expect((try parseExport(arena, "/srv:setid", &c)).options.setid);
    try testing.expectError(error.UnknownOption, parseExport(arena, "/srv:setid=1", &c));
    // `insecure` likewise (docs/reference.md, Exports, `insecure`).
    try testing.expect(!o.insecure);
    try testing.expect((try parseExport(arena, "/srv:insecure", &c)).options.insecure);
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

test "the table: canonical paths, and every bad argument named" {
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

    // A path through `..`, made canonical.
    const roundabout = try std.fmt.allocPrint(arena, "{s}/a/..:writers=501:10.1.0.0/16,10.0.0.0/8", .{dir});
    const t = (try table(arena, &.{roundabout}, &c, &out.writer)).?;
    try testing.expectEqualStrings("", out.written());
    try testing.expectEqual(2, t.rules.len);
    try testing.expectEqualStrings(dir, t.rules[0].path);
    try testing.expectEqual(16, t.rules[0].client.cidr.prefix);
    try testing.expectEqualSlices(u32, &.{501}, t.rules[0].options.writers.list);
    try testing.expectEqual(0, (try t.check(arena)).len);

    // Each problem named by its argument, the earlier one for a repeat.
    const first = try std.fmt.allocPrint(arena, "{s}:writers=1:10.0.0.1", .{dir});
    const again = try std.fmt.allocPrint(arena, "{s}/a/..::10.0.0.1/32", .{dir});
    const missing = try std.fmt.allocPrint(arena, "{s}/skynet", .{dir});
    const host = try std.fmt.allocPrint(arena, "{s}::hal", .{dir});
    const no_user = try std.fmt.allocPrint(arena, "{s}:readers=art+skynet:10.9.0.0/16", .{dir});
    try testing.expectEqual(null, try table(arena, &.{ first, again, missing, host, "/srv:ro", no_user }, &c, &out.writer));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena,
        \\znfsd: {s}: a second rule for {s} 10.0.0.1; the first is in {s}
        \\znfsd: {s}: {s} can't be reached: NOENT
        \\znfsd: {s}: a client isn't a CIDR, an address, or *
        \\znfsd: /srv:ro: an option isn't writers=[ID[+ID ...]|*], readers=[ID[+ID ...]|*], setid, or insecure
        \\znfsd: {s}: no user is named skynet
        \\
    , .{ again, dir, first, missing, missing, host, no_user }), out.written());
}

test "no exports: an empty table" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    var c = TestDb.context(4242);
    const t = (try table(arena, &.{}, &c, &out.writer)).?;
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
        try std.fmt.allocPrint(arena, "{s}:writers=hal+7,setid,readers=*,insecure:fd00::/8", .{dir}),
        try std.fmt.allocPrint(arena, "{s}:writers=", .{dir}),
    };
    const t = (try table(arena, &args, &c, &out.writer)).?;
    try testing.expectEqualStrings("", out.written());
    try writeRules(&out.writer, t, c.db);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena,
        \\znfsd: {0s} 10.0.0.0/8: writers 501 (art); readers none
        \\znfsd: {0s} fd00::/8: writers 1000 (hal), 7; readers all; setid; insecure
        \\znfsd: {0s} *: writers none; readers none
        \\
    , .{dir}), out.written());
}

// docs/reference.md, serve, Open writers
test "a rule letting every host write is followed by a warning; narrower CIDRs and no writers aren't" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDir(io, "a", .default_dir);
    try tmp.dir.createDir(io, "b", .default_dir);
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var out: Io.Writer.Allocating = .init(arena);
    var c = TestDb.context(501);
    const args = [_][]const u8{
        dir,
        try std.fmt.allocPrint(arena, "{s}::10.0.0.0/8", .{dir}),
        try std.fmt.allocPrint(arena, "{s}/a:writers=*", .{dir}),
        try std.fmt.allocPrint(arena, "{s}/b:writers=,readers=*", .{dir}),
        try std.fmt.allocPrint(arena, "{s}/a::0.0.0.0/0,::/0,::/1", .{dir}),
    };
    const t = (try table(arena, &args, &c, &out.writer)).?;
    try writeRules(&out.writer, t, c.db);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena,
        \\znfsd: {0s} *: writers 501 (art); readers none
        \\znfsd: warning: {0s}: every host but this one may write as a writer's UID; give its clients as CIDRs or addresses
        \\znfsd: {0s} 10.0.0.0/8: writers 501 (art); readers none
        \\znfsd: {0s}/a *: writers all; readers none
        \\znfsd: warning: {0s}/a: every host but this one may write as a writer's UID; give its clients as CIDRs or addresses
        \\znfsd: {0s}/b *: writers none; readers all
        \\znfsd: {0s}/a 0.0.0.0/0: writers 501 (art); readers none
        \\znfsd: warning: {0s}/a: every IPv4 host, this one included, may write as a writer's UID; give its clients as CIDRs or addresses
        \\znfsd: {0s}/a ::/0: writers 501 (art); readers none
        \\znfsd: warning: {0s}/a: every IPv6 host, this one included, may write as a writer's UID; give its clients as CIDRs or addresses
        \\znfsd: {0s}/a ::/1: writers 501 (art); readers none
        \\
    , .{dir}), out.written());
}
