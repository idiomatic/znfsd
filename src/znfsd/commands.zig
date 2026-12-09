//! The `export`, `group`, and `map` commands, on the config file. Through
//! a running daemon, they list its ephemeral entries too, marked, and
//! refuse to change or delete them.

const std = @import("std");
const Io = std.Io;
const libnfsd = @import("libnfsd");
const exports = libnfsd.exports;
const cli = @import("cli.zig");
const config = @import("config.zig");

pub const Context = struct {
    io: Io,
    /// The config file's path.
    config: []const u8,
    arena: std.mem.Allocator,
    out: *Io.Writer,
    err: *Io.Writer,
    /// A running daemon's ephemeral entries, from `serve`'s command line;
    /// none share a key with a stored entry.
    ephemera: config.Config = .{},
};

pub fn run(c: Context, noun: cli.Noun, verb: cli.Verb, args: []const []const u8) !u8 {
    return switch (noun) {
        .@"export" => exportCommand(c, verb, args),
        .group => groupCommand(c, verb, args),
        .map => mapCommand(c, verb, args),
        else => unreachable,
    };
}

fn usage(c: Context, text: []const u8) !u8 {
    try c.err.print("znfsd: usage: znfsd {s}\n", .{text});
    return 2;
}

/// An export path as kept: canonical when it exists, else as given.
fn exportPath(c: Context, path: []const u8, must_exist: bool) !?[]const u8 {
    const buf = try c.arena.create([libnfsd.sys.max_path]u8);
    var canonical: []const u8 = undefined;
    const e = libnfsd.sys.canonical(path, buf, &canonical);
    if (e == .SUCCESS) return canonical;
    if (!must_exist) return path;
    try c.err.print("znfsd: {s}: {t}\n", .{ path, e });
    return null;
}

/// Checks a client's syntax and returns it with its key.
fn client(c: Context, text: []const u8) !?config.Member {
    const parsed = exports.Client.parse(text) catch {
        try c.err.print("znfsd: {s}: not a host, *.domain, CIDR, @group, or *\n", .{text});
        return null;
    };
    if (parsed.needsName()) {
        try c.err.print("znfsd: {s}: host names aren't matched yet; use an address, CIDR, @group, or *\n", .{text});
        return null;
    }
    return .{ .client = parsed, .key = try config.clientKey(c.arena, text) };
}

fn read(c: Context) !?config.Config {
    return config.read(c.io, c.arena, c.config, c.err);
}

fn begin(c: Context) !?config.Edit {
    return config.Edit.begin(c.io, c.arena, c.config, c.err);
}

/// Refuses a change to an ephemeral entry, which lives as long as `serve`.
fn ephemeral(c: Context, e: config.Entry) !u8 {
    try c.err.print("znfsd: {f}: ephemeral, given to serve on its command line; it can't be changed or deleted while serve runs\n", .{e});
    return 1;
}

/// Whether a list shows `e`: not a stored entry with an ephemeral one's
/// key, which the daemon leaves out until it restarts.
fn listed(c: Context, e: config.Entry, is_ephemeral: bool) bool {
    return is_ephemeral or c.ephemera.find(e) == null;
}

/// The mark a listed row gets.
fn mark(is_ephemeral: bool) []const u8 {
    return if (is_ephemeral) "ephemeral" else "";
}

/// Writes an edit, returning the command's status.
fn commit(c: Context, e: *config.Edit) !u8 {
    return if (try e.commit(c.io, c.arena, c.err)) 0 else 1;
}

