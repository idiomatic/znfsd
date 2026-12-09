//! The config file: export rules, groups, and maps, one to a line, in the
//! words the commands take:
//!
//!     export PATH CLIENT [OPTION ...]
//!     group  GROUP CLIENT ...
//!     map    MAP LOCAL [REMOTE ...]
//!
//! `#` starts a comment where a word would start. A word holding spaces,
//! quotes, backslashes, or a leading `#` is quoted: `"..."`, with `\\`,
//! `\"`, and `\n` inside. Parsed strictly: every problem is reported with
//! its line, and a file with any is refused whole. Commands edit it in
//! place: the lines they change are rewritten in canonical form (keeping a
//! trailing comment), new lines go after their path's, group's, or map's
//! last line, and comments, blank lines, and other lines stay as written.
//! An edit never overwrites a hand edit saved since it read the file.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const libnfsd = @import("libnfsd");
const exports = libnfsd.exports;
const durable = @import("durable.zig");

/// The largest config file read.
pub const max_size = 16 * 1024 * 1024;

/// A new config file's mode; an existing one's is kept.
pub const mode = 0o644;

pub const Keyword = enum { @"export", group, map };

pub const Rule = struct {
    /// Canonical when the path exists, else as written.
    path: []const u8,
    client: Member,
    options: exports.Options,
};

/// A client, and its key: `clientKey`'s form, one however it's written.
pub const Member = struct {
    client: exports.Client,
    key: []const u8,
};

pub const Group = struct {
    name: []const u8,
    members: std.ArrayList(Member),
};

pub const MapLine = struct {
    name: []const u8,
    local: exports.Ids,
    /// Client IDs acting as `local`; none makes `local` the map's anon.
    remotes: std.ArrayList(exports.Ids),
};

pub const Entry = union(Keyword) {
    @"export": Rule,
    group: Group,
    map: MapLine,

    /// The path, group, or map the line is about.
    fn subject(e: Entry) []const u8 {
        return switch (e) {
            .@"export" => |r| r.path,
            .group => |g| g.name,
            .map => |m| m.name,
        };
    }

    /// Whether `a` and `b` are about the same thing: a rule for one path
    /// and client, or a group or map of one name.
    pub fn sameKey(a: Entry, b: Entry) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        if (!std.mem.eql(u8, a.subject(), b.subject())) return false;
        return a != .@"export" or std.mem.eql(u8, a.@"export".client.key, b.@"export".client.key);
    }

    /// Names what it's about, for messages: `export PATH CLIENT`, `group
    /// GROUP`, or `map MAP`.
    pub fn format(e: Entry, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{t} {s}", .{ e, e.subject() });
        if (e == .@"export") try w.print(" {s}", .{e.@"export".client.key});
    }
};

pub const Line = struct {
    /// Where it was read, from 1; 0 for a line added since; for `serve`'s
    /// ephemeral entries, its argument's place, from 1.
    number: usize,
    /// As read, while unchanged.
    text: ?[]const u8,
    /// Null for blank and comment-only lines.
    entry: ?Entry,
    /// A trailing comment, from its `#`, kept when the line is rewritten.
    comment: []const u8 = "",
};

pub const Problem = struct {
    line: usize,
    message: []const u8,
};

pub const Parsed = union(enum) {
    ok: Config,
    bad: []const Problem,
};

