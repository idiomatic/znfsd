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

pub const version: std.SemanticVersion = .{ .major = 0, .minor = 0, .patch = 0 };

test "defaults are AGENTS.md's values" {
    const t = std.testing;
    const Limits = quota.Limits;
    // Limits on clients: per address, in all, the reserve, and whom it's for.
    try t.expectEqual(Limits{ .per_address = 2048, .total = 32768, .reserve = 8192, .reserve_each = 32 }, locks.default_limits);
    try t.expectEqual(Limits{ .per_address = 64, .total = 1024, .reserve = 256, .reserve_each = 4 }, nlm.default_limits);
    try t.expectEqual(Limits{ .per_address = 16, .total = 16384, .reserve = 2048, .reserve_each = 1 }, nsm.default_limits);
    try t.expectEqual(Limits{ .per_address = 256, .total = 16384, .reserve = 2048, .reserve_each = 16 }, (mount.Mount{ .gpa = t.allocator, .table = undefined, .files = undefined }).limits);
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

test {
    std.testing.refAllDecls(@This());
    _ = @import("fuzz.zig");
    _ = @import("wire.zig");
}