fn exportCommand(c: Context, verb: cli.Verb, args: []const []const u8) !u8 {
    switch (verb) {
        .list => {
            if (args.len > 1) return usage(c, "export list [PATH]");
            const path = if (args.len == 1) try exportPath(c, args[0], false) else null;
            const cfg = try read(c) orelse return 1;
            var rows: std.ArrayList([4][]const u8) = .empty;
            for ([_]*const config.Config{ &cfg, &c.ephemera }, [_]bool{ false, true }) |list, is_ephemeral| {
                for (list.lines.items) |l| if (l.entry) |e| if (listed(c, e, is_ephemeral) and e == .@"export") {
                    const r = e.@"export";
                    if (path) |p| if (!std.mem.eql(u8, p, r.path)) continue;
                    var w: Io.Writer.Allocating = .init(c.arena);
                    try config.formatOptions(r.options, &w.writer);
                    try rows.append(c.arena, .{ r.path, r.client.key, w.written(), mark(is_ephemeral) });
                };
            }
            try table(c.out, 4, rows.items);
            return 0;
        },
        .add, .set => {
            if (args.len < 2 or (verb == .set and args.len < 3)) {
                return usage(c, if (verb == .add) "export add PATH CLIENT [OPTION ...]" else "export set PATH CLIENT OPTION ...");
            }
            const path = try exportPath(c, args[0], true) orelse return 1;
            const who = try client(c, args[1]) orelse return 2;
            const entry: config.Entry = .{ .@"export" = .{ .path = path, .client = who, .options = .{} } };
            if (c.ephemera.find(entry) != null) return ephemeral(c, entry);
            var e = try begin(c) orelse return 1;
            defer e.end();
            // `add` merges into the rule's options; `set` replaces them.
            const existing = e.config.ruleAt(path, who.key);
            if (verb == .set and existing == null) {
                try c.err.print("znfsd: no rule for {s} {s}; use export add\n", .{ path, who.key });
                return 1;
            }
            var options: exports.Options = if (verb == .add and existing != null) e.config.lines.items[existing.?].entry.?.@"export".options else .{};
            for (args[2..]) |word| options = config.applyOptions(options, word) catch {
                try c.err.print("znfsd: {s}: not rw, ro, squash=root|all|none, or map=MAP\n", .{word});
                return 2;
            };
            // A stored rule may name only a stored map: one naming a running
            // daemon's `--map` would keep the next start without it from
            // serving, and treating it as unmapped would pass IDs through
            // that the rule meant to translate.
            if (options.map) |m| if (!e.config.hasMap(m)) {
                if (c.ephemera.hasMap(m)) {
                    try c.err.print("znfsd: map={s}: ephemeral, given to serve; a stored rule may name only a stored map\n", .{m});
                } else try c.err.print("znfsd: map={s}: no such stored map; add it with map add\n", .{m});
                return 1;
            };
            try e.config.putRule(c.arena, .{ .path = path, .client = who, .options = options });
            return commit(c, &e);
        },
        .del => {
            if (args.len < 1 or args.len > 2) return usage(c, "export del PATH [CLIENT]");
            const path = try exportPath(c, args[0], false) orelse return 1;
            const key = if (args.len == 2) try config.clientKey(c.arena, args[1]) else null;
            // Deleting a path's rules would leave its ephemeral ones.
            for (c.ephemera.lines.items) |l| if (l.entry) |x| if (x == .@"export" and std.mem.eql(u8, x.@"export".path, path)) {
                if (key == null or std.mem.eql(u8, key.?, x.@"export".client.key)) return ephemeral(c, x);
            };
            var e = try begin(c) orelse return 1;
            defer e.end();
            if (e.config.deleteRules(path, key) == 0) {
                try c.err.print("znfsd: no such rule\n", .{});
                return 1;
            }
            return commit(c, &e);
        },
    }
}

