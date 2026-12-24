//! Linux's descriptions of a host and its NFS mounts, as the kernel
//! writes them: `/proc/cpuinfo` and `/proc/self/mountinfo`. Pure text
//! functions, so they're tested on any host; the kernel is trusted, and
//! a format they don't recognize yields nothing.

const std = @import("std");

/// The first `model name` in `/proc/cpuinfo` (x86; ARM's has none).
pub fn cpuModel(cpuinfo: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, cpuinfo, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "model name")) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const v = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (v.len > 0) return v;
    }
    return null;
}

/// The name of a `statfs` `f_type`, for the ones an export is likely on.
pub fn fsName(magic: u64) ?[]const u8 {
    return switch (magic) {
        0xEF53 => "ext4",
        0x58465342 => "xfs",
        0x9123683E => "btrfs",
        0x2FC12FC1 => "zfs",
        0xCA451A4E => "bcachefs",
        0xF2F52010 => "f2fs",
        0x01021994 => "tmpfs",
        0x858458F6 => "ramfs",
        0x794C7630 => "overlayfs",
        0x6969 => "nfs",
        0xFE534D42 => "smb2",
        0xFF534D42 => "cifs",
        0x65735546 => "fuse",
        0x4D44 => "vfat",
        0x2011BAB0 => "exfat",
        0x7366746E => "ntfs3",
        else => null,
    };
}

/// Whether a file system of that `f_type` keeps its files in memory.
pub fn inMemory(magic: u64) bool {
    return magic == 0x01021994 or magic == 0x858458F6;
}

/// One line of `/proc/self/mountinfo`, its mount point unescaped.
pub const Mount = struct {
    point: []const u8,
    fstype: []const u8,
    source: []const u8,
    options: []const u8,
};

/// The mount holding `path` (absolute, with no links): the one whose
/// mount point is its longest prefix, whole components only; the last
/// such line wins, as the kernel lists mounts in order. `buf` holds the
/// unescaped mount point.
pub fn findMount(mountinfo: []const u8, path: []const u8, buf: []u8) ?Mount {
    var best: ?Mount = null;
    var best_len: usize = 0;
    var it = std.mem.splitScalar(u8, mountinfo, '\n');
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    while (it.next()) |line| {
        const m = parseMount(line, &scratch) orelse continue;
        if (!within(path, m.point) or m.point.len < best_len) continue;
        if (m.point.len > buf.len) continue;
        @memcpy(buf[0..m.point.len], m.point);
        best = m;
        best.?.point = buf[0..m.point.len];
        best_len = m.point.len;
    }
    return best;
}

fn within(path: []const u8, point: []const u8) bool {
    if (!std.mem.startsWith(u8, path, point)) return false;
    return path.len == point.len or std.mem.eql(u8, point, "/") or path[point.len] == '/';
}

/// `ID PARENT MAJ:MIN ROOT POINT OPTIONS [OPTIONAL...] - TYPE SOURCE SUPER`.
fn parseMount(line: []const u8, buf: []u8) ?Mount {
    var f = std.mem.tokenizeScalar(u8, line, ' ');
    for (0..4) |_| _ = f.next() orelse return null;
    const point = unescape(f.next() orelse return null, buf) orelse return null;
    _ = f.next() orelse return null;
    while (f.next()) |x| if (std.mem.eql(u8, x, "-")) break;
    const fstype = f.next() orelse return null;
    const source = f.next() orelse return null;
    const options = f.next() orelse "";
    return .{ .point = point, .fstype = fstype, .source = source, .options = options };
}

/// Undoes mountinfo's octal escapes (`\040` for a space).
fn unescape(s: []const u8, buf: []u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        if (n >= buf.len) return null;
        if (s[i] == '\\' and i + 4 <= s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 4], 8)) |b| {
                buf[n] = b;
                i += 4;
                continue;
            } else |_| {}
        }
        buf[n] = s[i];
        i += 1;
    }
    return buf[0..n];
}

/// The mount options worth reporting, in this order: NFS's, as the
/// kernel shows them (`actimeo=0` as the four `ac` times, `nolock` as
/// `nolock` and `local_lock=all`); never `addr`, `mountaddr`, or
/// `clientaddr`, which name hosts.
pub const reported = [_][]const u8{
    "vers",
    "proto",
    "rsize",
    "wsize",
    "nconnect",
    "acregmin",
    "acregmax",
    "acdirmin",
    "acdirmax",
    "noac",
    "nolock",
    "local_lock",
    "sec",
};

/// Each of a mount's `options` in `reported`, in its order, as ` OPTION`.
pub fn writeOptions(w: *std.Io.Writer, options: []const u8) std.Io.Writer.Error!void {
    for (reported) |want| {
        var it = std.mem.splitScalar(u8, options, ',');
        while (it.next()) |opt| {
            const key = opt[0 .. std.mem.indexOfScalar(u8, opt, '=') orelse opt.len];
            if (std.mem.eql(u8, key, want)) try w.print(" {s}", .{opt});
        }
    }
}

test "a path's mount, its point unescaped" {
    const t = std.testing;
    const info =
        \\22 1 0:21 / / rw - ext4 /dev/vda rw
        \\42 22 0:35 / /tmp/my\040bench rw,relatime shared:27 - nfs 192.168.64.1:/srv/bench rw,vers=3,rsize=1048576,wsize=65536,namlen=255,acregmin=0,acregmax=0,acdirmin=0,acdirmax=0,hard,nolock,proto=tcp,nconnect=4,timeo=600,retrans=2,sec=sys,mountaddr=192.168.64.1,mountvers=3,mountport=20048,mountproto=tcp,local_lock=all,addr=192.168.64.1
        \\43 22 0:36 / /tmp/my rw - tmpfs tmpfs rw
    ;
    var buf: [256]u8 = undefined;
    const m = findMount(info, "/tmp/my bench/sub", &buf).?;
    try t.expectEqualStrings("/tmp/my bench", m.point);
    try t.expectEqualStrings("nfs", m.fstype);
    try t.expectEqualStrings("192.168.64.1:/srv/bench", m.source);
    var ob: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&ob);
    try writeOptions(&w, m.options);
    try t.expectEqualStrings(" vers=3 proto=tcp rsize=1048576 wsize=65536 nconnect=4 acregmin=0 acregmax=0 acdirmin=0 acdirmax=0 nolock local_lock=all sec=sys", w.buffered());
    w = .fixed(&ob);
    try writeOptions(&w, "rw,sync,vers=3,noac,proto=tcp,local_lock=none,addr=10.0.0.1");
    try t.expectEqualStrings(" vers=3 proto=tcp noac local_lock=none", w.buffered());
    try t.expectEqualStrings("ext4", findMount(info, "/tmp/mybench", &buf).?.fstype);
    try t.expectEqualStrings("tmpfs", findMount(info, "/tmp/my", &buf).?.fstype);
}

test "cpuinfo's model, where it has one" {
    try std.testing.expectEqualStrings("AMD Ryzen 7 5800U", cpuModel("processor\t: 0\nmodel name\t: AMD Ryzen 7 5800U\n").?);
    try std.testing.expectEqual(null, cpuModel("processor\t: 0\nCPU part\t: 0xd0c\n"));
}
