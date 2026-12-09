# znfsd architecture

znfsd is an NFS v3 server for Linux and macOS hosts, written in Zig, serving macOS, Linux, and Windows clients. One library, libnfsd, holds the protocols (NFS, MOUNT, NLM, NSM, and a portmapper); znfsd is its CLI daemon, over a config file and a state file.

This document covers how it works: processes and tasks, each module's job, the data between them, and the reasons behind them. The rules are in [AGENTS.md](AGENTS.md), which cites this document by section (§); plans and findings are in [DEVELOPMENT.md](DEVELOPMENT.md). "RFC 1813 §x" refers to [NFS v3's specification](docs/specifications/rfc1813.txt).

---

## 1. Goals and constraints

| Goal | Consequence for the design |
| --- | --- |
| Few options, sensible defaults | Every export is sync, crossmnt, no subtree check, and AUTH_SYS; ports are fixed; a rule has two options (`rw`/`ro`, `squash`) and an optional map. |
| Embeddable | libnfsd has no CLI, no database, and no fixed I/O model: the embedder supplies an `Io`, an `Allocator`, state-storage hooks, and, if it likes, connections it accepted itself. |
| Untrusted networks | Every parser is bounded and fuzzed ([SECURITY.md](SECURITY.md)); everything a host can grow is capped per address and in all (§4, §8); strangers learn nothing (§5). |
| Confinement | Files are reached through descriptors that follow no symbolic link in any component, and handles resolve only within their export (§5, §7). |
| Recovery | Handles survive renames, restarts, and device renumbering (§7); locks recover through NSM's notices and a grace period (§8); stored state is replaced atomically (§10). |
| Linux and macOS hosts | File-system and identity calls go through one thin layer, [sys.zig](src/libnfsd/sys.zig), with per-OS branches (§14). |

### Non-goals

Left out to keep the server small; each is a decision in [AGENTS.md](AGENTS.md).