pub const Config = struct {
    lines: std.ArrayList(Line) = .empty,

    // Queries.

    /// The index of the rule for `path` and client `key`.
    pub fn ruleAt(c: *const Config, path: []const u8, key: []const u8) ?usize {
        for (c.lines.items, 0..) |l, i| if (l.entry) |e| if (e == .@"export") {
            if (std.mem.eql(u8, e.@"export".path, path) and std.mem.eql(u8, e.@"export".client.key, key)) return i;
        };
        return null;
    }

    /// The first line about what `e` is about (`Entry.sameKey`).
    pub fn find(c: *const Config, e: Entry) ?Line {
        for (c.lines.items) |l| if (l.entry) |f| if (e.sameKey(f)) return l;
        return null;
    }

    pub fn hasGroup(c: *const Config, name: []const u8) bool {
        for (c.lines.items) |l| if (l.entry) |e| if (e == .group and std.mem.eql(u8, e.group.name, name)) return true;
        return false;
    }

    pub fn hasMap(c: *const Config, name: []const u8) bool {
        for (c.lines.items) |l| if (l.entry) |e| if (e == .map and std.mem.eql(u8, e.map.name, name)) return true;
        return false;
    }

    pub fn hasMember(c: *const Config, name: []const u8, key: []const u8) bool {
        for (c.lines.items) |l| if (l.entry) |e| if (e == .group and std.mem.eql(u8, e.group.name, name)) {
            for (e.group.members.items) |m| if (std.mem.eql(u8, m.key, key)) return true;
        };
        return false;
    }

    // Edits. Each marks the lines it changes for rewriting.

    /// Adds or replaces the rule for `path` and `client`.
    pub fn putRule(c: *Config, arena: std.mem.Allocator, rule: Rule) !void {
        if (c.ruleAt(rule.path, rule.client.key)) |i| {
            c.lines.items[i].entry = .{ .@"export" = rule };
            c.lines.items[i].text = null;
        } else try c.insert(arena, .{ .@"export" = rule });
    }

    /// Deletes the rules for `path`, or with `key`, its rule for that
    /// client; returns how many.
    pub fn deleteRules(c: *Config, path: []const u8, key: ?[]const u8) usize {
        return c.deleteWhere(struct {
            path: []const u8,
            key: ?[]const u8,
            fn matches(m: @This(), e: Entry) bool {
                if (e != .@"export" or !std.mem.eql(u8, e.@"export".path, m.path)) return false;
                return if (m.key) |k| std.mem.eql(u8, e.@"export".client.key, k) else true;
            }
        }{ .path = path, .key = key });
    }

    /// Adds the members `group` doesn't have yet, to its last line, or a
    /// new one.
    pub fn addMembers(c: *Config, arena: std.mem.Allocator, name: []const u8, members: []const Member) !void {
        var new: std.ArrayList(Member) = .empty;
        for (members) |m| {
            if (c.hasMember(name, m.key)) continue;
            for (new.items) |n| {
                if (std.mem.eql(u8, n.key, m.key)) break;
            } else try new.append(arena, m);
        }
        if (new.items.len == 0) return;
        var last: ?*Line = null;
        for (c.lines.items) |*l| if (l.entry) |e| if (e == .group and std.mem.eql(u8, e.group.name, name)) {
            last = l;
        };
        if (last) |l| {
            try l.entry.?.group.members.appendSlice(arena, new.items);
            l.text = null;
        } else try c.insert(arena, .{ .group = .{ .name = name, .members = new } });
    }

    /// Deletes group `name`'s members with these keys, or with none given,
    /// the whole group; returns how many members went.
    pub fn deleteMembers(c: *Config, name: []const u8, keys: ?[]const []const u8) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < c.lines.items.len) {
            const l = &c.lines.items[i];
            const e = if (l.entry) |*e| e else {
                i += 1;
                continue;
            };
            if (e.* != .group or !std.mem.eql(u8, e.group.name, name)) {
                i += 1;
                continue;
            }
            const members = &e.group.members;
            var j: usize = 0;
            while (j < members.items.len) {
                if (keys == null or contains(keys.?, members.items[j].key)) {
                    _ = members.orderedRemove(j);
                    removed += 1;
                    l.text = null;
                } else j += 1;
            }
            if (members.items.len == 0) _ = c.lines.orderedRemove(i) else i += 1;
        }
        return removed;
    }

    /// Maps each of `remotes` to `local` in map `name`, replacing any
    /// mapping it had; with no remotes, makes `local` the map's anon.
    pub fn putMapEntries(c: *Config, arena: std.mem.Allocator, name: []const u8, local: exports.Ids, remotes: []const exports.Ids) !void {
        if (remotes.len == 0) {
            for (c.lines.items) |*l| if (l.entry) |*e| if (e.* == .map and std.mem.eql(u8, e.map.name, name) and e.map.remotes.items.len == 0) {
                if (!std.meta.eql(e.map.local, local)) {
                    e.map.local = local;
                    l.text = null;
                }
                return;
            };
            return c.insert(arena, .{ .map = .{ .name = name, .local = local, .remotes = .empty } });
        }
        var new: std.ArrayList(exports.Ids) = .empty;
        for (remotes) |r| {
            if (c.localOf(name, r)) |l| if (std.meta.eql(l, local)) continue;
            _ = c.deleteRemotes(name, &.{r});
            for (new.items) |n| {
                if (std.meta.eql(n, r)) break;
            } else try new.append(arena, r);
        }
        if (new.items.len == 0) return;
        var last: ?*Line = null;
        for (c.lines.items) |*l| if (l.entry) |e| if (e == .map and std.mem.eql(u8, e.map.name, name) and
            e.map.remotes.items.len > 0 and std.meta.eql(e.map.local, local))
        {
            last = l;
        };
        if (last) |l| {
            try l.entry.?.map.remotes.appendSlice(arena, new.items);
            l.text = null;
        } else try c.insert(arena, .{ .map = .{ .name = name, .local = local, .remotes = new } });
    }

    /// The local IDs client IDs `remote` act as in map `name`.
    fn localOf(c: *const Config, name: []const u8, ids: exports.Ids) ?exports.Ids {
        for (c.lines.items) |l| if (l.entry) |e| if (e == .map and std.mem.eql(u8, e.map.name, name)) {
            for (e.map.remotes.items) |r| if (std.meta.eql(r, ids)) return e.map.local;
        };
        return null;
    }

    /// Deletes map `name`'s entries for `remotes`; returns how many.
    pub fn deleteRemotes(c: *Config, name: []const u8, remotes: []const exports.Ids) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < c.lines.items.len) {
            const l = &c.lines.items[i];
            const e = if (l.entry) |*e| e else {
                i += 1;
                continue;
            };
            if (e.* != .map or !std.mem.eql(u8, e.map.name, name) or e.map.remotes.items.len == 0) {
                i += 1;
                continue;
            }
            const list = &e.map.remotes;
            var j: usize = 0;
            while (j < list.items.len) {
                const hit = for (remotes) |r| {
                    if (std.meta.eql(r, list.items[j])) break true;
                } else false;
                if (hit) {
                    _ = list.orderedRemove(j);
                    removed += 1;
                    l.text = null;
                } else j += 1;
            }
            // A line left with no remotes would read as the anon.
            if (list.items.len == 0) _ = c.lines.orderedRemove(i) else i += 1;
        }
        return removed;
    }

    /// Deletes map `name`; returns how many entries went.
    pub fn deleteMap(c: *Config, name: []const u8) usize {
        var removed: usize = 0;
        for (c.lines.items) |l| if (l.entry) |e| if (e == .map and std.mem.eql(u8, e.map.name, name)) {
            removed += @max(e.map.remotes.items.len, 1);
        };
        _ = c.deleteWhere(struct {
            name: []const u8,
            fn matches(m: @This(), e: Entry) bool {
                return e == .map and std.mem.eql(u8, e.map.name, m.name);
            }
        }{ .name = name });
        return removed;
    }

    fn deleteWhere(c: *Config, matcher: anytype) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < c.lines.items.len) {
            if (c.lines.items[i].entry) |e| if (matcher.matches(e)) {
                _ = c.lines.orderedRemove(i);
                removed += 1;
                continue;
            };
            i += 1;
        }
        return removed;
    }

    /// Adds a line after the last about the same path, group, or map, else
    /// after the last of its kind, else at the end.
    fn insert(c: *Config, arena: std.mem.Allocator, entry: Entry) !void {
        var same: ?usize = null;
        var kind: ?usize = null;
        for (c.lines.items, 0..) |l, i| if (l.entry) |e| if (std.meta.activeTag(e) == std.meta.activeTag(entry)) {
            kind = i;
            if (std.mem.eql(u8, e.subject(), entry.subject())) same = i;
        };
        const at = if (same orelse kind) |i| i + 1 else c.lines.items.len;
        try c.lines.insert(arena, at, .{ .number = 0, .text = null, .entry = entry });
    }

    // Output.

    /// The file's text: unchanged lines as read, changed ones rewritten.
    pub fn render(c: *const Config, arena: std.mem.Allocator) ![]const u8 {
        var w: Io.Writer.Allocating = .init(arena);
        for (c.lines.items) |l| {
            if (l.text) |t| {
                try w.writer.writeAll(t);
            } else if (l.entry) |e| {
                try writeEntry(arena, &w.writer, e);
                if (l.comment.len > 0) try w.writer.print(" {s}", .{l.comment});
            } else try w.writer.writeAll(l.comment);
            try w.writer.writeByte('\n');
        }
        return w.written();
    }

    /// Adds an entry not read from a file, as `serve`'s ephemeral ones.
    pub fn append(c: *Config, arena: std.mem.Allocator, entry: Entry) !void {
        try c.lines.append(arena, .{ .number = 0, .text = null, .entry = entry });
    }

    /// The rules, groups, and maps, ready for an export table.
    pub fn load(c: *const Config, arena: std.mem.Allocator) !Loaded {
        var loaded: Loaded = .{};
        for (c.lines.items) |l| if (l.entry) |e| switch (e) {
            .@"export" => |r| try loaded.rules.append(arena, .{ .path = r.path, .client = r.client.client, .options = r.options }),
            .group => |g| {
                const gop = try loaded.groups.getOrPut(arena, g.name);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                for (g.members.items) |m| try gop.value_ptr.append(arena, m.client);
            },
            .map => |m| {
                const gop = try loaded.maps.getOrPut(arena, m.name);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                if (m.remotes.items.len == 0) try gop.value_ptr.append(arena, .{ .local = m.local, .remote = null });
                for (m.remotes.items) |r| try gop.value_ptr.append(arena, .{ .local = m.local, .remote = r });
            },
        };
        return loaded;
    }
};

