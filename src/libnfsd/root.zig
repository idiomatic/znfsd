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

/// What the guide (README.md) names, as it spells it, and where each lives
/// from this root, so a rename or removal fails `zig build test` here
/// rather than in an embedder's build. The test also reads the guide: a
/// name it gives that isn't here or in `guide_others` fails it, and so
/// does an entry here it no longer gives.
const guide_names = [_]struct { []const u8, []const u8 }{
    // Modules.
    .{ "callback", "callback" },
    .{ "exports", "exports" },
    .{ "fh", "fh" },
    .{ "files", "files" },
    .{ "locks", "locks" },
    .{ "mount", "mount" },
    .{ "nfs", "nfs" },
    .{ "nlm", "nlm" },
    .{ "nsm", "nsm" },
    .{ "portmap", "portmap" },
    .{ "quota", "quota" },
    .{ "rpc", "rpc" },
    .{ "server", "server" },
    .{ "service", "service" },
    .{ "sys", "sys" },
    .{ "uncancelable", "uncancelable" },
    .{ "volumes", "volumes" },
    .{ "xdr", "xdr" },
    // service: running, and a portmapper of one's own.
    .{ "service.run", "service.run" },
    .{ "run", "service.run" },
    .{ "service.Config", "service.Config" },
    .{ "Config", "service.Config" },
    .{ "binds", "service.Config.binds" },
    .{ "ports", "service.Config.ports" },
    .{ "portmap_address", "service.Config.portmap_address" },
    .{ "max_record", "service.Config.max_record" },
    .{ "max_calls", "service.Config.max_calls" },
    .{ "after_bind", "service.Config.after_bind" },
    .{ "observer", "service.Config.observer" },
    .{ "Ports", "service.Ports" },
    .{ "Registration", "service.Registration" },
    .{ "Diagnostic", "service.Diagnostic" },
    .{ "error.PortInUse", "service.Error.PortInUse" },
    .{ "error.AlreadyRegistered", "service.Error.AlreadyRegistered" },
    .{ "error.NoPortmapper", "service.Error.NoPortmapper" },
    .{ "error.PortmapperRunning", "service.Error.PortmapperRunning" },
    .{ "service.Portmapper", "service.Portmapper" },
    .{ "Portmapper", "service.Portmapper" },
    .{ "bind", "service.Portmapper.bind" },
    .{ "serve", "service.Portmapper.serve" },
    .{ "service.PortmapConfig", "service.PortmapConfig" },
    .{ "PortmapConfig", "service.PortmapConfig" },
    .{ "port", "service.PortmapConfig.port" },
    .{ "probe_address", "service.PortmapConfig.probe_address" },
    // server: programs, connections, and transports of one's own.
    .{ "server.Program", "server.Program" },
    .{ "Program", "server.Program" },
    .{ "Program.reply_bound", "server.Program.reply_bound" },
    .{ "reply_bound", "server.Program.reply_bound" },
    .{ "handle", "server.Program.handle" },
    .{ "failure", "server.Program.failure" },
    .{ "server.serveConnection", "server.serveConnection" },
    .{ "serveConnection", "server.serveConnection" },
    .{ "server.ConnectionOptions", "server.ConnectionOptions" },
    .{ "ConnectionOptions", "server.ConnectionOptions" },
    .{ "write_timeout", "server.ConnectionOptions.write_timeout" },
    .{ "record_timeout", "server.ConnectionOptions.record_timeout" },
    .{ "idle_timeout", "server.ConnectionOptions.idle_timeout" },
    .{ "pool", "server.ConnectionOptions.pool" },
    .{ "server.Pool", "server.Pool" },
    .{ "Pool", "server.Pool" },
    .{ "Pool.process", "server.Pool.process" },
    .{ "max_bytes", "server.Pool.max_bytes" },
    .{ "max_bytes_per_address", "server.Pool.max_bytes_per_address" },
    .{ "max_connections", "server.Pool.max_connections" },
    .{ "max_connections_per_address", "server.Pool.max_connections_per_address" },
    .{ "server.Observer", "server.Observer" },
    .{ "Observer", "server.Observer" },
    .{ "server.Observed", "server.Observed" },
    .{ "server.dispatch", "server.dispatch" },
    .{ "dispatch", "server.dispatch" },
    .{ "server.max_status_reply", "server.max_status_reply" },
    .{ "server.replyRoom", "server.replyRoom" },
    .{ "server.serveUdp", "server.serveUdp" },
    .{ "serveUdp", "server.serveUdp" },
    .{ "server.serveTcp", "server.serveTcp" },
    .{ "serveTcp", "server.serveTcp" },
    .{ "rpc.record", "rpc.record" },
    // exports: the table.
    .{ "exports.Table", "exports.Table" },
    .{ "Table", "exports.Table" },
    .{ "rules", "exports.Table.rules" },
    .{ "groups", "exports.Table.groups" },
    .{ "maps", "exports.Table.maps" },
    .{ "Table.maps", "exports.Table.maps" },
    .{ "Table.rootAt", "exports.Table.rootAt" },
    .{ "Table.respell", "exports.Table.respell" },
    .{ "Table.holdsRoot", "exports.Table.holdsRoot" },
    .{ "Table.takesRootsPlace", "exports.Table.takesRootsPlace" },
    .{ "Table.check", "exports.Table.check" },
    .{ "exports.Problem", "exports.Problem" },
    .{ "Problem.at", "exports.Problem.at" },
    .{ "Problem.first", "exports.Problem.first" },
    .{ "message", "exports.Problem.message" },
    .{ "MapEntry.mapsSomething", "exports.MapEntry.mapsSomething" },
    .{ "Client.format", "exports.Client.format" },
    .{ "Rule", "exports.Rule" },
    .{ "Client", "exports.Client" },
    .{ "Client.parse", "exports.Client.parse" },
    .{ "Cidr", "exports.Cidr" },
    .{ "Options", "exports.Options" },
    .{ "Options.apply", "exports.Options.apply" },
    .{ "Options.map", "exports.Options.map" },
    .{ "read_only", "exports.Options.read_only" },
    .{ "squash", "exports.Options.squash" },
    .{ "map", "exports.Options.map" },
    .{ "Map", "exports.Map" },
    .{ "Ids", "exports.Ids" },
    .{ "exportId", "exports.exportId" },
    .{ "exports.exportId", "exports.exportId" },
    // MOUNT and NFS.
    .{ "Mount", "mount.Mount" },
    .{ "mount.program", "mount.Mount.program" },
    .{ "setTable", "mount.Mount.setTable" },
    .{ "Mount.store", "mount.Mount.store" },
    .{ "Mount.restore", "mount.Mount.restore" },
    .{ "Mount.limits", "mount.Mount.limits" },
    .{ "mount.Store", "mount.Store" },
    .{ "mounted", "mount.Store.mounted" },
    .{ "unmounted", "mount.Store.unmounted" },
    .{ "unmountedAll", "mount.Store.unmountedAll" },
    .{ "Record", "mount.Record" },
    .{ "Nfs", "nfs.Nfs" },
    .{ "Nfs.init", "nfs.Nfs.init" },
    .{ "nfs.program", "nfs.Nfs.program" },
    .{ "Nfs.root", "nfs.Nfs.root" },
    .{ "nfs.root", "nfs.Nfs.root" },
    .{ "Nfs.locate", "nfs.Nfs.locate" },
    .{ "Nfs.LockUse", "nfs.Nfs.LockUse" },
    .{ "Creds", "nfs.Creds" },
    .{ "Status", "nfs.Status" },
    .{ "Files", "files.Files" },
    .{ "Key", "files.Key" },
    .{ "Entry", "files.Entry" },
    .{ "volumes.Volumes", "volumes.Volumes" },
    .{ "Volumes", "volumes.Volumes" },
    .{ "Handle", "fh.Handle" },
    // Locking and restarts.
    .{ "Locks", "locks.Locks" },
    .{ "Locks.limits", "locks.Locks.limits" },
    .{ "Locks.release", "locks.Locks.release" },
    .{ "Locks.revoke", "locks.Locks.revoke" },
    .{ "TooManyLocks", "locks.Locks.Error.TooManyLocks" },
    .{ "locks.snapshot", "locks.Locks.snapshot" },
    .{ "File", "locks.File" },
    .{ "Owner", "locks.Owner" },
    .{ "Range", "locks.Range" },
    .{ "Lock", "locks.Lock" },
    .{ "Nlm", "nlm.Nlm" },
    .{ "Nlm.limits", "nlm.Nlm.limits" },
    .{ "nlm.program", "nlm.Nlm.program" },
    .{ "nlm.startGrace", "nlm.Nlm.startGrace" },
    .{ "nlm.noticesSent", "nlm.Nlm.noticesSent" },
    .{ "nlm.awaitGraceEnd", "nlm.Nlm.awaitGraceEnd" },
    .{ "nlm.releaseHost", "nlm.Nlm.releaseHost" },
    .{ "nlm.releaseHostFile", "nlm.Nlm.releaseHostFile" },
    .{ "nlm.notice_seconds", "nlm.notice_seconds" },
    .{ "nlm.grace_seconds", "nlm.grace_seconds" },
    .{ "nlm.max_results", "nlm.max_results" },
    .{ "nlm.callback_limits", "nlm.callback_limits" },
    .{ "nlm.silent_life", "nlm.silent_life" },
    .{ "denied_nolocks", "nlm.Stat.denied_nolocks" },
    .{ "Nsm", "nsm.Nsm" },
    .{ "Nsm.init", "nsm.Nsm.init" },
    .{ "Nsm.store", "nsm.Nsm.store" },
    .{ "Nsm.limits", "nsm.Nsm.limits" },
    .{ "Nsm.dropRecorded", "nsm.Nsm.dropRecorded" },
    .{ "status.program", "nsm.Nsm.program" },
    .{ "nsm.program", "nsm.Nsm.program" },
    .{ "nsm.Store", "nsm.Store" },
    .{ "Store", "nsm.Store" },
    .{ "monitor", "nsm.Store.monitor" },
    .{ "unmonitor", "nsm.Store.unmonitor" },
    .{ "forget", "nsm.Store.forget" },
    .{ "sync", "nsm.Store.sync" },
    .{ "nsm.Store.sync", "nsm.Store.sync" },
    .{ "Host", "nsm.Host" },
    .{ "Rebooted", "nsm.Rebooted" },
    .{ "notify", "nsm.notify" },
    .{ "nsm.notify", "nsm.notify" },
    .{ "nextState", "nsm.nextState" },
    .{ "nsm.nextState", "nsm.nextState" },
    .{ "nsm.addressText", "nsm.addressText" },
    .{ "nsm.max_notices", "nsm.max_notices" },
    .{ "callback.Caller", "callback.Caller" },
    .{ "Caller", "callback.Caller" },
    .{ "portmap.Server", "portmap.Server" },
    .{ "Server", "portmap.Server" },
    .{ "portmap.Server.max_mappings", "portmap.Server.max_mappings" },
    // Limits.
    .{ "quota.Limits", "quota.Limits" },
    .{ "Limits", "quota.Limits" },
    .{ "Limits.admitsHeld", "quota.Limits.admitsHeld" },
    .{ "reserve", "quota.Limits.reserve" },
    .{ "reserve_each", "quota.Limits.reserve_each" },
    .{ "quota.Site", "quota.Site" },
    .{ "quota.Tally", "quota.Tally" },
    .{ "quota.site_share", "quota.site_share" },
    .{ "peerOf", "quota.peerOf" },
    // System calls and identity.
    .{ "sys.canonical", "sys.canonical" },
    .{ "canonical", "sys.canonical" },
    .{ "become", "sys.become" },
    .{ "revert", "sys.revert" },
    .{ "pause", "sys.pause" },
    .{ "sys.pause", "sys.pause" },
    .{ "resume", "sys.resume" },
    .{ "Swallowing", "uncancelable.Swallowing" },
    .{ "groupConcurrent", "uncancelable.groupConcurrent" },
    .{ "Allocator", "uncancelable.Allocator" },
};

