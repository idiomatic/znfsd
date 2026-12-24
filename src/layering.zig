//! Enforces ARCHITECTURE.md's module dependencies: every file under
//! `src/COMPONENT/` imports exactly what its line there lists, and only
//! files listed above it, so dependencies go one way.

const std = @import("std");
const Io = std.Io;
const paths = @import("paths");

const testing = std.testing;

/// A file's name: `COMPONENT/FILE`, without `.zig`.
const Name = []const u8;

/// The list's lines, in order: each file and what it imports.
const Line = struct {
    name: Name,
    imports: []const Name,
};

/// Marks the code block holding the list.
const marker = "<!-- layering:";

/// Reads the list from ARCHITECTURE.md's text, qualifying bare names with
/// their line's component and modules (`libnfsd`, `bench`) as
/// `MODULE/root`.
fn parseList(arena: std.mem.Allocator, text: []const u8) ![]const Line {
    const at = std.mem.indexOf(u8, text, marker) orelse return error.NoList;
    const open = std.mem.indexOfPos(u8, text, at, "```") orelse return error.NoList;
    const body_start = (std.mem.indexOfScalarPos(u8, text, open, '\n') orelse return error.NoList) + 1;
    const body_end = std.mem.indexOfPos(u8, text, body_start, "```") orelse return error.NoList;
    var lines: std.ArrayList(Line) = .empty;
    var it = std.mem.splitScalar(u8, text[body_start..body_end], '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadLine;
        const name = line[0..colon];
        const slash = std.mem.indexOfScalar(u8, name, '/') orelse return error.BadLine;
        const component = name[0..slash];
        var imports: std.ArrayList(Name) = .empty;
        var words = std.mem.tokenizeAny(u8, line[colon + 1 ..], ", ");
        while (words.next()) |word| try imports.append(arena, try qualify(arena, component, word));
        try lines.append(arena, .{ .name = name, .imports = imports.items });
    }
    return lines.items;
}

/// The components other components import as modules, by name.
const modules = [_][]const u8{
    "libnfsd",
    "bench",
};

/// `word` as a full name, from a file of `component`.
fn qualify(arena: std.mem.Allocator, component: []const u8, word: []const u8) ![]const u8 {
    for (modules) |m| if (std.mem.eql(u8, word, m)) return std.fmt.allocPrint(arena, "{s}/root", .{m});
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ component, word });
}

/// The files `source` imports, by name (`std`, `builtin`, and
/// `build_options` aside), as
/// `@import("FILE.zig")` and `@import("libnfsd")` or `@import("bench")`
/// name them.
fn importsOf(arena: std.mem.Allocator, component: []const u8, source: []const u8) ![]const Name {
    var found: std.ArrayList(Name) = .empty;
    const prefix = "@import(\"";
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, source, i, prefix)) |at| {
        const start = at + prefix.len;
        const end = std.mem.indexOfScalarPos(u8, source, start, '"') orelse break;
        i = end;
        const target = source[start..end];
        // `build_options` is build.zig's (the version), importing nothing.
        if (std.mem.eql(u8, target, "std") or std.mem.eql(u8, target, "builtin") or
            std.mem.eql(u8, target, "build_options")) continue;
        const name = if (std.mem.endsWith(u8, target, ".zig"))
            try qualify(arena, component, target[0 .. target.len - ".zig".len])
        else
            try qualify(arena, component, target);
        if (!contains(found.items, name)) try found.append(arena, name);
    }
    return found.items;
}

fn contains(list: []const Name, name: Name) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Each problem with `lines` against the files' actual imports, one per
/// line of the result; empty when the list holds.
fn check(arena: std.mem.Allocator, lines: []const Line, actual: []const Line) ![]const u8 {
    var problems: Io.Writer.Allocating = .init(arena);
    const w = &problems.writer;
    for (lines, 0..) |line, i| {
        for (line.imports) |name| {
            const above = for (lines[0..i]) |l| {
                if (std.mem.eql(u8, l.name, name)) break true;
            } else false;
            if (!above) try w.print("{s}: {s} isn't listed above it\n", .{ line.name, name });
        }
        for (lines[0..i]) |l| if (std.mem.eql(u8, l.name, line.name)) try w.print("{s}: listed twice\n", .{line.name});
    }
    for (actual) |file| {
        const listed = for (lines) |l| {
            if (std.mem.eql(u8, l.name, file.name)) break l;
        } else {
            try w.print("{s}: not in ARCHITECTURE.md's list\n", .{file.name});
            continue;
        };
        for (file.imports) |name| if (!contains(listed.imports, name)) try w.print("{s} imports {s}, which its line doesn't list\n", .{ file.name, name });
        for (listed.imports) |name| if (!contains(file.imports, name)) try w.print("{s}'s line lists {s}, which it doesn't import\n", .{ file.name, name });
    }
    for (lines) |l| {
        const exists = for (actual) |file| {
            if (std.mem.eql(u8, file.name, l.name)) break true;
        } else false;
        if (!exists) try w.print("{s}: listed, but there's no such file\n", .{l.name});
    }
    return problems.written();
}