/// Rules, groups, and maps, as an export table takes them.
pub const Loaded = struct {
    rules: std.ArrayList(exports.Rule) = .empty,
    groups: std.StringHashMapUnmanaged(std.ArrayList(exports.Client)) = .empty,
    maps: std.StringHashMapUnmanaged(std.ArrayList(exports.MapEntry)) = .empty,
};

/// What tells a changed config file: its inode, size, and modification
/// time, or that there's none.
pub const Identity = union(enum) {
    missing,
    file: struct { inode: Io.File.INode, size: u64, mtime: i96 },
    /// It couldn't be examined; never equal to what was seen before.
    unknown,

    pub fn eql(a: Identity, b: Identity) bool {
        if (a == .unknown or b == .unknown) return false;
        return std.meta.eql(a, b);
    }
};

/// The config file's identity now; its last component isn't followed, as
/// a link is refused anyway.
pub fn identify(io: Io, path: []const u8) Identity {
    const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |e| return switch (e) {
        error.FileNotFound => .missing,
        else => .unknown,
    };
    return .{ .file = .{ .inode = st.inode, .size = st.size, .mtime = st.mtime.nanoseconds } };
}

/// Reads and parses the config file at `path`; a missing file is an empty
/// config. Reports failures and problems to `err`, then returns null.
pub fn read(io: Io, arena: std.mem.Allocator, path: []const u8, err: *Io.Writer) !?Config {
    var diag: durable.Diagnostic = .{};
    var file = durable.File.open(io, arena, path, .existing, &diag) catch |e| switch (e) {
        error.Missing => return .{},
        error.Failed => {
            try err.print("znfsd: {s}\n", .{diag.message()});
            return null;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer file.close();
    const r = try readFrom(arena, &file, err) orelse return null;
    return r.config;
}

/// A config file as read: its text, null if there was none, and what it
/// holds.
const Read = struct { bytes: ?[]const u8, config: Config };

fn readFrom(arena: std.mem.Allocator, file: *const durable.File, err: *Io.Writer) !?Read {
    var diag: durable.Diagnostic = .{};
    const text = file.read(arena, max_size, &diag) catch |e| switch (e) {
        error.Failed => {
            try err.print("znfsd: {s}\n", .{diag.message()});
            return null;
        },
        error.OutOfMemory => return error.OutOfMemory,
    } orelse return .{ .bytes = null, .config = .{} };
    switch (try parse(arena, text)) {
        .ok => |c| return .{ .bytes = text, .config = c },
        .bad => |problems| {
            for (problems) |p| try err.print("znfsd: {s}:{d}: {s}\n", .{ file.path, p.line, p.message });
            return null;
        },
    }
}

/// An edit of the config file: locked against others from `begin` to
/// `end`, read fresh, so it applies to the file as it is, hand edits too.
/// Editors take no lock, so `commit` writes only if the file still holds
/// the bytes `begin` read.
pub const Edit = struct {
    file: durable.File,
    config: Config,
    /// The file's text as read, null if there was none.
    bytes: ?[]const u8,
    /// The config as read, rendered, so an edit changing nothing writes
    /// nothing.
    original: []const u8,

    /// Opens, locks, and reads the file, creating its directory; reports
    /// failures and problems to `err`, then returns null.
    pub fn begin(io: Io, arena: std.mem.Allocator, path: []const u8, err: *Io.Writer) !?Edit {
        var diag: durable.Diagnostic = .{};
        var file = durable.File.open(io, arena, path, .create, &diag) catch |e| switch (e) {
            error.Missing, error.Failed => {
                try err.print("znfsd: {s}\n", .{diag.message()});
                return null;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        errdefer file.close();
        file.lock(io, durable.lock_wait, &diag) catch |e| switch (e) {
            error.Failed, error.Busy => {
                try err.print("znfsd: {s}\n", .{diag.message()});
                file.close();
                return null;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        // Every write holds the lock, so a temporary file now is one a
        // killed edit left.
        _ = file.removeTemporaries();
        const r = try readFrom(arena, &file, err) orelse {
            file.close();
            return null;
        };
        return .{ .file = file, .config = r.config, .bytes = r.bytes, .original = try r.config.render(arena) };
    }

    /// Writes the edited file, durably, unless nothing changed; refuses if
    /// the file changed since `begin` read it, so a hand edit saved
    /// meanwhile is kept, not overwritten. Reports a failure or refusal to
    /// `err` and returns false.
    pub fn commit(e: *Edit, io: Io, arena: std.mem.Allocator, err: *Io.Writer) !bool {
        const text = try e.config.render(arena);
        if (std.mem.eql(u8, text, e.original)) return true;
        // Read back before writing, so no command writes a file every
        // later read refuses.
        switch (try parse(arena, text)) {
            .ok => {},
            .bad => |problems| {
                for (problems) |p| try err.print("znfsd: {s}: the edit would make line {d} unreadable ({s}); nothing written\n", .{ e.file.path, p.line, p.message });
                return false;
            },
        }
        var diag: durable.Diagnostic = .{};
        const now = e.file.read(arena, max_size, &diag) catch |x| switch (x) {
            error.Failed => {
                try err.print("znfsd: {s}\n", .{diag.message()});
                return false;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        const same = if (now) |n| (if (e.bytes) |b| std.mem.eql(u8, n, b) else false) else e.bytes == null;
        if (!same) {
            try err.print("znfsd: {s} changed while this command was editing it; nothing written, so the change there stays; run the command again\n", .{e.file.path});
            return false;
        }
        e.file.replace(io, text, mode, &diag) catch |x| switch (x) {
            error.Failed => {
                try err.print("znfsd: {s}\n", .{diag.message()});
                return false;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        return true;
    }

    /// Unlocks and closes the file.
    pub fn end(e: *Edit) void {
        // Closing the directory's descriptor releases its lock.
        e.file.close();
    }
};

/// Parses a config file's text, checking every line and how they fit
/// together.
pub fn parse(arena: std.mem.Allocator, text: []const u8) !Parsed {
    var c: Config = .{};
    var problems: std.ArrayList(Problem) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (it.next()) |raw| {
        number += 1;
        // The split's last piece, after a final newline, is no line.
        if (it.index == null and raw.len == 0) break;
        const line = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
        var why: Why = .{ .arena = arena };
        const parsed = parseLine(&why, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Bad => {
                try problems.append(arena, .{ .line = number, .message = why.message });
                continue;
            },
        };
        try c.lines.append(arena, .{ .number = number, .text = raw, .entry = parsed.entry, .comment = parsed.comment });
    }
    try check(arena, &c, &problems, .file);
    if (problems.items.len > 0) return .{ .bad = sorted(problems.items) };
    return .{ .ok = c };
}

/// Checks entries given as arguments, each line's number its argument's
/// place in `arguments`, from 1, as `parse` checks a file's lines, but for
/// maps named, which a file may hold.
pub fn checkArguments(arena: std.mem.Allocator, c: *const Config, arguments: []const []const u8) ![]const Problem {
    var problems: std.ArrayList(Problem) = .empty;
    try check(arena, c, &problems, .{ .arguments = arguments });
    return sorted(problems.items);
}

fn sorted(problems: []Problem) []Problem {
    std.mem.sort(Problem, problems, {}, struct {
        fn lessThan(_: void, a: Problem, b: Problem) bool {
            return a.line < b.line;
        }
    }.lessThan);
    return problems;
}

/// Where checked entries came from, for naming an earlier one.
const Origin = union(enum) {
    /// A file's lines.
    file,
    /// Arguments, as given.
    arguments: []const []const u8,

    /// "on line N", or "in ARGUMENT".
    fn first(o: Origin, arena: std.mem.Allocator, number: usize) ![]const u8 {
        return switch (o) {
            .file => std.fmt.allocPrint(arena, "on line {d}", .{number}),
            .arguments => |a| std.fmt.allocPrint(arena, "in {s}", .{a[number - 1]}),
        };
    }
};

/// What's wrong with a line, once `error.Bad` says something is.
const Why = struct {
    arena: std.mem.Allocator,
    message: []const u8 = "",

    fn bad(w: *Why, comptime fmt: []const u8, args: anytype) error{ Bad, OutOfMemory } {
        w.message = try std.fmt.allocPrint(w.arena, fmt, args);
        return error.Bad;
    }
};

const ParsedLine = struct { entry: ?Entry, comment: []const u8 };

fn parseLine(why: *Why, line: []const u8) error{ Bad, OutOfMemory }!ParsedLine {
    const arena = why.arena;
    const split = try splitWords(why, line);
    const words = split.words;
    if (words.len == 0) return .{ .entry = null, .comment = split.comment };
    const keyword = std.meta.stringToEnum(Keyword, words[0]) orelse
        return why.bad("{s}: not export, group, or map", .{words[0]});
    const args = words[1..];
    const entry: Entry = switch (keyword) {
        .@"export" => entry: {
            if (args.len < 2) return why.bad("expected export PATH CLIENT [OPTION ...]", .{});
            if (args[0].len == 0 or args[0][0] != '/') return why.bad("{s}: not an absolute path", .{args[0]});
            var options: exports.Options = .{};
            for (args[2..]) |w| options = applyOptions(options, w) catch
                return why.bad("{s}: not rw, ro, squash=root|all|none, or map=MAP", .{w});
            break :entry .{ .@"export" = .{
                .path = try canonicalPath(arena, args[0]),
                .client = try member(why, args[1]),
                .options = options,
            } };
        },
        .group => entry: {
            if (args.len < 2) return why.bad("expected group GROUP CLIENT ...", .{});
            var members: std.ArrayList(Member) = .empty;
            for (args[1..]) |w| {
                const m = try member(why, w);
                if (m.client == .group) return why.bad("{s}: groups can't contain groups", .{w});
                try members.append(arena, m);
            }
            break :entry .{ .group = .{ .name = args[0], .members = members } };
        },
        .map => entry: {
            if (args.len < 2) return why.bad("expected map MAP LOCAL [REMOTE ...]", .{});
            const local = resolveLocal(args[1]) catch
                return why.bad("{s}: not [UID|USER][:GID|:GROUP] with known names", .{args[1]});
            var remotes: std.ArrayList(exports.Ids) = .empty;
            for (args[2..]) |w| try remotes.append(arena, remote(local, w) catch |err| switch (err) {
                error.BadId => return why.bad("{s}: not [UID][:GID] in numbers", .{w}),
                error.Unpaired => return why.bad("{s}: maps nothing to {s}; pair UIDs with UIDs and GIDs with GIDs", .{ w, args[1] }),
            });
            break :entry .{ .map = .{ .name = args[0], .local = local, .remotes = remotes } };
        },
    };
    return .{ .entry = entry, .comment = split.comment };
}

fn member(why: *Why, text: []const u8) error{ Bad, OutOfMemory }!Member {
    const arena = why.arena;
    const client = exports.Client.parse(text) catch
        return why.bad("{s}: not a host, *.domain, CIDR, @group, or *", .{text});
    if (client.needsName()) return why.bad("{s}: host names aren't matched yet; use an address, CIDR, @group, or *", .{text});
    return .{ .client = client, .key = try clientKey(arena, text) };
}

/// Checks what single lines can't show, through `exports.Table.check`:
/// rules and map entries given twice, and rules naming maps the file lacks
/// (a file only, as arguments may name stored maps). Its problems are
/// reported at the lines that gave what they name, in this file's words.
fn check(arena: std.mem.Allocator, c: *const Config, problems: *std.ArrayList(Problem), origin: Origin) !void {
    // The table, and the line of each rule, group member, and map entry.
    var table: exports.Table = .{};
    var rules: std.ArrayList(exports.Rule) = .empty;
    var rule_lines: std.ArrayList(*const Line) = .empty;
    var member_lines: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
    var groups: std.StringHashMapUnmanaged(std.ArrayList(exports.Client)) = .empty;
    var entry_lines: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
    var maps: std.StringHashMapUnmanaged(std.ArrayList(exports.MapEntry)) = .empty;
    for (c.lines.items) |*l| if (l.entry) |e| switch (e) {
        .@"export" => |r| {
            try rules.append(arena, .{ .path = r.path, .client = r.client.client, .options = r.options });
            try rule_lines.append(arena, l);
        },
        .group => |g| {
            const members = try groups.getOrPutValue(arena, g.name, .empty);
            const numbers = try member_lines.getOrPutValue(arena, g.name, .empty);
            for (g.members.items) |m| {
                try members.value_ptr.append(arena, m.client);
                try numbers.value_ptr.append(arena, l.number);
            }
        },
        .map => |m| {
            const entries = try maps.getOrPutValue(arena, m.name, .empty);
            const numbers = try entry_lines.getOrPutValue(arena, m.name, .empty);
            if (m.remotes.items.len == 0) {
                try entries.value_ptr.append(arena, .{ .local = m.local, .remote = null });
                try numbers.value_ptr.append(arena, l.number);
            }
            for (m.remotes.items) |r| {
                try entries.value_ptr.append(arena, .{ .local = m.local, .remote = r });
                try numbers.value_ptr.append(arena, l.number);
            }
        },
    };
    table.rules = rules.items;
    var gi = groups.iterator();
    while (gi.next()) |g| try table.groups.put(arena, g.key_ptr.*, g.value_ptr.items);
    var mi = maps.iterator();
    while (mi.next()) |m| try table.maps.put(arena, m.key_ptr.*, .{ .entries = m.value_ptr.items });

    // A line sharing REMOTEs with earlier ones names the first such line,
    // and the first of its REMOTEs that line holds: one problem a line.
    var twice: std.AutoArrayHashMapUnmanaged(usize, struct { map: []const u8, remote: exports.Ids, first: usize }) = .empty;
    for (try table.check(arena)) |p| {
        const line = switch (p.at) {
            .rule => |i| rule_lines.items[i].number,
            .member => |m| member_lines.get(m.group).?.items[m.index],
            .entry => |e| entry_lines.get(e.map).?.items[e.index],
        };
        const first: usize = if (p.first) |f| switch (f) {
            .rule => |i| rule_lines.items[i].number,
            .member => |m| member_lines.get(m.group).?.items[m.index],
            .entry => |e| entry_lines.get(e.map).?.items[e.index],
        } else 0;
        const message = switch (p.what) {
            .repeated_rule => message: {
                const r = rule_lines.items[p.at.rule].entry.?.@"export";
                break :message try std.fmt.allocPrint(arena, "a second rule for {s} {s}; the first is {s}", .{ r.path, r.client.key, try origin.first(arena, first) });
            },
            .repeated_anon => try std.fmt.allocPrint(arena, "a second anon for map {s}; the first is {s}", .{ p.at.entry.map, try origin.first(arena, first) }),
            .repeated_remote => {
                // A REMOTE a line gives twice is no repeat.
                if (first == line) continue;
                const ids = table.maps.get(p.at.entry.map).?.entries[p.at.entry.index].remote.?;
                const seen = try twice.getOrPut(arena, line);
                if (!seen.found_existing or first < seen.value_ptr.first) seen.value_ptr.* = .{ .map = p.at.entry.map, .remote = ids, .first = first };
                continue;
            },
            // A stored rule may name only a stored map: one naming a
            // running daemon's `--map` would keep the next start without it
            // from serving, and treating it as unmapped would pass IDs
            // through.
            .unknown_map => if (origin == .file) message: {
                const name = rule_lines.items[p.at.rule].entry.?.@"export".options.map.?;
                break :message try std.fmt.allocPrint(arena, "map={s}: no map {s} in this file", .{ name, name });
            } else continue,
            // The line's own checks refuse the rest, but should one get
            // by (a path made a link since it was read), report it.
            else => p.message,
        };
        try problems.append(arena, .{ .line = line, .message = message });
    }
    var it = twice.iterator();
    while (it.next()) |t| {
        var buf: [32]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        t.value_ptr.remote.format(&w) catch {};
        try problems.append(arena, .{ .line = t.key_ptr.*, .message = try std.fmt.allocPrint(arena, "map {s} maps {s} a second time; the first is {s}", .{ t.value_ptr.map, w.buffered(), try origin.first(arena, t.value_ptr.first) }) });
    }
}

// Words.

const Split = struct { words: []const []const u8, comment: []const u8 };

fn splitWords(why: *Why, line: []const u8) error{ Bad, OutOfMemory }!Split {
    const arena = why.arena;
    var words: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (true) {
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        if (i == line.len) return .{ .words = words.items, .comment = "" };
        if (line[i] == '#') return .{ .words = words.items, .comment = line[i..] };
        if (line[i] == '"') {
            var word: std.ArrayList(u8) = .empty;
            i += 1;
            while (true) : (i += 1) {
                if (i == line.len) return why.bad("a quote isn't closed", .{});
                switch (line[i]) {
                    '"' => break,
                    '\\' => {
                        i += 1;
                        if (i == line.len) return why.bad("a quote isn't closed", .{});
                        try word.append(arena, switch (line[i]) {
                            '\\', '"' => line[i],
                            'n' => '\n',
                            else => return why.bad("\\{c}: not \\\\, \\\", or \\n", .{line[i]}),
                        });
                    },
                    else => try word.append(arena, line[i]),
                }
            }
            i += 1;
            if (i < line.len and line[i] != ' ' and line[i] != '\t') return why.bad("a quoted word runs into the next; put a space between", .{});
            try words.append(arena, word.items);
            continue;
        }
        const start = i;
        while (i < line.len and line[i] != ' ' and line[i] != '\t') i += 1;
        const word = line[start..i];
        if (std.mem.indexOfAny(u8, word, "\"\\") != null) return why.bad("{s}: quote a word holding \" or \\ whole", .{word});
        try words.append(arena, word);
    }
}

/// Writes `word`, quoted if it must be to read back as one word.
fn writeWord(w: *Io.Writer, word: []const u8) !void {
    const plain = word.len > 0 and word[0] != '#' and for (word) |b| {
        if (b <= ' ' or b == 0x7f or b == '"' or b == '\\') break false;
    } else true;
    if (plain) return w.writeAll(word);
    try w.writeByte('"');
    for (word) |b| switch (b) {
        '\\', '"' => try w.print("\\{c}", .{b}),
        '\n' => try w.writeAll("\\n"),
        else => try w.writeByte(b),
    };
    try w.writeByte('"');
}

fn writeEntry(arena: std.mem.Allocator, w: *Io.Writer, e: Entry) !void {
    var buf: [64]u8 = undefined;
    try w.writeAll(@tagName(e));
    switch (e) {
        .@"export" => |r| {
            try w.writeByte(' ');
            try writeWord(w, r.path);
            try w.writeByte(' ');
            try writeWord(w, r.client.key);
            try w.print(" {s} squash={t}", .{ if (r.options.read_only) "ro" else "rw", r.options.squash });
            if (r.options.map) |m| {
                try w.writeByte(' ');
                try writeWord(w, try std.fmt.allocPrint(arena, "map={s}", .{m}));
            }
        },
        .group => |g| {
            try w.writeByte(' ');
            try writeWord(w, g.name);
            for (g.members.items) |m| {
                try w.writeByte(' ');
                try writeWord(w, m.key);
            }
        },
        .map => |m| {
            try w.writeByte(' ');
            try writeWord(w, m.name);
            var iw: Io.Writer = .fixed(&buf);
            try m.local.format(&iw);
            try w.print(" {s}", .{iw.buffered()});
            for (m.remotes.items) |r| {
                iw = .fixed(&buf);
                try r.format(&iw);
                try w.print(" {s}", .{iw.buffered()});
            }
        },
    }
}

// Values shared with the commands.

/// A client as keyed, so each is one key however it's written:
/// `Client.format`'s form, or the text as given if it doesn't parse.
pub fn clientKey(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const parsed = exports.Client.parse(text) catch return text;
    var w: std.Io.Writer.Allocating = .init(arena);
    parsed.format(&w.writer) catch return error.OutOfMemory;
    return w.written();
}

/// Applies an `OPTION` word, or several comma-separated.
pub fn applyOptions(options: exports.Options, word: []const u8) exports.Options.ParseError!exports.Options {
    var o = options;
    var words = std.mem.tokenizeScalar(u8, word, ',');
    while (words.next()) |w| try o.apply(w);
    return o;
}

/// Writes options as listed: every option, defaults included.
pub fn formatOptions(o: exports.Options, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{s},squash={t}", .{ if (o.read_only) "ro" else "rw", o.squash });
    if (o.map) |m| try w.print(",map={s}", .{m});
}

/// A path as kept: canonical when it exists, else as given.
pub fn canonicalPath(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const buf = try arena.create([libnfsd.sys.max_path]u8);
    var canonical: []const u8 = undefined;
    if (libnfsd.sys.canonical(path, buf, &canonical) == .SUCCESS) return canonical;
    return path;
}

/// `[UID|USER][:GID|:GROUP]`, with names looked up now.
pub fn resolveLocal(text: []const u8) error{BadId}!exports.Ids {
    const colon = std.mem.indexOfScalar(u8, text, ':');
    const user = text[0 .. colon orelse text.len];
    const group = if (colon) |i| text[i + 1 ..] else "";
    var ids: exports.Ids = .{};
    if (user.len > 0) ids.uid = std.fmt.parseInt(u32, user, 10) catch lookup: {
        var z: [256]u8 = undefined;
        if (user.len >= z.len) return error.BadId;
        @memcpy(z[0..user.len], user);
        z[user.len] = 0;
        const pw = std.c.getpwnam(z[0..user.len :0]) orelse return error.BadId;
        break :lookup pw.uid;
    };
    if (group.len > 0) ids.gid = std.fmt.parseInt(u32, group, 10) catch lookup: {
        var z: [256]u8 = undefined;
        if (group.len >= z.len) return error.BadId;
        @memcpy(z[0..group.len], group);
        z[group.len] = 0;
        const gr = std.c.getgrnam(z[0..group.len :0]) orelse return error.BadId;
        break :lookup gr.gid;
    };
    if (ids.uid == null and ids.gid == null) return error.BadId;
    return ids;
}

/// A REMOTE for `local`: `[UID][:GID]` in numbers, mapping a UID or GID
/// `local` has.
pub fn remote(local: exports.Ids, text: []const u8) error{ BadId, Unpaired }!exports.Ids {
    const r = try exports.Ids.parse(text);
    if (!(exports.MapEntry{ .local = local, .remote = r }).mapsSomething()) return error.Unpaired;
    return r;
}

/// The default path: per the user unless root, per the OS.
pub fn defaultPath(arena: std.mem.Allocator, environ: *const std.process.Environ.Map, root: bool) error{ OutOfMemory, NoHome }![]const u8 {
    if (root) return "/etc/znfsd/znfsd.conf";
    const home = environ.get("HOME") orelse return error.NoHome;
    if (builtin.os.tag.isDarwin()) return std.fmt.allocPrint(arena, "{s}/Library/Application Support/znfsd/znfsd.conf", .{home});
    if (environ.get("XDG_CONFIG_HOME")) |dir| return std.fmt.allocPrint(arena, "{s}/znfsd/znfsd.conf", .{dir});
    return std.fmt.allocPrint(arena, "{s}/.config/znfsd/znfsd.conf", .{home});
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

const testing = std.testing;

fn parseOk(arena: std.mem.Allocator, text: []const u8) !Config {
    return switch (try parse(arena, text)) {
        .ok => |c| c,
        .bad => |problems| {
            for (problems) |p| std.debug.print("line {d}: {s}\n", .{ p.line, p.message });
            return error.TestUnexpectedResult;
        },
    };
}

test "examples/znfsd.conf parses, and renders as read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = @embedFile("example_config");
    const c = try parseOk(arena, text);
    const loaded = try c.load(arena);
    try testing.expectEqual(4, loaded.rules.items.len);
    try testing.expectEqual(3, loaded.groups.get("lab").?.items.len);
    try testing.expectEqual(3, loaded.maps.get("art").?.items.len);
    try testing.expectEqualStrings("/srv/team files", loaded.rules.items[3].path);
    try testing.expectEqualStrings(text, try c.render(arena));
}

test "good lines: exports, groups, maps, comments, and quoting" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\# znfsd's exports
        \\
        \\export /nonexistent/media * ro
        \\export "/nonexistent/my files" @lab rw,squash=none map=art   # the lab's
        \\group lab 10.1.0.0/16 ::ffff:10.2.0.1
        \\  group lab fd00::/8
        \\map art 501:20 1000 1001:100
        \\map art 65534:65534
        \\export /nonexistent/a#b 10.0.0.1/32 squash=all
        \\
    ;
    const c = try parseOk(arena, text);
    const loaded = try c.load(arena);
    try testing.expectEqual(3, loaded.rules.items.len);
    try testing.expectEqualStrings("/nonexistent/my files", loaded.rules.items[1].path);
    try testing.expectEqual(exports.Squash.none, loaded.rules.items[1].options.squash);
    try testing.expectEqualStrings("art", loaded.rules.items[1].options.map.?);
    try testing.expectEqualStrings("/nonexistent/a#b", loaded.rules.items[2].path);
    try testing.expectEqual(32, loaded.rules.items[2].client.cidr.prefix);
    try testing.expectEqual(3, loaded.groups.get("lab").?.items.len);
    const art = loaded.maps.get("art").?.items;
    try testing.expectEqual(3, art.len);
    try testing.expectEqual(null, art[2].remote);
    try testing.expectEqual(1001, art[1].remote.?.uid.?);
    // Unchanged, it renders as read.
    try testing.expectEqualStrings(text, try c.render(arena));
}

test "bad lines are each reported with their line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\export /srv * rw
        \\exports /srv *
        \\export srv *
        \\export /srv
        \\export /srv hal.example.com
        \\export /srv 10.0.0.0/8 async
        \\export /srv 10.0.0.1/32 ro
        \\export /srv ::ffff:10.0.0.1
        \\group lab @ops
        \\map art skynet-nobody-knows 1
        \\map art 501 :100
        \\export "/srv * ro
        \\export /srv/"x" *
        \\export /srv 10.9.0.0/16 map=hal
        \\map art 501 1000
        \\map art 502 1000
        \\map art 65534
        \\map art 65533
    ;
    const problems = switch (try parse(arena, text)) {
        .ok => return error.TestUnexpectedResult,
        .bad => |p| p,
    };
    const want = [_]struct { usize, []const u8 }{
        .{ 2, "exports: not export, group, or map" },
        .{ 3, "srv: not an absolute path" },
        .{ 4, "expected export PATH CLIENT [OPTION ...]" },
        .{ 5, "hal.example.com: host names aren't matched yet; use an address, CIDR, @group, or *" },
        .{ 6, "async: not rw, ro, squash=root|all|none, or map=MAP" },
        .{ 8, "a second rule for /srv 10.0.0.1; the first is on line 7" },
        .{ 9, "@ops: groups can't contain groups" },
        .{ 10, "skynet-nobody-knows: not [UID|USER][:GID|:GROUP] with known names" },
        .{ 11, ":100: maps nothing to 501; pair UIDs with UIDs and GIDs with GIDs" },
        .{ 12, "a quote isn't closed" },
        .{ 13, "/srv/\"x\": quote a word holding \" or \\ whole" },
        .{ 14, "map=hal: no map hal in this file" },
        .{ 16, "map art maps 1000 a second time; the first is on line 15" },
        .{ 18, "a second anon for map art; the first is on line 17" },
    };
    try testing.expectEqual(want.len, problems.len);
    for (want, problems) |w, p| {
        try testing.expectEqual(w[0], p.line);
        try testing.expectEqualStrings(w[1], p.message);
    }
}

test "a map line given remotes of two earlier lines names the first line, and its remote" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text =
        \\map ops 1 2000
        \\map ops 2 3000
        \\map ops 3 3000 2000
        \\map ops 4 4000 4000
        \\export /srv 10.0.0.0/8 map=ops
        \\export /srv 10.0.0.0/8 map=hal
    ;
    const problems = switch (try parse(arena_state.allocator(), text)) {
        .ok => return error.TestUnexpectedResult,
        .bad => |p| p,
    };
    const want = [_]struct { usize, []const u8 }{
        .{ 3, "map ops maps 2000 a second time; the first is on line 1" },
        .{ 6, "a second rule for /srv 10.0.0.0/8; the first is on line 5" },
        .{ 6, "map=hal: no map hal in this file" },
    };
    try testing.expectEqual(want.len, problems.len);
    for (want, problems) |w, p| {
        try testing.expectEqual(w[0], p.line);
        try testing.expectEqualStrings(w[1], p.message);
    }
}

test "a 20,000-line file parses in well under 3 s, its lines not compared pairwise" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    // Maps and groups of 100 names, each over many lines, and exports
    // naming them, so every kind's duplicate checks have company.
    for (0..100) |m| try w.print("map m{d} 65534:65534\n", .{m});
    for (0..2000) |i| try w.print("map m{d} {d}:{d} {d}:{d}\n", .{ i % 100, i, i, 100000 + i, 100000 + i });
    for (0..2000) |i| try w.print("group g{d} 10.{d}.{d}.0/24\n", .{ i % 100, i / 256, i % 256 });
    for (0..15900) |i| try w.print("export /nonexistent/share{d} 172.16.{d}.{d}/32 ro map=m{d}\n", .{ i / 4, i % 4, i % 256, i % 100 });
    const start = Io.Clock.awake.now(testing.io);
    const c = try parseOk(arena, text.written());
    const elapsed = start.durationTo(Io.Clock.awake.now(testing.io));
    try testing.expectEqual(20000, c.lines.items.len);
    // Generous, for slow CI machines: about 90 ms in a Debug build on an
    // Apple silicon Mac, where comparing every line with every other took
    // 35 s.
    try testing.expect(elapsed.toMilliseconds() < 3000);
}

test "edits keep comments and untouched lines, rewriting only what they change" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c = try parseOk(arena,
        \\# Media, for everyone.
        \\export /nonexistent/media   *   ro   # read-only
        \\
        \\# The lab.
        \\group lab 10.1.0.0/16
        \\map art 501 1000
        \\export /nonexistent/home @lab
        \\
    );
    try c.putRule(arena, .{ .path = "/nonexistent/media", .client = .{ .client = .any, .key = "*" }, .options = .{ .squash = .all } });
    try c.putRule(arena, .{ .path = "/nonexistent/media", .client = .{ .client = try .parse("10.0.0.0/8"), .key = "10.0.0.0/8" }, .options = .{ .map = "art" } });
    try c.addMembers(arena, "lab", &.{ .{ .client = try .parse("10.1.0.0/16"), .key = "10.1.0.0/16" }, .{ .client = try .parse("fd00::/8"), .key = "fd00::/8" } });
    try c.addMembers(arena, "ops", &.{.{ .client = .any, .key = "*" }});
    try c.putMapEntries(arena, "art", .{ .uid = 501 }, &.{.{ .uid = 1001 }});
    try c.putMapEntries(arena, "art", .{ .uid = 502 }, &.{.{ .uid = 1000 }});
    try c.putMapEntries(arena, "art", .{ .uid = 65534 }, &.{});
    try testing.expectEqualStrings(
        \\# Media, for everyone.
        \\export /nonexistent/media * rw squash=all # read-only
        \\export /nonexistent/media 10.0.0.0/8 rw squash=root map=art
        \\
        \\# The lab.
        \\group lab 10.1.0.0/16 fd00::/8
        \\group ops *
        \\map art 501 1001
        \\map art 502 1000
        \\map art 65534
        \\export /nonexistent/home @lab
        \\
    , try c.render(arena));

    // What it wrote reads back the same.
    const again = try parseOk(arena, try c.render(arena));
    try testing.expectEqualStrings(try c.render(arena), try again.render(arena));

    try testing.expectEqual(1, c.deleteRules("/nonexistent/media", "*"));
    try testing.expectEqual(1, c.deleteMembers("lab", &.{"10.1.0.0/16"}));
    try testing.expectEqual(1, c.deleteMembers("ops", null));
    try testing.expectEqual(1, c.deleteRemotes("art", &.{.{ .uid = 1001 }}));
    try testing.expectEqual(2, c.deleteMap("art"));
    try testing.expectEqual(1, c.deleteRules("/nonexistent/home", null));
    try testing.expectEqualStrings(
        \\# Media, for everyone.
        \\export /nonexistent/media 10.0.0.0/8 rw squash=root map=art
        \\
        \\# The lab.
        \\group lab fd00::/8
        \\
    , try c.render(arena));
}

test "an edit refuses to overwrite a change saved since it read the file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const path = try std.fmt.allocPrint(arena, "{s}/znfsd.conf", .{buf[0..try tmp.dir.realPath(io, &buf)]});
    var err: Io.Writer.Allocating = .init(arena);
    const ops: Member = .{ .client = .any, .key = "*" };

    // Saved by hand while a command edits it, as editors do, without the
    // lock: kept, and the command's change refused.
    try tmp.dir.writeFile(io, .{ .sub_path = "znfsd.conf", .data = "group lab 10.1.0.0/16\n" });
    var e = (try Edit.begin(io, arena, path, &err.writer)).?;
    try e.config.addMembers(arena, "ops", &.{ops});
    try tmp.dir.writeFile(io, .{ .sub_path = "znfsd.conf", .data = "group lab 10.2.0.0/16\n" });
    try testing.expect(!try e.commit(io, arena, &err.writer));
    e.end();
    try testing.expectEqualStrings("group lab 10.2.0.0/16\n", try tmp.dir.readFileAlloc(io, "znfsd.conf", arena, .unlimited));
    try testing.expectStringEndsWith(err.written(), "znfsd.conf changed while this command was editing it; nothing written, so the change there stays; run the command again\n");

    // Created meanwhile, too.
    try tmp.dir.deleteFile(io, "znfsd.conf");
    e = (try Edit.begin(io, arena, path, &err.writer)).?;
    try e.config.addMembers(arena, "ops", &.{ops});
    try tmp.dir.writeFile(io, .{ .sub_path = "znfsd.conf", .data = "" });
    try testing.expect(!try e.commit(io, arena, &err.writer));
    e.end();

    // Unchanged, the edit is written.
    e = (try Edit.begin(io, arena, path, &err.writer)).?;
    try e.config.addMembers(arena, "ops", &.{ops});
    try testing.expect(try e.commit(io, arena, &err.writer));
    e.end();
    try testing.expectEqualStrings("group ops *\n", try tmp.dir.readFileAlloc(io, "znfsd.conf", arena, .unlimited));
}

test "an edit removes temporary files a killed edit left, and only those" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const path = try std.fmt.allocPrint(arena, "{s}/znfsd.conf", .{buf[0..try tmp.dir.realPath(io, &buf)]});
    var err: Io.Writer.Allocating = .init(arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "znfsd.conf.tmp-0123456789abcdef", .data = "group lab *\n" });
    // An editor's own, by another pattern, stays.
    try tmp.dir.writeFile(io, .{ .sub_path = "znfsd.conf.tmp-hal", .data = "" });
    var e = (try Edit.begin(io, arena, path, &err.writer)).?;
    e.end();
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "znfsd.conf.tmp-0123456789abcdef", .{}));
    try tmp.dir.access(io, "znfsd.conf.tmp-hal", .{});
}