/// Names in the guide's code spans that aren't libnfsd's: the standard
/// library's, the system's, parameters, and words of the config syntax.
const guide_others = [_][]const u8{
    // The standard library's.
    "Io",
    "Io.Group",
    "std.Io",
    "std.Io.Threaded",
    "DebugAllocator",
    "io.concurrent",
    "error.Canceled",
    "std.process.raiseFileDescriptorLimit",
    "stream.socket.address",
    // The system's, and other programs'.
    "CAP_DAC_READ_SEARCH",
    "fsgetpath",
    "name_to_handle_at",
    "open_by_handle_at",
    "statx",
    "socketpair",
    "rpcbind",
    "mount_nfs",
    "nobody",
    "znfsd",
    "zig",
    "build.zig.zon",
    "libnfsd",
    // Planned (DEVELOPMENT.md's Curated root).
    "libnfsd.internal",
    // Parameters, protocol words, and the config syntax.
    "_RES",
    "rw",
    "ro",
    "host",
    "init",
    "diag",
    "out",
    "told",
};

/// Whether `path`, dot-separated, names a public declaration, field, enum
/// value, or error reachable from `T`.
fn guideResolves(comptime T: type, comptime path: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, path, '.');
    const name = path[0 .. dot orelse path.len];
    const rest: ?[]const u8 = if (dot) |d| path[d + 1 ..] else null;
    switch (@typeInfo(T)) {
        .error_set => |set| {
            if (rest != null) return false;
            for (set.error_names orelse return false) |e| if (std.mem.eql(u8, e, name)) return true;
            return false;
        },
        .@"struct", .@"enum", .@"union", .@"opaque" => {},
        else => return false,
    }
    if (@hasDecl(T, name)) {
        const r = rest orelse return true;
        // A variable's value isn't comptime, but its type is.
        const D = @TypeOf(@field(T, name));
        return guideResolves(if (D == type) @field(T, name) else D, r);
    }
    if (@typeInfo(T) != .@"opaque" and @hasField(T, name)) {
        if (@typeInfo(T) == .@"enum") return rest == null;
        return if (rest) |r| guideResolves(guideUnwrap(@FieldType(T, name)), r) else true;
    }
    return false;
}