fn groupCommand(c: Context, verb: cli.Verb, args: []const []const u8) !u8 {
    switch (verb) {
        .list => {
            if (args.len > 1) return usage(c, "group list [GROUP]");
            const cfg = try read(c) orelse return 1;
            var rows: std.ArrayList([3][]const u8) = .empty;
            for ([_]*const config.Config{ &cfg, &c.ephemera }, [_]bool{ false, true }) |list, is_ephemeral| {
                for (list.lines.items) |l| if (l.entry) |e| if (listed(c, e, is_ephemeral) and e == .group) {
                    if (args.len == 1 and !std.mem.eql(u8, args[0], e.group.name)) continue;
                    for (e.group.members.items) |m| try rows.append(c.arena, .{ e.group.name, m.key, mark(is_ephemeral) });
                };
            }
            try table(c.out, 3, rows.items);
            return 0;
        },
        .add => {
            if (args.len < 2) return usage(c, "group add GROUP CLIENT ...");
            var members: std.ArrayList(config.Member) = .empty;
            for (args[1..]) |text| {
                const who = try client(c, text) orelse return 2;
                if (who.client == .group) {
                    try c.err.print("znfsd: {s}: groups can't contain groups\n", .{who.key});
                    return 2;
                }
                try members.append(c.arena, who);
            }
            if (c.ephemera.hasGroup(args[0])) return ephemeral(c, .{ .group = .{ .name = args[0], .members = .empty } });
            var e = try begin(c) orelse return 1;
            defer e.end();
            try e.config.addMembers(c.arena, args[0], members.items);
            return commit(c, &e);
        },
        .del => {
            if (args.len < 1) return usage(c, "group del GROUP [CLIENT ...]");
            var keys: std.ArrayList([]const u8) = .empty;
            for (args[1..]) |who| try keys.append(c.arena, try config.clientKey(c.arena, who));
            if (c.ephemera.hasGroup(args[0])) return ephemeral(c, .{ .group = .{ .name = args[0], .members = .empty } });
            var e = try begin(c) orelse return 1;
            defer e.end();
            if (e.config.deleteMembers(args[0], if (args.len == 1) null else keys.items) == 0) {
                try c.err.print("znfsd: no such group or member\n", .{});
                return 1;
            }
            // A running daemon's ephemeral rule may name a stored group.
            if (!e.config.hasGroup(args[0])) if (groupUser(c, args[0])) |path| {
                try c.err.print("znfsd: group {s}: ephemeral rule {s} uses it, until serve restarts without it\n", .{ args[0], path });
                return 1;
            };
            return commit(c, &e);
        },
        .set => unreachable,
    }
}

fn mapCommand(c: Context, verb: cli.Verb, args: []const []const u8) !u8 {
    switch (verb) {
        .list => {
            if (args.len > 1) return usage(c, "map list [MAP]");
            const cfg = try read(c) orelse return 1;
            var rows: std.ArrayList([4][]const u8) = .empty;
            for ([_]*const config.Config{ &cfg, &c.ephemera }, [_]bool{ false, true }) |list, is_ephemeral| {
                for (list.lines.items) |l| if (l.entry) |e| if (listed(c, e, is_ephemeral) and e == .map) {
                    const m = e.map;
                    if (args.len == 1 and !std.mem.eql(u8, args[0], m.name)) continue;
                    const local = try formatIds(c.arena, m.local);
                    if (m.remotes.items.len == 0) try rows.append(c.arena, .{ m.name, local, "anon", mark(is_ephemeral) });
                    for (m.remotes.items) |r| try rows.append(c.arena, .{ m.name, local, try formatIds(c.arena, r), mark(is_ephemeral) });
                };
            }
            try table(c.out, 4, rows.items);
            return 0;
        },
        .add => {
            if (args.len < 2) return usage(c, "map add MAP LOCAL [REMOTE ...]");
            const local = config.resolveLocal(args[1]) catch {
                try c.err.print("znfsd: {s}: not [UID|USER][:GID|:GROUP] with known names\n", .{args[1]});
                return 2;
            };
            var remotes: std.ArrayList(exports.Ids) = .empty;
            for (args[2..]) |text| try remotes.append(c.arena, config.remote(local, text) catch |err| {
                switch (err) {
                    error.BadId => try c.err.print("znfsd: {s}: not [UID][:GID] in numbers\n", .{text}),
                    error.Unpaired => try c.err.print("znfsd: {s}: maps nothing to {s}; pair UIDs with UIDs and GIDs with GIDs\n", .{ text, args[1] }),
                }
                return 2;
            });
            if (c.ephemera.hasMap(args[0])) return ephemeral(c, .{ .map = .{ .name = args[0], .local = .{}, .remotes = .empty } });
            var e = try begin(c) orelse return 1;
            defer e.end();
            try e.config.putMapEntries(c.arena, args[0], local, remotes.items);
            return commit(c, &e);
        },
        .del => {
            if (args.len < 1) return usage(c, "map del MAP [REMOTE ...]");
            var remotes: std.ArrayList(exports.Ids) = .empty;
            for (args[1..]) |text| try remotes.append(c.arena, exports.Ids.parse(text) catch {
                try c.err.print("znfsd: {s}: not [UID][:GID] in numbers\n", .{text});
                return 2;
            });
            if (c.ephemera.hasMap(args[0])) return ephemeral(c, .{ .map = .{ .name = args[0], .local = .{}, .remotes = .empty } });
            var e = try begin(c) orelse return 1;
            defer e.end();
            // A map with no entries left is gone, so rules mustn't name it.
            const left = args.len > 1 and keepsEntries(&e.config, args[0], remotes.items);
            if (!left) if (mapUser(c, &e.config, args[0])) |path| {
                try c.err.print("znfsd: map {s}: {s} uses it; change or delete its rules first\n", .{ args[0], path });
                return 1;
            };
            const removed = if (args.len == 1) e.config.deleteMap(args[0]) else e.config.deleteRemotes(args[0], remotes.items);
            if (removed == 0) {
                try c.err.print("znfsd: no such map or entry\n", .{});
                return 1;
            }
            return commit(c, &e);
        },
        .set => unreachable,
    }
}