test "an edit that wouldn't read back is refused, and the file left alone" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const path = try std.fmt.allocPrint(arena, "{s}/znfsd.conf", .{buf[0..try tmp.dir.realPath(io, &buf)]});
    var err: Io.Writer.Allocating = .init(arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "znfsd.conf", .data = "group lab 10.1.0.0/16\n" });
    var e = (try Edit.begin(io, arena, path, &err.writer)).?;
    defer e.end();
    // No command makes a relative path, but nothing written may hold one.
    try e.config.putRule(arena, .{ .path = "srv", .client = .{ .client = .any, .key = "*" }, .options = .{} });
    try testing.expect(!try e.commit(io, arena, &err.writer));
    try testing.expectStringEndsWith(err.written(), "znfsd.conf: the edit would make line 2 unreadable (srv: not an absolute path); nothing written\n");
    try testing.expectEqualStrings("group lab 10.1.0.0/16\n", try tmp.dir.readFileAlloc(io, "znfsd.conf", arena, .unlimited));
}

test "CRLF line endings read as LF" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = try parseOk(arena, "export /nonexistent/a * ro\r\ngroup lab 10.1.0.0/16 # building 1\r\n\r\nmap art 501 1000\r\n");
    const loaded = try c.load(arena);
    try testing.expectEqual(1, loaded.rules.items.len);
    try testing.expect(loaded.rules.items[0].options.read_only);
    try testing.expectEqual(1, loaded.groups.get("lab").?.items.len);
    try testing.expectEqual(1000, loaded.maps.get("art").?.items[0].remote.?.uid.?);
}