fn guideUnwrap(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| guideUnwrap(o.child),
        .pointer => |p| guideUnwrap(p.child),
        else => T,
    };
}

/// A code span as a name: up to a call's `(` or an assignment's ` =`, if
/// what's left is dotted identifiers; else null.
fn guideName(span: []const u8) ?[]const u8 {
    const name = span[0 .. std.mem.indexOfAny(u8, span, "( ") orelse span.len];
    if (name.len == 0) return null;
    var parts = std.mem.splitScalar(u8, name, '.');
    while (parts.next()) |part| {
        if (part.len == 0 or std.ascii.isDigit(part[0])) return null;
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    }
    return name;
}

test "everything the guide names exists, and the guide names nothing else" {
    @setEvalBranchQuota(200_000);
    var missing: usize = 0;
    inline for (guide_names) |entry| {
        if (!comptime guideResolves(@This(), entry[1])) {
            std.debug.print("the guide's `{s}`: {s} is gone\n", .{ entry[0], entry[1] });
            missing += 1;
        }
    }

    // Each libnfsd name in the guide's prose is listed, and each listed
    // one is still in the guide.
    const guide = @embedFile("README.md");
    var named: [guide_names.len]bool = @splat(false);
    var unlisted: usize = 0;
    var lines = std.mem.splitScalar(u8, guide, '\n');
    var fenced = false;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "```")) {
            fenced = !fenced;
            continue;
        }
        if (fenced) continue;
        var spans = std.mem.splitScalar(u8, line, '`');
        _ = spans.next();
        while (spans.next()) |span| {
            defer _ = spans.next(); // the text up to the next span
            const name = guideName(span) orelse continue;
            for (guide_names, 0..) |entry, i| {
                if (std.mem.eql(u8, entry[0], name)) {
                    named[i] = true;
                    break;
                }
            } else for (guide_others) |other| {
                if (std.mem.eql(u8, other, name)) break;
            } else {
                std.debug.print("the guide names `{s}`, which guide_names lacks\n", .{name});
                unlisted += 1;
            }
        }
    }
    var stale: usize = 0;
    for (guide_names, named) |entry, n| if (!n) {
        std.debug.print("guide_names lists `{s}`, which the guide no longer names\n", .{entry[0]});
        stale += 1;
    };
    try std.testing.expectEqual(0, missing + unlisted + stale);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("fuzz.zig");
    _ = @import("wire.zig");
}
