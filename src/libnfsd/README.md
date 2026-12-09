# libnfsd

An embeddable NFS v3 server, with MOUNT and a portmapper for hosts without one, in Zig 0.17. [znfsd](../znfsd) is built on it. This guide is for embedding it; [ARCHITECTURE.md](../../ARCHITECTURE.md) covers how it works inside.

libnfsd keeps no state on disk, and serves no locking (NLM and NSM): clients lock locally. You supply the export table, an `std.Io`, and an allocator, and optionally a hook that keeps mount records across restarts; file handles need none.

## Using it

Add this repository as a dependency in `build.zig.zon` (a URL with a hash, or a `.path`), then import the `libnfsd` module:

```zig
const znfsd = b.dependency("znfsd", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("libnfsd", znfsd.module("libnfsd"));
```

The module links libc. Hosts are recent Linux and macOS.

## A minimal server

An export to one subnet, read by every client UID and written by UID 1000:

```zig
const std = @import("std");
const libnfsd = @import("libnfsd");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    // Export paths must be canonical.
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    var path: []const u8 = undefined;
    if (libnfsd.sys.canonical("/srv/share", &buf, &path) != .SUCCESS)
        return error.NoSuchExport;

    const rules = [_]libnfsd.exports.Rule{.{
        .path = path,
        .client = try .parse("192.168.1.0/24"),
        .options = .{ .writers = .{ .list = &.{1000} } },
    }};
    const table: libnfsd.exports.Table = .{ .rules = &rules };

    var files: libnfsd.files.Files = .init(gpa);
    defer files.deinit();
    var mount: libnfsd.mount.Mount = .init(gpa, &table, &files);
    defer mount.deinit();
    // A write verifier that differs at each start.
    var nfs: libnfsd.nfs.Nfs = .init(gpa, &table, &files, libnfsd.nfs.startVerifier(io));

    const binds = [_]std.Io.net.IpAddress{
        .{ .ip4 = .unspecified(0) },
        .{ .ip6 = .unspecified(0) },
    };
    var diag: libnfsd.service.Diagnostic = .{};
    libnfsd.service.run(io, gpa, .{ .binds = &binds }, &.{
        .{ .program = mount.program(), .service = .mount },
        .{ .program = nfs.program(), .service = .nfs },
    }, &diag) catch |err| {
        std.log.err("{s}", .{diag.message()});
        return err;
    };
}
```

`service.run` binds UDP and TCP on each address, registers with the portmapper, and serves until its task is canceled, then unregisters. Run it with `io.concurrent` to do other work alongside, as znfsd does. The test "the guide's minimal server binds and serves until canceled" in [root.zig](root.zig) compiles and runs this.

## Serving

`service.Config`:

| Field | Default | |
|---|---|---|
| `binds` | | addresses to listen on; ports are ignored |
| `ports` | nfs 2049, mount 20048 | per service |
| `portmap` | `.auto` | `.auto`: register with the portmapper, failing with `error.NoPortmapper` if none answers; `.off`: don't register |
| `portmap_address` | `127.0.0.1:111` | where to find the portmapper |
| `max_record` | 1 MiB + 4 KiB | largest TCP record |
| `max_calls` | 16 | calls answered at once on one TCP connection |
| `after_bind` | | runs once every port is bound and registered, before any request, as for saying it's ready; return false (with `diag` set) to stop |
| `observer` | | a `server.Observer`, told of every call answered (`server.Observed`: peer, protocol, program, version, procedure, outcome, the program's own failing status if the RPC succeeded (NFS and MOUNT's MNT name theirs), result bytes, and time), for activity monitoring; it runs in the call's task, so keep it quick |

