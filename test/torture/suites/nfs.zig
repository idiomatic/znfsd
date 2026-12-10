//! Each NFS v3 procedure's normal path and its documented errors (RFC 1813,
//! section 3.3), but READDIR and READDIRPLUS ([dir.zig](dir.zig)).

const std = @import("std");
const cl = @import("../client.zig");
const h = @import("../harness.zig");
const T = h.T;

pub const cases = [_]h.Case{
    .{ .name = "nfs.getattr", .spec = "RFC 1813 §3.3.1", .run = getattr },
    .{ .name = "nfs.setattr", .spec = "RFC 1813 §3.3.2; docs/reference.md, Writes and sync, Attribute changes", .run = setattr },
    .{ .name = "nfs.setattr-guard", .spec = "RFC 1813 §3.3.2 (NFS3ERR_NOT_SYNC)", .run = setattrGuard },
    .{ .name = "nfs.lookup", .spec = "RFC 1813 §3.3.3", .run = lookup },
    .{ .name = "nfs.lookup-dotdot-at-root", .spec = "RFC 1813 §3.3.3; docs/reference.md, Exports, `..` at an export root", .run = lookupDotdotAtRoot },
    .{ .name = "nfs.name-too-long", .spec = "docs/reference.md, NFS procedures, Names (NAMETOOLONG past NAME_MAX, 255)", .run = nameTooLong },
    .{ .name = "nfs.bad-names", .spec = "RFC 1813 §3.3.8 (NFS3ERR_EXIST, NFS3ERR_INVAL)", .run = badNames },
    .{ .name = "nfs.access", .spec = "RFC 1813 §3.3.4", .run = access },
    .{ .name = "nfs.symlink-readlink", .spec = "RFC 1813 §3.3.5, §3.3.10; docs/reference.md, NFS procedures, Link targets", .run = symlinkReadlink },
    .{ .name = "nfs.symlink-too-long", .spec = "docs/reference.md, NFS procedures, Link targets (NAMETOOLONG past PATH_MAX)", .run = symlinkTooLong },
    .{ .name = "nfs.read", .spec = "RFC 1813 §3.3.6", .run = read },
    .{ .name = "nfs.read-not-file", .spec = "RFC 1813 §3.3.6 (NFS3ERR_ISDIR, NFS3ERR_INVAL)", .run = readNotFile },
    .{ .name = "nfs.write-stable", .spec = "RFC 1813 §3.3.7; docs/reference.md, Writes and sync, Writes", .run = writeStable },
    .{ .name = "nfs.write-unstable-commit", .spec = "RFC 1813 §3.3.7, §3.3.21; docs/reference.md, Writes and sync, Writes", .run = writeUnstableCommit },
    .{ .name = "nfs.write-no-pre-op", .spec = "docs/reference.md, Writes and sync, Writes (WRITE's wcc has no pre-op attributes)", .run = writeNoPreOp },
    .{ .name = "nfs.write-offset", .spec = "RFC 1813 §3.3.7", .run = writeOffset },
    .{ .name = "nfs.create-guarded", .spec = "RFC 1813 §3.3.8 (GUARDED)", .run = createGuarded },
    .{ .name = "nfs.create-unchecked", .spec = "docs/reference.md, NFS procedures, CREATE UNCHECKED of an existing file (only the size)", .run = createUnchecked },
    .{ .name = "nfs.create-unchecked-reader", .spec = "docs/reference.md, NFS procedures, CREATE UNCHECKED of an existing file (for writers); docs/reference.md, Identity and access, Procedures", .run = createUncheckedReader },
    .{ .name = "nfs.create-exclusive", .spec = "RFC 1813 §3.3.8 (EXCLUSIVE); docs/reference.md, Writes and sync, New files (a retransmitted EXCLUSIVE CREATE)", .run = createExclusive },
    .{ .name = "nfs.mkdir-rmdir", .spec = "RFC 1813 §3.3.9, §3.3.13", .run = mkdirRmdir },
    .{ .name = "nfs.mknod-fifo", .spec = "RFC 1813 §3.3.11", .run = mknodFifo },
    .{ .name = "nfs.remove", .spec = "RFC 1813 §3.3.12", .run = remove },
    .{ .name = "nfs.rename", .spec = "RFC 1813 §3.3.14", .run = rename },
    .{ .name = "nfs.rename-into-itself", .spec = "RFC 1813 §3.3.14 (NFS3ERR_INVAL)", .run = renameIntoItself },
    .{ .name = "nfs.link", .spec = "RFC 1813 §3.3.15", .run = link },
    .{ .name = "nfs.fsstat", .spec = "RFC 1813 §3.3.18", .run = fsstat },
    .{ .name = "nfs.fsinfo", .spec = "docs/reference.md, NFS procedures, FSINFO (every value)", .run = fsinfo },
    .{ .name = "nfs.pathconf", .spec = "RFC 1813 §3.3.20", .run = pathconf },
    .{ .name = "nfs.owner-override", .spec = "docs/reference.md, Identity and access, Owner override", .run = ownerOverride },
    .{ .name = "nfs.owner-override-reader", .spec = "docs/reference.md, Identity and access, Owner override (for writers only)", .run = ownerOverrideReader },
    .{ .name = "nfs.setattr-owner", .spec = "docs/reference.md, Identity and access, Owner changes (SETATTR of another owner or group goes to the OS: a user's server's EPERM is PERM)", .run = setattrOwner },
};

