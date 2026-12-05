//! The wire formats alone, XDR and ONC RPC, for clients that must not see
//! the server: znfst, the protocol test client
//! ([test/torture](../../test/torture/README.md)), reaches libnfsd only
//! through this file, so its cases can't lean on the server's handlers,
//! tables, or encoders of results. ARCHITECTURE.md's module list, which
//! layering.zig checks, keeps it to these two.

pub const xdr = @import("xdr.zig");
pub const rpc = @import("rpc.zig");