test "modules depend one way, as ARCHITECTURE.md lists" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var root = try Io.Dir.cwd().openDir(io, paths.root, .{});
    defer root.close(io);
    const architecture = try root.readFileAlloc(io, "ARCHITECTURE.md", arena, .limited(1 << 20));
    const lines = try parseList(arena, architecture);

    // Every Zig file in each component directory under src/.
    var actual: std.ArrayList(Line) = .empty;
    var src = try root.openDir(io, "src", .{ .iterate = true });
    defer src.close(io);
    var components = src.iterate();
    while (try components.next(io)) |component| {
        if (component.kind != .directory) continue;
        const name = try arena.dupe(u8, component.name);
        var dir = try src.openDir(io, name, .{ .iterate = true });
        defer dir.close(io);
        var files = dir.iterate();
        while (try files.next(io)) |file| {
            if (file.kind != .file or !std.mem.endsWith(u8, file.name, ".zig")) continue;
            const source = try dir.readFileAlloc(io, file.name, arena, .limited(16 << 20));
            try actual.append(arena, .{
                .name = try std.fmt.allocPrint(arena, "{s}/{s}", .{ name, file.name[0 .. file.name.len - ".zig".len] }),
                .imports = try importsOf(arena, name, source),
            });
        }
    }
    try testing.expect(actual.items.len > 0);
    try testing.expectEqualStrings("", try check(arena, lines, actual.items));
}

/// The first fenced block after `## Usage` in `reference`, without its
/// fences.
fn usageBlock(reference: []const u8) ?[]const u8 {
    const heading = std.mem.indexOf(u8, reference, "\n## Usage\n") orelse return null;
    const open = std.mem.indexOfPos(u8, reference, heading, "\n```\n") orelse return null;
    const start = open + "\n```\n".len;
    const close = std.mem.indexOfPos(u8, reference, start, "\n```\n") orelse return null;
    return reference[start .. close + 1];
}

// Not about layering, but this is the test that reads the repository.
test "help's usage text is docs/reference.md's Usage block" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try Io.Dir.cwd().openDir(io, paths.root, .{});
    defer root.close(io);
    const reference = try root.readFileAlloc(io, "docs/reference.md", arena, .limited(1 << 20));
    const usage = try root.readFileAlloc(io, "src/znfsd/usage.txt", arena, .limited(1 << 20));
    try testing.expectEqualStrings(usageBlock(reference) orelse return error.NoUsageBlock, usage);
}

test "a new edge, a cycle, and an unlisted file are caught" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try parseList(arena,
        \\<!-- layering: -->
        \\```text
        \\libnfsd/xdr:
        \\libnfsd/rpc: xdr
        \\libnfsd/root: rpc, xdr
        \\znfsd/main: libnfsd
        \\```
    );
    try testing.expectEqualStrings("libnfsd/root", lines[3].imports[0]);
    var files = [_]Line{
        .{ .name = "libnfsd/xdr", .imports = &.{} },
        .{ .name = "libnfsd/rpc", .imports = try importsOf(arena, "libnfsd", "const std = @import(\"std\");\nconst xdr = @import(\"xdr.zig\");\n") },
        .{ .name = "libnfsd/root", .imports = &.{ "libnfsd/xdr", "libnfsd/rpc" } },
        .{ .name = "znfsd/main", .imports = try importsOf(arena, "znfsd", "const libnfsd = @import(\"libnfsd\");\n") },
    };
    try testing.expectEqualStrings("", try check(arena, lines, &files));

    // xdr importing rpc: a new edge.
    files[0].imports = &.{"libnfsd/rpc"};
    try testing.expectEqualStrings("libnfsd/xdr imports libnfsd/rpc, which its line doesn't list\n", try check(arena, lines, &files));
    // Listing it makes a cycle, which no order can put above.
    const cycle = try parseList(arena, "<!-- layering: -->\n```\nlibnfsd/xdr: rpc\nlibnfsd/rpc: xdr\nlibnfsd/root: rpc, xdr\nznfsd/main: libnfsd\n```\n");
    try testing.expectEqualStrings("libnfsd/xdr: libnfsd/rpc isn't listed above it\n", try check(arena, cycle, &files));
    // znfsd's files may not be imported by libnfsd's: nothing of znfsd's
    // lies above them. And every file needs a line.
    files[0].imports = &.{};
    const extra = files ++ [_]Line{.{ .name = "znfsd/skynet", .imports = &.{} }};
    try testing.expectEqualStrings("znfsd/skynet: not in ARCHITECTURE.md's list\n", try check(arena, lines, &extra));
}