fn getattr(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "hello");
    const a = try d.n.attr(f);
    try t.expectEq(cl.Ftype.reg, a.type, "type");
    try t.expectEq(@as(u64, 5), a.size, "size");
    try t.expectEq(@as(u32, 0o644), a.mode & 0o7777, "mode");
    try t.expectEq(@as(u32, 1), a.nlink, "nlink");
    try t.expectEq(cl.Ftype.dir, (try d.n.attr(d.fh)).type, "the directory's type");
}

fn setattr(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "hello world");
    var r = try d.n.setattr(f, .{ .mode = 0o600, .size = 5, .mtime = .{ .client = .{ .sec = 1_000_000_000, .nsec = 0 } } });
    try t.expectStatus(.ok, r.status);
    const after = r.wcc.?.after orelse return t.fail("SETATTR returned no post-op attributes", .{});
    try t.expectEq(@as(u32, 0o600), after.mode & 0o7777, "mode");
    try t.expectEq(@as(u64, 5), after.size, "size");
    try t.expectEq(@as(u32, 1_000_000_000), after.mtime.sec, "mtime");
    r = try d.n.setattr(f, .{ .mtime = .server });
    try t.expectStatus(.ok, r.status);
    try t.expect((try d.n.attr(f)).mtime.sec > 1_000_000_000, "mtime not set to the server's time", .{});
    const data = try d.n.read(f, 0, 100);
    try t.expect(std.mem.eql(u8, data.data, "hello"), "after truncating to 5: {s}", .{data.data});
}

fn setattrGuard(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "");
    const a = try d.n.attr(f);
    var wrong = a.ctime;
    wrong.sec -%= 100;
    try t.expectStatus(.not_sync, (try d.n.setattrGuarded(f, .{ .mode = 0o600 }, wrong)).status);
    try t.expectEq(@as(u32, 0o644), (try d.n.attr(f)).mode & 0o7777, "mode after a refused SETATTR");
    try t.expectStatus(.ok, (try d.n.setattrGuarded(f, .{ .mode = 0o600 }, a.ctime)).status);
}

