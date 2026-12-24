//! Command-line parsing: global options, then a command and its arguments.

const std = @import("std");

/// The usage text, for `help` and usage errors.
pub const usage = @embedFile("usage.txt");

pub const Globals = struct {
    /// Repeatable; empty means the defaults, `0.0.0.0` and `::`.
    binds: []const []const u8 = &.{},
};

/// `version` is given only as `--version`, not as a command word.
pub const Noun = enum { serve, portmap, bench, help, version };

pub const Command = struct {
    noun: Noun,
    /// Arguments after the command, unparsed.
    args: []const []const u8 = &.{},
};

pub const Invocation = struct {
    globals: Globals,
    command: Command,
};

pub const Error = error{
    MissingValue,
    UnknownOption,
    UnknownCommand,
    /// Words after a command that takes none.
    UnexpectedArgument,
    OutOfMemory,
};

/// Parses `args`, excluding the program name. Slices point into `args`;
/// `binds` is allocated with `arena`. For tests, which show no usage
/// error; `main` calls `parseNoting`.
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
        if (!std.mem.eql(u8, option, "--bind")) return error.UnknownOption;
        i += 1;
        if (i == args.len) return error.MissingValue;
        try binds.append(arena, args[i]);
    }
    globals.binds = binds.items;

    if (i == args.len) return .{ .globals = globals, .command = .{ .noun = .help } };
    const noun = std.meta.stringToEnum(Noun, args[i]) orelse return error.UnknownCommand;
    if (noun == .version) return error.UnknownCommand;
    noun_out.* = noun;
    i += 1;
    if (noun == .help and i < args.len) return error.UnexpectedArgument;
    return .{ .globals = globals, .command = .{ .noun = noun, .args = args[i..] } };
}

pub const Serve = struct {
    nfs_port: ?u16 = null,
    mount_port: ?u16 = null,
    no_portmap: bool = false,
    /// The user to run as, once bound, when started as root.
    run_as: ?[]const u8 = null,
    /// `PATH[:OPTIONS[:CLIENTS]]`, unparsed.
    exports: []const []const u8 = &.{},
};

/// `serve` options that take a value.
const ServeOption = enum { @"nfs-port", @"mount-port", @"run-as" };

/// A usage error in a command's own arguments.
pub const CommandError = error{ MissingValue, UnknownOption, BadPort, OutOfMemory, Usage };

pub fn parseServe(arena: std.mem.Allocator, args: []const []const u8) CommandError!Serve {
    var s: Serve = .{};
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
            .@"run-as" => s.run_as = value,
        }
    }
    s.exports = exports.items;
    return s;
}

pub const Portmap = struct {
    port: u16 = 111,
    run_as: ?[]const u8 = null,
};

/// `portmap` options, each taking a value.
const PortmapOption = enum { port, @"run-as" };

pub fn parsePortmap(args: []const []const u8) CommandError!Portmap {
    var p: Portmap = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (!std.mem.startsWith(u8, args[i], "--")) return error.UnknownOption;
        const option = std.meta.stringToEnum(PortmapOption, args[i][2..]) orelse return error.UnknownOption;
        i += 1;
        if (i == args.len) return error.MissingValue;
        switch (option) {
            .port => p.port = try parsePort(args[i]),
            .@"run-as" => p.run_as = args[i],
        }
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
        error.UnexpectedArgument => "this command takes no arguments",
        error.OutOfMemory => "out of memory",
    }});
    if (err == error.UnknownCommand) return w.writeAll(usage);
    try writeSynopsis(w, noun);
}

/// Writes a usage error from `parseServe`, `parsePortmap`, or bench's
/// `Options.parse`, then the command's synopsis.
pub fn writeCommandError(w: *std.Io.Writer, noun: Noun, err: CommandError) std.Io.Writer.Error!void {
    try w.print("znfsd: {t}: {s}\n", .{ noun, switch (err) {
        error.UnknownOption => "unknown option",
        error.MissingValue => "an option needs a value",
        error.BadPort => "port not a number from 0 to 65535",
        error.OutOfMemory => "out of memory",
        error.Usage => "arguments don't fit its synopsis",
    } });
    try writeSynopsis(w, noun);
}