/// Whether map `name` has an entry besides those for `remotes`.
fn keepsEntries(cfg: *const config.Config, name: []const u8, remotes: []const exports.Ids) bool {
    for (cfg.lines.items) |l| if (l.entry) |e| if (e == .map and std.mem.eql(u8, e.map.name, name)) {
        if (e.map.remotes.items.len == 0) return true;
        for (e.map.remotes.items) |r| {
            for (remotes) |gone| {
                if (std.meta.eql(r, gone)) break;
            } else return true;
        }
    };
    return false;
}

fn formatIds(arena: std.mem.Allocator, ids: exports.Ids) ![]const u8 {
    var w: Io.Writer.Allocating = .init(arena);
    try ids.format(&w.writer);
    return w.written();
}

/// The path of a rule that needs stored map `name`: any stored rule naming
/// it, or a running daemon's ephemeral one, as no ephemeral map has a
/// stored one's name.
fn mapUser(c: Context, cfg: *const config.Config, name: []const u8) ?[]const u8 {
    for ([_]*const config.Config{ cfg, &c.ephemera }) |list| {
        for (list.lines.items) |l| if (l.entry) |e| if (e == .@"export") if (e.@"export".options.map) |m| {
            if (std.mem.eql(u8, m, name)) return e.@"export".path;
        };
    }
    return null;
}

/// The path of a running daemon's ephemeral rule for `@name`.
fn groupUser(c: Context, name: []const u8) ?[]const u8 {
    for (c.ephemera.lines.items) |l| if (l.entry) |e| if (e == .@"export") {
        const who = e.@"export".client.client;
        if (who == .group and std.mem.eql(u8, who.group, name)) return e.@"export".path;
    };
    return null;
}

/// Prints rows in columns separated by two spaces; a row's trailing empty
/// cells are left off. Cells are escaped (`escape`), as some hold what
/// clients sent: host names, and paths they made.
pub fn table(out: *Io.Writer, comptime n: usize, rows: []const [n][]const u8) !void {
    var widths: [n]usize = @splat(0);
    for (rows) |row| for (row, &widths) |cell, *w| {
        w.* = @max(w.*, escapedLen(cell));
    };
    for (rows) |row| {
        var last: usize = n;
        while (last > 1 and row[last - 1].len == 0) last -= 1;
        for (row[0..last], 0..) |cell, i| {
            try escape(out, cell);
            if (i + 1 < last) try out.splatByteAll(' ', widths[i] - escapedLen(cell) + 2);
        }
        try out.writeByte('\n');
    }
}