fn lookup(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "");
    const l = try d.n.lookup(d.fh, "f");
    try t.expectStatus(.ok, l.status);
    try t.expect(l.fh.?.eql(f), "LOOKUP's handle differs from CREATE's", .{});
    try t.expect(l.attr != null and l.dir_attr != null, "LOOKUP left out attributes", .{});
    const missing = try d.n.lookup(d.fh, "missing");
    try t.expectStatus(.noent, missing.status);
    try t.expectStatus(.notdir, (try d.n.lookup(f, "x")).status);
    const dot = try d.n.lookup(d.fh, ".");
    try t.expectStatus(.ok, dot.status);
    try t.expectEq((try d.n.attr(d.fh)).fileid, dot.attr.?.fileid, "`.`'s fileid");
    const up = try d.n.lookup(d.fh, "..");
    try t.expectStatus(.ok, up.status);
    try t.expectEq((try d.n.attr(d.parent)).fileid, up.attr.?.fileid, "`..`'s fileid");
}

fn lookupDotdotAtRoot(t: *T) !void {
    const root = try t.root(t.env.exports.rw);
    const n = try t.nfs();
    const up = try n.lookup(root, "..");
    try t.expectStatus(.ok, up.status);
    try t.expectEq((try n.attr(root)).fileid, up.attr.?.fileid, "`..` of the export root's fileid");
}

fn nameTooLong(t: *T) !void {
    const d = try t.scratch();
    const longest = &@as([255]u8, @splat('n'));
    const too_long = &@as([256]u8, @splat('n'));
    try t.expectStatus(.noent, (try d.n.lookup(d.fh, longest)).status);
    try t.expectStatus(.nametoolong, (try d.n.lookup(d.fh, too_long)).status);
    try t.expectStatus(.nametoolong, (try d.n.create(d.fh, too_long, .{ .guarded = .{} })).status);
    try t.expectStatus(.nametoolong, (try d.n.mkdir(d.fh, too_long, .{})).status);
    try t.expectStatus(.nametoolong, (try d.n.symlink(d.fh, too_long, "x")).status);
    try t.expectStatus(.ok, (try d.n.create(d.fh, longest, .{ .guarded = .{} })).status);
    try t.expectStatus(.nametoolong, (try d.n.rename(d.fh, longest, d.fh, too_long)).status);
    try t.expectStatus(.nametoolong, (try d.n.remove(d.fh, too_long)).status);
    // Far past it, as names decode at any length.
    try t.expectStatus(.nametoolong, (try d.n.lookup(d.fh, try t.a().alloc(u8, 70000))).status);
}

fn badNames(t: *T) !void {
    try t.only(.znfsd);
    const d = try t.scratch();
    try t.expectStatus(.exist, (try d.n.create(d.fh, ".", .{ .guarded = .{} })).status);
    try t.expectStatus(.exist, (try d.n.mkdir(d.fh, "..", .{})).status);
    try t.expectStatus(.inval, (try d.n.create(d.fh, "a/b", .{ .guarded = .{} })).status);
    try t.expectStatus(.inval, (try d.n.create(d.fh, "", .{ .guarded = .{} })).status);
    try t.expectStatus(.inval, (try d.n.create(d.fh, "nul\x00", .{ .guarded = .{} })).status);
}

fn access(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "");
    const all = cl.access.read | cl.access.modify | cl.access.extend | cl.access.execute;
    const r = try d.n.access(f, all);
    try t.expectStatus(.ok, r.status);
    const want = cl.access.read | cl.access.modify | cl.access.extend;
    try t.expectEq(want, r.granted, "granted to the owner of a 0644 file");
    const dr = try d.n.access(d.fh, cl.access.lookup | cl.access.delete | cl.access.modify);
    try t.expectEq(cl.access.lookup | cl.access.delete | cl.access.modify, dr.granted, "granted on the scratch directory");
}

fn symlinkReadlink(t: *T) !void {
    const d = try t.scratch();
    const made = try d.n.symlink(d.fh, "l", "some/where/../else");
    try t.expectStatus(.ok, made.status);
    try t.expectEq(cl.Ftype.lnk, made.attr.?.type, "type");
    const r = try d.n.readlink(made.fh.?);
    try t.expectStatus(.ok, r.status);
    try t.expect(std.mem.eql(u8, r.path, "some/where/../else"), "READLINK: {s}", .{r.path});
    const f = try d.file("f", "");
    try t.expectStatus(.inval, (try d.n.readlink(f)).status);
    try t.expectStatus(.exist, (try d.n.symlink(d.fh, "l", "x")).status);
}

