//! libnfsd: an embeddable NFS v3 server with integrated MOUNT, NLM, NSM,
//! and portmapper services. Embedders supply an `std.Io`, an allocator, and
//! state-storage hooks.

const std = @import("std");

pub const xdr = @import("xdr.zig");
pub const rpc = @import("rpc.zig");
pub const server = @import("server.zig");
pub const portmap = @import("portmap.zig");
pub const service = @import("service.zig");
pub const exports = @import("exports.zig");
pub const sys = @import("sys.zig");
pub const fh = @import("fh.zig");
pub const mount = @import("mount.zig");
pub const files = @import("files.zig");
pub const volumes = @import("volumes.zig");
pub const nfs = @import("nfs.zig");
pub const quota = @import("quota.zig");
pub const locks = @import("locks.zig");
pub const callback = @import("callback.zig");
pub const nsm = @import("nsm.zig");
pub const nlm = @import("nlm.zig");
pub const uncancelable = @import("uncancelable.zig");

test "defaults are AGENTS.md's values" {
    const t = std.testing;
    const Limits = quota.Limits;
    // Limits on clients: per address, in all, the reserve, and whom it's for.
    try t.expectEqual(Limits{ .per_address = 2048, .total = 32768, .reserve = 8192, .reserve_each = 32 }, locks.default_limits);
    try t.expectEqual(Limits{ .per_address = 64, .total = 1024, .reserve = 256, .reserve_each = 4 }, nlm.default_limits);
    try t.expectEqual(Limits{ .per_address = 16, .total = 16384, .reserve = 2048, .reserve_each = 1 }, nsm.default_limits);
    try t.expectEqual(Limits{ .per_address = 256, .total = 16384, .reserve = 2048, .reserve_each = 16 }, mount.default_limits);
    try t.expectEqual(4, quota.site_share);
    // NLM callbacks, grants, and the grace period.
    try t.expectEqual(Limits{ .per_address = 8, .total = 64, .reserve = 16, .reserve_each = 2 }, nlm.callback_limits);
    try t.expectEqual(30, nlm.silent_life.raw.toSeconds());
    try t.expectEqual(5, nlm.grant_sends);
    try t.expectEqual(90, nlm.grace_seconds);
    try t.expectEqual(150, nlm.notice_seconds + nlm.grace_seconds);
    try t.expectEqual(64, nsm.max_notices);
    // TCP connections, their calls, timeouts, and the buffer budget.
    const pool: server.Pool = .{};
    try t.expectEqual(1024, pool.max_connections);
    try t.expectEqual(128, pool.max_connections_per_address);
    try t.expectEqual(256 << 20, pool.max_bytes);
    try t.expectEqual(64 << 20, pool.max_bytes_per_address);
    const options: server.ConnectionOptions = .{};
    try t.expectEqual(16, options.max_calls);
    try t.expectEqual(120, options.write_timeout.toSeconds());
    try t.expectEqual(30, options.record_timeout.toSeconds());
    try t.expectEqual(360, options.idle_timeout.toSeconds());
    // Ports, and the portmapper's table.
    try t.expectEqual(service.Ports{ .nfs = 2049, .mount = 20048, .stat = 32765, .lock = 32803 }, service.Ports{});
    try t.expectEqual(1024, portmap.Server.max_mappings);
    try t.expectEqual(64, portmap.Server.superuser_reserve);
    try t.expect(portmap.Server.max_dump + 28 <= (service.PortmapConfig{ .binds = &.{} }).max_record);
}

// The guide's (README.md) minimal server and its locking parts, as an
// embedder writes them against this module, on loopback with ephemeral
// ports and no portmapper; `after_bind` shows every port bound. Its
// locals are renamed where this module's own declarations would clash.
test "the guide's minimal server, with locking, binds and serves until canceled" {
    const libnfsd = @This();
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var real: [libnfsd.sys.max_path]u8 = undefined;
    const tmp_path = real[0..try tmp.dir.realPath(io, &real)];

    // Export paths must be canonical.
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    var path: []const u8 = undefined;
    if (libnfsd.sys.canonical(tmp_path, &buf, &path) != .SUCCESS)
        return error.NoSuchExport;

    const rules = [_]libnfsd.exports.Rule{.{
        .path = path,
        .client = try .parse("192.168.1.0/24"),
        .options = .{ .read_only = true },
    }};
    const table: libnfsd.exports.Table = .{ .rules = &rules };

    var file_cache: libnfsd.files.Files = .init(gpa);
    defer file_cache.deinit();
    var mountd: libnfsd.mount.Mount = .init(gpa, &table, &file_cache);
    defer mountd.deinit();
    // Different at each start.
    var verifier: [8]u8 = undefined;
    const now = std.Io.Clock.real.now(io).nanoseconds;
    std.mem.writeInt(i64, &verifier, @truncate(now), .big);
    var nfsd: libnfsd.nfs.Nfs = .init(gpa, &table, &file_cache, verifier);

    var lock_table: libnfsd.locks.Locks = .init(gpa);
    defer lock_table.deinit();
    var status: libnfsd.nsm.Nsm = .init(gpa, libnfsd.nsm.nextState(0));
    defer status.deinit();
    var lockd: libnfsd.nlm.Nlm = .init(gpa, &nfsd, &lock_table, &status);
    defer lockd.deinit(io);
    status.rebooted = lockd.rebooted(); // a client's restart drops its locks

    const Bound = struct {
        event: std.Io.Event = .unset,
        io: std.Io,
        fn call(ptr: *anyopaque, _: *libnfsd.service.Diagnostic) bool {
            const b: *@This() = @ptrCast(@alignCast(ptr));
            b.event.set(b.io);
            return true;
        }
    };
    var bound: Bound = .{ .io = io };
    const binds = [_]std.Io.net.IpAddress{.{ .ip4 = .loopback(0) }};
    var diag: libnfsd.service.Diagnostic = .{};
    var task = try io.concurrent(libnfsd.service.run, .{ io, gpa, .{
        .binds = &binds,
        .ports = .{ .nfs = 0, .mount = 0, .stat = 0, .lock = 0 },
        .portmap = .off,
        .after_bind = .{ .ptr = &bound, .call = Bound.call },
    }, &.{
        .{ .program = mountd.program(), .service = .mount },
        .{ .program = nfsd.program(), .service = .nfs },
        .{ .program = lockd.program(), .service = .lock },
        .{ .program = status.program(), .service = .stat },
    }, &diag });
    try bound.event.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    try std.testing.expectError(error.Canceled, task.cancel(io));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("fuzz.zig");
    _ = @import("wire.zig");
}
