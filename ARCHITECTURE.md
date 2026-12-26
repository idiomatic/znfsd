# znfsd architecture

How znfsd works, and why. One library, libnfsd, holds the protocols (NFS v3, MOUNT, and a portmapper); znfsd is its CLI daemon. What znfsd does is in [docs/reference.md](docs/reference.md), which cites this document by section (§); plans, findings, and test results are in [DEVELOPMENT.md](DEVELOPMENT.md). "RFC 1813 §x" is [NFS v3's specification](docs/specifications/rfc1813.txt).

---

## 1. Goals and constraints

| Goal | Consequence for the design |
| --- | --- |
| Few options, sensible defaults | Every export is sync, on its root's file system alone, without subtree checks, AUTH_SYS; ports are fixed; a rule's options are `writers`, `readers`, `setid`, and `insecure`. |
| One user | `serve` runs as one user, never root, and never acts as a caller; client UIDs only select what a call may do (§5, §8). |
| Nothing stored | Exports come from the command line; mount records and handles' paths live in memory; changing exports is a restart, which handles survive (§7, §9). |
| Embeddable | libnfsd has no CLI, database, or fixed I/O model: the embedder supplies an `Io`, an `Allocator`, an export table, and perhaps connections. |
| Untrusted networks | Every parser is bounded and fuzzed ([SECURITY.md](SECURITY.md)); all a host can grow is capped (§4, §5); strangers learn nothing (§5). |
| Confinement | Files are reached through descriptors following no symbolic link, and handles resolve only within their export (§5, §7). |
| Linux and macOS hosts | File-system calls go through one thin layer, [sys.zig](src/libnfsd/sys.zig) (§13). |

### Non-goals

Each is a decision in [docs/reference.md](docs/reference.md), left out to keep the server small.

- **NFS v4:** deferred, supported by design; its locking is in the protocol.
- **Network locking (NLM and NSM):** clients lock locally, so a lock coordinates one client's programs only; a client mounting without local locks asks the portmapper for NLM at its first lock, finds none, and fails or hangs (inferred).
- **Acting as each client user:** every access is the daemon's user's, so trees owned by several users aren't served as their owners would see them (§8).
- **Kerberos (RPCSEC_GSS):** AUTH_SYS, and AUTH_NONE as `nobody`; export rules decide which hosts' claims to trust.
- **Stored configuration or state:** no config file, state file, or control socket, so no commands to a running daemon (§9, §10).
- **A portmapper inside `serve`:** `znfsd portmap` is a process apart (§4).

---

## 2. Process overview

![Process overview: znfsd serve, run as one user, with its listeners, programs, and the host file system, registering with the portmapper](docs/images/process-overview.svg)

- **`serve`** ([daemon.zig](src/znfsd/daemon.zig)): builds an export table (§9) and starts libnfsd's service ([service.zig](src/libnfsd/service.zig)): NFS and MOUNT on TCP at each `--bind`, registered with the host's portmapper if one answers, then dropping root (§8), until a signal (§10).
- **`znfsd portmap`:** a process of its own, for hosts without `rpcbind`: libnfsd's `portmap.Server` served by `service.Portmapper`, sharing nothing with `serve` but the binary.
- **Calls:** the dispatcher ([server.zig](src/libnfsd/server.zig)) hands each to its program ([nfs.zig](src/libnfsd/nfs.zig), [mount.zig](src/libnfsd/mount.zig)), reaching files through [files.zig](src/libnfsd/files.zig) and [sys.zig](src/libnfsd/sys.zig); it calls out only to the portmapper.

---

## 3. Source layout

Outside `src/`: [test/torture/](test/torture/README.md) (`znfst`), [test/process/](test/process/README.md), [test/interop/](test/interop/README.md), [tools/perf/](tools/perf/README.md) and [tools/crash/](tools/crash/README.md) with [tools/guest.zig](tools/guest.zig) (guest tools), [.github/](.github/workflows/ci.yml) (CI and release archives), and [docs/](docs/reference.md) (the reference, the [guide](docs/guide.md), and [specifications](docs/specifications/README.md)).

```
build.zig            build, test, check, torture steps
build.zig.zon        the version
src/
  layering.zig       holds imports to the list below,
                     and help's text to docs/reference.md's
  libnfsd/
    README.md        the embedding guide
    root.zig         libnfsd's public API
    xdr.zig          XDR encoding (RFC 4506)
    rpc.zig          ONC RPC, AUTH_SYS, records
    wire.zig         XDR and RPC alone, for znfst
    sys.zig          file-system calls through libc
    quota.zig        per-address and total limits
    uncancelable.zig allocating with cancelation blocked
    exports.zig      rules, clients, UID lists
    local.zig        whether a peer is the host itself
    fh.zig           the file-handle format
    volumes.zig      file systems by stable ID
    files.zig        handles to files and back
    server.zig       dispatch over TCP and UDP
    portmap.zig      portmapper server and client
    service.zig      listeners and registrations
    mount.zig        MOUNT v3
    nfs.zig          NFS v3
    fuzz.zig         fuzz targets
  bench/             znfsd bench, std alone
    root.zig         seed, run, relay
    host.zig         a host's facts
    linux.zig        /proc's text
  znfsd/
    main.zig         global flags, run a command
    cli.zig          argument parsing
    usage.txt        help output
    users.zig        user names, dropping root
    arguments.zig    serve's exports
    daemon.zig       serve
    portmapper.zig   znfsd portmap
```

### Module dependencies

- **One way:** znfsd depends on libnfsd and bench, never the reverse; bench on nothing of libnfsd's (std alone, and libc's `statfs` and `sysctlbyname` on macOS); within a component, a file imports only files above it in the list below, from XDR up to libnfsd's root.
- **Names:** a bare name is a file of the same component; `libnfsd` and `bench` are those components' roots, all znfsd sees of them; `build_options`, the version, imports nothing and isn't listed.
- **Tests count:** an import only a test uses is still an edge, so a test needing a higher layer lives in it (MOUNT and NFS over an adopted connection are tested in [nfs.zig](src/libnfsd/nfs.zig), not [server.zig](src/libnfsd/server.zig)).
- **Checked:** by [layering.zig](src/layering.zig), in `zig build test`: each file's imports must equal its line, every file have one, and no line name a file below it.

