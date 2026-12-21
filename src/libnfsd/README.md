# libnfsd

libnfsd is an embeddable NFS v3 server in Zig 0.17, with MOUNT, and a portmapper for hosts without one. [znfsd](../znfsd) is built on it. This guide is for embedding it; [ARCHITECTURE.md](../../ARCHITECTURE.md) covers how it works inside.

## Contract

What an embedder must supply, and may rely on:

* **What you supply:** an `std.Io`, a thread-safe allocator, and an export table. libnfsd stores nothing on disk and serves no locking (NLM or NSM), so clients lock locally.
* **The `Io`:** everything that waits goes through it: each UDP socket is served in a loop, and each TCP connection concurrently, as tasks. Timeouts need an `Io` with timeouts on reads, as `std.Io.Threaded` has (znfsd uses it). Every type here is safe to share among requests.
* **Cancelation:** a service serves until its task is canceled. A task canceled to stop starts others through `groupConcurrent`, which blocks cancelation while `std.Io` allocates the task, as `DebugAllocator` can swallow a cancelation ([ARCHITECTURE.md](../../ARCHITECTURE.md) §11).
* **Nothing shared by default:** `writers` and `readers` default to empty, so a rule shares nothing until you say who may read or write.
* **UIDs only:** libnfsd takes UIDs only, having no user database; resolving user names is the embedder's job, as znfsd does at start.
* **The process's own access:** every file access is the process's own: libnfsd never acts as the client's user.
* **Stable names:** only what this guide names is meant for embedders; a test in [root.zig](root.zig), "everything the guide names exists, and the guide names nothing else", lists each name given here and fails when one is renamed or removed, or when the guide names one it doesn't list. Everything else is internal ([What's internal](#whats-internal)).

## Using it

### Adding it

Add this repository as a dependency in `build.zig.zon` (a URL with a hash, or a `.path`), then import the `libnfsd` module, which links libc:

```zig
const znfsd = b.dependency("znfsd", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport(
    "libnfsd",
    znfsd.module("libnfsd"),
);
```

Hosts are recent Linux and macOS.

### A minimal server

One export to one subnet, written, and so read, by client UID 1000 alone:

```zig
const std = @import("std");
const libnfsd = @import("libnfsd");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    // Export paths must be canonical.
    var buf: [libnfsd.sys.max_path]u8 = undefined;
    var path: []const u8 = undefined;
    if (libnfsd.sys.canonical(
        "/srv/share",
        &buf,
        &path,
    ) != .SUCCESS) return error.NoSuchExport;

    const rules = [_]libnfsd.exports.Rule{.{
        .path = path,
        .client = try .parse("192.168.1.0/24"),
        .options = .{ .writers = .{ .list = &.{1000} } },
    }};
    const table: libnfsd.exports.Table = .{
        .rules = &rules,
    };
    // Serving doesn't check it: refuse one with problems.
    if ((try table.check(init.arena.allocator())).len > 0)
        return error.BadExports;

    var files: libnfsd.files.Files = .init(gpa);
    defer files.deinit();
    var mount: libnfsd.mount.Mount =
        .init(gpa, &table, &files);
    defer mount.deinit();
    // A write verifier that differs at each start.
    const verifier = libnfsd.nfs.startVerifier(io);
    var nfs: libnfsd.nfs.Nfs =
        .init(gpa, &table, &files, verifier);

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

`service.run` listens over TCP alone at each address, registers with the portmapper for TCP, and serves until its task is canceled, then unregisters. Start it with `io.concurrent` to do other work alongside, as znfsd does. The test "the guide's minimal server binds and serves until canceled" in [root.zig](root.zig) compiles and runs this example, on loopback with ports the OS picks; change both together.

The pieces:

* **`Files`:** the cache of files' last-known paths, shared by `Mount` and `Nfs`.
* **`Mount`:** MOUNT version 3, and versions 1 and 2 for all but MNT, other versions answering PROG_MISMATCH; `mount.program` is its RPC program.
* **`Nfs`:** NFS v3; `nfs.program` is its RPC program. Give `Nfs.init` a verifier that changes at each start, as `nfs.startVerifier` makes, so clients resend UNSTABLE writes a restart may have lost.
* **`Registration`:** pairs a program with the port it's served on: `mount.program` with `.mount`, and `nfs.program` with `.nfs`.

### Exports and UID lists

An `exports.Table` holds `rules`. Each `Rule` is a canonical path, a `Client`, and `Options`.

* **`Client.parse`:** a CIDR, an address (a /32 or /128 `Cidr`), or `*`, which covers every address but the host's own; an IPv4-mapped address matches as IPv4.
* **The host's own:** loopback, the address a connection reached, and the host's interfaces' (a link-local one only on its interface), read at the first connection and again on a miss, at most once a second; libnfsd tells for each connection and datagram it serves, so a rule admits the host's own processes only by naming the address they call from, or a CIDR holding it.
* **Matching:** a path's export is the longest rule path holding it. Of that path's rules, the most specific matching client's wins, whole: the longest `Cidr`, then `*`. It then takes the call only from a reserved source port (below 1024), unless its `insecure` is set, so on Linux clients, only root can claim UIDs.
* **`Options`:** `writers` and `readers`, each an `exports.Uids`, `.all` or a `.list` of client UIDs (AUTH_SYS), perhaps empty (`Uids.none`), the default ([Contract](#contract)), and `insecure`, false by default (Matching, above). A writer reads too (`Options.mayRead`, `Options.mayWrite`). GIDs are ignored, and UID 0 is an ordinary UID. `setid`, false by default, keeps set-UID and set-GID in modes clients set (`Options.clientMode`), which are otherwise cleared.
* **Parsing:** `Options.apply` parses one `writers=…`, `readers=…`, `setid`, or `insecure` word, the lists each nothing (none) or `ID[+ID …]` (`Uids.parse`), into an arena you pass; a word repeating a list adds to the first given (`Options.given`), which replaces any default you set. An ID `*` means all UIDs, whatever else is listed (`*+501` is `.all`); one of digits only is a UID; any other is a user name, which libnfsd leaves to you: pass a `Uids.Names` whose `lookup` returns a name's UID, or null for none (`error.UnknownUser`), or pass null to take UIDs only (a name is `error.BadUids`). znfsd's default writer, its own user, and its `getpwnam` lookups are its own, not libnfsd's.

Who may call what, as `nfs.classOf` sorts procedures into an `nfs.Class`:

* **Credentials:** AUTH_SYS's UID, or for AUTH_NONE (an empty body; else AUTH_BADCRED), `nfs.anonymous_id`, 65534, as Linux's nfsd takes it as its anonymous user. Other flavors are AUTH_TOOWEAK.
* **Any caller the host rule admits:** NULL, GETATTR, ACCESS, FSINFO, FSSTAT, and PATHCONF, as clients mount as root.
* **Readers:** LOOKUP, READ, READLINK, READDIR, and READDIRPLUS.
* **Writers:** everything that changes files, and COMMIT.
* **Others:** ACCES, checked against the rule covering each handle, RENAME's and LINK's second one included. MOUNT checks only host rules.
* **ACCESS:** READ, LOOKUP, and EXECUTE for readers, and MODIFY, EXTEND, and DELETE too for writers, each as far as the process's own access to the file allows.

Files as the process sees them:

* **One user:** run the process as the exports' owner. As root, every writer reaches everything in the exports with root's access; `Config.after_bind` runs once every port is bound and registered, before anything is served, the place to drop root.
* **Owners:** shown as stored. New files and directories belong to the process's user, with the mode the client sent, less set-UID and set-GID unless the rule's `setid` keeps them. SETATTR of an owner or group other than the file's goes to the OS (`fchownat`, following no link), answering PERM where it refuses, so a root process gives files away and another changes a group only to one of its own; the file's own changes nothing, so `cp -p` works where they match.
* **Owner override:** for writers, the process opens a regular file it owns whatever its mode, briefly granting itself read and write, as Linux's kernel server lets an owner, through the file itself rather than its name.
* **Confinement:** every file is opened, stated, and has its link read without following symbolic links in any component, so no path leaves its export.
* **Fixed options:** exports are always synchronous, stay on the file system their root is on (no crossmnt), skip subtree checks, and take AUTH_SYS, and AUTH_NONE as UID 65534.

Export roots are recognized by device and inode and respelled as their rules spell them (`Table.rootAt`, `Table.respell`), so a case-insensitive file system can't reach a nested root under its parent's rules; LOOKUP and READDIRPLUS reach a nested root only under its own rule, and a handle's export's rule is checked before the handle is resolved. RENAME and RMDIR of a root or a directory holding one, and RENAME, LINK, CREATE, MKDIR, SYMLINK, or MKNOD onto a root's place, answer ACCES (`Table.holdsRoot`, `Table.takesRootsPlace`), as does RENAME onto the place of a directory on the way to a missing root, or of one holding a root (`Table.takesRootsPath`). These checks stat a rule path only when a name could name its root, so a table without nested exports pays nothing.

To change exports while serving, build a new table and call `setTable` on `Mount` and `Nfs`. Keep the old table alive, as requests already running may still read it; MNT, UMNT, and EXPORT each answer from one table.

### Checking a table

Serving doesn't check the table. Call `Table.check` on one you build, and refuse to serve it if it returns any `exports.Problem`, as znfsd does with its command line. Each problem has a `message` naming the rule at fault (`Problem.at`, its index in `rules`), and for a repeat, the first of its kind (`Problem.first`). It finds:

* **A relative path:** a rule path that isn't absolute.
* **A path that isn't canonical:** one that exists but isn't as `sys.canonical` spells it, reaching a link, `.`, or `..`, so no request matches it.
* **A repeated rule:** a second rule for one path and client, compared in `Client.format`'s form with host bits cleared; matching takes only the first.

`Table.check` stats each rule path that exists.

### Adopted connections

To serve connections you accept yourself, over any stream socket (vsock relayed from a host, say), skip `service.run` and run `server.serveConnection` on each, in an `Io.Group` of your own:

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
libnfsd.uncancelable.groupConcurrent(
    &connections,
    io,
    libnfsd.server.serveConnection,
    .{ io, gpa, &programs, stream, .{} },
) catch stream.close(io);
```

* **Programs:** each connection carries every program you pass, told apart by program number, so one port serves MOUNT and NFS (on macOS, `mount_nfs -o vers=3,tcp,port=P,mountport=P,locallocks`).
* **Lifetime:** `serveConnection` serves until the peer closes the stream or the task is canceled, then closes it.
* **Trust:** AUTH_SYS credentials are taken as given, so whoever hands over the connection vouches for it.
* **Peer:** `stream.socket.address` stands for the peer in export rules (its port in their reserved-port check), logs, the observer, and the pool's per-address caps; it's the host's own, outside `*`, if it's loopback, the stream's local address, or an interface's. For other address families, give the unspecified address `0.0.0.0`, port 0, which counts in no address's caps and as a reserved port, and isn't the host's, and export to `*`.
* **Caps:** adopted connections count in their pool's caps as accepted ones do; past one, `serveConnection` closes the stream unserved.
* **Options:** `server.ConnectionOptions` has `max_record`, `max_calls`, and `observer`, with `service.Config`'s defaults, and `write_timeout`, `record_timeout`, `idle_timeout`, and `pool` (see [Limits](#limits)).
* **Starting tasks:** through `groupConcurrent`, as the [Contract](#contract) says.

The test "a connection the embedder accepted carries MOUNT and NFS" in [nfs.zig](nfs.zig) does this over a `socketpair`.

### Services

`service.Config`:

| Field | Default | |
| --- | --- | --- |
| `binds` | | addresses to listen on; their ports are ignored |
| `ports` | nfs 2049, mount 20048 | a `Ports`, per service |
| `portmap` | `.auto` | `.auto` registers with the portmapper, failing with `error.NoPortmapper` if none answers; `.optional` registers if one answers, else tells `unregistered` and serves unregistered, as znfsd does; `.off` doesn't register |
| `unregistered` | | a `service.Notice`, told why `.optional` serves unregistered, before serving |
| `portmap_address` | `127.0.0.1:111` | where to find the portmapper |
| `max_record` | 1 MiB + 4 KiB | largest TCP record |
| `max_calls` | 16 | calls answered at once on one TCP connection |
| `after_bind` | | runs once every port is bound and registered, before any request, as for saying it's ready; return false, with `diag` set, to stop |
| `observer` | | a `server.Observer`, told of every call answered |

* **Errors:** a taken port fails with `error.PortInUse`, and a program another server registered (the host's own NFS services, say) with `error.AlreadyRegistered`; the `Diagnostic` says which. However `run` or `Portmapper`'s `bind` fails, out of memory included, it first closes every socket it bound, so a failed start holds no port and can be retried.
* **Waking `rpcbind`:** on macOS, the probe for a portmapper first wakes launchd's on-demand `rpcbind`.
* **Observing:** an `Observer` gets a `server.Observed` for each call: peer, protocol, program, version, procedure, RPC outcome, the program's own failing status in a successful reply (NFS's, and MNT's), result bytes, and time. It runs in the call's task, so keep it quick.

#### A portmapper of your own

`service.run` never serves a portmapper. For hosts without one, run a `service.Portmapper`, as `znfsd portmap` does in a process of its own. `bind` probes for a portmapper, failing with `error.PortmapperRunning` if one answers, and binds UDP and TCP; after anything that must come between, such as dropping root, `serve` serves a `portmap.Server` table until canceled:

```zig
var table: libnfsd.portmap.Server = .init(gpa);
defer table.deinit();
var diag: libnfsd.service.Diagnostic = .{};
var pmap: libnfsd.service.Portmapper = try .bind(
    io,
    gpa,
    &table,
    .{ .binds = &binds },
    &diag,
);
defer pmap.deinit(io);
try pmap.serve(io, gpa);
```

`service.PortmapConfig`:

| Field | Default | |
| --- | --- | --- |
| `binds` | | addresses to listen on; their ports are ignored |
| `port` | 111 | 0 picks one, and skips the probe |
| `probe_address` | `127.0.0.1:port` | where to look for a portmapper already running |
| `max_record` | 64 KiB | largest TCP record, which a full table's DUMP fits |
| `max_calls` | 16 | calls answered at once on one TCP connection |

The table takes SET and UNSET only from loopback, holds at most `portmap.Server.max_mappings` (1024), and maps the portmapper itself once bound.

#### Other transports and programs

* **One message:** `server.dispatch(programs, ctx, message, out)` answers one RPC message into `out`, or returns null when no reply is due. A `server.Context` names the caller; set its `local` when the caller is the host itself, from an address other than loopback, so `*` leaves it out. `out` must hold `server.max_status_reply` bytes, and `server.replyRoom(programs, message, max_record)` says how much the whole reply can need. `rpc.record` frames TCP records. These serve RPC over anything, or test without sockets.
* **One socket:** `server.serveUdp` and `server.serveTcp` serve one bound socket or listener without a portmapper, as `service.run` does each of its TCP listeners.
* **Programs of your own:** a `server.Program` is its number, lowest and highest versions, a pointer, and `handle`, which writes a successful call's results or returns another status. Give it a `reply_bound`, the most bytes of results a call can produce, so TCP calls hold no more than that from the pool; without one, each holds `max_record`. Give it a `failure`, naming the failing status of its own that a successful reply carries, so observers count it as an error.

### Mount records

Mount records live in memory, and are forgotten when the process ends, as RFC 1813 lets them be; file handles need nothing kept. To keep the records across restarts, set `Mount.store` before serving to a `mount.Store`: a pointer and the functions `mounted`, `unmounted`, and `unmountedAll`. They can't fail, so log and carry on. At start, `Mount.restore` re-adds each `Record` without storing it again, exempt from the limits.

## API

The names this guide gives, by module:

| Module | Holds |
| --- | --- |
| `service` | `run`, `Config`, `Registration`, `Ports`, and `Diagnostic`; `Portmapper` and `PortmapConfig` |
| `server` | `Program`, `dispatch` and `Context`, `serveUdp`, `serveTcp`, `serveConnection`, `ConnectionOptions`, `Pool`, and `Observer` |
| `exports` | `Table`, `Rule`, `Client`, `Cidr`, `Options`, `Uids`, and `exportId` |
| `mount` | `Mount`, `Store`, and `Record` |
| `nfs` | `Nfs`, `Class` and `classOf`, `Status`, and the protocol's constants |
| `files` | `Files`, the path cache and handle resolution, with `Key` and `Entry` |
| `volumes` | `Volumes`: file systems' stable IDs, and finding files on them by handle |
| `fh` | `Handle`: encoding and decoding file handles |
| `quota` | `Limits`, and `peerOf`, how addresses count against them |
| `portmap` | portmapper version 2: `Server`, the table and its program, and a client for probing and registering |
| `rpc`, `xdr` | ONC RPC messages, AUTH_SYS, record marking, and XDR |
| `sys` | the file-system calls, the owner override, and `canonical` |
| `uncancelable` | `Allocator` and `groupConcurrent`, which allocate and start tasks with cancelation blocked; `Swallowing`, an allocator that swallows a cancelation, for tests |

## File handles

File handles are 64 bytes, a `Handle`: format version, export ID (`exports.exportId`, a hash of the export path), file-system ID, inode, generation, and on Linux the kernel's own handle (`name_to_handle_at`).

* **File-system ID:** from the file system's UUID where it has one, else the device number (`volumes.Volumes`), so handles survive reboots that renumber devices.
* **Generation:** on Linux, a hash of the birth time, as `statx` reports no generation; none on macOS.
* **Resolution:** through the handle's export, to its file's last-known path while the file there is still the handle's; to the export root it names; else to where the kernel finds the file, if that lies in the export (`open_by_handle_at` on Linux, `fsgetpath` on macOS). Otherwise it's stale.
* **Last-known paths:** recorded by MNT, LOOKUP, READDIRPLUS, and creation, moved by renames, and kept in memory, bounded at two generations of 65536 paths and 16 MiB each.
* **Kernel resolution on Linux:** needs `CAP_DAC_READ_SEARCH`, used when the process has it (systemd's `AmbientCapabilities=` grants it alone); without it, handles resolve by last-known path only. `Files.init` lowers it from the calling thread's effective set, keeping it permitted, and each lookup by kernel handle raises it in its thread for that call alone, so no other access reads past modes; capabilities are per thread on Linux and threads inherit their maker's, so make `Files` before starting threads, or threads made earlier keep it effective until their first lookup by kernel handle.
* **Fileids:** inode numbers, as every file of an export is on its root's file system; a mount point of another inside it is refused (ACCES) unless it's an export's root itself.

## Limits

* **Transfers:** reads and writes up to 1 MiB. UNSTABLE writes reach storage at COMMIT, others before the reply.
* **UDP:** `service.run` serves NFS and MOUNT over TCP alone, as over UDP a forged source would make their large replies a flood's amplifier; `server.serveUdp` serves any program over a socket of yours, replies up to 65535 bytes, one call at a time per socket.
* **Calls per connection:** a TCP connection, accepted or adopted, answers up to `max_calls` calls at once, each in a task of its own, replying as each finishes, matched by XID. Without a task to spare, a call is answered before the next is read.
* **Buffers:** each call in flight holds a buffer for its record, grown as its bytes arrive, and then one for its reply: as large as its program's `Program.reply_bound` allows (NFS: 1 KiB, plus READ's, READDIR's, and READDIRPLUS's counts and READLINK's path; MOUNT: a few bytes, plus DUMP's records and EXPORT's rules), else `max_record`.
* **The pool:** buffers come from a `server.Pool`, by default `Pool.process`, whose `max_bytes` (256 MiB) and `max_bytes_per_address` (64 MiB) calls wait on while some call that isn't waiting holds bytes, so calls can't all wait on each other.
* **Connections:** connections sharing a pool count against its `max_connections` (1024), its `max_connections_per_address` (128), and half the soft descriptor limit, which an embedder may raise with `std.process.raiseFileDescriptorLimit`; past any, they're closed unserved.
* **Timeouts:** a connection closes when a reply takes over `write_timeout` (2 minutes) to write, a record part or a new connection's first waits over `record_timeout` (30 s) for its next bytes, or after `idle_timeout` (6 minutes) with no call in flight and no bytes arriving.
* **Addresses:** counted IPv6 by /64 and IPv4-mapped as IPv4 (`peerOf`); an unspecified address counts in no address's caps.
* **Mount records:** 256 per address and 16384 in all (`Mount.limits`, a `quota.Limits`), keeping the last 2048 (`reserve`) for addresses holding fewer than 16 (`reserve_each`), so a few addresses can't shut out the rest. Each IPv6 /48 (`quota.Site`) holds at most `quota.site_share` (4) addresses' worth, the reserve included (`Limits.admitsHeld`). Past them, MNT of a path not yet recorded answers SERVERFAULT. Set the field before serving to change it.

## What's internal

Everything public is reachable, but what this guide doesn't name serves the protocols and tests, and may change. A root re-exporting only the guide's names, with the rest under `libnfsd.internal`, is planned before libnfsd's first tagged release.

## Not yet

* **Later:** NFS v4, and file-system backends other than the local one; see [DEVELOPMENT.md](../../DEVELOPMENT.md).

## Testing

`zig build test` runs libnfsd's unit and loopback tests; [fuzz.zig](fuzz.zig) fuzzes record marking, connections, dispatch, and replies to the server's own calls. See [DEVELOPMENT.md](../../DEVELOPMENT.md).
