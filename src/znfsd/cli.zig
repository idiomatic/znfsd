//! Command-line parsing: global options, then a command and its arguments.

const std = @import("std");

/// The usage text, for `help` and usage errors.
pub const usage = @embedFile("usage.txt");

pub const Globals = struct {
    socket: ?[]const u8 = null,
    run_as: ?[]const u8 = null,
    state: ?[]const u8 = null,
    config: ?[]const u8 = null,
    /// Repeatable; empty means the defaults, `0.0.0.0` and `::`.
    binds: []const []const u8 = &.{},
};

/// `version` is given only as `--version`, not as a command word.
pub const Noun = enum { serve, portmap, stop, activity, help, version, @"export", group, map, mount, lock };

pub const Verb = enum { list, add, set, del };

pub const Command = struct {
    noun: Noun,
    /// Null for `serve`, `portmap`, `stop`, `activity`, `help`, and
    /// `version`.
    verb: ?Verb = null,
    /// Arguments after the command, unparsed.
    args: []const []const u8 = &.{},
};

pub const Invocation = struct {
    globals: Globals,
    command: Command,
    /// The command's words as given, from its noun on, for sending to a
    /// running daemon.
    words: []const []const u8 = &.{},
};

pub const Error = error{
    MissingValue,
    UnknownOption,
    UnknownCommand,
    UnknownVerb,
    MissingVerb,
    /// Words after a command that takes none.
    UnexpectedArgument,
    OutOfMemory,
};

/// Parses `args`, excluding the program name. Slices point into `args`;
/// `binds` is allocated with `arena`.
pub fn parse(arena: std.mem.Allocator, args: []const []const u8) Error!Invocation {
    var noun: ?Noun = null;
    return parseNoting(arena, args, &noun);
}

/// `parse`, setting `noun` to the command once it's known, so a usage
/// error can show that command's synopsis.
pub fn parseNoting(arena: std.mem.Allocator, args: []const []const u8, noun_out: *?Noun) Error!Invocation {
    var globals: Globals = .{};
    var binds: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len and std.mem.startsWith(u8, args[i], "--")) : (i += 1) {
        const option = args[i];
        // `--help` and `--version` take no value and end the options.
        if (std.mem.eql(u8, option, "--help")) return .{ .globals = globals, .command = .{ .noun = .help } };
        if (std.mem.eql(u8, option, "--version")) return .{ .globals = globals, .command = .{ .noun = .version } };
        i += 1;
        if (i == args.len) return error.MissingValue;
        const value = args[i];
        if (std.mem.eql(u8, option, "--socket")) {
            globals.socket = value;
        } else if (std.mem.eql(u8, option, "--run-as")) {
            globals.run_as = value;
        } else if (std.mem.eql(u8, option, "--state")) {
            globals.state = value;
        } else if (std.mem.eql(u8, option, "--config")) {
            globals.config = value;
        } else if (std.mem.eql(u8, option, "--bind")) {
            try binds.append(arena, value);
        } else {
            return error.UnknownOption;
        }
    }
    globals.binds = binds.items;

    if (i == args.len) return .{ .globals = globals, .command = .{ .noun = .help } };
    const words = args[i..];
    const noun = std.meta.stringToEnum(Noun, args[i]) orelse return error.UnknownCommand;
    if (noun == .version) return error.UnknownCommand;
    noun_out.* = noun;
    i += 1;
    switch (noun) {
        .stop, .activity, .help => if (i < args.len) return error.UnexpectedArgument,
        .serve, .portmap, .version, .@"export", .group, .map, .mount, .lock => {},
    }
    switch (noun) {
        .serve, .portmap, .stop, .activity, .help => return .{
            .globals = globals,
            .command = .{ .noun = noun, .args = args[i..] },
            .words = words,
        },
        .version => unreachable,
        .@"export", .group, .map, .mount, .lock => {},
    }
    if (i == args.len) return error.MissingVerb;
    const verb = parseVerb(args[i]) orelse return error.UnknownVerb;
    if (!allows(noun, verb)) return error.UnknownVerb;
    return .{
        .globals = globals,
        .command = .{ .noun = noun, .verb = verb, .args = args[i + 1 ..] },
        .words = words,
    };
}