/// Writes `text` so it can't drive a terminal: control characters (C0,
/// DEL, and C1) and bytes that aren't UTF-8 as `\xNN`, each byte, and `\`
/// as `\\`, so an escape can't be forged; other UTF-8 as it is.
pub fn escape(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const n = plainAt(text, i);
        if (n > 0) {
            try w.writeAll(text[i..][0..n]);
            i += n;
        } else {
            if (text[i] == '\\') try w.writeAll("\\\\") else try w.print("\\x{x:0>2}", .{text[i]});
            i += 1;
        }
    }
}

fn escapedLen(text: []const u8) usize {
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const n = plainAt(text, i);
        if (n > 0) {
            len += n;
            i += n;
        } else {
            len += if (text[i] == '\\') 2 else 4;
            i += 1;
        }
    }
    return len;
}

/// The length of the character at `i` if it's written as it is, else 0.
fn plainAt(text: []const u8, i: usize) usize {
    const n = std.unicode.utf8ByteSequenceLength(text[i]) catch return 0;
    if (i + n > text.len) return 0;
    const c = std.unicode.utf8Decode(text[i..][0..n]) catch return 0;
    if (c < 0x20 or c == '\\' or (c >= 0x7f and c < 0xa0)) return 0;
    return n;
}

const testing = std.testing;

/// A scratch config file, and a context writing to buffers.
const Scratch = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    dir: []const u8,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,

    fn init(s: *Scratch) !void {
        s.tmp = testing.tmpDir(.{});
        s.arena = .init(testing.allocator);
        const arena = s.arena.allocator();
        var buf: [libnfsd.sys.max_path]u8 = undefined;
        s.dir = try arena.dupe(u8, buf[0..try s.tmp.dir.realPath(testing.io, &buf)]);
        s.out = .init(arena);
        s.err = .init(arena);
    }

    fn deinit(s: *Scratch) void {
        s.arena.deinit();
        s.tmp.cleanup();
    }

    fn context(s: *Scratch) Context {
        const arena = s.arena.allocator();
        return .{
            .io = testing.io,
            .config = std.fmt.allocPrint(arena, "{s}/etc/znfsd.conf", .{s.dir}) catch unreachable,
            .arena = arena,
            .out = &s.out.writer,
            .err = &s.err.writer,
        };
    }

    /// The config file's text, or "" if there's none.
    fn text(s: *Scratch) ![]const u8 {
        return s.tmp.dir.readFileAlloc(testing.io, "etc/znfsd.conf", s.arena.allocator(), .unlimited) catch |e| switch (e) {
            error.FileNotFound => "",
            else => e,
        };
    }

    fn rules(s: *Scratch) !usize {
        const cfg = (try config.read(testing.io, s.arena.allocator(), s.context().config, &s.err.writer)).?;
        return (try cfg.load(s.arena.allocator())).rules.items.len;
    }
};