fn symlinkTooLong(t: *T) !void {
    const d = try t.scratch();
    // Past PATH_MAX on Linux (4096) and macOS (1024).
    const target = try t.a().alloc(u8, 5000);
    @memset(target, 'a');
    for (1..50) |i| target[i * 100] = '/';
    try t.expectStatus(.nametoolong, (try d.n.symlink(d.fh, "l", target)).status);
}

fn read(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "0123456789");
    var r = try d.n.read(f, 3, 4);
    try t.expectStatus(.ok, r.status);
    try t.expect(std.mem.eql(u8, r.data, "3456"), "READ 3..7: {s}", .{r.data});
    try t.expectEq(@as(u32, 4), r.count, "count");
    try t.expect(!r.eof, "eof before the end", .{});
    r = try d.n.read(f, 6, 100);
    try t.expect(std.mem.eql(u8, r.data, "6789") and r.eof, "READ to the end: {s}, eof {}", .{ r.data, r.eof });
    r = try d.n.read(f, 50, 10);
    try t.expectStatus(.ok, r.status);
    try t.expect(r.count == 0 and r.eof, "READ past the end: {d} bytes, eof {}", .{ r.count, r.eof });
    r = try d.n.read(f, std.math.maxInt(u64) - 1, 10);
    try t.expectStatus(.ok, r.status);
    try t.expect(r.count == 0 and r.eof, "READ at 2^64-2: {d} bytes, eof {}", .{ r.count, r.eof });
    r = try d.n.read(f, 0, 0);
    try t.expect(r.status == .ok and r.count == 0, "READ of 0 bytes: {t}, {d}", .{ r.status, r.count });
}

fn readNotFile(t: *T) !void {
    const d = try t.scratch();
    try t.expectStatusIn(&.{.isdir}, (try d.n.read(d.fh, 0, 10)).status);
    const l = try d.n.symlink(d.fh, "l", "x");
    try t.expectStatusIn(&.{.inval}, (try d.n.read(l.fh.?, 0, 10)).status);
    try t.expectStatusIn(&.{ .isdir, .inval }, (try d.n.write(d.fh, 0, .file_sync, "x")).status);
}

fn writeStable(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "");
    const w1 = try d.n.write(f, 0, .file_sync, "abc");
    try t.expectStatus(.ok, w1.status);
    try t.expectEq(cl.Stable.file_sync, w1.committed, "FILE_SYNC's committed");
    try t.expectEq(@as(u32, 3), w1.count, "count");
    const w2 = try d.n.write(f, 3, .data_sync, "def");
    try t.expectStatus(.ok, w2.status);
    try t.expect(@backingInt(w2.committed) >= @backingInt(cl.Stable.data_sync), "DATA_SYNC answered {t}", .{w2.committed});
    try t.expect(std.mem.eql(u8, &w1.verf, &w2.verf), "the write verifier changed between WRITEs", .{});
    const after = w2.wcc.after orelse return t.fail("WRITE returned no post-op attributes", .{});
    try t.expectEq(@as(u64, 6), after.size, "size after both");
}

fn writeUnstableCommit(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "");
    const w = try d.n.write(f, 0, .unstable, "unstable");
    try t.expectStatus(.ok, w.status);
    if (t.env.profile == .znfsd) try t.expectEq(cl.Stable.unstable, w.committed, "UNSTABLE's committed");
    const c = try d.n.commit(f, 0, 0);
    try t.expectStatus(.ok, c.status);
    try t.expect(std.mem.eql(u8, &w.verf, &c.verf), "COMMIT's verifier {x} isn't WRITE's {x}", .{ &c.verf, &w.verf });
    const r = try d.n.read(f, 0, 100);
    try t.expect(std.mem.eql(u8, r.data, "unstable"), "READ after COMMIT: {s}", .{r.data});
    // COMMIT of a range.
    try t.expectStatus(.ok, (try d.n.commit(f, 2, 3)).status);
}