<!-- layering: one line per file, `COMPONENT/FILE: IMPORTS`, each import above it -->
```text
libnfsd/xdr:
libnfsd/sys:
libnfsd/uncancelable:
libnfsd/quota:
libnfsd/rpc: xdr
libnfsd/wire: rpc, xdr
libnfsd/exports: rpc, sys
libnfsd/local: exports, rpc
libnfsd/fh: sys
libnfsd/volumes: sys
libnfsd/files: exports, fh, sys, volumes
libnfsd/server: exports, local, quota, rpc, uncancelable, xdr
libnfsd/portmap: rpc, server, xdr
libnfsd/service: portmap, rpc, server, sys, uncancelable, xdr
libnfsd/mount: exports, fh, files, quota, rpc, server, sys, xdr
libnfsd/nfs: exports, fh, files, mount, rpc, server, sys, xdr
libnfsd/fuzz: exports, fh, files, mount, nfs, portmap, rpc, server, sys, xdr
libnfsd/root: exports, fh, files, fuzz, local, mount, nfs, portmap, quota, rpc, server, service, sys, uncancelable, volumes, wire, xdr
bench/linux:
bench/host: linux
bench/root: host, linux
znfsd/cli:
znfsd/users: libnfsd
znfsd/arguments: libnfsd, users
znfsd/daemon: libnfsd, arguments, cli, users
znfsd/portmapper: libnfsd, cli, daemon, users
znfsd/main: bench, arguments, cli, daemon, portmapper, users
```

---

## 4. RPC serving: [server.zig](src/libnfsd/server.zig), [service.zig](src/libnfsd/service.zig)

### Programs and ports