test "a file past 16 MiB is refused whole, a missing one is empty" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const path = try std.fmt.allocPrint(arena, "{s}/znfsd.conf", .{buf[0..try tmp.dir.realPath(io, &buf)]});
    var err: Io.Writer.Allocating = .init(arena);

    try testing.expectEqual(0, (try read(io, arena, path, &err.writer)).?.lines.items.len);
    // A blank line of 16 MiB is read.
    const blank = try arena.alloc(u8, max_size);
    @memset(blank, ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = "znfsd.conf", .data = blank });
    try testing.expectEqual(1, (try read(io, arena, path, &err.writer)).?.lines.items.len);
    try testing.expectEqualStrings("", err.written());
    // A byte more is refused, unread.
    const larger = try tmp.dir.openFile(io, "znfsd.conf", .{ .mode = .read_write });
    try larger.setLength(io, max_size + 1);
    larger.close(io);
    try testing.expect(try read(io, arena, path, &err.writer) == null);
    try testing.expectStringEndsWith(err.written(), "znfsd.conf: larger than 16777216 bytes\n");
}

test "the config file's default path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    try testing.expectError(error.NoHome, defaultPath(arena, &environ, false));
    try testing.expectEqualStrings("/etc/znfsd/znfsd.conf", try defaultPath(arena, &environ, true));
    try environ.put("HOME", "/home/hal");
    try testing.expectEqualStrings("/etc/znfsd/znfsd.conf", try defaultPath(arena, &environ, true));
    if (builtin.os.tag.isDarwin()) {
        try testing.expectEqualStrings("/home/hal/Library/Application Support/znfsd/znfsd.conf", try defaultPath(arena, &environ, false));
        // macOS has no XDG directories.
        try environ.put("XDG_CONFIG_HOME", "/home/hal/xdg");
        try testing.expectEqualStrings("/home/hal/Library/Application Support/znfsd/znfsd.conf", try defaultPath(arena, &environ, false));
    } else {
        try testing.expectEqualStrings("/home/hal/.config/znfsd/znfsd.conf", try defaultPath(arena, &environ, false));
        try environ.put("XDG_CONFIG_HOME", "/home/hal/xdg");
        try testing.expectEqualStrings("/home/hal/xdg/znfsd/znfsd.conf", try defaultPath(arena, &environ, false));
    }
}