fn writeNoPreOp(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "");
    const w = try d.n.write(f, 0, .file_sync, "x");
    try t.expectStatus(.ok, w.status);
    try t.expect(w.wcc.before == null, "WRITE returned pre-op attributes", .{});
}

fn writeOffset(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "");
    try t.expectStatus(.ok, (try d.n.write(f, 10, .file_sync, "end")).status);
    const r = try d.n.read(f, 0, 100);
    try t.expectEq(@as(usize, 13), r.data.len, "size after a WRITE at 10");
    try t.expect(std.mem.allEqual(u8, r.data[0..10], 0), "the gap isn't zeros", .{});
    try t.expectStatusIn(&.{ .fbig, .inval }, (try d.n.write(f, std.math.maxInt(u64) - 1, .file_sync, "xyz")).status);
}

fn createGuarded(t: *T) !void {
    const d = try t.scratch();
    const r = try d.n.create(d.fh, "f", .{ .guarded = .{ .mode = 0o640, .size = 0 } });
    try t.expectStatus(.ok, r.status);
    try t.expect(r.fh != null and r.attr != null, "CREATE returned no handle or attributes", .{});
    try t.expectEq(@as(u32, 0o640), r.attr.?.mode & 0o7777, "mode (no umask)");
    try t.expect(r.dir.?.after != null, "CREATE returned no directory attributes", .{});
    try t.expectStatus(.exist, (try d.n.create(d.fh, "f", .{ .guarded = .{} })).status);
}

fn createUnchecked(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "hello");
    // No size: the file stays as it is, mode too.
    var r = try d.n.create(d.fh, "f", .{ .unchecked = .{ .mode = 0o600 } });
    try t.expectStatus(.ok, r.status);
    var a = try d.n.attr(f);
    try t.expectEq(@as(u64, 5), a.size, "size after UNCHECKED without a size");
    try t.expectEq(@as(u32, 0o644), a.mode & 0o7777, "mode after UNCHECKED");
    r = try d.n.create(d.fh, "f", .{ .unchecked = .{ .size = 0 } });
    try t.expectStatus(.ok, r.status);
    a = try d.n.attr(f);
    try t.expectEq(@as(u64, 0), a.size, "size after UNCHECKED with size 0");
    _ = try d.dir("sub");
    try t.expectStatus(.isdir, (try d.n.create(d.fh, "sub", .{ .unchecked = .{ .size = 0 } })).status);
}

fn createUncheckedReader(t: *T) !void {
    try t.only(.znfsd);
    const path = try t.need(t.env.exports.lists, "no export with UID lists (--lists)");
    const w = try t.nfsAs(h.lists.writer);
    const root = try t.root(path);
    const name = try t.str("znfst-{s}", .{try t.unique()});
    const made = try w.create(root, name, .{ .guarded = .{ .mode = 0o666 } });
    try t.expectStatus(.ok, made.status);
    defer _ = w.remove(root, name) catch {};
    try t.expectStatus(.ok, (try w.write(made.fh.?, 0, .file_sync, "keep")).status);
    // A reader may not, whatever the file's mode.
    const r = try t.nfsAs(h.lists.reader);
    try t.expectStatus(.acces, (try r.create(root, name, .{ .unchecked = .{ .size = 0 } })).status);
    try t.expectStatus(.acces, (try r.create(root, name, .{ .unchecked = .{} })).status);
    try t.expectEq(@as(u64, 4), (try w.attr(made.fh.?)).size, "size after a reader's UNCHECKED");
    // A writer may.
    try t.expectStatus(.ok, (try w.create(root, name, .{ .unchecked = .{ .size = 0 } })).status);
    try t.expectEq(@as(u64, 0), (try w.attr(made.fh.?)).size, "size after a writer's UNCHECKED");
}