pub const Serve = struct {
    nfs_port: ?u16 = null,
    mount_port: ?u16 = null,
    stat_port: ?u16 = null,
    lock_port: ?u16 = null,
    no_portmap: bool = false,
    /// `GROUP:CLIENT[,CLIENT ...]`, unparsed.
    groups: []const []const u8 = &.{},
    /// `MAP:LOCAL=[REMOTE[,REMOTE ...]]`, unparsed.
    maps: []const []const u8 = &.{},
    /// `PATH[:OPTIONS[:CLIENTS]]`, unparsed.
    exports: []const []const u8 = &.{},
};

/// `serve` options that take a value.
const ServeOption = enum { @"nfs-port", @"mount-port", @"stat-port", @"lock-port", group, map };

pub const ServeError = error{ MissingValue, UnknownOption, BadPort, OutOfMemory };

pub fn parseServe(arena: std.mem.Allocator, args: []const []const u8) ServeError!Serve {
    var s: Serve = .{};
    var groups: std.ArrayList([]const u8) = .empty;
    var maps: std.ArrayList([]const u8) = .empty;
    var exports: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!std.mem.startsWith(u8, arg, "--")) {
            try exports.append(arena, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-portmap")) {
            s.no_portmap = true;
            continue;
        }
        const option = std.meta.stringToEnum(ServeOption, arg[2..]) orelse return error.UnknownOption;
        i += 1;
        if (i == args.len) return error.MissingValue;
        const value = args[i];
        switch (option) {
            .@"nfs-port" => s.nfs_port = try parsePort(value),
            .@"mount-port" => s.mount_port = try parsePort(value),
            .@"stat-port" => s.stat_port = try parsePort(value),
            .@"lock-port" => s.lock_port = try parsePort(value),
            .group => try groups.append(arena, value),
            .map => try maps.append(arena, value),
        }
    }
    s.groups = groups.items;
    s.maps = maps.items;
    s.exports = exports.items;
    return s;
}

pub const Portmap = struct {
    port: u16 = 111,
};

pub fn parsePortmap(args: []const []const u8) ServeError!Portmap {
    var p: Portmap = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (!std.mem.eql(u8, args[i], "--port")) return error.UnknownOption;
        i += 1;
        if (i == args.len) return error.MissingValue;
        p.port = try parsePort(args[i]);
    }
    return p;
}

fn parsePort(text: []const u8) error{BadPort}!u16 {
    return std.fmt.parseInt(u16, text, 10) catch error.BadPort;
}

/// Writes a usage error from `parse`: what's wrong, then the synopsis of
/// the command it was in, or with none known, of the global options, or
/// for an unknown command, the whole usage.
pub fn writeUsageError(w: *std.Io.Writer, err: Error, noun: ?Noun) std.Io.Writer.Error!void {
    try w.print("znfsd: {s}\n", .{switch (err) {
        error.MissingValue => "an option needs a value",
        error.UnknownOption => "unknown option",
        error.UnknownCommand => "unknown command",
        error.UnknownVerb => "unknown verb for this command",
        error.MissingVerb => "this command needs a verb",
        error.UnexpectedArgument => "this command takes no arguments",
        error.OutOfMemory => "out of memory",
    }});
    if (err == error.UnknownCommand) return w.writeAll(usage);
    try writeSynopsis(w, noun);
}