test "rules name only maps that exist, and maps in use stay" {
    var s: Scratch = undefined;
    try s.init();
    defer s.deinit();
    const c = s.context();
    try testing.expectEqual(1, try run(c, .@"export", .add, &.{ s.dir, "*", "map=art" }));
    try testing.expectEqual(0, try run(c, .map, .add, &.{ "art", "501", "1000" }));
    try testing.expectEqual(0, try run(c, .@"export", .add, &.{ s.dir, "*", "map=art" }));
    try testing.expectEqual(1, try run(c, .map, .del, &.{"art"}));
    // Deleting its last entry would delete the map.
    try testing.expectEqual(1, try run(c, .map, .del, &.{ "art", "1000" }));
    try testing.expectEqual(0, try run(c, .map, .add, &.{ "art", "501", "1001" }));
    try testing.expectEqual(0, try run(c, .map, .del, &.{ "art", "1000" }));
    try testing.expectEqual(0, try run(c, .@"export", .del, &.{s.dir}));
    try testing.expectEqual(0, try run(c, .map, .del, &.{"art"}));

    // A running daemon's ephemeral maps can't be named, as the next start
    // may lack them, but its ephemeral rules keep stored maps.
    const arena = s.arena.allocator();
    var live = c;
    try live.ephemera.append(arena, .{ .map = .{ .name = "perihelion", .local = .{ .uid = 501 }, .remotes = .empty } });
    try live.ephemera.append(arena, .{ .@"export" = .{ .path = "/srv", .client = .{ .client = .any, .key = "*" }, .options = .{ .map = "hal" } } });
    try testing.expectEqual(1, try run(live, .@"export", .add, &.{ s.dir, "*", "map=perihelion" }));
    try testing.expectStringEndsWith(s.err.written(), "znfsd: map=perihelion: ephemeral, given to serve; a stored rule may name only a stored map\n");
    try testing.expectEqual(0, try s.rules());
    try testing.expectEqual(0, try run(live, .map, .add, &.{ "hal", "501" }));
    try testing.expectEqual(1, try run(live, .map, .del, &.{"hal"}));
    try testing.expectStringEndsWith(s.err.written(), "znfsd: map hal: /srv uses it; change or delete its rules first\n");

    // Likewise a stored group an ephemeral rule names, while members stay.
    try live.ephemera.append(arena, .{ .@"export" = .{ .path = "/srv", .client = .{ .client = .{ .group = "lab" }, .key = "@lab" }, .options = .{} } });
    try testing.expectEqual(0, try run(live, .group, .add, &.{ "lab", "10.1.0.0/16", "10.2.0.0/16" }));
    try testing.expectEqual(0, try run(live, .group, .del, &.{ "lab", "10.1.0.0/16" }));
    try testing.expectEqual(1, try run(live, .group, .del, &.{"lab"}));
    try testing.expectStringEndsWith(s.err.written(), "znfsd: group lab: ephemeral rule /srv uses it, until serve restarts without it\n");
    try testing.expectEqual(1, try run(live, .group, .del, &.{ "lab", "10.2.0.0/16" }));
}

test "ephemeral entries are listed, marked, and can't be changed or deleted" {
    var s: Scratch = undefined;
    try s.init();
    defer s.deinit();
    const arena = s.arena.allocator();
    var c = s.context();
    try c.ephemera.append(arena, .{ .@"export" = .{ .path = s.dir, .client = .{ .client = try .parse("10.0.0.0/8"), .key = "10.0.0.0/8" }, .options = .{ .read_only = true } } });
    var lab: std.ArrayList(config.Member) = .empty;
    try lab.append(arena, .{ .client = try .parse("10.1.0.0/16"), .key = "10.1.0.0/16" });
    try c.ephemera.append(arena, .{ .group = .{ .name = "lab", .members = lab } });
    var remotes: std.ArrayList(exports.Ids) = .empty;
    try remotes.append(arena, .{ .uid = 1000 });
    try c.ephemera.append(arena, .{ .map = .{ .name = "art", .local = .{ .uid = 501 }, .remotes = remotes } });

    // Their keys, however written, are refused, by every verb.
    const refusals = [_]struct { cli.Noun, cli.Verb, []const []const u8, []const u8 }{
        .{ .@"export", .add, &.{ s.dir, "10.0.0.1/8", "rw" }, "10.0.0.0/8" },
        .{ .@"export", .set, &.{ s.dir, "10.0.0.0/8", "rw" }, "10.0.0.0/8" },
        .{ .@"export", .del, &.{ s.dir, "10.0.0.0/8" }, "10.0.0.0/8" },
        .{ .@"export", .del, &.{s.dir}, "10.0.0.0/8" },
        .{ .group, .add, &.{ "lab", "10.2.0.0/16" }, "group lab" },
        .{ .group, .del, &.{"lab"}, "group lab" },
        .{ .map, .add, &.{ "art", "502", "1001" }, "map art" },
        .{ .map, .del, &.{ "art", "1000" }, "map art" },
    };
    for (refusals) |r| {
        try testing.expectEqual(1, try run(c, r[0], r[1], r[2]));
        try testing.expect(std.mem.indexOf(u8, s.err.written(), r[3]) != null);
        try testing.expectStringEndsWith(s.err.written(), ": ephemeral, given to serve on its command line; it can't be changed or deleted while serve runs\n");
    }
    try testing.expectEqualStrings("", try s.text());

    // Stored entries of other keys are free, and lists show both.
    try testing.expectEqual(0, try run(c, .@"export", .add, &.{ s.dir, "*" }));
    try testing.expectEqual(0, try run(c, .group, .add, &.{ "ops", "10.3.0.0/16" }));
    try testing.expectEqual(0, try run(c, .@"export", .list, &.{}));
    try testing.expectEqual(0, try run(c, .group, .list, &.{}));
    try testing.expectEqual(0, try run(c, .map, .list, &.{}));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena,
        \\{s}  *           rw,squash=root
        \\{s}  10.0.0.0/8  ro,squash=root  ephemeral
        \\ops  10.3.0.0/16
        \\lab  10.1.0.0/16  ephemeral
        \\art  501  1000  ephemeral
        \\
    , .{ s.dir, s.dir }), s.out.written());
    try testing.expectEqual(0, try run(c, .@"export", .del, &.{ s.dir, "*" }));
}

