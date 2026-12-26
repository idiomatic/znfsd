//! znfst's self-tests, run by `zig build test`: its encoders and parsers,
//! and every suite against libnfsd served in-process, NFS and MOUNT on one
//! port, with the record timeout shortened to a second so the half-sent
//! record's case runs too.
//!
//! This module alone sees libnfsd whole: `znfst` gets only the wire
//! module, and here `wire` is libnfsd itself, whose `xdr` and `rpc` are
//! the same files.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const libnfsd = @import("libnfsd");
const exports = libnfsd.exports;
const h = @import("harness.zig");
const runner = @import("main.zig");
const known = @import("known.zig");

const testing = std.testing;

test {
    _ = @import("client.zig");
    _ = @import("main.zig");
}

test "every suite against libnfsd in-process" {
    const io = testing.io;
    const gpa = testing.allocator;
    // The record cases make libnfsd warn of what they send, as it should.
    testing.log_level = .err;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "rw/outer/nested", "ro", "lists", "v4only", "hidden" }) |p| try tmp.dir.createDirPath(io, p);
    try tmp.dir.writeFile(io, .{ .sub_path = "ro/file", .data = "read-only\n" });
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    const base = try arena.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
    const path = struct {
        fn of(a: std.mem.Allocator, dir: []const u8, sub: []const u8) ![]const u8 {
            return std.fmt.allocPrint(a, "{s}/{s}", .{ dir, sub });
        }
    }.of;
    const rw = try path(arena, base, "rw");
    const nested = try path(arena, base, "rw/outer/nested");
    const ro = try path(arena, base, "ro");
    const lists = try path(arena, base, "lists");
    const v4only = try path(arena, base, "v4only");
    const hidden = try path(arena, base, "hidden");

    const v4: exports.Client = try .parse("127.0.0.1");
    const v6: exports.Client = try .parse("::1");
    // `insecure`, as the client calls from unreserved ports.
    const all: exports.Options = .{ .writers = .all, .insecure = true };
    const listed: exports.Options = .{ .writers = .{ .list = &.{h.lists.writer.uid} }, .readers = .{ .list = &.{h.lists.reader.uid} }, .insecure = true };
    const read_only: exports.Options = .{ .readers = .all, .insecure = true };
    const rules = [_]exports.Rule{
        .{ .path = rw, .client = v4, .options = all },
        .{ .path = rw, .client = v6, .options = all },
        .{ .path = nested, .client = v4, .options = all },
        .{ .path = nested, .client = v6, .options = all },
        .{ .path = ro, .client = v4, .options = read_only },
        .{ .path = ro, .client = v6, .options = read_only },
        .{ .path = lists, .client = v4, .options = listed },
        .{ .path = lists, .client = v6, .options = listed },
        .{ .path = v4only, .client = v4, .options = all },
        .{ .path = hidden, .client = try .parse("192.0.2.1"), .options = all },
    };
    const table: exports.Table = .{ .rules = &rules };
    var files: libnfsd.files.Files = .init(gpa);
    defer files.deinit();
    var mount: libnfsd.mount.Mount = .init(gpa, &table, &files);
    defer mount.deinit();
    var nfs: libnfsd.nfs.Nfs = .init(gpa, &table, &files, "znfst-in".*);
    const programs = [_]libnfsd.server.Program{ mount.program(), nfs.program() };

    // Every program on one port, IPv4 and, where the host has it, IPv6,
    // over TCP alone, as `serve` serves them.
    var listener4 = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer listener4.deinit(io);
    const port = listener4.socket.address.getPort();
    var listener6: ?net.Server = (net.IpAddress{ .ip6 = .loopback(port) }).listen(io, .{ .reuse_address = true }) catch null;
    defer if (listener6) |*l| l.deinit(io);
    const options: libnfsd.server.ConnectionOptions = .{ .record_timeout = .fromSeconds(1) };

    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, libnfsd.server.serveTcp, .{ io, gpa, &programs, &listener4, options });
    if (listener6) |*l| try group.concurrent(io, libnfsd.server.serveTcp, .{ io, gpa, &programs, l, options });

    const env: h.Env = .{
        .gpa = gpa,
        .io = io,
        .v4 = .{ .ip4 = .loopback(0) },
        .v6 = if (listener6 != null) .{ .ip6 = .loopback(0) } else null,
        .ports = .{ .nfs = port, .mount = port },
        .exports = .{ .rw = rw, .nested = nested, .ro = ro, .lists = lists, .v4only = v4only, .hidden = hidden },
        .profile = .znfsd,
        // In-process, as root, libnfsd's access is root's.
        .server_root = std.c.geteuid() == 0,
        .cred = .{ .uid = std.c.getuid(), .gid = std.c.getgid() },
        .record_timeout_s = 1,
    };

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var failed: usize = 0;
    inline for (runner.suites) |s| for (s.cases) |c| {
        // Open findings' cases are left out until they're fixed; `znfst`
        // still runs them, as expected failures.
        if (known.why(&known.failures, c.name) == null) {
            const counts = try runner.runCases(&env, c.name, &out.writer, false, &known.failures);
            failed += counts.failed;
        }
    };
    if (failed > 0) {
        std.debug.print("{s}", .{out.written()});
        return error.TestUnexpectedResult;
    }

    // test/torture/README.md, Known failures: a listed case "is `XFAIL`,
    // not failing the run, or `XPASS`, failing it until removed". A case
    // that passes, listed, fails the run; judged as Linux, it's ignored.
    const passing = "dir.readdir-all";
    const planted = [_]known.Failure{.{ .name = passing, .why = "planted" }};
    out.clearRetainingCapacity();
    const xpass = try runner.runCases(&env, passing, &out.writer, false, &planted);
    try testing.expectEqual(runner.Counts{ .failed = 1 }, xpass);
    try testing.expectStringStartsWith(out.written(), "XPASS " ++ passing ++ ": expected to fail (planted)");
    var linux = env;
    linux.profile = .linux;
    out.clearRetainingCapacity();
    try testing.expectEqual(runner.Counts{ .passed = 1 }, try runner.runCases(&linux, passing, &out.writer, false, &planted));
}

test "every expected failure names a case" {
    for (known.failures) |f| {
        const found = found: {
            inline for (runner.suites) |s| for (s.cases) |c| {
                if (std.mem.eql(u8, c.name, f.name)) break :found true;
            };
            break :found false;
        };
        if (!found) std.debug.print("known.zig names {s}, which no suite has\n", .{f.name});
        try testing.expect(found);
    }
}