/// Writes `noun`'s lines of the usage text, as commands (`usage: znfsd
/// stop`), or with none, the global options'.
pub fn writeSynopsis(w: *std.Io.Writer, noun: ?Noun) std.Io.Writer.Error!void {
    var first = true;
    var lines = std.mem.splitScalar(u8, usage, '\n');
    while (lines.next()) |line| {
        // As given: `znfsd COMMAND ...`, or the global options' lines.
        var buf: [128]u8 = undefined;
        const shown = if (noun) |n| shown: {
            if (!std.mem.startsWith(u8, line, "    ")) continue;
            const command = line[4..];
            if (!std.mem.startsWith(u8, command, @tagName(n))) continue;
            const rest = command[@tagName(n).len..];
            if (rest.len > 0 and rest[0] != ' ') continue;
            break :shown std.fmt.bufPrint(&buf, "znfsd {s}", .{command}) catch line;
        } else shown: {
            const continues = !first and std.mem.startsWith(u8, line, "      [");
            if (!std.mem.startsWith(u8, line, "znfsd [") and !continues) continue;
            break :shown line;
        };
        try w.print("{s}{s}\n", .{ if (first) "usage: " else "       ", std.mem.trimEnd(u8, shown, " ") });
        first = false;
    }
}

fn parseVerb(word: []const u8) ?Verb {
    const aliases = std.StaticStringMap(Verb).initComptime(.{
        .{ "list", .list },
        .{ "ls", .list },
        .{ "add", .add },
        .{ "set", .set },
        .{ "del", .del },
        .{ "delete", .del },
        .{ "rm", .del },
    });
    return aliases.get(word);
}

fn allows(noun: Noun, verb: Verb) bool {
    return switch (noun) {
        .@"export" => true,
        .group, .map => verb != .set,
        .mount, .lock => verb == .list or verb == .del,
        .serve, .portmap, .stop, .activity, .help, .version => false,
    };
}

const testing = std.testing;

fn parseTest(args: []const []const u8) Error!Invocation {
    return parse(testing.allocator, args);
}

test "no arguments means help" {
    const inv = try parseTest(&.{});
    try testing.expectEqual(Noun.help, inv.command.noun);
}

test "globals, repeated bind, and serve arguments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const inv = try parse(arena.allocator(), &.{
        "--socket", "/tmp/z.sock", "--bind", "10.0.0.1", "--bind", "::1",
        "serve",    "/srv:ro",
    });
    try testing.expectEqualStrings("/tmp/z.sock", inv.globals.socket.?);
    try testing.expectEqual(2, inv.globals.binds.len);
    try testing.expectEqualStrings("::1", inv.globals.binds[1]);
    try testing.expectEqual(Noun.serve, inv.command.noun);
    try testing.expectEqualStrings("/srv:ro", inv.command.args[0]);
}

test "verb aliases" {
    const inv = try parseTest(&.{ "export", "rm", "/srv", "hal" });
    try testing.expectEqual(Noun.@"export", inv.command.noun);
    try testing.expectEqual(Verb.del, inv.command.verb.?);
    try testing.expectEqual(2, inv.command.args.len);
}

test "verbs a noun doesn't take" {
    try testing.expectError(error.UnknownVerb, parseTest(&.{ "group", "set", "lab" }));
    try testing.expectError(error.UnknownVerb, parseTest(&.{ "lock", "add", "hal" }));
    try testing.expectError(error.MissingVerb, parseTest(&.{"map"}));
}

test "serve options, repeated groups and maps, and exports" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const s = try parseServe(arena.allocator(), &.{
        "--nfs-port", "12049",           "--no-portmap", "/srv/media:ro",
        "--group",    "lab:10.1.0.0/16", "--map",        "art:art=501,1000",
        "--group",    "ops:fd00::/8",    "/srv/home",
    });
    try testing.expectEqual(12049, s.nfs_port.?);
    try testing.expectEqual(null, s.mount_port);
    try testing.expect(s.no_portmap);
    try testing.expectEqual(2, s.groups.len);
    try testing.expectEqualStrings("art:art=501,1000", s.maps[0]);
    try testing.expectEqualStrings("/srv/home", s.exports[1]);
    try testing.expectError(error.BadPort, parseServe(arena.allocator(), &.{ "--lock-port", "70000" }));
    try testing.expectError(error.UnknownOption, parseServe(arena.allocator(), &.{"--skynet"}));
}