Each `Registration` pairs a program with the service whose port it uses: `mount.program()` with `.mount`, and `nfs.program()` with `.nfs`. A taken port fails with `error.PortInUse`, and a program another server registered (the host's own NFS services, say) with `error.AlreadyRegistered`; `diag` says which.

On macOS, the probe for a portmapper first wakes launchd's on-demand `rpcbind`.

## A portmapper of your own

`service.run` never serves a portmapper. For hosts without one, run `service.Portmapper` beside it, as `znfsd portmap` does in a process of its own: `bind` probes for a portmapper (failing with `error.PortmapperRunning` if one answers) and binds UDP and TCP; then, after anything that must come between, such as dropping root, `serve` serves `portmap.Server`'s table until canceled.

```zig
var table: libnfsd.portmap.Server = .init(gpa);
defer table.deinit();
var diag: libnfsd.service.Diagnostic = .{};
var pmap: libnfsd.service.Portmapper = try .bind(io, gpa, &table, .{ .binds = &binds }, &diag);
defer pmap.deinit(io);
try pmap.serve(io, gpa);
```

`service.PortmapConfig`:

| Field | Default | |
|---|---|---|
| `binds` | | addresses to listen on; ports are ignored |
| `port` | 111 | 0 picks one, and skips the probe |
| `probe_address` | `127.0.0.1:port` | where to look for a portmapper already running |
| `max_record` | 64 KiB | largest TCP record, which a full table's DUMP fits |
| `max_calls` | 16 | calls answered at once on one TCP connection |

The table takes SET and UNSET only from loopback, holds at most `portmap.Server.max_mappings` (1024), and maps the portmapper itself once bound.

## Adopted connections

To serve connections you accept yourself, over any stream socket (vsock, say, relayed from a host), skip `service.run` (no listeners or portmapper) and run `server.serveConnection` for each, in an `Io.Group` of your own:

```zig
const programs = [_]libnfsd.server.Program{
    mount.program(),
    nfs.program(),
};
var connections: std.Io.Group = .init;
defer connections.cancel(io);

// For each connection accepted:
const stream: std.Io.net.Stream = .{ .socket = .{
    .handle = fd,
    .address = .{ .ip4 = .unspecified(0) },
} };
connections.concurrent(io, libnfsd.server.serveConnection, .{
    io, gpa, &programs, stream, .{},
}) catch stream.close(io);
```

* **Programs:** each connection carries every program you pass, told apart by program number, so one port serves MOUNT and NFS (macOS: `mount_nfs -o vers=3,tcp,port=P,mountport=P,locallocks`).
* **Lifetime:** `serveConnection` serves until the peer closes the stream or the task is canceled, then closes it.
* **Trust:** AUTH_SYS credentials are taken as given, so whoever hands over the connection authorizes it.
* **Peer:** `stream.socket.address` stands for the peer in export rules, logs, the observer, and the pool's per-address caps. For other address families, give the unspecified address `0.0.0.0`, which counts in no address's caps, and export to `*`.
* **Caps:** adopted connections count in their pool's connection caps as accepted ones do; past one, `serveConnection` closes the stream unserved.
* **Options:** `server.ConnectionOptions` has `max_record`, `max_calls`, and `observer`, with `service.Config`'s defaults, and `write_timeout`, `record_timeout`, `idle_timeout`, and `pool` (see [Concurrency](#concurrency)).

The test "a connection the embedder accepted carries MOUNT and NFS" in [nfs.zig](nfs.zig) does this over a `socketpair`.

## Concurrency

* **Threads:** each UDP socket is served in a loop and each TCP connection concurrently, through the `Io` you supply (znfsd uses `std.Io.Threaded`). Every type here is safe to share among requests; the allocator must be thread-safe.
* **Calls per connection:** a TCP connection, accepted or adopted, answers up to `max_calls` calls at once, each in a task of its own, and replies as each finishes, so replies may go out of order, matched by XID. Without a task to spare, a call is answered before the next is read. Each call in flight holds a buffer for its record, grown as its bytes arrive (at most doubling them), and, once it's read, one for its reply, freed when it ends: as large as its program's `Program.reply_bound` says its results can be for the call (NFS: 1 KiB, plus READ's and READDIR's and READDIRPLUS's counts and READLINK's path; MOUNT: a few bytes, plus DUMP's mount records and EXPORT's export rules, all of them), else `max_record` bytes (record buffers of 4 KiB or less are kept); they come from a `server.Pool`, by default `Pool.process`, whose `max_bytes` (256 MiB) and `max_bytes_per_address` (64 MiB) calls wait on while some call not waiting holds bytes, so calls can't all wait on each other. Connections sharing a pool, accepted or adopted, count against its `max_connections` (1024), its `max_connections_per_address` (128), and half the soft descriptor limit, which embedders may raise with `std.process.raiseFileDescriptorLimit`; past any, they're closed unserved. Addresses count IPv6 by /64 and IPv4-mapped as IPv4; an unspecified one counts in no address's caps. A reply that takes over `write_timeout` (2 minutes) to write, as when the peer stops reading, closes the connection, as do `record_timeout` (30 s) without the next bytes of a record part read, or of a new connection's first, and `idle_timeout` (6 minutes) with no call in flight and no bytes arriving; these need an `Io` with timeouts on reads (`std.Io.Threaded` has them).

## Identity and access

* **One user:** every file access is the process's own; libnfsd never acts as a caller. Run it as the user who owns the exports; as root, it reaches everything (znfsd's `serve` refuses root).
* **UID lists:** each rule's `Options` say which client UIDs (AUTH_SYS) write, `writers`, and which read, `readers`, each an `exports.Uids`: `.all` or a `.list`. A writer reads too (`Options.mayRead`, `Options.mayWrite`). GIDs are ignored, and UID 0 is an ordinary UID.
* **Procedures:** `nfs.classOf` sorts them: NULL, GETATTR, ACCESS, FSINFO, FSSTAT, and PATHCONF answer any caller the host rule admits, as clients mount as root; LOOKUP, READ, READLINK, READDIR, and READDIRPLUS need a reader; the rest, which change files, and COMMIT, need a writer (`nfs.Class`). Other callers get ACCES, checked against the rule covering each handle, RENAME's and LINK's second included. MOUNT checks only host rules.
* **ACCESS:** READ, LOOKUP, and EXECUTE for readers, and MODIFY, EXTEND, and DELETE too for writers, each only as the process's own access to the file allows; nothing for other callers.
* **Owners:** shown as stored. New files and directories belong to the process's user, with the mode the client sent, whatever owner it asked for; SETATTR of an owner or group other than the file's answers PERM, and of its own changes nothing, so `cp -p` works where they match.
* **Owner override:** for writers, the process opens a regular file it owns whatever its mode, by briefly granting itself read and write, as the Linux kernel server lets an owner; readers go without, so their opens change no mode.
* **Kernel resolution:** on Linux, finding a file by its kernel handle needs `CAP_DAC_READ_SEARCH`, used when the process has it (a service manager can grant it alone, as systemd's `AmbientCapabilities=` does); without it, handles resolve by last-known path only.

## The export table

`exports.Table` holds `rules`, and the `groups` they name. A `Rule` is a canonical path, a `Client`, and `Options`:

* `Client.parse`: `host`, `*.domain`, an address or CIDR (IPv4-mapped peers, addresses, and CIDRs match as IPv4), `@GROUP`, or `*`. For a path, the most specific matching client's rule wins, whole: host, longest CIDR, longest domain, group, then `*`.
* `Options`: `writers` (default none: read-only) and `readers` (default `.all`). `Options.apply` parses `writers=…` and `readers=…`, each `*` or `UID[+UID …]` (`Uids.parse`), into an arena you pass.

Call `Table.check` on a table you build before serving it, and refuse it if it returns any `exports.Problem`, as znfsd does with its command line; serving doesn't check. It returns each, with a `message` naming the rule or group member at fault (`Problem.at`), and for a repeat the first (`Problem.first`): a rule path that isn't absolute, or exists but isn't canonical (`sys.canonical`), as a path reached through a link or `..` matches no request; a host or `*.domain` client, which nothing matches yet; a group among a group's members, which matching skips; and a second rule for one path and client (by `Client.format`'s form), of which the first wins. It stats each rule path that exists.

A path's export is the longest rule path holding it. Export roots are recognized by device and inode wherever a path is built (MNT, LOOKUP, READDIRPLUS, creation) and respelled as their rule spells them, so a case-insensitive file system can't reach a nested root under its parent's rules (`Table.rootAt`, `Table.respell`); RENAME and RMDIR of a root or a directory holding one, and RENAME or LINK onto a root's place, answer ACCES (`Table.holdsRoot`, `Table.takesRootsPlace`). The checks stat a rule path only when an entry's name could name its root, so they cost nothing in a table without nested exports.

Exports are always synchronous, cross mount points, skip subtree checks, and take AUTH_SYS only. Paths can't escape an export: every file is opened, stated, and has its link read without following symbolic links in any component.

To change exports while serving, build a new table and call `setTable` on `Mount` and `Nfs`. Keep the old table alive: requests already running may still read it. znfsd takes its exports from its command line, so never does.

## Persistence hooks

Without a hook, mount records are forgotten when the server restarts, as RFC 1813 lets them be; file handles outlive restarts through the kernel, needing no hook. A hook is a pointer and functions, set as a field before serving. It can't fail: log and carry on.

| Hook | Field | Calls |
|---|---|---|
| `mount.Store` | `Mount.store` | `mounted`, `unmounted`, and `unmountedAll`; at start, `Mount.restore` re-adds records without storing them again |

File handles are 64 bytes: format version, export ID (`exports.exportId`, a hash of the export path), file-system ID (from the file system's UUID where it has one, else the device number; `volumes.Volumes`), inode, generation (on Linux, a hash of the birth time, as `statx` reports no generation; none on macOS), and on Linux the kernel's own handle (`name_to_handle_at`). A handle resolves through its export: to its file's last-known path, kept in memory (bounded: two generations of 65536 paths and 16 MiB), while the file there is still the handle's; to the export root it names; else to where the kernel finds the file (`open_by_handle_at` on Linux, which needs `CAP_DAC_READ_SEARCH`; `fsgetpath` on macOS), if that lies in the export. Otherwise it's stale. MNT, LOOKUP, READDIRPLUS, and creation record paths, and renames move them. Fileids are inodes on the export root's own file system; elsewhere, inodes with the file system's ID folded in, since clients see one device per mount.

## Other transports

`server.dispatch(programs, ctx, message, out)` answers one RPC message, writing into `out`, or returns null when none is due; `out` must hold `server.max_status_reply` bytes, and `server.replyRoom(programs, message, max_record)` says how much the whole reply can need; `rpc.record` frames TCP records. These serve RPC over anything, or test without sockets. `server.serveUdp` and `server.serveTcp` serve one bound socket or listener, as `service.run` does for each, without a portmapper.

A program of your own is a `server.Program`: its number, lowest and highest versions, a pointer, and `handle`, which writes a successful call's results or returns another status. Give it a `reply_bound`, the most bytes of results a call can produce, so TCP calls hold no more than that from the pool; without one, each holds `max_record`. Give it a `failure`, naming the failing status of its own a successful call's results carry, so observers count it as an error.

## Modules

| Module | Holds |
| --- | --- |
| `service` | `run`, `Config`, `Registration`, `Ports`, `Diagnostic`: listening, registering, serving; `Portmapper` and `PortmapConfig`: a portmapper of your own |
| `server` | `Program`, `dispatch`, `serveUdp`, `serveTcp`, `serveConnection`, `ConnectionOptions`, `Pool`, `Observer` |
| `exports` | `Table`, `Rule`, `Client`, `Cidr`, `Options`, `Uids`, `exportId`: the export table and its matching |
| `mount` | `Mount` (MOUNT v1–3; MNT in v3 only), `Store`, `Record` |
| `nfs` | `Nfs` (NFS v3), `Class` and `classOf`, `Status`, and protocol constants |
| `files` | `Files`, the path cache and handle resolution, `Key`, and `Entry` |
| `volumes` | `Volumes`: file systems' stable IDs, and where to find files on them by handle |
| `fh` | `Handle`: encoding and decoding file handles |
| `quota` | `Limits`, and `peerOf`, how addresses count against them |
| `portmap` | portmapper v2: `Server`, the table and its program, and `Client`, for probing and registering |
| `rpc`, `xdr` | ONC RPC messages, AUTH_SYS, record marking, and XDR |
| `sys` | the file-system calls, the owner override, and `canonical` |
| `uncancelable` | `Allocator` and `groupConcurrent`: allocating and starting tasks with cancelation blocked, as a task canceled to stop must in Zig 0.17.1, whose `DebugAllocator` can swallow a cancelation; `Swallowing`, an allocator that does, for tests |

Everything public is reachable, but the types, calls, and fields this guide names are the ones meant for embedders; the rest serve the protocols and tests, and may change. A test in [root.zig](root.zig) ("everything the guide names exists, and the guide names nothing else") lists each name the guide gives, failing when one is renamed or removed, or when the guide names one it doesn't list. A root re-exporting only these, with the rest under `libnfsd.internal`, is planned for before libnfsd's first tagged release.

## Limits

* Reads and writes: up to 1 MiB. UNSTABLE writes reach storage at COMMIT, others before the reply; pass `Nfs.init` a verifier that changes at each start, as `nfs.startVerifier` makes, so clients resend what a restart lost.
* UDP replies: 65,535 bytes, so large reads need TCP.
* Mount records: 256 per client address and 16384 in all, the last 2048 for addresses with under 16 (`Mount.limits`, a `quota.Limits`, which counts IPv6 addresses by /64 and an unspecified one in no address's limit; also each IPv6 /48, `quota.Site`, as `quota.site_share` (4) addresses, the reserve included, `Limits.admitsHeld`; and keeps the last of its total, `reserve`, for addresses holding fewer than `reserve_each`, so a few addresses can't shut out the rest). Past them, MNT of a path not yet recorded answers SERVERFAULT, and `Mount.restore` is exempt. Set the field before serving to change it.

## Not yet

* **Host-name matching:** `host` and `*.domain` clients match only a caller's name, which nothing resolves yet (planned: forward-confirmed reverse DNS, cached), so such rules match no one. Use addresses or CIDRs.
* NFS v4, and file-system backends other than the local one; see [DEVELOPMENT.md](../../DEVELOPMENT.md).

## Testing

`zig build test` runs libnfsd's unit and loopback tests; [fuzz.zig](fuzz.zig) fuzzes record marking, connections, dispatch, replies to the server's own calls, and Linux's mount points. See [DEVELOPMENT.md](../../DEVELOPMENT.md).