fn createExclusive(t: *T) !void {
    const d = try t.scratch();
    const verf = "znfst\x00\x01\x02".*;
    const first = try d.n.create(d.fh, "x", .{ .exclusive = verf });
    try t.expectStatus(.ok, first.status);
    // A retransmission finds its own file.
    const again = try d.n.create(d.fh, "x", .{ .exclusive = verf });
    try t.expectStatus(.ok, again.status);
    if (first.fh != null and again.fh != null) try t.expect(first.fh.?.eql(again.fh.?), "the retransmission got another handle", .{});
    // Another verifier is another client's create.
    try t.expectStatus(.exist, (try d.n.create(d.fh, "x", .{ .exclusive = "skynet!!".* })).status);
    // As is any other file of that name.
    _ = try d.file("plain", "");
    try t.expectStatus(.exist, (try d.n.create(d.fh, "plain", .{ .exclusive = verf })).status);
    // The client then sets the attributes it wants.
    try t.expectStatus(.ok, (try d.n.setattr(first.fh orelse try d.n.find(d.fh, "x"), .{ .mode = 0o640 })).status);
}

fn mkdirRmdir(t: *T) !void {
    const d = try t.scratch();
    const r = try d.n.mkdir(d.fh, "sub", .{ .mode = 0o750 });
    try t.expectStatus(.ok, r.status);
    try t.expectEq(cl.Ftype.dir, r.attr.?.type, "type");
    try t.expectEq(@as(u32, 0o750), r.attr.?.mode & 0o7777, "mode");
    try t.expectStatus(.exist, (try d.n.mkdir(d.fh, "sub", .{})).status);
    _ = try d.n.create(r.fh.?, "inside", .{ .guarded = .{} });
    try t.expectStatus(.notempty, (try d.n.rmdir(d.fh, "sub")).status);
    try t.expectStatus(.ok, (try d.n.remove(r.fh.?, "inside")).status);
    try t.expectStatus(.ok, (try d.n.rmdir(d.fh, "sub")).status);
    try t.expectStatus(.noent, (try d.n.rmdir(d.fh, "sub")).status);
    _ = try d.file("f", "");
    try t.expectStatus(.notdir, (try d.n.rmdir(d.fh, "f")).status);
    // A mode with no owner access still makes a directory with that mode.
    const closed = try d.n.mkdir(d.fh, "closed", .{ .mode = 0o000 });
    try t.expectStatus(.ok, closed.status);
    try t.expectEq(@as(u32, 0), closed.attr.?.mode & 0o7777, "mode 0");
}

fn mknodFifo(t: *T) !void {
    const d = try t.scratch();
    const r = try d.n.mkfifo(d.fh, "fifo");
    try t.expectStatus(.ok, r.status);
    try t.expectEq(cl.Ftype.fifo, r.attr.?.type, "type");
    try t.expectStatusIn(&.{.inval}, (try d.n.read(r.fh.?, 0, 1)).status);
    try t.expectStatus(.exist, (try d.n.mkfifo(d.fh, "fifo")).status);
}

fn remove(t: *T) !void {
    const d = try t.scratch();
    _ = try d.file("f", "");
    const r = try d.n.remove(d.fh, "f");
    try t.expectStatus(.ok, r.status);
    try t.expect(r.wcc.?.after != null, "REMOVE returned no directory attributes", .{});
    try t.expectStatus(.noent, (try d.n.remove(d.fh, "f")).status);
    try t.expectStatus(.noent, (try d.n.lookup(d.fh, "f")).status);
}

