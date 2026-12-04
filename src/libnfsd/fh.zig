//! File handles: a file's identity without its path, so they survive
//! renames, and on Linux the kernel's own handle, so the file can be found
//! again whatever has moved.
//!
//! Layout (64 bytes, NFS v3's largest), big-endian: format version, the
//! kernel handle's type (low byte), its flags (connectable, directory), and
//! its length; export ID; filesystem ID; inode; generation; then the kernel
//! handle's bytes, zero-padded.

const std = @import("std");
const sys = @import("sys.zig");

pub const size = 64;
pub const format_version = 2;
const header = 28;

comptime {
    std.debug.assert(header + sys.max_kernel_handle == size);
}

pub const Handle = struct {
    export_id: u32,
    /// The file system's stable ID (`volumes.Volumes.idOf`).
    fsid: u64,
    inode: u64,
    generation: u32,
    kernel: ?sys.KernelHandle = null,

    pub const DecodeError = error{BadHandle};

    pub fn of(export_id: u32, fsid: u64, attr: sys.Attr) Handle {
        return .{ .export_id = export_id, .fsid = fsid, .inode = attr.ino, .generation = attr.gen };
    }

    pub fn encode(h: Handle) [size]u8 {
        var b: [size]u8 = @splat(0);
        b[0] = format_version;
        if (h.kernel) |k| {
            b[1] = @truncate(k.type);
            b[2] = @truncate(k.type >> 16 & 3);
            b[3] = k.len;
            @memcpy(b[header..][0..k.len], k.bytes[0..k.len]);
        }
        std.mem.writeInt(u32, b[4..8], h.export_id, .big);
        std.mem.writeInt(u64, b[8..16], h.fsid, .big);
        std.mem.writeInt(u64, b[16..24], h.inode, .big);
        std.mem.writeInt(u32, b[24..28], h.generation, .big);
        return b;
    }

    pub fn decode(b: []const u8) DecodeError!Handle {
        if (b.len != size or b[0] != format_version) return error.BadHandle;
        const len = b[3];
        if (len > sys.max_kernel_handle or b[2] > 3) return error.BadHandle;
        var h: Handle = .{
            .export_id = std.mem.readInt(u32, b[4..8], .big),
            .fsid = std.mem.readInt(u64, b[8..16], .big),
            .inode = std.mem.readInt(u64, b[16..24], .big),
            .generation = std.mem.readInt(u32, b[24..28], .big),
        };
        if (len > 0) {
            var k: sys.KernelHandle = .{ .type = @as(u32, b[2]) << 16 | b[1], .len = len, .bytes = @splat(0) };
            @memcpy(k.bytes[0..len], b[header..][0..len]);
            h.kernel = k;
        }
        return h;
    }

    /// Whether two handles name the same file through the same export,
    /// whatever kernel handles they carry.
    pub fn eql(a: Handle, b: Handle) bool {
        return a.export_id == b.export_id and a.fsid == b.fsid and a.inode == b.inode and a.generation == b.generation;
    }
};

const testing = std.testing;

test "round trip, and reject other versions and sizes" {
    var attr: sys.Attr = undefined;
    try testing.expectEqual(sys.E.SUCCESS, sys.lstat("/", &attr));
    var h: Handle = .of(7, 0x2001, attr);
    var k: sys.KernelHandle = .{ .type = 0x10002, .len = 16, .bytes = @splat(0) };
    k.bytes[15] = 9;
    h.kernel = k;
    const b = h.encode();
    const back: Handle = try .decode(&b);
    try testing.expect(h.eql(back));
    try testing.expectEqual(7, back.export_id);
    try testing.expectEqual(0x2001, back.fsid);
    try testing.expectEqual(attr.ino, back.inode);
    try testing.expectEqual(0x10002, back.kernel.?.type);
    try testing.expectEqualSlices(u8, k.bytes[0..16], back.kernel.?.bytes[0..back.kernel.?.len]);
    try testing.expectEqual(null, (try Handle.decode(&Handle.of(7, 1, attr).encode())).kernel);

    var other = b;
    other[0] = 1;
    try testing.expectError(error.BadHandle, Handle.decode(&other));
    other = b;
    other[3] = sys.max_kernel_handle + 1;
    try testing.expectError(error.BadHandle, Handle.decode(&other));
    try testing.expectError(error.BadHandle, Handle.decode(b[0..36]));
}