test "portmap takes global binds and --run-as, and --port" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const inv = try parse(arena.allocator(), &.{ "--run-as", "art", "--bind", "127.0.0.1", "portmap", "--port", "1111" });
    try testing.expectEqual(Noun.portmap, inv.command.noun);
    try testing.expectEqual(null, inv.command.verb);
    try testing.expectEqualStrings("art", inv.globals.run_as.?);
    try testing.expectEqualStrings("127.0.0.1", inv.globals.binds[0]);
    try testing.expectEqual(1111, (try parsePortmap(inv.command.args)).port);
    try testing.expectEqual(111, (try parsePortmap(&.{})).port);
    try testing.expectError(error.UnknownOption, parsePortmap(&.{"--no-portmap"}));
    try testing.expectError(error.UnknownOption, parsePortmap(&.{"/srv"}));
    try testing.expectError(error.MissingValue, parsePortmap(&.{"--port"}));
    try testing.expectError(error.BadPort, parsePortmap(&.{ "--port", "skynet" }));
}

test "stop takes no verb, and --config a path; reload is gone" {
    const inv = try parseTest(&.{ "--config", "/etc/znfsd/test.conf", "stop" });
    try testing.expectEqual(Noun.stop, inv.command.noun);
    try testing.expectEqualStrings("/etc/znfsd/test.conf", inv.globals.config.?);
    try testing.expectError(error.UnknownCommand, parseTest(&.{"reload"}));
}

test "activity takes no verb" {
    const inv = try parseTest(&.{"activity"});
    try testing.expectEqual(Noun.activity, inv.command.noun);
    try testing.expectEqual(null, inv.command.verb);
    try testing.expectEqualStrings("activity", inv.words[0]);
}

test "--help and --version, after global options too" {
    try testing.expectEqual(Noun.help, (try parseTest(&.{"--help"})).command.noun);
    try testing.expectEqual(Noun.version, (try parseTest(&.{"--version"})).command.noun);
    const inv = try parseTest(&.{ "--config", "/etc/znfsd/test.conf", "--version", "serve" });
    try testing.expectEqual(Noun.version, inv.command.noun);
    try testing.expectError(error.UnknownCommand, parseTest(&.{"version"}));
}

test "bad options and commands" {
    try testing.expectError(error.UnknownOption, parseTest(&.{ "--skynet", "x", "stop" }));
    try testing.expectError(error.MissingValue, parseTest(&.{"--state"}));
    try testing.expectError(error.UnknownCommand, parseTest(&.{"launch"}));
}

test "commands taking no arguments refuse them, and usage errors show the command's synopsis" {
    var noun: ?Noun = null;
    try testing.expectError(error.UnexpectedArgument, parseNoting(testing.allocator, &.{ "stop", "now" }, &noun));
    try testing.expectEqual(.stop, noun.?);
    try testing.expectError(error.UnexpectedArgument, parseTest(&.{ "activity", "skynet" }));

    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeUsageError(&w, error.UnexpectedArgument, .stop);
    try testing.expectEqualStrings("znfsd: this command takes no arguments\nusage: znfsd stop\n", w.buffered());

    noun = null;
    try testing.expectError(error.MissingVerb, parseNoting(testing.allocator, &.{ "--config", "/etc/znfsd/test.conf", "map" }, &noun));
    w = .fixed(&buf);
    try writeUsageError(&w, error.MissingVerb, noun);
    try testing.expectEqualStrings(
        \\znfsd: this command needs a verb
        \\usage: znfsd map    list [MAP]
        \\       znfsd map    add  MAP LOCAL [REMOTE ...]         # no REMOTE: anon
        \\       znfsd map    del  MAP [REMOTE ...]
        \\
    , w.buffered());

    // Before any command, the global options'.
    noun = null;
    try testing.expectError(error.UnknownOption, parseNoting(testing.allocator, &.{ "--skynet", "x", "stop" }, &noun));
    w = .fixed(&buf);
    try writeUsageError(&w, error.UnknownOption, noun);
    try testing.expectEqualStrings(
        \\znfsd: unknown option
        \\usage: znfsd [--socket PATH|none] [--run-as USER] [--bind ADDR ...]
        \\             [--config PATH] [--state PATH]
        \\
    , w.buffered());
}
