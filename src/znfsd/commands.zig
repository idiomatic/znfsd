//! The `export`, `group`, and `map` commands, on the config file, and
//! `mount`, on the database.

const std = @import("std");
const Io = std.Io;
const libnfsd = @import("libnfsd");
const exports = libnfsd.exports;
const cli = @import("cli.zig");
const config = @import("config.zig");
const Db = @import("db.zig").Db;

pub const Context = struct {
    io: Io,
    /// The config file's path.
    config: []const u8,
    db: *Db,
    arena: std.mem.Allocator,
    out: *Io.Writer,
    err: *Io.Writer,
    /// What a running daemon serves beyond the config file.
    ephemera: Ephemera = .{},
    /// The running daemon's locks, which aren't stored; none without it.
    locks: ?LockHolder = null,
};

/// Tells whether a host, by name or address, holds any lock.
pub const LockHolder = struct {
    ptr: *anyopaque,
    holds: *const fn (ptr: *anyopaque, host: []const u8) anyerror!bool,
};

/// A running daemon's ephemeral maps and rules, which stored rules may
/// name and which may name stored maps.
pub const Ephemera = struct {
    maps: []const []const u8 = &.{},
    rules: []const exports.Rule = &.{},
};

pub fn run(c: Context, noun: cli.Noun, verb: cli.Verb, args: []const []const u8) !u8 {
    return switch (noun) {
        .@"export" => exportCommand(c, verb, args),
        .group => groupCommand(c, verb, args),
        .mount => mountCommand(c, verb, args),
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
            var rows: std.ArrayList([3][]const u8) = .empty;
            for (cfg.lines.items) |l| if (l.entry) |e| if (e == .@"export") {
                const r = e.@"export";
                if (path) |p| if (!std.mem.eql(u8, p, r.path)) continue;
                var w: Io.Writer.Allocating = .init(c.arena);
                try config.formatOptions(r.options, &w.writer);
                try rows.append(c.arena, .{ r.path, r.client.key, w.written() });
            };
            try table(c.out, 3, rows.items);
            return 0;
        },
        .add, .set => {
            if (args.len < 2 or (verb == .set and args.len < 3)) {
                return usage(c, if (verb == .add) "export add PATH CLIENT [OPTION ...]" else "export set PATH CLIENT OPTION ...");
            }
            const path = try exportPath(c, args[0], true) orelse return 1;
            const who = try client(c, args[1]) orelse return 2;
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
                try c.err.print("znfsd: map={s}: no such stored map; add it with map add\n", .{m});
                return 1;
            };
            try e.config.putRule(c.arena, .{ .path = path, .client = who, .options = options });
            return commit(c, &e);
        },
        .del => {
            if (args.len < 1 or args.len > 2) return usage(c, "export del PATH [CLIENT]");
            const path = try exportPath(c, args[0], false) orelse return 1;
            var e = try begin(c) orelse return 1;
            defer e.end();
            const key = if (args.len == 2) try config.clientKey(c.arena, args[1]) else null;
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
            var rows: std.ArrayList([2][]const u8) = .empty;
            for (cfg.lines.items) |l| if (l.entry) |e| if (e == .group) {
                if (args.len == 1 and !std.mem.eql(u8, args[0], e.group.name)) continue;
                for (e.group.members.items) |m| try rows.append(c.arena, .{ e.group.name, m.key });
            };
            try table(c.out, 2, rows.items);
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
            var e = try begin(c) orelse return 1;
            defer e.end();
            try e.config.addMembers(c.arena, args[0], members.items);
            return commit(c, &e);
        },
        .del => {
            if (args.len < 1) return usage(c, "group del GROUP [CLIENT ...]");
            var keys: std.ArrayList([]const u8) = .empty;
            for (args[1..]) |who| try keys.append(c.arena, try config.clientKey(c.arena, who));
            var e = try begin(c) orelse return 1;
            defer e.end();
            if (e.config.deleteMembers(args[0], if (args.len == 1) null else keys.items) == 0) {
                try c.err.print("znfsd: no such group or member\n", .{});
                return 1;
            }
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
            var rows: std.ArrayList([3][]const u8) = .empty;
            for (cfg.lines.items) |l| if (l.entry) |e| if (e == .map) {
                const m = e.map;
                if (args.len == 1 and !std.mem.eql(u8, args[0], m.name)) continue;
                const local = try formatIds(c.arena, m.local);
                if (m.remotes.items.len == 0) try rows.append(c.arena, .{ m.name, local, "anon" });
                for (m.remotes.items) |r| try rows.append(c.arena, .{ m.name, local, try formatIds(c.arena, r) });
            };
            try table(c.out, 3, rows.items);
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
/// it, or a running daemon's ephemeral one unless its own map shadows it.
fn mapUser(c: Context, cfg: *const config.Config, name: []const u8) ?[]const u8 {
    for (cfg.lines.items) |l| if (l.entry) |e| if (e == .@"export") if (e.@"export".options.map) |m| {
        if (std.mem.eql(u8, m, name)) return e.@"export".path;
    };
    for (c.ephemera.maps) |m| if (std.mem.eql(u8, m, name)) return null;
    for (c.ephemera.rules) |r| if (r.options.map) |m| {
        if (std.mem.eql(u8, m, name)) return r.path;
    };
    return null;
}

fn mountCommand(c: Context, verb: cli.Verb, args: []const []const u8) !u8 {
    switch (verb) {
        .list => {
            if (args.len > 1) return usage(c, "mount list [PATH]");
            var rows: std.ArrayList([2][]const u8) = .empty;
            for (if (args.len == 1) try c.db.pathMounts(c.arena, args[0]) else try c.db.mounts(c.arena)) |m| try rows.append(c.arena, .{ m.host, m.path });
            try table(c.out, 2, rows.items);
        },
        .del => {
            if (args.len < 1 or args.len > 2) return usage(c, "mount del HOST [PATH]");
            const deleted = if (args.len == 2) try c.db.deleteMount(args[0], args[1]) else try c.db.deleteHostMounts(args[0]);
            if (deleted == 0) {
                try c.err.print("znfsd: no such mount record\n", .{});
                return 1;
            }
            // Its statd monitor goes too, once it's done with us; a running
            // daemon then forgets it in memory.
            if (args.len == 1 or try idle(c, args[0])) try c.db.forgetMonitors(args[0]);
        },
        .add, .set => unreachable,
    }
    return 0;
}

/// Whether `host` has no mount records left and holds no locks, so its
/// statd monitor can go with its last mount record.
pub fn idle(c: Context, host: []const u8) !bool {
    if (try c.db.hostMounted(host)) return false;
    const locks = c.locks orelse return true;
    return !try locks.holds(locks.ptr, host);
}

/// Prints rows in columns separated by two spaces.
pub fn table(out: *Io.Writer, comptime n: usize, rows: []const [n][]const u8) !void {
    var widths: [n]usize = @splat(0);
    for (rows) |row| for (row, &widths) |cell, *w| {
        w.* = @max(w.*, cell.len);
    };
    for (rows) |row| {
        for (row, 0..) |cell, i| {
            try out.writeAll(cell);
            if (i + 1 < n) try out.splatByteAll(' ', widths[i] - cell.len + 2);
        }
        try out.writeByte('\n');
    }
}

const testing = std.testing;

/// A scratch config file and database, and a context writing to buffers.
const Scratch = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    db: Db,
    dir: []const u8,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,

    fn init(s: *Scratch) !void {
        s.tmp = testing.tmpDir(.{});
        s.arena = .init(testing.allocator);
        const arena = s.arena.allocator();
        var buf: [libnfsd.sys.max_path]u8 = undefined;
        s.dir = try arena.dupe(u8, buf[0..try s.tmp.dir.realPath(testing.io, &buf)]);
        s.db = try .open(try std.fmt.allocPrintSentinel(arena, "{s}/znfsd.db", .{s.dir}, 0));
        s.out = .init(arena);
        s.err = .init(arena);
    }

    fn deinit(s: *Scratch) void {
        s.db.close();
        s.arena.deinit();
        s.tmp.cleanup();
    }

    fn context(s: *Scratch) Context {
        const arena = s.arena.allocator();
        return .{
            .io = testing.io,
            .config = std.fmt.allocPrint(arena, "{s}/etc/znfsd.conf", .{s.dir}) catch unreachable,
            .db = &s.db,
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

    // A running daemon's own maps don't count, as the next start may lack
    // them, but its rules keep stored maps.
    var live = c;
    const rule: exports.Rule = .{ .path = "/srv", .client = .any, .options = .{ .map = "hal" } };
    live.ephemera = .{ .maps = &.{"perihelion"}, .rules = &.{rule} };
    try testing.expectEqual(1, try run(live, .@"export", .add, &.{ s.dir, "*", "map=perihelion" }));
    try testing.expectEqual(0, try s.rules());
    try testing.expectEqual(0, try run(live, .map, .add, &.{ "hal", "501" }));
    try testing.expectEqual(1, try run(live, .map, .del, &.{"hal"}));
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

test "mount del forgets the host's monitor, by name or address" {
    var s: Scratch = undefined;
    try s.init();
    defer s.deinit();
    const c = s.context();
    const store = s.db.nsmStore();
    store.monitor(store.ptr, .{ .name = "art", .address = "192.168.213.11" });
    store.monitor(store.ptr, .{ .name = "hal", .address = "192.168.213.12" });
    try s.db.addMount("art", "/srv");
    try s.db.addMount("192.168.213.12", "/srv");
    try testing.expectEqual(0, try run(c, .mount, .del, &.{"art"}));
    try testing.expectEqual(0, try run(c, .mount, .del, &.{ "192.168.213.12", "/srv" }));
    try testing.expectEqual(0, (try s.db.monitors(c.arena)).len);
}

test "mount del HOST PATH keeps the monitor while the host has mounts or locks" {
    var s: Scratch = undefined;
    try s.init();
    defer s.deinit();
    var c = s.context();
    const store = s.db.nsmStore();
    store.monitor(store.ptr, .{ .name = "hal", .address = "192.168.213.12" });
    try s.db.addMount("192.168.213.12", "/srv");
    try s.db.addMount("192.168.213.12", "/home");
    try testing.expectEqual(0, try run(c, .mount, .del, &.{ "192.168.213.12", "/srv" }));
    try testing.expectEqual(1, (try s.db.monitors(c.arena)).len);
    // Its last mount, while it holds locks.
    const Holding = struct {
        fn holds(ptr: *anyopaque, host: []const u8) anyerror!bool {
            _ = ptr;
            return std.mem.eql(u8, host, "192.168.213.12");
        }
    };
    var dummy: u8 = 0;
    c.locks = .{ .ptr = &dummy, .holds = Holding.holds };
    try testing.expectEqual(0, try run(c, .mount, .del, &.{ "192.168.213.12", "/home" }));
    try testing.expectEqual(1, (try s.db.monitors(c.arena)).len);
    try s.db.addMount("192.168.213.12", "/home");
    c.locks = null;
    try testing.expectEqual(0, try run(c, .mount, .del, &.{ "192.168.213.12", "/home" }));
    try testing.expectEqual(0, (try s.db.monitors(c.arena)).len);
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