fn rename(t: *T) !void {
    const d = try t.scratch();
    _ = try d.file("a", "aaa");
    const b = try d.file("b", "bb");
    _ = b;
    const sub = try d.dir("sub");
    // Over an existing file, replacing it.
    try t.expectStatus(.ok, (try d.n.rename(d.fh, "a", d.fh, "b")).status);
    try t.expectStatus(.noent, (try d.n.lookup(d.fh, "a")).status);
    const r = try d.n.read(try d.n.find(d.fh, "b"), 0, 10);
    try t.expect(std.mem.eql(u8, r.data, "aaa"), "the replaced file holds {s}", .{r.data});
    // Into another directory.
    try t.expectStatus(.ok, (try d.n.rename(d.fh, "b", sub, "c")).status);
    _ = try d.n.find(sub, "c");
    // Missing source.
    try t.expectStatus(.noent, (try d.n.rename(d.fh, "missing", d.fh, "x")).status);
    // A file over a directory, a directory over a file, and onto a
    // non-empty directory.
    _ = try d.file("f", "");
    _ = try d.dir("empty");
    try t.expectStatusIn(&.{ .isdir, .exist }, (try d.n.rename(d.fh, "f", d.fh, "empty")).status);
    try t.expectStatusIn(&.{ .notdir, .exist }, (try d.n.rename(d.fh, "empty", d.fh, "f")).status);
    try t.expectStatusIn(&.{ .notempty, .exist }, (try d.n.rename(d.fh, "empty", d.fh, "sub")).status);
    // Onto itself: nothing happens.
    try t.expectStatus(.ok, (try d.n.rename(d.fh, "f", d.fh, "f")).status);
}

fn renameIntoItself(t: *T) !void {
    const d = try t.scratch();
    const sub = try d.dir("sub");
    try t.expectStatus(.inval, (try d.n.rename(d.fh, "sub", sub, "inner")).status);
}

fn link(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "linked");
    try t.expectStatus(.ok, try d.n.link(f, d.fh, "g"));
    try t.expectEq(@as(u32, 2), (try d.n.attr(f)).nlink, "nlink");
    const g = try d.n.find(d.fh, "g");
    try t.expectEq((try d.n.attr(f)).fileid, (try d.n.attr(g)).fileid, "the link's fileid");
    try t.expectStatus(.exist, try d.n.link(f, d.fh, "g"));
    try t.expectStatus(.notdir, try d.n.link(f, f, "h"));
}

fn fsstat(t: *T) !void {
    const root = try t.root(t.env.exports.rw);
    const n = try t.nfs();
    var a: cl.Args = .init(t.a());
    try a.opaque_(root.slice());
    var d: cl.Decoder = .init(try n.call(.fsstat, a.bytes()));
    try t.expectEq(@as(u32, 0), try d.u32_(), "FSSTAT status");
    _ = try cl.postOp(&d);
    const tbytes = try d.u64_();
    const fbytes = try d.u64_();
    const abytes = try d.u64_();
    try t.expect(tbytes >= fbytes and fbytes >= abytes and tbytes > 0, "bytes total {d}, free {d}, available {d}", .{ tbytes, fbytes, abytes });
}

fn fsinfo(t: *T) !void {
    const root = try t.root(t.env.exports.rw);
    const n = try t.nfs();
    const r = try n.fsinfo(root);
    try t.expectStatus(.ok, r.status);
    const i = r.info.?;
    try t.expect(i.rtmax >= i.rtpref and i.wtmax >= i.wtpref and i.rtmax > 0 and i.wtmax > 0, "sizes {any}", .{i});
    try t.only(.znfsd);
    const mib = 1024 * 1024;
    try t.expectEq(@as(u32, mib), i.rtmax, "rtmax");
    try t.expectEq(@as(u32, mib), i.rtpref, "rtpref");
    try t.expectEq(@as(u32, 4096), i.rtmult, "rtmult");
    try t.expectEq(@as(u32, mib), i.wtmax, "wtmax");
    try t.expectEq(@as(u32, 64 * 1024), i.wtpref, "wtpref");
    try t.expectEq(@as(u32, 4096), i.wtmult, "wtmult");
    try t.expectEq(@as(u32, 64 * 1024), i.dtpref, "dtpref");
    try t.expectEq(@as(u64, std.math.maxInt(i64)), i.maxfilesize, "maxfilesize");
    try t.expect(i.time_delta.sec == 0 and i.time_delta.nsec == 1, "time_delta {any}", .{i.time_delta});
    try t.expectEq(cl.fsf.link | cl.fsf.symlink | cl.fsf.homogeneous | cl.fsf.cansettime, i.properties, "properties");
}