| Program | Number | Version | Port |
| --- | --- | --- | --- |
| Portmapper (`znfsd portmap`, or the host's) | 100000 | 2 | 111 |
| NFS | 100003 | 3 | 2049 |
| MOUNT | 100005 | 1–3 | 20048 |

- **TCP alone:** NFS and MOUNT listen and register on TCP only, as over UDP a forged source would turn a READ or READDIRPLUS of under 150 bytes into up to 64 KiB aimed at others; the portmapper keeps UDP, which clients query it over.
- **MOUNT 1 and 2:** NULL, EXPORT, DUMP, UMNT, and UMNTALL are answered as version 3's, whose layout they share, for macOS's `showmount`, `/net`, and `umount`; MNT, which can't carry NFS v3's 64-byte handles, answers PROC_UNAVAIL (`Mount.inVersions1And2`).
- **Dual stack:** `0.0.0.0` and `::` together, the default, bind one dual-stack `::` socket, as Zig 0.17 can't make a TCP listener IPv6-only and on Linux the two would collide.
- **Collisions:** a registration or bound port znfsd needs is fatal, so it never silently shares duties with the host's NFS services.
- **Adopted connections:** `server.serveConnection` serves one the embedder accepted (vsock, say) with every program given, without listener or portmapper; its unspecified address stands for other families and counts in no per-address limit.

### The portmapper

Behavior is in [docs/reference.md](docs/reference.md#portmapper); the mechanisms:

- **Waking macOS's:** the probe first connects to `/var/run/portmap.socket`, so launchd starts the on-demand `rpcbind`, and retries pings for up to 15 s (else 1 s), as launchd waits 10 s to relaunch a recently run daemon and pings fail at once until `rpcbind` binds.
- **Optional registration:** libnfsd's `.optional`, with `Config.unregistered` saying why, as a missing portmapper costs only clients that can't name ports.
- **Apart from `serve`:** so restarting `serve` can't take other programs' registrations down with it.
- **Owners:** as Linux's `rpcbind` (`is_localroot` and `map_unset`, [security.c](https://git.linux-nfs.org/?p=steved/rpcbind.git;a=blob;f=src/security.c)), told by the caller's port; on macOS, where any user binds reserved ports, every caller is `unknown`'s (`portmap.ReservedPorts`).
- **Registrar's port:** as root, the registrar binds one of 512 to 1023 as libtirpc's `bindresvport` would, skipping `/etc/bindresvport.blacklist`'s or `portmap.default_reserved_skips`, as it holds that port until exit, when unregistering reuses it.
- **Outgoing calls:** each of two attempts waits until its own deadline, counting replies only from the address called, so stray datagrams can't stall unregistering at exit.

### Requests

1. **Record:** a record-marked TCP fragment sequence, or a portmapper datagram. A TCP reader takes one of 16 slots per record, waiting while all are busy, and answers it in a task of its own, so a slow call doesn't hold up the rest.
2. **Header:** XDR decodes the RPC call header; program, version, and procedure select a handler.
3. **Handler:** resolves handles (§7), checks the caller against its export's rule for the procedure's class (§5), acts as the daemon's user, and encodes the reply, attributes as stored, with the inode as the fileid.
4. **Reply:** written whole, under the connection's lock, as its call ends, so replies may go out of order, matched by XID.

### Call buffers

- **Record buffers:** grow as bytes arrive, at most doubling them, so announcing a large record costs nothing; only those of 4 KiB or less are kept for the next.
- **Reply buffers:** taken once the record is read, sized by the program's bound on the call's results (NFS's 1 KiB plus the data or path asked for; MOUNT's and the portmapper's lists as they then stand, sending what fits), so a GETATTR holds 1 KiB, not a megabyte.
- **READ:** reads file data straight into its reply buffer, after the fields before it, so data is copied once.
- **Budget:** both buffers are held only while the call runs, from a budget of 256 MiB, 64 MiB per address, waiting for room; a call waits only while some call not waiting holds room, so calls can't all wait on each other.

### Connections and timeouts

- **Timeouts:** `write_timeout` (2 minutes) for a reply's write, `record_timeout` (30 s) between a record's bytes or before a new connection's first, and `idle_timeout` (6 minutes) with no call in flight and no bytes, as Linux's server; each closes the connection, and clients reconnect.
- **Connection caps:** 1024 in all, accepted or adopted, at most half the soft descriptor limit (raised to the hard limit at start), and 128 per address; while descriptors or memory run out, accepting backs off up to a second at a time, rather than spin.
- **Throttled logs:** what connections and datagrams log, which strangers cause before any rule is checked, goes through `throttled`: each message at most once a second, process-wide, the next counting those left out.
- **Strangers:** the server layer serves any program, so it can't tell admitted hosts from strangers when caps fill ([Limit](docs/reference.md#resource-limits)).

---

## 5. Exports and access: [exports.zig](src/libnfsd/exports.zig), [mount.zig](src/libnfsd/mount.zig)

### Export rules

Rules, matching, and reserved ports are in [docs/reference.md](docs/reference.md#exports); the mechanisms:

- **Rule:** (path, client, options), the options two `exports.Uids` lists and the flags `setid` (§6) and `insecure`, all empty or off in libnfsd, so a rule shares nothing until its embedder says; `exports.Table.check` refuses a second rule for one path and client.
- **Where checked:** `Table.match` and `Table.admits`, with the caller's address and port (`Rule.admitsPort`, `exports.fromReservedPort`), for every NFS procedure but NULL and for MNT; EXPORT by address alone (`Table.matchHost`); DUMP, UMNT, and UMNTALL touch only the caller's records.
- **The host itself:** the server layer, which alone holds the socket, tells per connection as it starts and per datagram whether the peer is the host (`server.Context.local`, carried to rules as `exports.Peer`), for `*` to leave out ([local.zig](src/libnfsd/local.zig)).
- **How:** loopback, the connection's own address (`getsockname`), or an interface's (`getifaddrs`, link-local ones by interface), at most 1024, read at the first connection and reread on a miss at most once a second, process-wide, as every other host's connection misses.
- **Embedders:** one calling `server.dispatch` itself sets `Context.local` (false by default); an adopted connection's unspecified address is never the host's, and its port 0 counts as reserved, as the embedder vouches for it.
- **Root spellings:** wherever a path is built from a name (MNT, LOOKUP, READDIRPLUS, creation), an entry whose device and inode, statted fresh, are an export root's takes the rule's path, so a case-insensitive file system's other spellings can't escape a nested export's rule.
- **Name filter:** the stat only where the names are equal ignoring ASCII case, or either isn't ASCII, so it's rare.
- **Roots held in place:** as paths decide exports, clients can't move or remove an export root or a directory holding one, nor put a file in a missing nested root's place, nor rename a directory onto a missing root's ancestor's (`Table.takesRootsPath`), which could bring a root in beneath it.

### Access by UID

Each procedure's class is in [docs/reference.md](docs/reference.md#identity-and-access) (`Options.mayRead`, `Options.mayWrite`); the mechanisms:

- **Before resolving:** `find` checks the rule of the export a handle names (`exportWithId`), so a refused caller gets one answer whether the file exists or not: ACCES where a rule of that export covers its host, else STALE, as IDs hash export paths and ACCES would confirm a guess.
- **After resolving:** the rule of the export holding the resolved path; LOOKUP and READDIRPLUS reach a nested export's root only under its own rule, so a parent's rule tells nothing of it.
- **ACCESS:** answers by class and the daemon's own access, so clients trusting it (macOS's) don't offer what would fail.
- **The OS's checks:** are against the daemon's user, so a file the daemon may not write is refused to every writer.

### MOUNT

- **By name:** MNT takes its path by name (`mount.byName`: empty and `.` components dropped, each `..` removing the one before), and must find it inside an export admitting the caller's host (`Table.mayHold`) before looking anything up.
- **Why:** so a host can't make the daemon walk paths elsewhere, which could block on a dead mount or trigger an automount (macOS's `/net/HOST`, Linux's autofs) connecting to hosts of its choosing.
- **Then:** a link-free stat, refusing a link in any component, the last included; NOENT and NOTDIR come only from it, anything else is ACCES, so MNT can't probe what exists elsewhere. UID lists don't apply, as clients mount as root.
- **UMNT:** takes its path by name too, to find MNT's record, respelling roots only in a path that may lie in an export admitting the caller's address (`Table.mayHoldHost`); others it compares as given, touching no file system, as MNT recorded none of them.
- **Records:** in memory only (znfsd sets no `mount.Store`), limited by a `quota.Limits` ([quota.zig](src/libnfsd/quota.zig)), whose values are in [docs/reference.md](docs/reference.md#resource-limits); records an embedder restores at start are exempt.
- **Past the limits:** MNT of a path the host hasn't recorded answers SERVERFAULT, a server-side want, as ACCES would send an administrator to the rules.

### Confinement

- **Descriptors:** never bare paths: a handle's cached path is opened refusing links in every component (`O_NOFOLLOW_ANY`, `openat2`'s `RESOLVE_NO_SYMLINKS`), its inode checked, and entries changed relative to it (`openat`, `renameat`), so a directory swapped for a link can't redirect an operation.
- **Metadata:** stats, link reads, and file-system queries go through the parent opened for search only (`O_PATH`, `O_SEARCH`) under the same rule; READDIRPLUS stats entries relative to the directory it reads; a renamed directory's cached descendants move with it.
- **`realpath`:** which Zig discourages ([#19353](https://github.com/ziglang/zig/issues/19353)), only for export paths, once at start, which must resolve as their giver named them.

### One file system per export

- **Same file system:** a file is in an export only if its device, and on Linux its mount (`statx`'s unique mount ID), are the root's (`files.sameFileSystem`), as Linux's nfsd without `crossmnt` tells mounts apart; so a bind mount, even of the same file system, is another, as is a Btrfs subvolume.
- **Crossings:** LOOKUP and MNT answer ACCES for another file system but an export's root; READDIR lists the name, unable to tell without a stat, and READDIRPLUS lists it without attributes or handle.
- **Mount points:** Linux's nfsd shows the directory beneath instead, which a server reaching files by path can't reach.
- **Stale:** a handle resolving to a file on another file system (something mounted over its path since) is stale (§7).
- **Fileids:** inode numbers, as every file an export hands out shares its root's file system; a nested export on another shows its own beneath its parent's, which Linux's client takes for a mount of its own by the changed `fsid` (inferred).

---

## 6. NFS procedures and sync: [nfs.zig](src/libnfsd/nfs.zig)

### Sizes

- **`wtpref`:** 64 KiB, steering macOS past a stall, as it lowers any larger `wsize` to it; Linux takes it when `wsize` is unset; Windows keeps 1 MiB. Other values are in [docs/reference.md](docs/reference.md#protocol).
- **macOS's stall:** its client holds each WRITE's 16 KiB mbuf clusters until the reply and sleeps seconds when its pool runs short, so WRITEs past 128 KiB are slow against any server; without `wsize`, it writes 32 KiB.

### Writes

- **Stable:** FILE_SYNC and DATA_SYNC writes reach storage (`fsync`) before the reply.
- **UNSTABLE:** left to COMMIT, which syncs the whole file, as Linux's server does for `sync` exports; on Linux each UNSTABLE WRITE starts its data's writeback (`sys.startWriteback`, `sync_file_range`), so the disk keeps up with the network.
- **Opening to sync:** for writing, else, refused for want of permission or as a running program (Linux's `ETXTBSY`), for reading.
- **No pre-op attributes:** in WRITE's wcc, as the handle's lookup isn't atomic with the write.
- **Write verifier:** the start time, so clients resend whatever a restart may have lost.

### Directory changes and new files

- **Directory sync:** each change syncs its directory before the reply, RENAME both, as RFC 1813 §1.6 requires.
- **Lookups only:** the directory is opened for lookups only (`O_PATH`, `O_SEARCH`), so write and search permission suffice (0300); macOS syncs that descriptor, but Linux's `fsync` refuses `O_PATH`, so there it's reopened for reading, else its file system is synced.
- **New files:** CREATE and MKDIR sync the new file or directory first; MKDIR's is owner-readable until its mode is set, so it opens. CREATE UNCHECKED of an existing file syncs only its truncation; a retransmitted EXCLUSIVE CREATE syncs its directory again.
- **Owners:** new files are the daemon's user's, whatever owner a client asks for, as one creating as root sends its own.
- **Set-ID bits:** cleared from every mode a client sets (`Options.clientMode`) unless the rule gives `setid`, as the OS lets the daemon set them on its own files.
- **Unopenable files:** a new link, device, or FIFO, and LINK's file, can't be opened safely (a link not at all, a device or FIFO with effects, and read may be denied), so it reaches storage with its directory's sync, which journaling file systems carry.

### Attribute changes

- **How SETATTR syncs:** a file opened as for COMMIT (owner override included, §8); a directory for reading; links, devices, FIFOs, and what neither opens, through their file system: `syncfs` on Linux, their directory's sync on macOS, which has none; truncation alone syncs only the file.
- **`syncfs`:** refuses a directory opened for lookups only, so it takes the directory opened for reading, else its nearest readable ancestor on the same file system, as an unchanged directory's own sync carries nothing.
- **Owners and times:** go through the file's directory (`fchownat`, `utimensat`, following no link), opened for lookups only, so they need its search permission, not read, nor the file open; LINK opens the file's directory so too. Modes go to the file (§8).
- **Owner first:** an owner or group change goes to the OS before the mode, as it can clear set-ID bits, so its refusal (`EPERM`, PERM) comes before any change; one equal to the file's is left out, so `cp -p` succeeds where owners match.

---

## 7. File handles: [fh.zig](src/libnfsd/fh.zig), [files.zig](src/libnfsd/files.zig), [volumes.zig](src/libnfsd/volumes.zig)

### Format

```
version │ kernel handle's type, flags, length
│ export ID │ filesystem ID │ inode │ generation
│ kernel handle
```

- **Size:** 64 bytes, NFS v3's most, zero-padded, the last 36 for the kernel's handle; format version 2; another version or length, or a kernel handle past 36 bytes, answers BADHANDLE (`fh.Handle.decode`).
- **Nothing stored:** a handle names a file without its path, so it survives renames, and nothing about it must reach the disk before a reply.

### Filesystem IDs and fileids

- **From the UUID:** where a file system has one, so handles outlive remounts that renumber devices (Btrfs's at each mount): Linux's `f_fsid` for ext2–4, Btrfs (each subvolume its own), ZFS, and F2FS; XFS's `FS_IOC_GETFSUUID`, hashed; macOS's `ATTR_VOL_UUID`, hashed; else the device number.
- **Shared UUIDs:** (cloned disk images) share an ID; their handles differ by export, and resolve only on their export root's file system.
- **Cache:** IDs are worked out once per device and mount (Linux's unique mount ID, never reused, tells a reused device number apart), for up to 4096 file systems, then afresh each time.
- **macOS:** keys file systems by device number alone, so IDs of devices no longer mounted (`getfsstat`) are dropped when a handle is made, at most once a second.
- **Fileids:** inode numbers, unique within the one file system an export holds.

### Generation

- **Linux:** a hash of `statx`'s birth time (0 when unreported), which needs no open, as ext4 and XFS reuse a removed file's inode number at once; new inodes are stamped from a coarse clock (a jiffy), unless a fine-grained time was handed out since.
- **Not `FS_IOC_GETVERSION`:** it needs a file opened for reading, which LOOKUP and READDIRPLUS needn't open, devices and FIFOs can't safely, and the daemon may lack read permission for.
- **macOS:** 0, for a root `serve` too, so handles don't depend on the user serving: `st_gen` is reported to root only, and APFS and HFS+ never reuse inode numbers.

### Resolution

A handle resolves within its export and on its root's file system (§5), in three steps, else `NFS3ERR_STALE`:

1. **The last-known path:** kept per export (so a file reached through two exports keeps each one's rules), recorded by MNT, LOOKUP, READDIRPLUS, creation, and resolution, and moved by NFS renames; used if the file there is still the handle's (filesystem ID, inode, generation).
2. **The export root** the handle names.
3. **The kernel:** on Linux, `open_by_handle_at` (`O_PATH`) with the handle `name_to_handle_at` took, if it fit, through the export root opened per lookup and never held, so it can unmount, then the descriptor's path in `/proc/self/fd`; on macOS, `fsgetpath` with the volume's `f_fsid` and the inode.

- **The kernel's path:** respelled at export roots (§5), as the kernel spells names as the disk does; it must lie in the handle's export, not be deleted, and stat as the handle's file, and becomes the last-known path.
- **Root file systems:** each export root's device and mount, as last statted, are kept beside the path cache (at most 4096 roots) and read under its lock, so a file found on them costs no stat of the root.
- **A mount laid over a root:** a file not on the kept device and mount restats the root, keeping what it finds.
- **Path cache:** recorded or used paths go in the newer of two generations (65536 paths and 16 MiB each), and when it fills, the older is dropped; a rename lengthening paths drops those that would overfill theirs, walking both generations under the cache's lock.
- **Counting:** each path is counted out as it's removed, so the count is what's held even when an allocation fails partway; RENAME updates the cache best-effort, so a done rename still syncs and answers by its own result.
- **Connectable handles:** used where the kernel offers them (`AT_HANDLE_CONNECTABLE`, Linux 6.13+), encoding the directory, as a plain handle to a file the kernel no longer caches opens with no path to check.
- **`CAP_DAC_READ_SEARCH`:** `open_by_handle_at` needs it; effective, it would let every access read past modes, so `Files.init` lowers it, keeping it permitted (`sys.lowerReadSearch`, `capset` before any thread starts, so each inherits that).
- **Raised:** `sys.openByHandle` raises it in its thread around `open_by_handle_at` alone; nothing between waits, so the call stays on one thread, as capabilities are per thread. Refused (`EPERM`), files are found by last-known path only.

---

## 8. Identity and access: [nfs.zig](src/libnfsd/nfs.zig), [sys.zig](src/libnfsd/sys.zig), [daemon.zig](src/znfsd/daemon.zig)

### One user

Behavior is in [docs/reference.md](docs/reference.md#identity-and-access) and [its `serve` section](docs/reference.md#serve); the mechanisms:

- **One identity:** once serving, `serve` never changes its credentials, per thread or process, so the OS checks every access against its user, new files are that user's, and no task's identity depends on its thread (§11).
- **Refusing root:** `daemon.runAs` refuses root (`sys.isRoot`) without `--run-as`, whose USER `users.runAs` resolves ([users.zig](src/znfsd/users.zig)); `users.retained` refuses root kept otherwise (`getresuid`, and `capget`, ambient capabilities being permitted too).
- **Dropping root:** as root, `serve` binds and registers first, then, in `Config.after_bind`, calls `initgroups`, `setgid`, and `setuid`, which as root sets the real, effective, and saved IDs, in every thread (libc broadcasts them).
- **Checked after:** `setuid(0)` must fail, and `setgid(0)` unless USER's GID is 0 (Alpine's `sync`), the real and effective IDs must be USER's, and on Linux no capability may remain (`capget`); otherwise `serve` exits 1.
- **`portmap`:** drops root the same way once bound, to `nobody` without `--run-as`, and refuses a real or saved UID of 0 as `serve` does; started as another user, it keeps the capabilities granted, as binding 111 without root needs one.

### Owner override

- **Override:** for a writer, an open refused on a file the daemon's user owns briefly grants the owner read and write, through the directory opened for lookups only (so a 0711 directory serves), then restores the mode, checking the inode throughout, as Linux's server's owner override.
- **Through the file itself:** both changes, and SETATTR's mode, go to the file, not its name (`sys.Held`), so a rename or swap meanwhile (`RENAME_EXCHANGE`, `RENAME_SWAP`) can't carry them to another file, such as a hard link to a daemon's file outside the export.
- **Linux:** an `O_PATH` descriptor on the file, checked by device and inode, changed by `fchmodat2` with `AT_EMPTY_PATH`, needing no permission on the file.
- **macOS:** which can't open a file its owner can't read, the volume's lookup by ID (`/.vol/DEV/INODE`), else the name after a stat shows it still names the file; the restore goes through the descriptor just opened, where that's the file.
- **Locks:** overrides and SETATTR's mode changes hold the file's lock from reading the mode to restoring it, so two can't restore each other's temporary mode, nor undo a SETATTR made meanwhile.
- **Stripes:** 64, keyed by device and inode, each found by a stat and rechecked after, so an open that blocks despite being nonblocking (a hung network or FUSE file system) holds up only files sharing its stripe.
- **Readers:** get only what modes allow, as nothing changes a mode for them.

---

## 9. Exports on the command line: [arguments.zig](src/znfsd/arguments.zig), [daemon.zig](src/znfsd/daemon.zig)

The grammar, defaults, checks, and log are in [docs/reference.md](docs/reference.md#exports); the mechanisms:

- **Parsing:** each export is split at unescaped colons, so IPv6 clients, last, need no escaping; paths go through `realpath` once, at start.
- **UID lists:** one grammar, libnfsd's `Uids.parse`; names go to znfsd's `Uids.Names` for `getpwnam`, before binding; a list repeated in a rule is merged (`Options.given`); `arguments.writeRules` logs the table as resolved.
- **Nothing written:** no config, state, or lock file, or socket, so no stored state can disagree with a running daemon, and several `serve`s keep apart by their ports alone (§4).
- **Restarts:** changing exports means restarting; clients retry meanwhile (hard mounts wait, soft ones fail after their timeout), handles survive (§7), and UNSTABLE data is resent for the new verifier (§6); mount records start empty, as RFC 1813 §5.2.2 allows.

---

## 10. Stopping

- **`sigwait`:** each process blocks its signals before binding, so none sent once a port listens takes its default action, and waits for them in its main task; SIGINT and SIGTERM cancel the service's group; `serve` also takes SIGHUP there, and goes on.
- **SIGINT ignored at start:** it stays ignored, as POSIX intends for background jobs, and out of the blocked and waited set, as Linux hands `sigwait` a blocked signal though it's ignored, where macOS discards it.

---

## 11. Concurrency and I/O

| Shared thing | Protection | Notes |
| --- | --- | --- |
| The export table | none needed | Built once at start, read-only after. |
| Last-known paths | the path cache's lock | |
| A file's mode during an owner override | its stripe of the override locks | Held only for calls that don't wait, but a hung file system's open (§8). |
| Mount records | MOUNT's lock | Bounded per address and in all (§5). |
| A TCP connection's replies | a per-connection write lock | Replies written whole, in any order. |
| Call buffers | the process-wide budget | Calls wait only on calls not waiting (§4). |

- **`std.Io`:** everything that waits goes through it, so libnfsd runs on whatever implementation its embedder chooses; znfsd's is a build rule (§14).
- **File-system calls:** through libc in [sys.zig](src/libnfsd/sys.zig), as `std.Io`'s file model lacks owners, modes, and link-free resolution; they return errno values, and under `std.Io.Threaded` run on worker threads. Linux system calls are made directly where libc lacks them.
- **Any thread:** as the server never changes its credentials, a task may run on any thread and wait anywhere.
- **Handlers uncancelable:** `server.dispatch` blocks cancelation, as `std.Io` reports one once and a handler answers it with a status, so the loop would serve on; blocked, it waits for the handler (none waits on a client), then ends the loop at its next wait.
- **Allocating uncancelably:** tasks canceled to stop allocate, free, and start tasks with cancelation blocked ([uncancelable.zig](src/libnfsd/uncancelable.zig)), as Zig 0.17.1's `DebugAllocator` on macOS drops a cancelation ([fixed](https://codeberg.org/ziglang/zig/pulls/36010) after 0.17.1).
- **Why:** `std.Io` then makes every wait of that task uncancelable, so a listener would stay in `accept`, a connection reading, and `service.run` in its `await`, for good.
- **Where:** tasks start through `uncancelable.groupConcurrent`; `service.run`'s arena allocates through `uncancelable.Allocator`; call and UDP buffers are allocated blocked (§4). Embedders may give libnfsd any allocator.
- **Passing cancelation on:** a task seeing `error.Canceled` passes it on rather than going on, as nothing reports it again: the portmapper probe returns it.

---

## 12. Error handling

- **Parsing never trusts lengths:** [xdr.zig](src/libnfsd/xdr.zig)'s `Decoder` checks each length before taking it, failing with `Truncated` or `TooLong`, which a program answers GARBAGE_ARGS.
- **RPC errors:** another RPC version is RPC_MISMATCH; bad credentials AUTH_BADCRED; a flavor other than AUTH_SYS and AUTH_NONE AUTH_TOOWEAK; an unserved version PROG_MISMATCH, naming the lowest and highest served.
- **Server-side failures:** a reply that can't be encoded, or memory that runs out, answers SYSTEM_ERR for that call.
- **File-system errors:** each call in [sys.zig](src/libnfsd/sys.zig) returns an errno, mapped by `Status.fromErrno`; a failed sync answers IO.
- **Connections:** framing errors, records past their limit, and timeouts close one connection.
- **Exit status:** as [docs/reference.md](docs/reference.md#cli) gives; a usage error prints that command's lines of the usage text (`cli.writeUsageError`).

---

## 13. Platform notes

| Concern | Linux | macOS |
| --- | --- | --- |
| Link-free opens | `openat2` with `RESOLVE_NO_SYMLINKS` | `O_NOFOLLOW_ANY` |
| Search-only directories | `O_PATH`, opened again for reading to sync | `O_SEARCH`, synced as is |
| Mode changes | `fchmodat2` on an `O_PATH` descriptor (`AT_EMPTY_PATH`) | `fchmodat` by ID (`/.vol/DEV/INODE`), else by a checked name |
| Flushing a file | `fsync` | `F_FULLFSYNC`, falling back to `fsync`, as `fsync` stops at the drive's cache |
| File-system sync | `syncfs` | none: the directory's sync |
| Filesystem ID | `f_fsid` from the UUID; XFS's `FS_IOC_GETFSUUID` | `ATTR_VOL_UUID` |
| Generation | hash of `statx`'s birth time | 0 (`st_gen` is root's only) |
| Finding files by handle | `open_by_handle_at`, when granted `CAP_DAC_READ_SEARCH` | `fsgetpath` (needs none) |
| Remounted file systems | unique mount IDs, never reused | `getfsstat`, dropping unmounted devices' IDs |
| One file system per export | device and mount ID | device |
| Portmapper | the system's `rpcbind`, or `znfsd portmap` | launchd's on-demand `rpcbind`, woken through `/var/run/portmap.socket` |
| Service manager | systemd (`User=`, `AmbientCapabilities=`) | launchd (`UserName`) |

Hosts are macOS and Linux on x86_64 and aarch64; Windows and Android aren't.

---

## 14. Build and test

### Rules

- **Commands:** steps in [build.zig](build.zig) (`zig build -l`), jobs in [ci.yml](.github/workflows/ci.yml), and what each covers in [DEVELOPMENT.md](DEVELOPMENT.md#building), [its test tiers](DEVELOPMENT.md#test-tiers), and [Releasing](DEVELOPMENT.md#releasing); this section copies none of them.
- **Runtime:** znfsd runs on `std.Io.Threaded`, with `std.heap.c_allocator`, but Debug builds' leak-checking one; switching `Io` touches only znfsd's `main`.
- **Version:** from [build.zig.zon](build.zig.zon) alone, passed as `build_options.version`; a release tag fails unless it matches and [CHANGELOG.md](CHANGELOG.md) has its section.
- **`znfst` apart:** it sees libnfsd only through [wire.zig](src/libnfsd/wire.zig) (XDR and RPC), as [build.zig](build.zig) gives it no other module, so it can't share the server's mistakes; open findings' cases ([known.zig](test/torture/known.zig)) must fail.
- **Guest tools:** what runs in a test VM is a static Zig binary built on the host, not a script ([perf](tools/perf/README.md), [crash](tools/crash/README.md), [interop](test/interop/README.md)), sharing only [guest.zig](tools/guest.zig).
- **Fuzzing:** every parser of untrusted input has a target in [fuzz.zig](src/libnfsd/fuzz.zig), but bench's, in [root.zig](src/bench/root.zig), each listed in [SECURITY.md](SECURITY.md).
- **CI:** skips changes to docs alone, but this file, [docs/reference.md](docs/reference.md), and [libnfsd's guide](src/libnfsd/README.md), which tests read; tags never skip.
- **Supply chain:** actions by commit, images by digest, Zig by SHA-256 ([.github/zig.sh](.github/zig.sh)), minisign-checked when pinned; the token read-only outside the release job, and kept by no checkout (`persist-credentials: false`).

### How

- **Runtime:** `std.Io.Threaded` is Zig 0.17's only `Io` that can run a server: `std.Io.Evented` stubs TCP listen and accept on Linux (io_uring), and UDP bind too on macOS (Grand Central Dispatch).
- **Allocator:** not std's for ReleaseSafe, which never reuses memory, nor `std.heap.smp_allocator`, which grows without bound when blocks are freed on other threads than allocated them, as call buffers are.

---

## 15. Status

Everything in sections 2 to 13 is built. Deferred work (NFS v4 and file-system backends) is in [docs/reference.md](docs/reference.md#status); test results by hand, the interoperability, performance, crash-consistency, and traceability routines, and their findings are in [DEVELOPMENT.md](DEVELOPMENT.md#routine), each naming the commit it ran at.