test "words that need it are quoted, and read back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var w: Io.Writer.Allocating = .init(arena);
    for ([_][]const u8{ "/srv/plain", "/srv/two words", "#lead", "a\"b\\c", "line\nbreak", "" }) |word| {
        try writeWord(&w.writer, word);
        try w.writer.writeByte(' ');
    }
    var why: Why = .{ .arena = arena };
    const split = try splitWords(&why, w.written());
    try testing.expectEqualStrings("/srv/plain \"/srv/two words\" \"#lead\" \"a\\\"b\\\\c\" \"line\\nbreak\" \"\" ", w.written());
    try testing.expectEqual(6, split.words.len);
    try testing.expectEqualStrings("line\nbreak", split.words[4]);
    try testing.expectEqualStrings("", split.words[5]);
}

test "options and client keys" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try formatOptions(try applyOptions(.{}, "ro,map=art"), &w);
    try testing.expectEqualStrings("ro,squash=root,map=art", w.buffered());
    try testing.expectError(error.UnknownOption, applyOptions(.{}, "rw,skynet"));
    try testing.expectEqualStrings("10.0.0.1", try clientKey(arena, "::ffff:10.0.0.1"));
    try testing.expectEqualStrings("10.0.0.1", try clientKey(arena, "10.0.0.1/32"));
    try testing.expectEqualStrings("fd00::/8", try clientKey(arena, "fd00:0::/8"));
    try testing.expectEqualStrings("10.0.0.0/8", try clientKey(arena, "10.0.0.1/8"));
}