fn pathconf(t: *T) !void {
    const root = try t.root(t.env.exports.rw);
    const n = try t.nfs();
    var a: cl.Args = .init(t.a());
    try a.opaque_(root.slice());
    var d: cl.Decoder = .init(try n.call(.pathconf, a.bytes()));
    try t.expectEq(@as(u32, 0), try d.u32_(), "PATHCONF status");
    _ = try cl.postOp(&d);
    _ = try d.u32_(); // linkmax
    try t.expectEq(@as(u32, 255), try d.u32_(), "name_max");
    try t.expect(try d.boolean(), "no_trunc is false", .{});
}

fn ownerOverride(t: *T) !void {
    const d = try t.scratch();
    const f = try d.file("f", "secret");
    try t.expectStatus(.ok, (try d.n.setattr(f, .{ .mode = 0o000 })).status);
    const r = try d.n.read(f, 0, 10);
    try t.expectStatus(.ok, r.status);
    try t.expect(std.mem.eql(u8, r.data, "secret"), "the owner read {s}", .{r.data});
    try t.expectStatus(.ok, (try d.n.write(f, 0, .file_sync, "S")).status);
    try t.expectEq(@as(u32, 0), (try d.n.attr(f)).mode & 0o7777, "mode after the owner's override");
}

/// A reader gets what the file's mode allows the daemon, no override.
fn ownerOverrideReader(t: *T) !void {
    try t.only(.znfsd);
    try t.needModes();
    const path = try t.need(t.env.exports.lists, "no export with UID lists (--lists)");
    const w = try t.nfsAs(h.lists.writer);
    const root = try t.root(path);
    const name = try t.str("znfst-{s}", .{try t.unique()});
    const made = try w.create(root, name, .{ .guarded = .{ .mode = 0o644 } });
    try t.expectStatus(.ok, made.status);
    defer _ = w.remove(root, name) catch {};
    try t.expectStatus(.ok, (try w.write(made.fh.?, 0, .file_sync, "secret")).status);
    const r = try t.nfsAs(h.lists.reader);
    try t.expectStatus(.ok, (try r.read(made.fh.?, 0, 10)).status);
    try t.expectStatus(.ok, (try w.setattr(made.fh.?, .{ .mode = 0o000 })).status);
    try t.expectStatus(.acces, (try r.read(made.fh.?, 0, 10)).status);
    // The writer still reads it.
    try t.expectStatus(.ok, (try w.read(made.fh.?, 0, 10)).status);
}

/// Owners stay the daemon's: setting the one a file has changes nothing,
/// any other answers PERM, as `cp -p` and `rsync -a` need.
/// Judged against a server that isn't root, as znfst's own and interop's
/// are, so the OS refuses it another owner or a group it isn't in.
fn setattrOwner(t: *T) !void {
    try t.only(.znfsd);
    const d = try t.scratch();
    const f = try d.file("f", "");
    const a = try d.n.attr(f);
    if (a.uid == 0) return t.skip("the server runs as root, which may give files away");
    try t.expectStatus(.ok, (try d.n.setattr(f, .{ .uid = a.uid, .gid = a.gid })).status);
    try t.expectStatus(.perm, (try d.n.setattr(f, .{ .uid = a.uid +% 1 })).status);
    // A group no server's user is in.
    try t.expectStatus(.perm, (try d.n.setattr(f, .{ .gid = 3999999999 })).status);
    try t.expectStatus(.perm, (try d.n.setattr(f, .{ .uid = a.uid +% 1, .mode = 0o600 })).status);
    const after = try d.n.attr(f);
    try t.expectEq(a.uid, after.uid, "owner after refused changes");
    try t.expectEq(a.gid, after.gid, "group after refused changes");
    try t.expectEq(a.mode & 0o7777, after.mode & 0o7777, "mode after a refused SETATTR");
}
