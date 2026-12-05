//! znfst's self-tests, run by `zig build test`: its encoders and parsers,
//! and every suite against libnfsd served in-process, NFS, MOUNT, NLM, and
//! NSM on one port, with the record timeout shortened to a second so the
//! half-sent record's case runs too.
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
    for ([_][]const u8{ "rw/outer/nested", "ro", "all", "v4only", "hidden" }) |p| try tmp.dir.createDirPath(io, p);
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
    const all = try path(arena, base, "all");
    const v4only = try path(arena, base, "v4only");
    const hidden = try path(arena, base, "hidden");
    const root = std.c.geteuid() == 0;
    if (root) for ([_][]const u8{ rw, try path(arena, base, "rw/outer"), nested, all, v4only, hidden }) |p| {
        try testing.expectEqual(0, std.c.chmod(try arena.dupeSentinel(u8, p, 0), 0o777));
    };

    const v4: exports.Client = try .parse("127.0.0.1");
    const v6: exports.Client = try .parse("::1");
    const rules = [_]exports.Rule{
        .{ .path = rw, .client = v4, .options = .{} },
        .{ .path = rw, .client = v6, .options = .{} },
        .{ .path = nested, .client = v4, .options = .{} },
        .{ .path = nested, .client = v6, .options = .{} },
        .{ .path = ro, .client = v4, .options = .{ .read_only = true } },
        .{ .path = ro, .client = v6, .options = .{ .read_only = true } },
        .{ .path = all, .client = v4, .options = .{ .squash = .all } },
        .{ .path = all, .client = v6, .options = .{ .squash = .all } },
        .{ .path = v4only, .client = v4, .options = .{} },
        .{ .path = hidden, .client = try .parse("192.0.2.1"), .options = .{} },
    };
    const table: exports.Table = .{ .rules = &rules };
    var files: libnfsd.files.Files = .init(gpa);
    defer files.deinit();
    var mount: libnfsd.mount.Mount = .init(gpa, &table, &files);
    defer mount.deinit();
    var nfs: libnfsd.nfs.Nfs = .init(gpa, &table, &files, "znfst-in".*);
    var locks: libnfsd.locks.Locks = .init(gpa);
    defer locks.deinit();
    var status: libnfsd.nsm.Nsm = .init(gpa, 1);
    defer status.deinit();
    var nlm: libnfsd.nlm.Nlm = .init(gpa, &nfs, &locks, &status);
    defer nlm.deinit(io);
    status.rebooted = nlm.rebooted();
    const programs = [_]libnfsd.server.Program{ mount.program(), nfs.program(), nlm.program(), status.program() };

    // Every program on one port, IPv4 and, where the host has it, IPv6.
    var listener4 = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer listener4.deinit(io);
    const port = listener4.socket.address.getPort();
    var listener6: ?net.Server = (net.IpAddress{ .ip6 = .loopback(port) }).listen(io, .{ .reuse_address = true }) catch null;
    defer if (listener6) |*l| l.deinit(io);
    const udp = try (net.IpAddress{ .ip4 = .loopback(port) }).bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer udp.close(io);
    const options: libnfsd.server.ConnectionOptions = .{ .record_timeout = .fromSeconds(1) };

    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, libnfsd.server.serveTcp, .{ io, gpa, &programs, &listener4, options });
    if (listener6) |*l| try group.concurrent(io, libnfsd.server.serveTcp, .{ io, gpa, &programs, l, options });
    try group.concurrent(io, libnfsd.server.serveUdp, .{ io, gpa, &programs, udp, null });

    const env: h.Env = .{
        .gpa = gpa,
        .io = io,
        .v4 = .{ .ip4 = .loopback(0) },
        .v6 = if (listener6 != null) .{ .ip6 = .loopback(0) } else null,
        .ports = .{ .nfs = port, .mount = port, .nlm = port, .nsm = port },
        .exports = .{ .rw = rw, .nested = nested, .ro = ro, .all = all, .v4only = v4only, .hidden = hidden },
        .profile = .znfsd,
        .root = root,
        .cred = if (root) .{ .uid = 4242, .gid = 4242 } else .{ .uid = std.c.getuid(), .gid = std.c.getgid() },
        .nobody = if (root) (if (std.c.getpwnam("nobody")) |pw| pw.uid else null) else null,
        .record_timeout_s = 1,
    };

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var failed: usize = 0;
    inline for (runner.suites) |s| for (s.cases) |c| {
        // Open findings' cases are left out until they're fixed; `znfst`
        // still runs them, as expected failures.
        if (known.why(c.name) == null) {
            const counts = try runner.runCases(&env, c.name, &out.writer, false);
            failed += counts.failed;
        }
    };
    if (failed > 0) {
        std.debug.print("{s}", .{out.written()});
        return error.TestUnexpectedResult;
    }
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
