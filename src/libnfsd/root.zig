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

test {
    std.testing.refAllDecls(@This());
    _ = @import("fuzz.zig");
    _ = @import("wire.zig");
}