test "commands edit the file, keeping its comments, and list it" {
    var s: Scratch = undefined;
    try s.init();
    defer s.deinit();
    const c = s.context();
    try s.tmp.dir.createDirPath(testing.io, "etc");
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/znfsd.conf", .data =
        \\# The lab's machines.
        \\group lab 10.1.0.0/16   # building 1
        \\
    });
    try testing.expectEqual(0, try run(c, .group, .add, &.{ "lab", "10.2.0.0/16" }));
    try testing.expectEqual(0, try run(c, .map, .add, &.{ "art", "501:20", "1000:100" }));
    try testing.expectEqual(0, try run(c, .@"export", .add, &.{ s.dir, "@lab", "ro" }));
    try testing.expectEqual(0, try run(c, .@"export", .add, &.{ s.dir, "@lab", "map=art" }));
    const want = try std.fmt.allocPrint(s.arena.allocator(),
        \\# The lab's machines.
        \\group lab 10.1.0.0/16 10.2.0.0/16 # building 1
        \\map art 501:20 1000:100
        \\export {s} @lab ro squash=root map=art
        \\
    , .{s.dir});
    try testing.expectEqualStrings(want, try s.text());

    // An add changing nothing leaves the file as it is.
    try testing.expectEqual(0, try run(c, .group, .add, &.{ "lab", "10.2.0.0/16" }));
    try testing.expectEqualStrings(want, try s.text());

    try testing.expectEqual(0, try run(c, .@"export", .list, &.{}));
    try testing.expectEqual(0, try run(c, .map, .list, &.{"art"}));
    try testing.expectEqual(0, try run(c, .group, .list, &.{}));
    try testing.expectEqualStrings(try std.fmt.allocPrint(s.arena.allocator(),
        \\{s}  @lab  ro,squash=root,map=art
        \\art  501:20  1000:100
        \\lab  10.1.0.0/16
        \\lab  10.2.0.0/16
        \\
    , .{s.dir}), s.out.written());
}

test "a bad file is refused, by lists and edits, and left alone" {
    var s: Scratch = undefined;
    try s.init();
    defer s.deinit();
    const c = s.context();
    try s.tmp.dir.createDirPath(testing.io, "etc");
    const bad = "export /srv * rw\nexport /srv * skynet\n";
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/znfsd.conf", .data = bad });
    try testing.expectEqual(1, try run(c, .@"export", .list, &.{}));
    try testing.expectEqual(1, try run(c, .group, .add, &.{ "lab", "10.2.0.0/16" }));
    try testing.expectEqualStrings(bad, try s.text());
    try testing.expectStringEndsWith(s.err.written(), "etc/znfsd.conf:2: skynet: not rw, ro, squash=root|all|none, or map=MAP\n");
}