/// Writes `noun`'s lines of the usage text, as commands (`usage: znfsd
/// serve ...`), each one's continuation lines aligned under it, or with
/// none, the global options'.
fn writeSynopsis(w: *std.Io.Writer, noun: ?Noun) std.Io.Writer.Error!void {
    const command_indent = "    ";
    const lead = "usage: znfsd ";
    var lines = std.mem.splitScalar(u8, usage, '\n');
    const n = noun orelse {
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, "znfsd [")) {
            return w.print("usage: {s}\n", .{line});
        };
        return;
    };
    var in_command = false;
    while (lines.next()) |line| {
        if (in_command) {
            // Continuation lines are indented past the command's own.
            if (std.mem.startsWith(u8, line, command_indent ++ " ")) {
                try w.print("{s}{s}\n", .{ @as([lead.len - command_indent.len]u8, @splat(' ')), std.mem.trimEnd(u8, line, " ") });
                continue;
            }
            in_command = false;
        }
        if (!std.mem.startsWith(u8, line, command_indent)) continue;
        const command = line[command_indent.len..];
        if (!std.mem.startsWith(u8, command, @tagName(n))) continue;
        const rest = command[@tagName(n).len..];
        if (rest.len > 0 and rest[0] != ' ') continue;
        try w.print("{s}{s}\n", .{ lead, std.mem.trimEnd(u8, command, " ") });
        in_command = true;
    }
}

const testing = std.testing;

fn parseTest(args: []const []const u8) Error!Invocation {
    return parse(testing.allocator, args);
}

test "no arguments means help" {
    const inv = try parseTest(&.{});
    try testing.expectEqual(Noun.help, inv.command.noun);
}

test "repeated bind, and serve arguments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const inv = try parse(arena.allocator(), &.{ "--bind", "10.0.0.1", "--bind", "::1", "serve", "/srv:writers=501" });
    try testing.expectEqual(2, inv.globals.binds.len);
    try testing.expectEqualStrings("::1", inv.globals.binds[1]);
    try testing.expectEqual(Noun.serve, inv.command.noun);
    try testing.expectEqualStrings("/srv:writers=501", inv.command.args[0]);
}

test "serve options and exports" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const s = try parseServe(arena.allocator(), &.{
        "--nfs-port", "12049", "--no-portmap", "/srv/media", "/srv/home", "--run-as", "art",
    });
    try testing.expectEqualStrings("art", s.run_as.?);
    try testing.expectEqual(null, (try parseServe(arena.allocator(), &.{"/srv"})).run_as);
    try testing.expectError(error.MissingValue, parseServe(arena.allocator(), &.{ "/srv", "--run-as" }));
    try testing.expectEqual(12049, s.nfs_port.?);
    try testing.expectEqual(null, s.mount_port);
    try testing.expect(s.no_portmap);
    try testing.expectEqualStrings("/srv/home", s.exports[1]);
    try testing.expectError(error.BadPort, parseServe(arena.allocator(), &.{ "--mount-port", "70000", "/srv" }));
    // The removed options are unknown.
    for ([_][]const u8{ "--stat-port", "--lock-port", "--map", "--group", "--skynet" }) |option| {
        try testing.expectError(error.UnknownOption, parseServe(arena.allocator(), &.{ option, "1", "/srv" }));
    }
    // No exports at all.
    try testing.expectEqual(0, (try parseServe(arena.allocator(), &.{"--no-portmap"})).exports.len);
}