- **NFS v4.** Deferred, supported by design.
- **Kerberos (RPCSEC_GSS).** AUTH_SYS only; export rules decide which hosts' claims to trust.
- **Host-wide locking.** NLM locks coordinate NFS clients with each other, not with processes on the server, since one server process can't hold host locks for many owners.
- **A portmapper inside `serve`.** `znfsd portmap` is a process apart (§4).
- **Stored mount records and file-handle paths.** Both live in memory; no client depends on DUMP's list, and handles are found again without stored paths (§7).
- **A web server in the daemon.** A web admin, deferred, would be a separate process ([DEVELOPMENT.md](DEVELOPMENT.md#web-admin)).

---

## 2. Process overview

![Process overview: znfsd serve with its listeners, programs, and files; the CLI through the control socket; and the portmapper](docs/images/process-overview.svg)

`serve` ([daemon.zig](src/znfsd/daemon.zig)) reads the config and state files, claims the control socket (§11), increments the NSM state number, and starts libnfsd's service ([service.zig](src/libnfsd/service.zig)): a TCP and a UDP listener per program at each `--bind` address, registered with the host's portmapper. Once every service is bound and registered (`Config.after_bind`), it drops to `--run-as`'s user if given (§9) and sends restart notices (§8). It serves until `stop`, SIGINT, or SIGTERM; SIGHUP is ignored, as the config file is reread when changed (§10).

Other commands either edit the config file themselves or, when the daemon runs, send their words through the control socket, where the daemon runs the same code and puts the result in force (§11). `znfsd portmap` is a process of its own, for hosts without `rpcbind`: libnfsd's `portmap.Server` served by `service.Portmapper`, with none of the daemon's files or socket.

Clients' calls reach libnfsd's dispatcher ([server.zig](src/libnfsd/server.zig)), which hands each to its program ([nfs.zig](src/libnfsd/nfs.zig), [mount.zig](src/libnfsd/mount.zig), [nlm.zig](src/libnfsd/nlm.zig), [nsm.zig](src/libnfsd/nsm.zig)); file access goes through [files.zig](src/libnfsd/files.zig) and [sys.zig](src/libnfsd/sys.zig). The server also calls clients: their portmappers, NLM's `_RES` and GRANTED_MSG callbacks, and NSM's SM_NOTIFY ([callback.zig](src/libnfsd/callback.zig)).

---

## 3. Source layout

```
build.zig            build, test, check, torture steps
build.zig.zon        the version
examples/znfsd.conf  an annotated config file
src/
  layering.zig       holds imports to the list below,
                     and help's text to AGENTS.md's
  libnfsd/
    README.md        the embedding guide
    root.zig         libnfsd's public API
    xdr.zig          XDR encoding (RFC 4506)
    rpc.zig          ONC RPC, AUTH_SYS, records
    wire.zig         XDR and RPC alone, for znfst
    sys.zig          file-system calls through libc
    quota.zig        per-address and total limits
    uncancelable.zig allocating with cancelation blocked
    exports.zig      rules, clients, groups, maps
    fh.zig           the file-handle format
    volumes.zig      file systems by stable ID
    files.zig        handles to files and back
    locks.zig        POSIX byte-range locks
    server.zig       dispatch over TCP and UDP
    portmap.zig      portmapper server and client
    service.zig      listeners and registrations
    callback.zig     calls to clients' programs
    mount.zig        MOUNT v1 to v3
    nfs.zig          NFS v3
    nsm.zig          NSM (statd)
    nlm.zig          NLM v4 (lockd)
    fuzz.zig         fuzz targets
  znfsd/
    main.zig         global flags, run a command
    cli.zig          argument parsing
    usage.txt        help output
    durable.zig      whole-file atomic replacement
    config.zig       the config file
    state.zig        the state file
    ephemeral.zig    serve's ephemeral entries
    commands.zig     export, group, map
    control.zig      the control socket
    activity.zig     activity for znfsd activity
    daemon.zig       serve
    portmapper.zig   znfsd portmap
test/
  torture/           znfst, the protocol test client
  interop/           interop: Linux's client against znfsd
tools/
  perf/, crash/      performance and crash scripts
  stop/              serve and stop, repeatedly
docs/
  specifications/    the specifications followed
  images/            figures for this document
.github/
  workflows/ci.yml   CI and releases
  dist.sh, zig.sh    archives; a pinned Zig
```

### Module dependencies

Modules depend one way: znfsd on libnfsd, never the reverse, and within each, a file imports only files listed above it here, so the layers read bottom up: XDR and system calls, then RPC, exports, and handles, then serving, then the programs (MOUNT, NFS, NSM, NLM), then the fuzz targets and libnfsd's root, which gathers them for embedders. A bare name is a file of the same component; `libnfsd` is libnfsd's root, the only part of it znfsd sees; `build_options`, the version from [build.zig](build.zig), imports nothing and isn't listed. Tests count: an import a test alone uses is still an edge, so a test needing a higher layer lives in that layer (MOUNT and NFS over an adopted connection is tested in [nfs.zig](src/libnfsd/nfs.zig), not [server.zig](src/libnfsd/server.zig)). [layering.zig](src/layering.zig), run by `zig build test`, reads this list and fails when a file's imports differ from its line, a file is missing, or a line names a file below it.

<!-- layering: one line per file, `COMPONENT/FILE: IMPORTS`, each import above it -->
```text
libnfsd/xdr:
libnfsd/sys:
libnfsd/uncancelable:
libnfsd/quota:
libnfsd/rpc: xdr
libnfsd/wire: rpc, xdr
libnfsd/exports: sys
libnfsd/fh: sys
libnfsd/locks: quota
libnfsd/volumes: exports, sys
libnfsd/files: exports, fh, sys, volumes
libnfsd/server: quota, rpc, sys, uncancelable, xdr
libnfsd/portmap: rpc, server, xdr
libnfsd/service: portmap, rpc, server, sys, uncancelable, xdr
libnfsd/callback: portmap, rpc, server
libnfsd/mount: exports, fh, files, quota, rpc, server, sys, xdr
libnfsd/nfs: exports, fh, files, locks, mount, rpc, server, sys, xdr
libnfsd/nsm: callback, quota, rpc, server, sys, uncancelable, xdr
libnfsd/nlm: callback, exports, fh, files, locks, nfs, nsm, quota, rpc, server, sys, uncancelable, xdr
libnfsd/fuzz: exports, fh, files, locks, mount, nfs, nlm, nsm, portmap, rpc, server, sys, xdr
libnfsd/root: callback, exports, fh, files, fuzz, locks, mount, nfs, nlm, nsm, portmap, quota, rpc, server, service, sys, uncancelable, volumes, wire, xdr
znfsd/cli:
znfsd/durable: libnfsd
znfsd/activity: libnfsd
znfsd/control: libnfsd, durable
znfsd/config: libnfsd, durable
znfsd/state: libnfsd, durable
znfsd/ephemeral: libnfsd, config
znfsd/commands: libnfsd, cli, config
znfsd/daemon: libnfsd, activity, cli, commands, config, control, durable, ephemeral, state
znfsd/portmapper: libnfsd, cli, daemon
znfsd/main: libnfsd, activity, cli, commands, config, control, daemon, durable, ephemeral, portmapper, state
```

---

## 4. RPC serving: [server.zig](src/libnfsd/server.zig), [service.zig](src/libnfsd/service.zig)

### Programs and ports

| Program | Number | Version | Port |
| --- | --- | --- | --- |
| Portmapper (`znfsd portmap`, or the host's) | 100000 | 2 | 111 |
| NFS | 100003 | 3 | 2049 |
| MOUNT | 100005 | 1–3 (MNT in 3 only) | 20048 |
| NLM | 100021 | 4 | 32803 |
| NSM | 100024 | 1 | 32765 |

Each program listens on TCP and UDP at every `--bind` address. When both `0.0.0.0` and `::` are requested, as by default, znfsd binds one dual-stack `::` socket instead, which also serves IPv4: Zig 0.17 can't make a TCP listener IPv6-only, and on Linux the two would collide. Any existing registration or bound port that znfsd needs is fatal, which keeps it from silently sharing duties with the host's own NFS services.

Embedders can also adopt connections they accepted themselves (vsock, say): `server.serveConnection` serves each with every program given, dispatched by program number, with no listener or portmapper. An adopted connection's address is unspecified, standing for other address families, and counts in no per-address limit.

### The portmapper

At startup, znfsd probes port 111 at `127.0.0.1`; on macOS, it first connects to `/var/run/portmap.socket`, which makes launchd start the on-demand `rpcbind`, and retries for up to 15 seconds: launchd waits 10 seconds before relaunching a daemon that recently ran, and until `rpcbind` binds, pings fail at once rather than time out. `rpcbind` exits when idle, but stays while it holds registrations. If a portmapper answers, znfsd registers with it, and unregisters at exit; otherwise it exits, naming `rpcbind`, `znfsd portmap`, and `--no-portmap`. With `--no-portmap`, it skips the portmapper entirely and serves only NFS and MOUNT on their fixed ports.

`serve` never runs a portmapper itself, so it never holds port 111, a restart of it doesn't take every other program's registrations down with its portmapper, and one `serve` serves the same way as root or not. `znfsd portmap` probes the same way before binding (waking macOS's `rpcbind` for 111), and refuses to start where one answers, as two would split registrations. Its table, in memory only, takes SET and UNSET only from loopback, at most 1024 mappings, so a DUMP fits its 64 KiB TCP records. Over UDP, it answers DUMP only from loopback: a datagram's source can be forged, and a full table's DUMP is about 500 times its call, so it would amplify floods aimed at others; `rpcinfo -p` asks over TCP. Each mapping has an owner, as Linux's `rpcbind` tells them apart (`is_localroot`, [security.c](https://git.linux-nfs.org/?p=steved/rpcbind.git;a=blob;f=src/security.c)): a call from a reserved port, which only root can bind, is the superuser's, any other `unknown`'s; SET over an existing mapping fails whoever's it is, and UNSET of a mapping another owns fails unless from the superuser (`map_unset`), and the last 64 mappings are kept for the superuser, so other local users can neither undo, replace, nor crowd out a root `serve`'s registrations, which it makes, and later undoes, from a reserved port of the one socket it keeps throughout, so dropping root doesn't stop it unregistering. On macOS (10.14+) any user can bind a reserved port on a wildcard address, and a datagram from it to loopback leaves from loopback, so there every caller is `unknown`'s (`portmap.ReservedPorts`), and a root `serve`'s registrations are as open to local users as an unprivileged one's; Linux hosts with `net.ipv4.ip_unprivileged_port_start` below 1024 are the same, undetected ([DEVELOPMENT.md](DEVELOPMENT.md#portmapper-peer-credentials) plans peer credentials over a Unix socket). FreeBSD's `rpcbind` is stricter: without `-L` it takes registrations over loopback IP from no one, and with it only from a reserved port, its owners all `unknown` but those from its Unix socket; it maps itself, as `rpcbind` does; its TCP connections count in the same limits as the daemon's. With `--run-as USER`, it drops root once its ports are bound. A restarted `znfsd portmap` has forgotten `serve`'s registrations; `rpcbind` keeps them only with `-w`, and a warm start would need a file of its own.

Calls the server makes (portmapper queries and registrations, NLM and NSM callbacks) carry random XIDs, and count replies only from the address called.

### Requests

1. A record arrives: a datagram, or a record-marked TCP fragment sequence. A TCP connection's reader takes one of 16 slots per record and answers it in a task of its own, so a slow call doesn't hold up the rest; each reply is written whole, under a lock, as its call finishes, so replies may go out of order, matched by XID. With every slot busy, the reader waits.
2. XDR decodes the RPC call header; the program, version, and procedure select a handler.
3. AUTH_SYS credentials pass through squash and the matching rule's map, yielding host IDs (§5).
4. The handler resolves file handles (§7), checks access against the export rule, performs the operation, and encodes the reply, mapping host IDs back to client IDs.

Every attribute in a reply goes through one function that maps owners back to client IDs and folds the file system into the fileid (§7); the encoders accept nothing else, so no reply, failure or not, can carry host owners.

### Call buffers

A record's buffer grows as its bytes arrive, at most doubling them, so announcing a large record costs nothing. Its reply's is taken once the record is read, as large as the program bounds the call's results (NFS's are 1 KiB, plus the data READ, READDIR, and READDIRPLUS ask for, or READLINK's path; the portmapper's 4 bytes, or a full table's DUMP; MOUNT's a few bytes, but DUMP's and EXPORT's those of all the mount records and export rules then, each sending as many as fit should they grow before it runs; programs without a bound get a whole record), so a GETATTR holds 1 KiB, not a megabyte. READ reads file data straight into its reply buffer, after the fields before it, so the data is copied once, from the file. Both are held only while the call runs, and come from a process-wide budget (256 MiB, 64 MiB per address), waiting for room; only record buffers of 4 KiB or less are kept for the next. A call waits only while some call not waiting holds room, which it will free, so calls can't all wait on each other.

### Connections and timeouts

A reply that takes over `write_timeout` (2 minutes) to write, as when the peer stops reading, closes the connection, as do 30 s (`record_timeout`) without the next bytes of a record part read, or of a new connection's first, and 6 minutes (`idle_timeout`) with no call in flight and no bytes arriving, as Linux's server does; clients reconnect. Connections, accepted or adopted, share a cap of 1024, of half the soft descriptor limit, which znfsd raises to the hard limit at start, and of 128 per address; while descriptors or memory run out, accepting backs off, up to a second at a time, rather than spin. What connections and datagrams make the server log (refusals, closings, failed reads and writes), which strangers cause before any export rule is checked, goes through `throttled`: each message at most once a second, process-wide, the next saying how many were left out, so a flood of connections can't grow the log.

Per-address limits count IPv6 by /64 and IPv4-mapped addresses as IPv4. Many addresses can still fill the caps: 8 at 128 each, or 8 IPv6 /64s, of which one /48 has 65536, each sending a call and idling 6 minutes; and bytes trickled under 30 s apart hold the budget. Telling admitted hosts from strangers there would need export knowledge the server layer, serving any program, lacks. Over UDP a source address can be forged, so what's keyed by address (lock owners, SM_NOTIFY and FREE_ALL releases, UNLOCK, quotas) holds only as far as the network stops spoofing; that's inherent to AUTH_SYS over UDP.

---

## 5. Exports, access, and maps: [exports.zig](src/libnfsd/exports.zig), [mount.zig](src/libnfsd/mount.zig)

### Export rules

A rule is (path, client, options). Stored rules come from the config file and ephemeral ones from `serve`'s arguments, which never share a stored rule's (path, client), nor a stored group's or map's name, so neither hides the other (§10). For each request, the most specific matching client wins, among the rules of the longest exported path holding the file. CLIENT keys are stored canonical, as `Client.format` writes them, CIDRs with their host bits cleared, so `10.0.0.1`, `10.0.0.1/32`, and `::ffff:10.0.0.1` name one rule or group member.

Paths in the cache spell export roots as their rules do: wherever a path is built from a name (MNT, LOOKUP, READDIRPLUS, creation), an entry whose device and inode are an export root's, statted fresh, takes the rule's path, so a case-insensitive file system's other spellings can't put a nested export under its parent's rules. Names filter first (a root's name must equal the entry's ignoring ASCII case, unless either isn't ASCII), so the stats are rare. Since paths decide exports, clients can't move or remove an export root, or a directory holding one, or put a file in a root's place.

Host and `*.domain` clients need the caller's name, to be found by forward-confirmed reverse DNS and cached; until that's built, no caller has a name, so those rules would match no one, and new ones are refused.

### MOUNT

MNT answers ACCES to strangers (hosts no rule covers) before resolving anything, as NFS does for any handle of theirs. For others, the requested path is resolved with `realpath` and must then lie inside an export admitting the caller. Since `realpath` runs as the server and follows links, MNT's other statuses (NOENT, NOTDIR) come only from a link-free stat of a path inside such an export; anything else is ACCES, so MNT can't probe what exists elsewhere. Dirpaths past MNTPATHLEN (1024) are GARBAGE_ARGS, as MOUNT's protocol bounds them.

MOUNT's EXPORT lists only the exports admitting the caller, each with the client of the rule it gets, and DUMP only the caller's own mounts, so `showmount` tells no host of others' rules or mounts. Mount records hold MNT's canonical paths; UMNT canonicalizes too (to find MNT's record), respelling export roots as MNT does; a stranger's UMNT, or one whose path no longer resolves, only trims trailing slashes, touching no file system, as resolving a path costs a lookup per component and can block on a dead network mount. They live only in memory (znfsd sets no `mount.Store`), as no client depends on DUMP's list, which RFC 1813 §5.2.2 lets go stale, so `mount list` and DUMP show this run's mounts. They're limited as locks are (§8): 256 per address and 16384 in all, the last 2048 kept for addresses with under 16; past them, MNT of a path the host hasn't recorded answers SERVERFAULT, a server-side want, since ACCES would send an administrator to the export rules. Records an embedder restores at startup are exempt, and DUMP sends as many as fit.

### Confinement

Files are reached through descriptors, never bare paths: a handle's cached path is opened refusing symbolic links in every component (`O_NOFOLLOW_ANY` on macOS, `openat2` with `RESOLVE_NO_SYMLINKS` on Linux) and its inode checked, then entries are changed relative to that descriptor (`openat`, `mkdirat`, `renameat`, and so on), so a client swapping a directory for a link can't redirect an operation outside its export. Metadata goes the same way: stats, link reads, and file-system queries (resolving a handle, LOOKUP, READLINK, FSSTAT, PATHCONF) go through the parent directory opened for search only (`O_PATH` on Linux, `O_SEARCH` on macOS) under the same no-links rule, and READDIRPLUS stats entries relative to the directory it reads. A renamed directory's cached descendants move with it.

`realpath`, which Zig discourages ([#19353](https://github.com/ziglang/zig/issues/19353)), is used only where a path must be resolved as its giver named it: export paths once at startup, paths given to commands, and UMNT's and MNT's requested paths, only for callers some rule covers.

### Maps

A map is a list of entries, each a host ID (`[UID][:GID]`) and the client IDs that act as it, or with none, the map's anon. Each rule names at most one. In a request, the caller's UID, GID, and supplementary GIDs each become their mapped host ID, else the anon's, else themselves; squashed callers become the anon, else the host's `nobody`. In replies, owners become the first client ID mapped to them; owners a client sets (SETATTR, and the attributes of CREATE, MKDIR, SYMLINK, and MKNOD) are mapped like callers. Stored maps keep host IDs as numbers, names resolved when an entry is added.

A stored rule must name a stored map, not only a running daemon's `--map`, which the next start may lack; an ephemeral rule may name either. `map del` refuses to leave a map that stored rules, or the daemon's, name with no entries.

---

## 6. NFS procedures and sync: [nfs.zig](src/libnfsd/nfs.zig)

### Sizes

FSINFO's values are in [AGENTS.md](AGENTS.md). `wtpref` 64 KiB steers macOS past a stall, as macOS lowers any larger `wsize` to it; Linux takes it when `wsize` is unset, and gets `wsize=1048576` if it asks; Windows keeps 1 MiB. macOS clients write slowly with WRITEs past 128 KiB against any server, as their client holds each WRITE's 16 KiB mbuf clusters until the reply and sleeps seconds when its pool runs short; without `wsize`, macOS writes 32 KiB.

### Writes

Writes asked for as FILE_SYNC or DATA_SYNC reach storage (`fsync`) before the reply; UNSTABLE ones are left to COMMIT, which syncs the whole file, as Linux's kernel server does for `sync` exports, opened for writing, else, when that's refused for want of permission or as a program running (Linux's `ETXTBSY`), for reading. WRITE's wcc has no pre-op attributes, as the handle's lookup isn't atomic with the write. The write verifier changes at each start, so clients resend whatever a restart may have lost.

### Directory changes and new files

Changes to directories (CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME, and LINK) sync the directory before the reply, RENAME both when they differ, as RFC 1813 §1.6 requires. The directory is opened for lookups only (`O_PATH`, `O_SEARCH`), so its write and search permission suffice, as with Linux's server, without read (0300); macOS syncs that descriptor, but Linux's `fsync` refuses `O_PATH`, so there it's opened again for reading to sync it, as the caller, else as the server, as only the sync needs it, else, lacking read too, its file system is synced, as for SETATTR's links (below), which, for an unprivileged or `--run-as` server, means each change in such a directory flushes all the file system's dirty data (a `Limit:` in [AGENTS.md](AGENTS.md)). CREATE and MKDIR sync the new file or directory first; MKDIR's is made owner-readable until its mode is set, so it opens. CREATE UNCHECKED of an existing file syncs only its truncation; a retransmitted EXCLUSIVE CREATE syncs its directory again. A new link, device, or FIFO, and LINK's file, can't be opened safely (a link can't be opened at all, opening a device or FIFO has effects, and the caller may lack read permission), so it reaches storage with its directory's sync, which journaling file systems carry.

### Attribute changes

SETATTR syncs what it changed, as Linux's server's `commit_metadata` does; truncation alone syncs only the file. A file is opened as for COMMIT (owner override included, §9); a directory as the caller, else as the server, as only the sync needs it open; links, devices, FIFOs, and what neither can open, through their file system: `syncfs` on Linux, their directory's sync on macOS, which has none, as a directory left unchanged carries nothing with its own sync on Linux. `syncfs` refuses a directory opened for lookups only, so it takes the directory opened for reading, else, lacking read permission, its nearest readable ancestor on the same file system, as the caller, else as the server. Mode, owner, and time changes go through the file's directory (`fchmodat2` on Linux, `fchmodat` on macOS, neither following links), opened for lookups only (`O_PATH`, `O_SEARCH`), so they need its search permission, not read, nor the file open at all; LINK opens the file's directory so too.

---

## 7. File handles: [fh.zig](src/libnfsd/fh.zig), [files.zig](src/libnfsd/files.zig), [volumes.zig](src/libnfsd/volumes.zig)

### Format

```
version │ kernel handle's type, flags, length │ export ID │ filesystem ID │ inode │ generation │ kernel handle
```

Handles name a file without its path, so they survive renames; they're 64 bytes, NFS v3's most, zero-padded, the last 36 for the kernel's own handle. The format version is 2; version 1's handles went stale once. Nothing about handles is stored, so nothing about them must reach the disk before a reply.

### Filesystem IDs and fileids

A file system is named by an ID from its UUID where it has one, so handles outlive reboots that renumber devices, as Btrfs does with each mount, as Linux's nfsd's `uuid` fsids do: Linux's `f_fsid` for ext2, 3, and 4, Btrfs (each subvolume its own), ZFS, and F2FS, which derive it from their UUIDs; XFS's UUID (`FS_IOC_GETFSUUID`, hashed); macOS's volume UUID (`ATTR_VOL_UUID`, hashed); else the device number. IDs are worked out once per device and mount (Linux's unique mount ID, so a reused device number is told apart), for up to 4096 file systems, then afresh each time. The first file system seen with an ID keeps it while its device is mounted (`/proc/self/mountinfo`, `getfsstat`): a later one with the same gets the ID if that device is gone (the file system remounted under another number), else its device number (a cloned disk image), so which of two mounted at once keeps it follows the order they're seen, which a restart can change. macOS keys file systems by device number alone, so there IDs of devices no longer mounted are dropped when a handle is made, at most once a second, as a volume mounted later may reuse the number; one mounted before that takes the old volume's ID (a Limit). Linux keys them by mount too, and drops nothing but on such a clash, as a Btrfs subvolume's device is in no mount's entry.

Handles are distinct across file systems an export crosses into, but clients see one device per mount, so fileids are too: the inode on the export root's own file system, and elsewhere the inode XORed with bits from a hash of the file system's ID (its top bit set, so they can't meet the root's), the device number's until the ID is known, which finding the file makes it.

### Generation

A handle's generation tells a file from a later one given its inode number. On Linux it's a hash of the birth time from `statx`, 0 when unreported, which reports no generation but needs no open; ext4 and XFS reuse a removed file's inode number at once, so without it a handle would reach the new file. Linux stamps new inodes from a coarse clock, of jiffy resolution, unless a fine-grained time was handed out since, so a file remade within one tick could keep the generation (not observed). `FS_IOC_GETVERSION` would tell them apart, but needs a file opened for reading, which LOOKUP and READDIRPLUS needn't open, devices and FIFOs can't safely, and callers may lack read permission for. On macOS it's 0: `st_gen` is reported to root only, so a root server acting as a caller would read 0 where it read the generation as itself, and APFS and HFS+ never reuse inode numbers anyway; FAT and exFAT do, and have no generation.

### Resolution

A handle resolves, always within its own export, in three steps, else `NFS3ERR_STALE`:

1. **The last-known path,** kept per export (so a file reached through two exports, by hard links, say, keeps each one's rules), recorded in memory by MNT, LOOKUP, READDIRPLUS, creation, and resolution, and moved by NFS renames: used if the file there is still the handle's (filesystem ID, inode, and generation) and it lies in the export. Paths live in two generations of at most 65536 paths and 16 MiB each: those recorded or used go in the newer, and when it fills, the older is dropped, so clients can't grow the cache.
2. **The export root** the handle names, always recognized.
3. **The kernel,** as the server. On Linux, `open_by_handle_at` (`O_PATH`) with the kernel's handle, taken by `name_to_handle_at` whenever a handle is made, if it fits 36 bytes, through a directory of that file system opened for reading (export roots and the mounts beneath them, from `/proc/self/mountinfo`; else, for a Btrfs subvolume with no mount of its own, the export root's), opened for each lookup and checked to be the mount scanned, never held, so the mounts stay free to unmount, then the path the kernel gives the descriptor in `/proc/self/fd`. On macOS, `fsgetpath` with the volume's `f_fsid` and the inode (export roots' volumes and those mounted beneath, from `getfsstat`); macOS has no kernel handle. Mounts are rescanned when a handle's filesystem ID isn't among those known, at most once a second. Either way, the path, its export roots respelled as their rules spell them (§5), as the kernel spells names as the disk does, must lie in the handle's export, not be deleted, and stat as the handle's file, and it becomes the last-known path.

The kernel's handles are connectable (`AT_HANDLE_CONNECTABLE`, Linux 6.13+: ext4, XFS, Btrfs, not tmpfs) where it offers them, encoding the file's directory, since a plain handle to a file the kernel no longer caches (after a reboot, or under memory pressure) opens with no path to check; a file moved to another directory since goes stale, and tmpfs keeps every file cached. `open_by_handle_at` needs `CAP_DAC_READ_SEARCH`, so only a root server without `--run-as` finds files this way on Linux, and others' clients look files up again after a restart, a rename on the server, or a path aged out of memory; `fsgetpath` needs no privilege (as observed on macOS 27.2).

---

## 8. Locking and recovery: [locks.zig](src/libnfsd/locks.zig), [nlm.zig](src/libnfsd/nlm.zig), [nsm.zig](src/libnfsd/nsm.zig), [callback.zig](src/libnfsd/callback.zig)

### Locks

NLM locks live only in memory, with POSIX byte-range semantics per owner (client host, by the name it gives and the address it calls from, process ID, and owner handle, so no host can pass for another). Linux clients use NLM's synchronous procedures; macOS clients use the `_MSG` ones, whose results go back as `_RES` calls to the client's lock manager, found through its portmapper. Locking a file needs the access Linux's server opens it with: an exclusive lock needs write permission on a read-write export, a shared one read permission, and TEST either, owners exempt, judged by the call's AUTH_SYS credentials after squashing and mapping (anon without them); otherwise `NLM4_FAILED`. Locks are kept by file, so taking one looks only at that file's, and counted by host name and address. A file is its handle's filesystem ID, inode, and generation (§7), so a removed file's locks, held until its owner unlocks them by its old handle or its host is released, don't lock a new file given its inode number, as ext4 and XFS soon give it; Linux's lockd gets the same by holding a locked file open, so its inode can't be reused (inferred). Releasing a file's locks when REMOVE or RENAME unlinks its last name would miss files removed on the server itself.

### Callbacks

A blocked request waits in a queue and is granted with a `GRANTED_MSG` callback, carrying a random 8-byte cookie of the server's own (as Linux's lockd sends its own; clients match grants to requests by the lock), resent at doubling intervals until the client confirms it with `GRANTED_RES` returning that cookie from the address it went to, or asks for the lock again; a grant canceled, refused after one send, or unconfirmed after five sends (about 30 seconds) is released. A refusal of a resend keeps the lock: Linux's and macOS's lock managers refuse a grant they find nothing waiting for, as when they took an earlier send whose GRANTED_RES was lost or came after the first resend (1 second), so releasing would take a lock its client holds. Calls to clients' portmappers and lock managers carry random XIDs, and count replies only from the address called, so another host can't forge the port a callback goes to. Callbacks go in the background, at most 64 at once, so neither replies nor UDP's single loop wait on a client's portmapper; each client's port is remembered for 30 seconds, or until its SM_NOTIFY or FREE_ALL, as its lock manager may have moved. A callback to a host whose portmapper stays silent holds its slot about 4 seconds (the portmapper query's timeout), so an address may hold only 8, the last 16 kept for addresses holding under 2, and for 30 seconds after a host's portmapper doesn't answer, `_RES` callbacks to it are dropped at once; grants still go, as without one the client loses its lock. Callback warnings are each logged at most once a second, the next one counting those left out, as connections' are (§4), so a client can't flood the log.

### Monitored hosts and releases

Hosts are monitored by name and address together, so one giving another's name gets a monitor of its own rather than the other's, and FREE_ALL and SM_NOTIFY release only what the names they give hold from the address they come from (FREE_ALL whether monitored or not, as NM_LOCK, for clients without statd, never monitors), so one host behind a NAT restarting leaves its neighbors' locks alone. SM_NOTIFY's name matches ignoring case and by first label unless it's an address literal, as statd may give `art.example.com` where lockd gave `art`; an address with one monitored name releases it whatever the notice says.

### Limits

Locks, blocked requests (granted ones awaiting confirmation included), and monitored hosts are limited per client address (IPv6 by /64, as connections are), per IPv6 /48 (four addresses' worth, the reserve's share included, so one subscriber's /64s can't fill a total or a reserve), and in all, each by a `quota.Limits` ([quota.zig](src/libnfsd/quota.zig)), as mount records are (per /48 too), so no client can exhaust memory or fill the state file; the last of each total is kept for addresses holding little, so the dozen or so addresses it takes to fill the rest can't shut out everyone else. The values are in [AGENTS.md](AGENTS.md#limits-on-clients). Past a limit, requests get `denied_nolocks`. A lock request counts as the locks it leaves once the owner's are split and joined, so a host at its limit can still join or replace its locks, and an UNLOCK that would split one past the limit is refused too, as Linux's lockd answers when it can't allocate the split, so unlocking middles can't grow locks without end; the server undoing a grant it made never is, as that leaves no more locks than before it. With `--no-portmap`, NLM and NSM aren't served.

### Restart and grace

NSM records which clients hold state, and that list persists with an NSM state number (§10). At startup, znfsd increments the number; then, once every service is bound and registered (libnfsd's `Config.after_bind`, however long the portmapper probe took), it notifies each listed client with SM_NOTIFY, 64 at once, so silent hosts delay the rest by one call's timeout per 64 of them rather than each, and grants only lock reclaims until about 90 seconds after the first round of notices ends (the round holding it open for at most 60 seconds, so 150 in all), so clients recover their locks before new ones compete. Hosts that don't answer are tried four more times, 2 seconds apart. Every host stays in the store until the grace period ends, told or not, then is dropped unless it's locked again meanwhile, so if znfsd stops before they reclaim, its next start tells them again and opens another grace period. Unlike Linux's lockd, znfsd opens a grace period only when hosts were monitored before the start: only told hosts reclaim, and a host holding locks is always monitored (NM_LOCK's unmonitored clients excepted, which no notice reaches), so a grace period with no one to tell would only refuse new locks for 90 seconds.

---

## 9. Privileges and identity: [sys.zig](src/libnfsd/sys.zig), [daemon.zig](src/znfsd/daemon.zig)

### Acting as callers

As root without `--run-as`, each NFS request acts as its caller once its file's rule is known, so the OS checks access with the caller's credentials (after squashing and mapping) and new entries are theirs. Whether it's root is read from the effective UID as each request arrives, as the server (on macOS, acting changes the thread's), so a process that drops root, as `--run-as` does, serves as its user with nothing told:

- **Linux:** per-thread `setfsuid`, `setfsgid`, and `setgroups` system calls (libc's wrappers would change every thread), which also drops root's file-system overrides, then a per-thread `capset` clearing the rest of root's effective capabilities (quota and reserved-block bypass among them) unless the caller is root, restored first on return, as `setgroups` needs them; if it fails, the request does.
- **macOS:** `pthread_setugid_np`, which takes supplementary groups from the host's membership rather than the client's, and gives new entries their directory's group under BSD rules, so znfsd then sets the caller's group where the host allows it.

Each request returns to the server's identity when it ends. Handles are found as the server, a second one (RENAME's and LINK's) too, so a file the caller can't reach is ACCES when used, not STALE; learning a file system's ID and finding a file through the kernel pause the caller's identity too; if it can't be resumed, the request fails rather than go on as the server. Identity belongs to the OS thread, not the task (§12).

### Owner override

znfsd opens files whose mode denies their owner, as Linux's kernel server's owner override does: when refused on a file the effective user owns (the caller being acted as, else the server's user), it briefly grants the owner read and write to open it, through its directory opened for lookups only, so a directory the owner may search but not list (0711) serves, then restores the mode, checking the inode throughout. Overrides, and SETATTR's mode changes, hold the file's lock from reading the mode to restoring it, so two at once can't restore the mode the other set for the moment, nor undo a SETATTR made meanwhile; the locks are 64 stripes keyed by device and inode, each found by a stat before it's taken and checked by another after, so an open that blocks despite being nonblocking (a regular file on a hung network or FUSE file system) holds up only the files sharing its stripe, not every client's overrides. Not on read-only exports, whose files' modes nothing may change, so there owners get only what their modes allow. SETATTR's sync opens a file as COMMIT does, owner override included (§6).

### `--run-as` and unprivileged servers

When root, znfsd binds its ports, then with `--run-as USER` drops to that user and accesses files as them: once every port is bound and registered (libnfsd's `Config.after_bind`), it hands the state and config files, the config file's lock file, their directories, and the control socket to USER, then sets USER's groups, GID, and UID, and checks root can't be regained. A directory is handed over (made if missing, as replacing a file needs its directory writable) only if it holds nothing but those files, their lock and temporary files, and the control socket. Maps are disabled, because acting as other users needs root. Opening files by handle needs `CAP_DAC_READ_SEARCH` on Linux, so a `--run-as` or unprivileged znfsd relies on last-known paths there (§7). Unprivileged, znfsd can't set owners, so a root client's `cp -a` loses ownership.

---

## 10. Config and state files: [config.zig](src/znfsd/config.zig), [state.zig](src/znfsd/state.zig), [durable.zig](src/znfsd/durable.zig)

### Atomic replacement

Each file is replaced whole through [durable.zig](src/znfsd/durable.zig): written to `NAME.tmp-` and 16 random hex digits beside it, created exclusively, synced (macOS: `F_FULLFSYNC`), renamed over it, then its directory synced, so a crash leaves the old file or the new (about 10 ms on APFS, measured in-process; ext4 unmeasured). The file's mode is kept (new: config 0644, state 0600), and as root its owner. Each must be a regular file with no other name, not a symbolic or hard link, since a rename would turn a link into a copy and `--run-as` gives the file away; their directories' paths are followed as given.

A writer killed between creating its temporary file and renaming it leaves the file behind, so leftovers are removed (`File.removeTemporaries`) where no live writer can own one: the state file's when `serve` advances the state number, after it has claimed the control socket, so no other daemon is writing (without a socket, a second `serve` may remove a running one's, failing that write, as it may change stored state anyway); the config file's when an edit has taken `CONFIG.lock`, which every write of it holds. Only names exactly `NAME.tmp-` and 16 lowercase hex digits go, each unlinked by name through the directory's descriptor, so a symbolic link goes without what it names, a hard link's other names stay, a directory isn't removed, and an editor's own temporary files, named otherwise, are left alone; failures are ignored, as a leftover harms nothing but space.

### The config file

Exports, groups, and maps live in the config file, a line each, in the commands' words. It's parsed whole, into lines that keep their text until an edit changes them; problems are collected with their line numbers, and any refuses the file. Problems between lines (a second rule for a path and client, a second anon or REMOTE for a map, `map=` naming no map in the file) are found by libnfsd's `exports.Table.check`, run on the table the lines make, each problem reported at the line that gave what it names; it finds repeats through hash maps of each rule's and each map entry's first index, not by comparing pairwise, so a 20,000-line file parses in about 90 ms in a Debug build. Commands lock it (`flock` of `CONFIG.lock` beside it, mode 0600, opened without following a link and refused unless it's a regular file of the command's user, or root's to use; one root makes takes the directory's owner, so a `--run-as` daemon can open it; not the directory, which any local user can open and lock, holding every edit, and the daemon's commands, shielded from cancelation, up), waiting at most 5 s for another edit to end, then failing, read it fresh, hand edits included, edit the lines, and write it only if changed and only if it still holds the bytes they read: editors take no lock, so before replacing it a command reads it again and, if it differs, writes nothing and exits 1, keeping the hand edit; only a save landing between that read and the rename is lost. A changed line is rewritten canonically (CLIENT keys, every option, IDs as numbers), keeping its trailing comment; a new line goes after the last for its path, group, or map, else of its kind, else at the end; a line left with no members or REMOTEs goes; comments, blank lines, and other lines stay byte for byte. Words that need quoting (paths, CLIENT keys, names) are written quoted, and an edit's text is parsed before it's written, refused if it wouldn't read back, so no command leaves a file every later read refuses. Export rules are keyed by path and the client's canonical form; maps keep host IDs as numbers once written.

The daemon rebuilds its export table from the file after each command through it, and when the file changes. MOUNT, NFS, and NLM are registered wrapped (`Watched`), so a call first has the daemon check the file, at most once a second (an atomic timestamp, claimed by compare-and-swap, so one caller checks and the rest go on): it compares the file's inode, size, and modification time (`config.identify`, not following a link) with those taken before its last read, and rereads it if they differ, under the daemon's mutex, skipping the check if a command holds it, as the command rereads the file itself. `activity` checks too, without the bound. Checking on need rather than on a timer keeps an idle daemon from waking; the second's bound keeps a `stat` from every call. A bad file is reported once per change, each problem as `PATH:LINE: message`, to the command or the daemon's stderr, and the table in force stays. `serve`'s ephemeral entries are parsed ([ephemeral.zig](src/znfsd/ephemeral.zig)) into the config file's own entries (`config.Entry`, keyed by `Entry.sameKey`: an export's path and canonical CLIENT key, a group's or map's name), held as a `Config` of their own, never written. They're checked against each other as a file's lines are (`config.checkArguments`: a rule, a map's anon, or a REMOTE given twice), naming both arguments, with exit 2. At start, before the socket is claimed or the state number advances, one sharing a stored entry's key stops `serve` with exit 1, naming both. Each table built after takes the ephemeral entries and the stored ones but any sharing their key, which only a hand edit or a command without the daemon can add; those are left out, of the table and of lists through the daemon, with a warning naming their line at every rebuild, until a restart refuses the clash. Nothing shadows anything, so the table is the two sets side by side. Ephemeral rules may name stored maps and groups; a rebuild finding one of them gone (a hand edit, or a command without the daemon, took it away) is refused like a bad file, naming the rule, as unmapped IDs would pass through as host IDs. An earlier build's SQLite database is ignored, not migrated (it was unreleased).

### The state file

The NSM state number and monitored hosts live in the state file, written only by znfsd: `state N`, then a `monitor NAME ADDRESS` line per host, names percent-escaped. znfsd reads it once, at `serve`'s start, keeps it in memory, and replaces it whole, the same way: the state number at each start before anything is served, and each newly monitored host before its lock is taken or its blocked lock's grant sent, so a server crash can't make a client holding a lock miss the restart's notice. `nsm.Store.monitor` and `unmonitor`, called under NSM's lock, change only memory; NLM then calls `nsm.Store.sync` holding no lock, which writes unless a write since the host was added has taken it, so one host's write holds up no other's call, and syncs waiting on one write share the next. LOCK monitors its host first, as Linux's lockd does, then syncs, then takes the lock, monitoring the host again if it was dropped meanwhile; a failed write refuses the lock with `denied_nolocks`, and a blocked lock whose host can't be written is released before its grant goes, its client asking again. Dropped hosts (unlocked, or dropped at the grace period's end) are only marked, reaching the file with the next write (whosever), when the grace period ends, or at exit, so unlocking costs no write, and a host monitored again before then is in the file still and costs none either; a crash before keeps a host that holds nothing, which only hears the next notice. A failed write leaves its hosts unwritten, so the next sync or flush writes them. `forget` (`lock del`, `mount del`) writes at once. Each write rewrites every host's line, so with 16384 hosts of 1024-byte names (the most NSM's limits and NLM's names allow) a new host costs about 50 MB written; a file per host, as Linux's `statd` keeps in `sm/`, would make that small, at the cost of a new format. A state file it didn't write (no `state` line or a second, an unknown keyword, a bad escape, extra words) stops the start, rather than risk repeating a state number. Monitored hosts, by name and address, come through `nsm.Store`.

---

## 11. Commands, the control socket, and activity: [commands.zig](src/znfsd/commands.zig), [control.zig](src/znfsd/control.zig), [activity.zig](src/znfsd/activity.zig)

### Commands

While the daemon runs, `export`, `group`, and `map` reach it through the control socket and it writes the config file; otherwise commands edit it themselves. The daemon runs the same command code as the CLI against the config file, given its ephemeral entries, which lists show marked and edits refuse to touch, then applies the change: export and group changes rebuild the export table, swapped into MOUNT and NFS atomically, and `mount list` and `mount del` act on its live records, `mount del` also forgetting the host's statd monitor; given a path, it forgets the monitor only once the host has no mount records left and holds no locks, so its other mounts' and locks' clients still hear of a restart. Replaced tables are kept until exit, since requests may still be reading them; each rebuild reads and parses the file in an arena of its own, freed once the table is copied out, so a reread keeps only its table, not the file's text and parse.

### The socket

A Unix socket, mode 0600, at `--socket` or, by default, beside the config file, at its path plus `.sock` (`CONFIG.sock`, as zsmbd's), so the socket belongs to the file it applies and lives in a directory that's znfsd's own (`serve` makes it if missing); `--socket none` runs without one. The path must fit `sockaddr_un` less its NUL (103 bytes on macOS, 107 on Linux); std asserts it does rather than refusing, so znfsd checks first, and refuses a path too long, the default included, with exit 2, rather than running without a socket with a warning as zsmbd does, since a daemon without one loses `stop`, `activity`, changes applied at once, and the second-`serve` check, which should be chosen, not fallen into.

Each connection carries one request, a command's words (a count, then each word's length and bytes), and one reply: the exit status, the output, and the error text, each length-prefixed, all integers big-endian u32s. Requests are at most 4096 words of at most 16 MiB each; each peer has 5 seconds to send its request and 5 seconds to take the reply, after which its connection is shut down, so a silent one can't hold up the rest.

The server answers one connection at a time, in a task `serve` cancels when it stops. A command runs shielded from cancelation (`swapCancelProtection`), so it's never left half done; a cancelation while reading a request or writing a reply, which `std.Io`'s stream readers and writers report as `ReadFailed` or `WriteFailed` with the cause in their `err`, ends the server rather than that request, as `std.Io` reports a cancelation once and the server would otherwise wait in `accept` for good. For the same reason a request allocates and frees with cancelation blocked (its arena through libnfsd's `uncancelable.Allocator`, and its watchdogs' tasks, which `std.Io` allocates), as every task canceled to stop does (§12): a `stop` landing in an allocation in a Debug build left the server in `accept` (about one test run in 700 under load). `stop` answers first: its handler asks the server to return once the reply is written (`control.Then.stop`), and only then does the task wake `serve`'s `sigwait` (SIGTERM to itself, as the service's task does when it fails), so the command has its reply before the daemon exits.

### Peers

Peers are checked by their credentials (`getpeereid` on macOS, `SO_PEERCRED` on Linux) before a byte is read: the daemon answers only its own user and root. A command uses a socket, and its peer, only as itself, root, or the socket's owner when the socket's directory is the command's user's, root's, or the socket owner's and others can't write it (a `--run-as` daemon's socket is its user's, in the config file's directory, which `--run-as` gave its user too; whoever owns that directory can rewrite the config file commands trust anyway), so a socket planted in a shared directory can't pass for the daemon.

### The claim

`serve` claims the socket before changing anything stored, so a second `serve` leaves the first's state alone. It binds first, and only if the path is taken checks what's there through its directory, opened once, so no change to the path's directories between check and removal can aim the removal elsewhere: a socket file nobody answers on is stale and replaced, one that answers means another daemon is running (checking, removing, and binding again hold `SOCKET.lock`, locked as config edits are, so of two daemons finding one stale socket the second finds the first's rather than removing it, and one waiting over 5 s for the lock takes it for another daemon starting), and anything else at the path is left alone and `serve` fails. At exit, it removes the socket through the directory it was bound in, kept open, and only if it's still the file bound, by device and inode. Without a socket, nothing stops a second `serve` changing stored state before its ports collide.

### Activity

libnfsd's dispatcher tells an optional observer (`Config.observer`) of every answered call: client, program, procedure, outcome, result size, and time taken. znfsd's observer keeps calls by procedure and by client and a ring of the latest 200, all bounded whatever callers send: procedures past a program's share one "other" row per program, as do programs not served, and only the 1024 clients heard from latest are kept. Errors are RPC failures and programs' own failing statuses (NFS errors, MNT's, NLM refusals), each call's outcome naming it. Snapshots are copied under the observer's lock and sorted after, so calls don't wait on a sort. `znfsd activity` returns a JSON snapshot of them over the control socket, adding exports (each marked `ephemeral` or not, as lists mark them), mounts, and locks.

---

## 12. Concurrency and I/O

| Shared thing | Protection | Notes |
| --- | --- | --- |
| The export table | an atomic pointer | Swapped whole after each change; replaced tables kept until exit, as requests may still read them. |
| Last-known paths | the path cache's lock | Waited on as the server, never while acting as a caller. |
| A file's mode during an owner override | its stripe of the override locks | Waited on as the server; held only for calls that don't wait, but a hung file system's open (§9). |
| Locks, blocked requests, monitored hosts | NLM's and NSM's locks | Callbacks and notices go in the background, at most 64 at once. |
| A TCP connection's replies | a per-connection write lock | Replies written whole, in any order. |
| Call buffers | the process-wide budget | Calls wait only on calls not waiting (§4). |
| Activity | the observer's lock | Snapshots copied, then sorted outside it. |

Everything that waits (networking, waiting, concurrency) goes through `std.Io`, so libnfsd runs on whatever implementation its embedder chooses, given it runs a task acting as a caller on one thread with no other task interleaved there. libnfsd's file-system calls go through libc in [sys.zig](src/libnfsd/sys.zig) (stats, link-free opens, the `*at` calls, directory reading, reads and writes, sync, capacity, `realpath`, identity switching, `name_to_handle_at`, `open_by_handle_at`, and `fsgetpath`), since `std.Io`'s file model lacks owners, modes, link-free resolution, and per-thread identity; they return errno values for mapping to protocol statuses, and under `std.Io.Threaded` these blocking calls run on worker threads like any other. Linux system calls are made directly where libc's would act process-wide or don't exist.

Identity belongs to the OS thread, not the task, so nothing waits while acting except as the server: a request that finds the path cache's lock taken pauses the caller's identity, waits as the server, then resumes the caller on whatever thread it's then on, and no task is started while acting (debug builds assert it), as a new thread would inherit the caller's credentials. That's enough for `std.Io.Threaded`, which never interleaves tasks on a thread; an `Io` that switches tasks only at waits would be too.

Handlers run with cancelation blocked (`server.dispatch`): they answer `error.Canceled` with a status, as with any failure, and `std.Io` reports a cancelation once, so one a handler saw would be lost, and UDP's loop, or a TCP reader answering a call itself for want of a task, would serve on, and `stop` would wait for good. Blocked, a cancelation waits for the handler to return (none waits on a client, as callbacks go in the background), then ends the loop at its next wait.

Tasks canceled to stop allocate, free, and start tasks, which `std.Io` allocates, only with cancelation blocked ([uncancelable.zig](src/libnfsd/uncancelable.zig)): in Zig 0.17.1, `DebugAllocator` on macOS takes a cancelable lock while capturing a stack trace and drops the cancelation it gets there ([fixed](https://codeberg.org/ziglang/zig/pulls/36010) after 0.17.1), after which `std.Io` makes every wait of that task uncancelable, so a listener would stay in `accept`, a connection reading, `service.run` in its group's `await`, and the restart notifier and grant resender in their sleeps, for good or for minutes. Blocked, the cancelation waits for the task's next cancelable wait. So the listeners start connections' tasks, and connections calls', through `uncancelable.groupConcurrent`, as SM_NOTIFY's rounds start their senders and `service.run` its listeners; `service.run`'s arena, the notifier's list, and the control socket's requests allocate through `uncancelable.Allocator`; calls' buffers and UDP's are allocated blocked (§4); and the grant resender runs blocked between its sleeps, as handlers do. Release builds take libc's `malloc`, which never waits on `std.Io`, but embedders may give libnfsd any allocator. Likewise a task seeing `error.Canceled` passes it on rather than going on, since nothing reports it again: SM_NOTIFY's rounds and the portmapper probe return it.

znfsd uses `std.Io.Threaded`, the only implementation in Zig 0.17 that can run a server: `std.Io.Evented` stubs TCP listen and accept on Linux (io_uring) and also UDP bind on macOS (Grand Central Dispatch). Switching later touches only znfsd's `main`. Its allocator is `std.heap.c_allocator` (libc's malloc), except Debug builds' checking one, which finds leaks; not std's for ReleaseSafe, which never reuses memory, nor `std.heap.smp_allocator`, which grows without bound when blocks are freed on other threads than allocated them, as call buffers are.

---

## 13. Error handling

- **Parsing never trusts lengths:** [xdr.zig](src/libnfsd/xdr.zig)'s `Decoder` checks each length before taking it, failing with `Truncated` or `TooLong`, which a program answers GARBAGE_ARGS; another RPC version is RPC_MISMATCH, bad credentials AUTH_BADCRED, a flavor other than AUTH_SYS AUTH_TOOWEAK, an unserved version PROG_MISMATCH.
- **Server-side failures:** a reply that can't be encoded, memory that runs out, or a caller's identity that can't be resumed answers SYSTEM_ERR for that call; one that can't be assumed answers SERVERFAULT.
- **File-system errors:** each call in [sys.zig](src/libnfsd/sys.zig) returns an errno, mapped to an NFS status (`Status.fromErrno`); a failed sync answers IO.
- **Refusals:** strangers and paths outside admitting exports get ACCES; full mount records SERVERFAULT; locks past a limit `denied_nolocks`; NLM access refusals `NLM4_FAILED`.
- **Connections:** framing errors, records past their limit, and timeouts close one connection; accepting backs off while descriptors or memory run out.
- **Files:** a bad config file is refused whole, every problem as `PATH:LINE: message`, the rules in force kept; a state file znfsd didn't write refuses the start.
- **CLI:** exit 0 on success, 1 on failure (including errors no command reports itself, such as running out of memory), 2 on a usage error with that command's synopsis, its lines of the usage text (`cli.writeUsageError`).

---

## 14. Platform notes

| Concern | Linux | macOS |
| --- | --- | --- |
| Link-free opens | `openat2` with `RESOLVE_NO_SYMLINKS` | `O_NOFOLLOW_ANY` |
| Search-only directories | `O_PATH`, opened again for reading to sync | `O_SEARCH`, synced as is |
| Acting as callers | per-thread `setfsuid`, `setfsgid`, `setgroups`, `capset` | `pthread_setugid_np` |
| Mode changes | `fchmodat2` | `fchmodat` |
| Flushing a file | `fsync` | `F_FULLFSYNC`, falling back to `fsync`, as `fsync` stops at the drive's cache |
| File-system sync | `syncfs` | none: the directory's sync |
| Filesystem ID | `f_fsid` from the UUID; XFS's `FS_IOC_GETFSUUID` | `ATTR_VOL_UUID` |
| Generation | hash of `statx`'s birth time | 0 (`st_gen` is root's only) |
| Finding files by handle | `open_by_handle_at` (needs `CAP_DAC_READ_SEARCH`) | `fsgetpath` (needs none) |
| Mount scans | `/proc/self/mountinfo` | `getfsstat` |
| Socket peers | `SO_PEERCRED` | `getpeereid` |
| Portmapper | the system's `rpcbind`, or `znfsd portmap` | launchd's on-demand `rpcbind`, woken through `/var/run/portmap.socket` |
| Socket paths | 107 bytes | 103 bytes |

Hosts are macOS and Linux on x86_64 and aarch64; Windows and Android aren't.

---

## 15. Build and test

The rules are in [AGENTS.md](AGENTS.md#build); [DEVELOPMENT.md](DEVELOPMENT.md) has the commands and test tiers.

- **Version:** from [build.zig.zon](build.zig.zon) alone; [build.zig](build.zig) passes it as `build_options.version`, which `znfsd --version` and `znfst --version` print.
- **Type checks:** `zig build check` type-checks libnfsd, znfsd, `znfst`, and their tests, the process tests, and the guest tools ([`locker`](tools/locktest/README.md), [`perf-server` and `perf-client`](tools/perf/README.md), [`crash-server` and `crash-client`](tools/crash/README.md), [`interop`](test/interop/README.md)), for `aarch64-macos`, `x86_64-macos`, and Linux with musl and glibc on `aarch64` and `x86_64`, emitting nothing, so code for another OS breaks there first.
- **Unit tests:** `zig build test` runs libnfsd's and znfsd's tests, loopback tests running libnfsd in-process, the fuzz targets' fixed inputs, [layering.zig](src/layering.zig), `znfst`'s self-tests: every case against libnfsd in-process, and the guest tools' parsing and arithmetic.
- **Process tests:** [test/process/](test/process/README.md), in `zig build test` and alone as `zig build process`, run the built `znfsd` as processes of their own, unprivileged, for what needs a real `serve`: SIGHUP ignored, SIGINT, SIGTERM, and `stop` exiting 0, the write verifier across a restart, the state file and NSM state number across `--no-portmap` starts, a second `serve` refused at the socket, and, with `RLIMIT_NOFILE` lowered by `fork` and `setrlimit` before `execve`, the connection cap and accepting's back-off. Each daemon gets loopback ports the OS reports free (retried if another process takes one first), `--no-portmap`, and a run directory under `/tmp`, so test binaries run at once; each is stopped or killed and reaped before its test returns, and on Linux dies with its test process. Root cases run only on Linux as root with `ZNFSD_PROCESS_ROOT=1` (CI's containers set it) and nothing at `127.0.0.1:111`: each starts `znfsd portmap` on port 111, so `serve` serves NLM and NSM, for the grace period and restart notices (the test answering GETPORT and SM_NOTIFY at `127.0.0.2` as a monitored host's statd), and runs commands as `nobody` (`setuid` between `fork` and `execve`), for `--run-as`, the control socket's peers, and root's file owners.
- **Guest tools:** what runs in a test VM is a static Zig binary built on the host, not a script: [`locker`](tools/locktest/README.md), and the [performance](tools/perf/README.md), [crash](tools/crash/README.md), and [interoperability](test/interop/README.md) tools, which share [guest.zig](tools/guest.zig) (system commands with timeouts that kill the command's process group, timing, the Fedora guests' network fix, and dropping to the test user) and import nothing else of the project.
- **Fuzzing:** every parser of untrusted input has a target in [fuzz.zig](src/libnfsd/fuzz.zig) or [state.zig](src/znfsd/state.zig), listed in [SECURITY.md](SECURITY.md); [DEVELOPMENT.md](DEVELOPMENT.md#fuzzing) says how to run them.
- **`znfst`:** `zig build torture` makes it ([test/torture/](test/torture/README.md)), an NFS, MOUNT, NLM, and NSM client whose cases each cite the line or RFC section they check; it sees libnfsd only through [wire.zig](src/libnfsd/wire.zig) (XDR and RPC), as [build.zig](build.zig) gives it no other module, so it can't share the server's mistakes. `znfst --server zig-out/bin/znfsd` tests a znfsd of its own, unprivileged with `--no-portmap` (`--locking` registers at `127.0.0.1:111`, for NLM and NSM); `--target` requires `--profile` (`znfsd` or `linux`, Linux's kernel nfsd). Judging znfsd, cases of open findings ([known.zig](test/torture/known.zig)) are expected failures, and one passing fails the run.
- **Interoperability:** `interop` ([test/interop/](test/interop/README.md)), built by `zig build interop`, as root on Linux: a real `znfsd serve` in a network namespace of its own with `znfsd portmap`, so the kernel client's `lockd` and `rpc.statd` don't collide with its NLM and NSM, driven by the kernel's NFS client (`nolock` and `lock`), the CLI, and `znfst --server` and `--target`. Kernel groups skip without an NFS client, or fail with `INTEROP_REQUIRE_KERNEL=1`. It runs the workloads (`mount`, `cp -a`, `rsync`, `git`, `dd`, `ip`) as commands, each with a timeout, and checks what they did itself, comparing trees and files, taking `flock` and `fcntl` locks, and waiting, so guests need no Python or shell beyond the workloads.
- **CI** ([ci.yml](.github/workflows/ci.yml)): Fedora and Alpine (x86_64 and aarch64), each in a privileged container on a runner that loaded `nfs` and `nfsv3`: `zig build test`, `check`, `build`, `torture`, and the interoperability tests with the kernel's required; macOS: test, build, and `znfst --server`; fuzzing as root on Fedora, ReleaseSafe, `--fuzz=100K` per push and `20M` weekly (stopped at 5 hours), keeping the fuzzer's inputs as an artifact on failure. Pushes and pull requests changing only docs (`*.md` but ARCHITECTURE.md and AGENTS.md, which tests read; `docs/`; LICENSE) skip it, and tags never do.
- **Supply chain:** actions pinned by commit, Zig by SHA-256 per platform in [.github/zig.sh](.github/zig.sh), from ziglang.org's index, minisign-checked when pinned; the token is read-only outside the release job.
- **Releases:** a `vX.Y.Z` tag fails unless it's [build.zig.zon](build.zig.zon)'s version and [CHANGELOG.md](CHANGELOG.md) has its section. Once every check passes, [.github/dist.sh](.github/dist.sh) builds ReleaseSafe archives on each platform's own runner, smoke-testing `--version`: Linux static musl and glibc 2.34+, macOS 13+, each on x86_64 and aarch64, as `znfsd-VERSION-PLATFORM.tar.gz` (`bin/znfsd`, README.md, LICENSE, CHANGELOG.md, `examples/znfsd.conf`); then a GitHub Release with the section as notes, `SHA256SUMS`, and build provenance.

---

## 16. Status

Everything in sections 2 to 14 is built, except matching clients by host name ([DEVELOPMENT.md](DEVELOPMENT.md#to-do)). Deferred work (NFS v4, retro clients, admin users, file-system backends, a web admin, and `--run-as` keeping `CAP_DAC_READ_SEARCH`) is in [AGENTS.md](AGENTS.md#status) and [DEVELOPMENT.md](DEVELOPMENT.md).

| Check | Result |
| --- | --- |
| Unit tests, fuzz targets' fixed inputs, `znfst` self-tests, process tests | `zig build test`, in CI on Fedora, Alpine, and macOS |
| `znfst` | Against znfsd in CI; open findings in [DEVELOPMENT.md](DEVELOPMENT.md#protocol-test-findings) |
| Linux interop | [interop](test/interop/interop.zig) in CI on Fedora and Alpine, kernel groups required; at `0f1ba9f` in a Fedora 45 VM, all 20 groups passed |
| Connectathon, by hand | At `0f1ba9f`: Linux 7.2 (Fedora 45) passed basic, general, special, and lock, as root and as a user; macOS 27.2 basic, special, and lock |
| Recovery, by hand | At `0f1ba9f`: Linux recovered locks after a server restart and a client crash; macOS's `rpc.statd` drops a restart's notice, so it doesn't reclaim; at `e9c4ce7`, Linux kept handles across a restart and server-side renames, a remade file's old handle going stale |
| Blocked-lock grants, by hand | At `0f1ba9f`: macOS 27.2 and Linux 7.2 waiters took znfsd's `GRANTED_MSG` within milliseconds of the holder's release, Linux and macOS both ways and Linux to Linux ([tools/locktest](tools/locktest/README.md)) |
| Windows 11, by hand | At `0f1ba9f`: mounted through a map, wrote, copied, renamed, locked, shared, and deleted; at `e9c4ce7`, listed a 20,000-entry directory whole |
| `--run-as`, by hand | At `0f1ba9f`, as root on Fedora 45: dropped to USER with no capabilities, served a Linux client, locked, took CLI edits and `stop` through the socket; [findings](DEVELOPMENT.md#interoperability-findings) open |
| Crash consistency | Audited at `84486ca`; findings fixed ([DEVELOPMENT.md](DEVELOPMENT.md#crash-consistency)) |
| Performance | Baseline at `a9f47b2`; findings open ([DEVELOPMENT.md](DEVELOPMENT.md#performance-findings)) |
| Spec traceability | At `6781d59`: 190 claims, each with its code and checks ([docs/traceability.md](docs/traceability.md)); [findings](DEVELOPMENT.md#traceability-findings) open |