test "clients needing quotes are written so the file reads back" {
    var s: Scratch = undefined;
    try s.init();
    defer s.deinit();
    const c = s.context();
    try testing.expectEqual(0, try run(c, .group, .add, &.{ "my lab", "10.1.0.0/16" }));
    try testing.expectEqual(0, try run(c, .@"export", .add, &.{ s.dir, "@my lab", "ro" }));
    try testing.expectEqualStrings(try std.fmt.allocPrint(s.arena.allocator(),
        \\group "my lab" 10.1.0.0/16
        \\export {s} "@my lab" ro squash=root
        \\
    , .{s.dir}), try s.text());
    // Later commands still read it.
    try testing.expectEqual(0, try run(c, .@"export", .set, &.{ s.dir, "@my lab", "rw" }));
    try testing.expectEqual(1, try s.rules());
    try testing.expectEqualStrings("", s.err.written());
}

test "export set replaces a rule's options, where add merges them" {
    var s: Scratch = undefined;
    try s.init();
    defer s.deinit();
    const c = s.context();
    try testing.expectEqual(1, try run(c, .@"export", .set, &.{ s.dir, "*", "ro" }));
    try testing.expectStringEndsWith(s.err.written(), try std.fmt.allocPrint(s.arena.allocator(), "znfsd: no rule for {s} *; use export add\n", .{s.dir}));
    try testing.expectEqual(0, try run(c, .map, .add, &.{ "art", "501", "1000" }));
    try testing.expectEqual(0, try run(c, .@"export", .add, &.{ s.dir, "*", "ro", "squash=all" }));
    try testing.expectEqual(0, try run(c, .@"export", .add, &.{ s.dir, "*", "map=art" }));
    try testing.expectStringEndsWith(try s.text(), try std.fmt.allocPrint(s.arena.allocator(), "export {s} * ro squash=all map=art\n", .{s.dir}));
    try testing.expectEqual(0, try run(c, .@"export", .set, &.{ s.dir, "*", "rw" }));
    try testing.expectStringEndsWith(try s.text(), try std.fmt.allocPrint(s.arena.allocator(), "export {s} * rw squash=root\n", .{s.dir}));
}

test "host and *.domain clients are refused, by rules and groups" {
    var s: Scratch = undefined;
    try s.init();
    defer s.deinit();
    const c = s.context();
    for ([_][]const u8{ "hal.example.com", "*.example.com" }) |name| {
        try testing.expectEqual(2, try run(c, .@"export", .add, &.{ s.dir, name }));
        try testing.expectStringEndsWith(s.err.written(), ": host names aren't matched yet; use an address, CIDR, @group, or *\n");
        try testing.expectEqual(2, try run(c, .group, .add, &.{ "lab", name }));
    }
    try testing.expectEqualStrings("", try s.text());
}

test "clients are one key however they're written" {
    var s: Scratch = undefined;
    try s.init();
    defer s.deinit();
    const c = s.context();
    try testing.expectEqual(0, try run(c, .@"export", .add, &.{ s.dir, "10.0.0.1/32", "ro" }));
    try testing.expectEqual(0, try run(c, .@"export", .set, &.{ s.dir, "::ffff:10.0.0.1", "rw" }));
    try testing.expectEqual(1, try s.rules());
    try testing.expectEqual(0, try run(c, .@"export", .del, &.{ s.dir, "10.0.0.1" }));
    try testing.expectEqual(0, try run(c, .group, .add, &.{ "lab", "10.1.0.0/16", "::ffff:10.1.0.0/112" }));
    try testing.expectEqualStrings("group lab 10.1.0.0/16\n", try s.text());
    try testing.expectEqual(0, try run(c, .group, .del, &.{ "lab", "::ffff:10.1.0.0/112" }));
    try testing.expectEqualStrings("", try s.text());
}