test "portmap takes global binds, --port, and --run-as" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const inv = try parse(arena.allocator(), &.{ "--bind", "127.0.0.1", "portmap", "--port", "1111", "--run-as", "art" });
    try testing.expectEqual(Noun.portmap, inv.command.noun);
    try testing.expectEqualStrings("127.0.0.1", inv.globals.binds[0]);
    const p = try parsePortmap(inv.command.args);
    try testing.expectEqual(1111, p.port);
    try testing.expectEqualStrings("art", p.run_as.?);
    try testing.expectEqual(111, (try parsePortmap(&.{})).port);
    try testing.expectEqual(null, (try parsePortmap(&.{})).run_as);
    try testing.expectError(error.UnknownOption, parsePortmap(&.{"--no-portmap"}));
    try testing.expectError(error.UnknownOption, parsePortmap(&.{"/srv"}));
    try testing.expectError(error.MissingValue, parsePortmap(&.{"--port"}));
    try testing.expectError(error.MissingValue, parsePortmap(&.{"--run-as"}));
    try testing.expectError(error.BadPort, parsePortmap(&.{ "--port", "skynet" }));
    // --run-as is portmap's and serve's, not a global option.
    try testing.expectError(error.UnknownOption, parseTest(&.{ "--run-as", "art", "portmap" }));
}

test "--help and --version, after global options too" {
    try testing.expectEqual(Noun.help, (try parseTest(&.{"--help"})).command.noun);
    try testing.expectEqual(Noun.version, (try parseTest(&.{"--version"})).command.noun);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const inv = try parse(arena.allocator(), &.{ "--bind", "::1", "--version", "serve" });
    try testing.expectEqual(Noun.version, inv.command.noun);
    try testing.expectError(error.UnknownCommand, parseTest(&.{"version"}));
}

test "removed options and commands are unknown" {
    for ([_][]const u8{ "--socket", "--config", "--state", "--run-as" }) |option| {
        try testing.expectError(error.UnknownOption, parseTest(&.{ option, "x", "serve" }));
    }
    for ([_][]const u8{ "stop", "activity", "export", "group", "map", "mount", "lock", "reload" }) |command| {
        try testing.expectError(error.UnknownCommand, parseTest(&.{command}));
    }
    try testing.expectError(error.MissingValue, parseTest(&.{"--bind"}));
}

test "usage errors show the command's synopsis, or the global options'" {
    var noun: ?Noun = null;
    try testing.expectError(error.UnexpectedArgument, parseNoting(testing.allocator, &.{ "help", "now" }, &noun));
    try testing.expectEqual(.help, noun.?);
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeUsageError(&w, error.UnexpectedArgument, noun);
    try testing.expectEqualStrings("znfsd: this command takes no arguments\nusage: znfsd help\n", w.buffered());

    w = .fixed(&buf);
    try writeCommandError(&w, .serve, error.MissingValue);
    try testing.expectEqualStrings(
        \\znfsd: serve: an option needs a value
        \\usage: znfsd serve [--nfs-port PORT] [--mount-port PORT] [--no-portmap]
        \\                   [--run-as USER]
        \\                   [PATH[:OPTION[,OPTION ...][:CLIENT[,CLIENT ...]]] ...]
        \\
    , w.buffered());

    w = .fixed(&buf);
    try writeCommandError(&w, .portmap, error.BadPort);
    try testing.expectEqualStrings(
        \\znfsd: portmap: port not a number from 0 to 65535
        \\usage: znfsd portmap [--port PORT] [--run-as USER]    # for hosts without rpcbind
        \\
    , w.buffered());

    // A command of several lines, each with its continuation.
    w = .fixed(&buf);
    try writeCommandError(&w, .bench, error.Usage);
    try testing.expectEqualStrings(
        \\znfsd: bench: arguments don't fit its synopsis
        \\usage: znfsd bench seed DIR [--mib N]                 # on the server
        \\usage: znfsd bench run ROOT [--mib N] [--block KiB]   # on a client
        \\                       [--files N]
        \\
    , w.buffered());

    // Before any command, the global options'.
    noun = null;
    try testing.expectError(error.UnknownOption, parseNoting(testing.allocator, &.{ "--skynet", "x", "serve" }, &noun));
    w = .fixed(&buf);
    try writeUsageError(&w, error.UnknownOption, noun);
    try testing.expectEqualStrings("znfsd: unknown option\nusage: znfsd [--bind ADDR ...]\n", w.buffered());
}
