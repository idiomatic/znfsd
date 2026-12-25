# libnfsd

libnfsd is an embeddable NFS v3 and MOUNT server in Zig 0.17, with a portmapper; [znfsd](../znfsd) is built on it. [ARCHITECTURE.md](../../ARCHITECTURE.md) covers the inside.

## Contract

* **You supply:** an `std.Io`, a thread-safe allocator, and an export table. libnfsd stores nothing on disk and serves no locking (NLM or NSM), so clients lock locally.
* **The `Io`:** everything that waits goes through it, each TCP connection a concurrent task; timeouts need reads with timeouts, as `std.Io.Threaded` has. Every type is safe to share among requests.
* **Cancelation:** services serve until canceled; start tasks through `groupConcurrent`, which blocks cancelation while `std.Io` allocates, as `DebugAllocator` can swallow one (§11).
* **Nothing shared by default:** `writers` and `readers` default to empty.
* **UIDs only:** libnfsd resolves no user names, and accesses files as the process, never as the client's user.
* **Stable names:** only what this guide names is for embedders; [root.zig](root.zig)'s test "everything the guide names exists, and the guide names nothing else" fails when one is renamed or removed, or the guide names one it doesn't list ([What's internal](#whats-internal)).

## Using it

### Adding it

Add this repository to `build.zig.zon` and import the `libnfsd` module, which links libc, for recent Linux and macOS:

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

### A minimal server

One export to one subnet, written, and so read, by client UID 1000 alone. The test "the guide's minimal server binds and serves until canceled" in [root.zig](root.zig) runs it on loopback with ports the OS picks; change both together.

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

`service.run` listens over TCP at each address, registers, serves until canceled, and unregisters; start it with `io.concurrent` to work alongside.

* **`Files`:** files' last-known paths, shared by `Mount` and `Nfs`.
* **`Mount`:** MOUNT version 3, and 1 and 2 for all but MNT; other versions answer PROG_MISMATCH. `mount.program` is its RPC program.
* **`Nfs`:** NFS v3, program `nfs.program`. `Nfs.init` takes a verifier that changes at each start (`nfs.startVerifier`), so clients resend UNSTABLE writes a restart may have lost.
* **`Registration`:** pairs `mount.program` with `.mount`, and `nfs.program` with `.nfs`.

### Exports and UID lists

An `exports.Table` holds `rules`, each `Rule` a canonical path, a `Client`, and `Options`.

* **`Client.parse`:** a CIDR, an address (a /32 or /128 `Cidr`), or `*`, every address but the host's own; IPv4-mapped addresses match as IPv4.
* **The host's own:** loopback, the address a connection reached, and the interfaces' (re-read on a miss, at most once a second); a rule admits the host's processes only by naming their address or a CIDR holding it.
* **Matching:** the longest rule path holding a path wins, then its most specific matching client (longest `Cidr`, then `*`), whole; it takes calls only from ports below 1024 unless `insecure`.
* **`Options`:** `writers` and `readers`, each an `exports.Uids` (`.all`, or a `.list`, default `Uids.none`), writers reading too (`Options.mayRead`, `Options.mayWrite`), UID 0 ordinary, GIDs ignored; `insecure`; and `setid`, keeping set-ID bits in modes clients set (`Options.clientMode`).
* **Parsing:** `Options.apply` parses one `writers=…`, `readers=…`, `setid`, or `insecure` word into your arena (lists by `Uids.parse`); a repeated list adds to the first (`Options.given`), replacing your default.
* **IDs:** `*` anywhere means `.all`; digits are a UID; names go to your `Uids.Names` `lookup` (null: `error.UnknownUser`; no `lookup`: `error.BadUids`).

Who may call what (`nfs.classOf`, into an `nfs.Class`):

* **Credentials:** AUTH_SYS's UID; AUTH_NONE (empty body, else AUTH_BADCRED) as `nfs.anonymous_id`, 65534, Linux nfsd's anonymous user; other flavors AUTH_TOOWEAK.
* **Any admitted caller:** NULL, GETATTR, ACCESS, FSINFO, FSSTAT, and PATHCONF, as clients mount as root.
* **Readers:** LOOKUP, READ, READLINK, READDIR, and READDIRPLUS.
* **Writers:** everything that changes files, and COMMIT.
* **Others:** ACCES, checked per handle, RENAME's and LINK's second too; MOUNT checks host rules only.
* **ACCESS:** READ, LOOKUP, and EXECUTE for readers, plus MODIFY, EXTEND, and DELETE for writers, as the process's access allows.

Files as the process sees them:

* **One user:** run as the exports' owner; as root, writers have root's access, so drop it in `Config.after_bind`.
* **Owners:** shown as stored; new files are the process's. SETATTR to another owner or group goes to `fchownat`, PERM where refused; the file's own changes nothing, so `cp -p` works.
* **Owner override:** writers can open a regular file the process owns whatever its mode, as Linux's kernel server lets owners.
* **Confinement:** no symbolic link is followed, so no path leaves its export.
* **Fixed options:** synchronous, no crossmnt, no subtree checks.
* **Nested roots:** found by device and inode and respelled as their rules spell them (`Table.rootAt`, `Table.respell`), reached only under their own rules.
* **Root protection:** moving, removing, or replacing a root, a directory holding one, or one on the way to a missing one answers ACCES (`Table.holdsRoot`, `Table.takesRootsPlace`, `Table.takesRootsPath`), costing nothing without nested exports.
* **Changing exports:** call `setTable` on `Mount` and `Nfs`, keeping the old table alive for running requests; MNT, UMNT, and EXPORT each read one table.

### Checking a table

Refuse a table whose `Table.check` returns any `exports.Problem`, each with a `message`, its rule's index (`Problem.at`), and a repeat's first (`Problem.first`):

* **Relative:** a rule path that isn't absolute.
* **Not canonical:** an existing path not as `sys.canonical` spells it, which no request matches.
* **Repeated:** a second rule for one path and client (as `Client.format` writes it); matching takes the first.

### Adopted connections

To serve stream sockets you accept (vsock, say), run `server.serveConnection` on each in an `Io.Group`, as [nfs.zig](nfs.zig)'s test "a connection the embedder accepted carries MOUNT and NFS" does over a `socketpair`.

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

* **Programs:** told apart by number, so one port serves MOUNT and NFS (macOS: `mount_nfs -o vers=3,tcp,port=P,mountport=P,locallocks`).
* **Lifetime:** until the peer closes or the task is canceled; it closes the stream.
* **Trust:** whoever hands over the connection vouches for its AUTH_SYS credentials.
* **Peer:** `stream.socket.address` stands for the peer in rules (its port too), logs, the observer, and caps. For other families, give `0.0.0.0` port 0, which counts in no caps, as a reserved port, and not as the host's, and export to `*`.
* **Caps:** they count in their pool's caps, past which the stream closes unserved.
* **Options:** `server.ConnectionOptions`: `max_record`, `max_calls`, and `observer`, defaulting as `service.Config`; `write_timeout`, `record_timeout`, `idle_timeout`, and `pool` ([Limits](#limits)).

### Services

`service.Config`:

| Field | Default | |
| --- | --- | --- |
| `binds` | | addresses to listen on; ports ignored |
| `ports` | nfs 2049, mount 20048 | a `Ports`, per service |
| `portmap` | `.auto` | `.auto` registers, else `error.NoPortmapper`; `.optional` registers if one answers, else tells `unregistered` and serves unregistered (znfsd's); `.off` doesn't |
| `unregistered` | | a `service.Notice`, told why `.optional` serves unregistered |
| `portmap_address` | `127.0.0.1:111` | the portmapper |
| `max_record` | 1 MiB + 4 KiB | largest TCP record |
| `max_calls` | 16 | calls at once per TCP connection |
| `after_bind` | | runs once every port is bound and registered, before any request; return false, with `diag` set, to stop |
| `observer` | | a `server.Observer`, told of every call answered |

* **Errors:** a taken port is `error.PortInUse`, a program another server registered `error.AlreadyRegistered`, explained in the `Diagnostic`; a failed `run` or `Portmapper`'s `bind` holds no port.
* **Waking `rpcbind`:** on macOS, the probe wakes launchd's `rpcbind`.
* **Observing:** a `server.Observed` per call (peer, program, procedure, outcome, result bytes, and time), in the call's task, so keep it quick.

#### A portmapper of your own

For hosts without a portmapper, run a `service.Portmapper`, as `znfsd portmap` does: `bind` binds UDP and TCP (`error.PortmapperRunning` if one answers); then, after dropping root, say, `serve` serves a `portmap.Server` until canceled:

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
| `binds` | | addresses to listen on; ports ignored |
| `port` | 111 | 0 picks one and skips the probe |
| `probe_address` | `127.0.0.1:port` | where to probe for a running portmapper |
| `max_record` | 64 KiB | largest TCP record; a full table's DUMP fits |
| `max_calls` | 16 | calls at once per TCP connection |

The table takes SET and UNSET only from loopback and holds `portmap.Server.max_mappings` (1024).

#### Other transports and programs

* **One message:** `server.dispatch(programs, ctx, message, out)` answers one RPC message into `out`, or null for no reply; set the `server.Context`'s `local` for the host's own non-loopback addresses.
* **Reply room:** `out` holds `server.max_status_reply` bytes, and `server.replyRoom(programs, message, max_record)` a whole reply's; `rpc.record` frames TCP records.
* **One socket:** `server.serveUdp` and `server.serveTcp` serve one bound socket or listener, without a portmapper.
* **Your own programs:** a `server.Program` is its number, versions, a pointer, and `handle`, which writes results or returns a status; `reply_bound`, its most result bytes, caps what calls hold (else `max_record`); `failure` names its error status, for observers.

### Mount records

Mount records live in memory. To keep them, set `Mount.store` to a `mount.Store` (a pointer and infallible `mounted`, `unmounted`, and `unmountedAll`); at start, `Mount.restore` re-adds each `Record`, exempt from limits.

## API

| Module | Holds |
| --- | --- |
| `service` | `run`, `Config`, `Registration`, `Ports`, and `Diagnostic`; `Portmapper` and `PortmapConfig` |
| `server` | `Program`, `dispatch` and `Context`, `serveUdp`, `serveTcp`, `serveConnection`, `ConnectionOptions`, `Pool`, and `Observer` |
| `exports` | `Table`, `Rule`, `Client`, `Cidr`, `Options`, `Uids`, and `exportId` |
| `mount` | `Mount`, `Store`, and `Record` |
| `nfs` | `Nfs`, `Class` and `classOf`, `Status`, and constants |
| `files` | `Files`, resolving handles, with `Key` and `Entry` |
| `volumes` | `Volumes`: file systems' IDs, and kernel handles |
| `fh` | `Handle` |
| `quota` | `Limits`, and `peerOf`, how addresses count |
| `portmap` | portmapper v2: `Server`, and a client |
| `rpc`, `xdr` | ONC RPC, AUTH_SYS, record marking, XDR |
| `sys` | file-system calls and `canonical` |
| `uncancelable` | `Allocator` and `groupConcurrent`, with cancelation blocked; `Swallowing`, for tests |

## File handles

A `Handle` (64 bytes) holds a format version, export ID (`exports.exportId`, a hash of the export path), file-system ID (from its UUID, else device number: `volumes.Volumes`), inode (the fileid), generation, and on Linux the kernel's handle; [ARCHITECTURE.md](../../ARCHITECTURE.md) §7 says how they resolve.

* **Kernel resolution on Linux:** uses `CAP_DAC_READ_SEARCH` if permitted, else last-known paths only. `Files.init` lowers it from the calling thread's effective set, and each kernel-handle lookup raises it for that call alone.
* **Threads:** capabilities are per thread and inherited, so make `Files` before starting threads, or earlier ones keep it effective until their first such lookup.
* **Other file systems:** one mounted inside an export is refused (ACCES) unless it's an export's root.

## Limits

* **Transfers:** up to 1 MiB; UNSTABLE writes reach storage at COMMIT, others before replying.
* **UDP:** `service.run` serves TCP alone, as forged sources would make large replies an amplifier; `server.serveUdp` replies up to 65535 bytes, one call at a time per socket.
* **Calls per connection:** up to `max_calls` at once per TCP connection, each a task, replied as each finishes; without a spare task, one at a time.
* **Buffers:** each call holds its record's buffer, grown as bytes arrive, then its reply's, sized by `Program.reply_bound`, else `max_record`.
* **The pool:** a `server.Pool`, by default `Pool.process`: `max_bytes` (256 MiB) and `max_bytes_per_address` (64 MiB), waited on without deadlock.
* **Connections:** per pool, `max_connections` (1024), `max_connections_per_address` (128), and half the soft descriptor limit (`std.process.raiseFileDescriptorLimit`).
* **Timeouts:** `write_timeout` (2 minutes) per reply; `record_timeout` (30 s) between a record's parts, or before a connection's first; `idle_timeout` (6 minutes) idle.
* **Addresses:** IPv6 counts by /64, IPv4-mapped as IPv4 (`peerOf`); unspecified counts in no caps.
* **Mount records:** 256 per address and 16384 in all (`Mount.limits`, a `quota.Limits`, settable before serving), the last 2048 (`reserve`) for addresses holding under 16 (`reserve_each`); an IPv6 /48 (`quota.Site`) holds `quota.site_share` (4) addresses' worth (`Limits.admitsHeld`).
* **Past mount limits:** MNT of a new path answers SERVERFAULT.

## What's internal

What this guide doesn't name may change; before the first tagged release, the rest moves under `libnfsd.internal`.

## Not yet

* **Later:** NFS v4, and backends other than the local file system ([DEVELOPMENT.md](../../DEVELOPMENT.md)).

## Testing

`zig build test` runs the unit and loopback tests; [fuzz.zig](fuzz.zig) fuzzes record marking, connections, dispatch, and replies to the server's own calls.
