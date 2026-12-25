# znfsd architecture

znfsd is an NFS v3 server for Linux and macOS hosts, written in Zig, serving macOS, Linux, and Windows clients. One library, libnfsd, holds the protocols (NFS, MOUNT, and a portmapper); znfsd is its CLI daemon, run as one user, its exports on its command line, storing nothing.

This document covers how it works: processes and tasks, each module's job, the data between them, and the reasons behind them. What znfsd does is in [docs/reference.md](docs/reference.md), which cites this document by section (§); plans and findings are in [DEVELOPMENT.md](DEVELOPMENT.md). "RFC 1813 §x" refers to [NFS v3's specification](docs/specifications/rfc1813.txt).

---

## 1. Goals and constraints

| Goal | Consequence for the design |
| --- | --- |
| Few options, sensible defaults | Every export is sync, on its root's file system alone (no crossmnt), no subtree check, and AUTH_SYS; ports are fixed; a rule's options are two UID lists, `writers` and `readers`, and two flags, `setid` and `insecure`. |
| One user | `serve` runs as one user, meant to be the exports' owner, never root, and never acts as a caller; client UIDs only select what a call may do (§5, §8). |
| Nothing stored | Exports come from the command line; mount records and handles' paths live in memory; changing exports is a restart, which clients ride out, as handles survive it (§7, §9). |
| Embeddable | libnfsd has no CLI, no database, and no fixed I/O model: the embedder supplies an `Io`, an `Allocator`, an export table, and, if it likes, connections it accepted itself. |
| Untrusted networks | Every parser is bounded and fuzzed ([SECURITY.md](SECURITY.md)); everything a host can grow is capped per address and in all (§4, §5); strangers learn nothing (§5). |
| Confinement | Files are reached through descriptors that follow no symbolic link in any component, and handles resolve only within their export (§5, §7). |
| Linux and macOS hosts | File-system calls go through one thin layer, [sys.zig](src/libnfsd/sys.zig), with per-OS branches (§13). |

### Non-goals

Left out to keep the server small; each is a decision in [docs/reference.md](docs/reference.md).

- **NFS v4.** Deferred, supported by design; its locking is in the protocol.
- **Network locking (NLM and NSM).** Clients mount with locks kept local (Linux's `nolock`, macOS's `locallocks`, Windows's `-o nolock`), so a lock coordinates programs on one client, not across clients or with the server's own. A client mounting without them asks the portmapper for NLM at its first lock, finds none, and fails or hangs (inferred), which znfsd can't change.
- **Acting as each client user.** Every access is the daemon's user's; UID lists decide what each caller may do (§5, §8).
- **Several users' trees.** Every file is the daemon's user's to read and write, so trees owned by several users (home directories) aren't served as their owners would see them, and permissions between client users aren't enforced (§8).
- **Kerberos (RPCSEC_GSS).** AUTH_SYS, and AUTH_NONE as `nobody`; export rules decide which hosts' claims to trust.
- **Stored configuration or state.** No config file, state file, or control socket, so no commands to a running daemon (§9, §10).
- **A portmapper inside `serve`.** `znfsd portmap` is a process apart (§4).

---

## 2. Process overview

![Process overview: znfsd serve, run as one user, with its listeners, programs, and the host file system, registering with the portmapper](docs/images/process-overview.svg)

`serve` ([daemon.zig](src/znfsd/daemon.zig)) parses its exports into an export table, logs each rule as resolved, and starts libnfsd's service ([service.zig](src/libnfsd/service.zig)): a TCP listener for NFS and MOUNT at each `--bind` address, registered with the host's portmapper if one answers, dropping root for `--run-as`'s user once they are. It serves until SIGINT or SIGTERM, then unregisters and exits 0; SIGHUP is ignored, as there's nothing to reload.

`znfsd portmap` is a process of its own, for hosts without `rpcbind`: libnfsd's `portmap.Server` served by `service.Portmapper`, sharing nothing with `serve` but the binary.

Clients' calls reach libnfsd's dispatcher ([server.zig](src/libnfsd/server.zig)), which hands each to its program ([nfs.zig](src/libnfsd/nfs.zig), [mount.zig](src/libnfsd/mount.zig)); file access goes through [files.zig](src/libnfsd/files.zig) and [sys.zig](src/libnfsd/sys.zig). The only calls the server makes are to the local portmapper.

---

## 3. Source layout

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
test/
  torture/           znfst, the protocol test client
  interop/           interop: Linux's client against znfsd
  process/           the built znfsd as processes
tools/
  perf/              the performance baseline's tools
  guest.zig          what guest tools share
docs/
  reference.md       what znfsd does
  specifications/    the specifications followed
  images/            figures for this document
.github/
  workflows/ci.yml   CI and releases
  dist.sh, zig.sh    archives; a pinned Zig
```

### Module dependencies

Modules depend one way: znfsd on libnfsd and bench, never the reverse, bench on nothing of libnfsd's (std alone, and libc's `statfs` and `sysctlbyname` on macOS), and within each, a file imports only files listed above it here, so the layers read bottom up: XDR and system calls, then RPC, exports, and handles, then serving and the portmapper, then the programs (MOUNT, NFS), then the fuzz targets and libnfsd's root, which gathers them for embedders. A bare name is a file of the same component; `libnfsd` is libnfsd's root, the only part of it znfsd sees, as `bench` is bench's; `build_options`, the version from [build.zig](build.zig), imports nothing and isn't listed. Tests count: an import a test alone uses is still an edge, so a test needing a higher layer lives in that layer (MOUNT and NFS over an adopted connection is tested in [nfs.zig](src/libnfsd/nfs.zig), not [server.zig](src/libnfsd/server.zig)). [layering.zig](src/layering.zig), run by `zig build test`, reads this list and fails when a file's imports differ from its line, a file is missing, or a line names a file below it.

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

NFS and MOUNT listen on TCP alone at every `--bind` address, and are registered for TCP alone: over UDP, any host could forge a call's source, and a READ or READDIRPLUS of under 150 bytes draws up to 64 KiB, so they would amplify floods aimed at others; Linux's `rpc.nfsd` serves no UDP by default either (`nfs.conf`'s `udp=n`; inferred). The portmapper keeps UDP, which clients query it over (below). Each program is registered in each version it serves; a call in another version answers PROG_MISMATCH, naming the lowest and highest served. MOUNT's versions 1 and 2 serve all but MNT, whose arguments and replies have version 3's layout, for macOS's `showmount` and `/net`, which ask version 1, and its `umount`, which sends version 1's UMNT; their MNT, whose handles can't carry NFS v3's 64-byte ones, and the rest answer PROC_UNAVAIL (`Mount.inVersions1And2`). When both `0.0.0.0` and `::` are requested, as by default, znfsd binds one dual-stack `::` socket instead, which also serves IPv4: Zig 0.17 can't make a TCP listener IPv6-only, and on Linux the two would collide. Any existing registration or bound port that znfsd needs is fatal, which keeps it from silently sharing duties with the host's own NFS services. The ports are above 1024, so `serve` needs no privilege to bind them; `--nfs-port` and `--mount-port` move them, so several users can each run a `serve`, only one of which can register (below).

Embedders can also adopt connections they accepted themselves (vsock, say): `server.serveConnection` serves each with every program given, dispatched by program number, with no listener or portmapper. An adopted connection's address is unspecified, standing for other address families, and counts in no per-address limit.

### The portmapper

At startup, znfsd probes port 111 at `127.0.0.1`; on macOS, it first connects to `/var/run/portmap.socket`, which makes launchd start the on-demand `rpcbind`, and retries for up to 15 seconds: launchd waits 10 seconds before relaunching a daemon that recently ran, and until `rpcbind` binds, pings fail at once rather than time out. `rpcbind` exits when idle, but stays while it holds registrations. If a portmapper answers, znfsd registers NFS and MOUNT with it, and unregisters at exit; otherwise it warns, naming `rpcbind`, `znfsd portmap`, and `--no-portmap`, and serves unregistered (libnfsd's `.optional` registration, which tells `Config.unregistered` why), as a missing portmapper costs only clients that can't name ports. With `--no-portmap`, it skips the portmapper entirely, and the warning. A portmapper maps each program and version to one port, so of several `serve`s on one host only the first registers; the rest find NFS registered and exit unless given `--no-portmap`.

`serve` never runs a portmapper itself, so it never holds port 111, and a restart of it doesn't take every other program's registrations down with its portmapper. `znfsd portmap` probes the same way before binding (waking macOS's `rpcbind` for 111), and refuses to start where one answers, as two would split registrations. Its table, in memory only, takes SET and UNSET only from loopback, at most 1024 mappings, so a DUMP fits its 64 KiB TCP records. Over UDP, it answers DUMP only from loopback: a datagram's source can be forged, and a full table's DUMP is about 500 times its call, so it would amplify floods aimed at others; `rpcinfo -p` asks over TCP. Each mapping has an owner, as Linux's `rpcbind` tells them apart (`is_localroot`, [security.c](https://git.linux-nfs.org/?p=steved/rpcbind.git;a=blob;f=src/security.c)): a call from a reserved port, which only root can bind, is the superuser's, any other `unknown`'s; SET over an existing mapping fails whoever's it is, and UNSET of a mapping another owns fails unless from the superuser (`map_unset`), and the last 64 mappings are kept for the superuser, so other local users can neither undo, replace, nor crowd out root programs' registrations. `serve` started as its user registers as `unknown`, as an unprivileged program does under `rpcbind`: any local user can register NFS first or undo its registrations, while one started as root registers from a reserved port (before dropping root, with `--run-as`, §8), so on Linux its registrations are the superuser's ([DEVELOPMENT.md](DEVELOPMENT.md#portmapper-peer-credentials) plans peer credentials over a Unix socket). On macOS (10.14+) any user can bind a reserved port on a wildcard address, and a datagram from it to loopback leaves from loopback, so there every caller is `unknown`'s (`portmap.ReservedPorts`); Linux hosts with `net.ipv4.ip_unprivileged_port_start` below 1024 would need the same, undetected. FreeBSD's `rpcbind` is stricter: without `-L` it takes registrations over loopback IP from no one, and with it only from a reserved port, its owners all `unknown` but those from its Unix socket. `znfsd portmap` maps itself, as `rpcbind` does; its TCP connections count in the same limits as the daemon's. With `--run-as USER`, it drops root once its ports are bound. A restarted `znfsd portmap` has forgotten `serve`'s registrations; `rpcbind` keeps them only with `-w`, and a warm start would need a file of its own.

Calls the server makes (portmapper queries and registrations) leave from loopback when the portmapper is on it, as `serve`'s always is, so no other host's datagrams reach the client; they carry random XIDs, count replies only from the address called, and wait for each of two attempts until one deadline, so a trickle of stray datagrams, which once restarted the wait with each, can't hold `serve`'s unregistering at exit. As root, the client's reserved port is one of 512 to 1023 that libtirpc's `bindresvport` would take: those `/etc/bindresvport.blacklist` lists are skipped, or without it a built-in list of ports host services are commonly assigned (`portmap.default_reserved_skips`), as the registrar holds its port until exit.

### Requests

1. A record arrives: a record-marked TCP fragment sequence, or, for the portmapper, a datagram. A TCP connection's reader takes one of 16 slots per record and answers it in a task of its own, so a slow call doesn't hold up the rest; each reply is written whole, under a lock, as its call finishes, so replies may go out of order, matched by XID. With every slot busy, the reader waits.
2. XDR decodes the RPC call header; the program, version, and procedure select a handler.
3. The handler resolves file handles (§7), finds the export rule for the caller's host, checks the caller's AUTH_SYS UID against the rule's `writers` and `readers` as the procedure's class needs (§8), performs the operation as the daemon's user, and encodes the reply.

Attributes go out as stored: owners as they are, and the inode as the fileid, as every file of an export is on one file system (§5).

### Call buffers

A record's buffer grows as its bytes arrive, at most doubling them, so announcing a large record costs nothing. Its reply's is taken once the record is read, as large as the program bounds the call's results (NFS's are 1 KiB, plus the data READ, READDIR, and READDIRPLUS ask for, or READLINK's path; the portmapper's 4 bytes, or a full table's DUMP; MOUNT's a few bytes, but DUMP's and EXPORT's those of all the mount records and export rules then, each sending as many as fit should they grow before it runs; programs without a bound get a whole record), so a GETATTR holds 1 KiB, not a megabyte. READ reads file data straight into its reply buffer, after the fields before it, so the data is copied once, from the file. Both are held only while the call runs, and come from a process-wide budget (256 MiB, 64 MiB per address), waiting for room; only record buffers of 4 KiB or less are kept for the next. A call waits only while some call not waiting holds room, which it will free, so calls can't all wait on each other.

### Connections and timeouts

A reply that takes over `write_timeout` (2 minutes) to write, as when the peer stops reading, closes the connection, as do 30 s (`record_timeout`) without the next bytes of a record part read, or of a new connection's first, and 6 minutes (`idle_timeout`) with no call in flight and no bytes arriving, as Linux's server does; clients reconnect. Connections, accepted or adopted, share a cap of 1024, of half the soft descriptor limit, which znfsd raises to the hard limit at start, and of 128 per address; while descriptors or memory run out, accepting backs off, up to a second at a time, rather than spin. What connections and datagrams make the server log (refusals, closings, failed reads and writes), which strangers cause before any export rule is checked, goes through `throttled`: each message at most once a second, process-wide, the next saying how many were left out, so a flood of connections can't grow the log.

Per-address limits count IPv6 by /64 and IPv4-mapped addresses as IPv4. Many addresses can still fill the caps: 8 at 128 each, or 8 IPv6 /64s, of which one /48 has 65536, each sending a call and idling 6 minutes; and bytes trickled under 30 s apart hold the budget. Telling admitted hosts from strangers there would need export knowledge the server layer, serving any program, lacks. As NFS and MOUNT are served over TCP alone, their callers' addresses are ones the network routes replies to; over the portmapper's UDP, a source can be forged, so a limit by address there holds only as far as the network stops spoofing.

---

## 5. Exports and access: [exports.zig](src/libnfsd/exports.zig), [mount.zig](src/libnfsd/mount.zig)

### Export rules

A rule is (path, client, options), the options two UID lists, `writers` and `readers`, each `exports.Uids`, either all UIDs or a list, perhaps empty, and two flags, `setid` (§6) and `insecure` (below); libnfsd defaults both lists to empty and both flags off, so a rule shares nothing until its embedder says. They come from `serve`'s arguments ([arguments.zig](src/znfsd/arguments.zig)), which default `writers` to the daemon's user (§8) and `readers` to none, and are checked as `exports.Table.check` checks any table: a second rule for one path and client refuses the start, naming both arguments (§9). A client is a CIDR, an address standing for a /32 or /128, or `*`, which covers every address but the host's own, so the server's own users reach an export only through a rule naming the address they call from; for each request, the most specific matching client wins, the longest prefix and then `*`, among the rules of the longest exported path holding the file. That rule then takes the call only from a reserved source port (below 1024, `rpc.reserved_ports_end`, `exports.fromReservedPort`), unless it's `insecure` (`Rule.admitsPort`), for the reasons [docs/reference.md](docs/reference.md#exports) gives, with its limit on macOS (§4). The check is in the table's matching (`Table.match`, `Table.admits`), which every NFS procedure but NULL goes through, and MOUNT's MNT, as the caller's address arrives with its port; MOUNT's other procedures go by address alone: EXPORT matches by `Table.matchHost`, DUMP, UMNT, and UMNTALL touch only the caller's own records, UMNT resolving its path only where MNT would, by address (`Table.mayHoldHost`, below); an adopted connection given the unspecified address has port 0, which counts as reserved, as its embedder vouches for it. CLIENT keys are canonical, as `Client.format` writes them, CIDRs with their host bits cleared, so `10.0.0.1`, `10.0.0.1/32`, and `::ffff:10.0.0.1` name one rule.

A process on the host calls from whichever of the host's addresses it reaches, its LAN address or, on macOS, lo0's `fe80::1`, not only loopback, so `*` leaves out every one of them ([local.zig](src/libnfsd/local.zig)). The server layer tells, for each connection as it starts serving it, and each datagram, whether the peer is the host (`server.Context.local`, carried to the rules as `exports.Peer`): loopback, the connection's own address (`getsockname`), which a local caller reaching an address calls from unless it binds another, or an address of the host's interfaces (`getifaddrs`, a link-local one compared with its interface, macOS's embedded scope moved to it). The interfaces' addresses, at most 1024, are read once, at the first connection, and reread on a miss at most once a second, process-wide, under a lock: every other host's connection is a miss, so rereading on each would let any host make the server call `getifaddrs` at its rate. A caller from an address the host gained since the last read, and binding it rather than reaching it, goes unrecognized until the next miss a second later (a `Limit:` in [docs/reference.md](docs/reference.md#exports)). The server layer decides, not the programs, as it alone holds the socket; an embedder calling `server.dispatch` itself says (`Context.local`, false by default), and an adopted connection's unspecified address is never the host's.

Paths in the cache spell export roots as their rules do: wherever a path is built from a name (MNT, LOOKUP, READDIRPLUS, creation), an entry whose device and inode are an export root's, statted fresh, takes the rule's path, so a case-insensitive file system's other spellings can't put a nested export under its parent's rules. Names filter first (a root's name must equal the entry's ignoring ASCII case, unless either isn't ASCII), so the stats are rare. Since paths decide exports, clients can't move or remove an export root, or a directory holding one, or put a file in a root's place, by RENAME, LINK, or making one (CREATE, MKDIR, SYMLINK, MKNOD) where a nested root is missing; nor rename a directory to a missing root's ancestor's place (`Table.takesRootsPath`), as it could bring a root in beneath it, though MKDIR may make the ancestor, empty, in which the root then can't be made.

### Access by UID

Once a handle's rule is known, the procedure's class decides what the caller's UID must be (`Options.mayRead`, `Options.mayWrite`, a writer reading too): NULL, GETATTR, ACCESS, FSINFO, FSSTAT, and PATHCONF need nothing past the host rule, as clients mount as root and must see the root's attributes; LOOKUP, READ, READLINK, READDIR, and READDIRPLUS need a reader; the rest, everything that changes the file system, and COMMIT, a writer. Others get ACCES. `find` checks the rule of the export a handle names (`exportWithId`) before resolving it, so a caller that rule refuses gets the same answer whether or not the file exists: ACCES where a rule of that export covers its host (whose EXPORT lists it anyway), else STALE, as for an ID naming no export, since IDs hash export paths and ACCES would confirm a guessed one; then the rule of the export holding the resolved path; and LOOKUP and READDIRPLUS reach a nested export's root only under its own rule, LOOKUP answering ACCES and READDIRPLUS listing it without attributes or handle otherwise, so a parent's rule tells nothing of a nested export. ACCESS answers READ, LOOKUP, and EXECUTE to readers, MODIFY, EXTEND, and DELETE too to writers, each only where the daemon's own access to the file allows, and nothing to others, so clients that trust ACCESS's answer (macOS's) don't offer what would fail. GIDs aren't consulted; UID 0 is an ordinary UID. An AUTH_NONE call is UID and GID 65534 (`nfs.anonymous_id`), as Linux's nfsd takes it as its anonymous user, so lists admit it by 65534 or `*`; its body must be empty (AUTH_BADCRED otherwise), and other flavors, which can't be checked, are AUTH_TOOWEAK. The file system's own checks are the daemon's, so a file the daemon may not write is refused to every writer.

### MOUNT

MNT answers ACCES to strangers (hosts no rule covers, or calls from a port their rule refuses) before resolving anything, as NFS does for any handle of theirs; with no exports, every host is one, so a `serve` given none answers every MNT so, as its log says at start. For others, the requested path is taken by name (`mount.byName`: empty and `.` components dropped, each `..` taking off the one before), and must then begin, by whole components, with the path of an export admitting the caller's host (`Table.mayHold`, each component compared ignoring ASCII case, as a case-insensitive file system may take it, and other bytes exactly, as Unicode's folding would admit names outside), before anything of it is looked up, so a host can't make the daemon walk paths elsewhere, which could block on a dead mount or trigger an automount (macOS's `/net/HOST`, Linux's autofs) connecting to hosts of its choosing. Inside, a link-free stat reaches it, refusing a link in any component, the last included, so a link mounts only by its target's own path, as NFS would reach it; UID lists don't apply, as clients mount as root. MNT's other statuses (NOENT, NOTDIR) come only from that stat; anything else is ACCES, so MNT can't probe what exists elsewhere. Dirpaths past MNTPATHLEN (1024) are GARBAGE_ARGS, as MOUNT's protocol bounds them.

MOUNT's EXPORT lists only the exports admitting the caller, each with the client of the rule it gets, and DUMP only the caller's own mounts, so `showmount` tells no host of others' rules or mounts. Mount records hold MNT's paths by name; UMNT takes its path by name too (to find MNT's record), respelling export roots as MNT does, but only in a path that may lie in an export admitting the caller's address; it takes others by name, or one whose `..` climbs above `/` with only trailing slashes trimmed, touching no file system, as resolving a path costs a lookup per component and can block on a dead network mount or trigger an automount, and MNT recorded none of them. They live only in memory (znfsd sets no `mount.Store`), as no client depends on DUMP's list, which RFC 1813 §5.2.2 lets go stale, so DUMP shows this run's mounts. They're limited per client address (IPv6 by /64), per IPv6 /48 (four addresses' worth, the reserve's share included, so one subscriber's /64s can't fill the total or the reserve), and in all, by a `quota.Limits` ([quota.zig](src/libnfsd/quota.zig)): 256 per address and 16384 in all, the last 2048 kept for addresses with under 16, so the dozens of addresses it takes to fill the rest can't shut out everyone else; past them, MNT of a path the host hasn't recorded answers SERVERFAULT, a server-side want, since ACCES would send an administrator to the export rules. Records an embedder restores at startup are exempt, and DUMP sends as many as fit.

### Confinement

Files are reached through descriptors, never bare paths: a handle's cached path is opened refusing symbolic links in every component (`O_NOFOLLOW_ANY` on macOS, `openat2` with `RESOLVE_NO_SYMLINKS` on Linux) and its inode checked, then entries are changed relative to that descriptor (`openat`, `mkdirat`, `renameat`, and so on), so a client swapping a directory for a link can't redirect an operation outside its export. Metadata goes the same way: stats, link reads, and file-system queries (resolving a handle, LOOKUP, READLINK, FSSTAT, PATHCONF) go through the parent directory opened for search only (`O_PATH` on Linux, `O_SEARCH` on macOS) under the same no-links rule, and READDIRPLUS stats entries relative to the directory it reads. A renamed directory's cached descendants move with it.

`realpath`, which Zig discourages ([#19353](https://github.com/ziglang/zig/issues/19353)), is used only where a path must be resolved as its giver named it: export paths once at startup.

### One file system per export

An export covers the file system its root is on, as Linux's nfsd does without `crossmnt` or `nohide`: a file belongs to it only if its device, and on Linux its mount (`statx`'s unique mount ID), are the root's (`files.sameFileSystem`), so a bind mount, even of the export's own file system, is another, as Linux's nfsd tells mounts apart, and so is a Btrfs subvolume, which has a device of its own. LOOKUP of an entry on another file system answers ACCES, unless the entry is an export's root, reached then under that export's rule (nested exports, above), and MNT of a path on one does too; READDIR lists the entry by name, as it can't tell without a stat, and READDIRPLUS, which stats each entry, lists it without attributes or handle, as an entry it couldn't stat. Linux's nfsd shows the directory beneath a mount point instead, which a server reaching files by path can't reach. Clients then list the name but can't stat or enter it (inferred). A handle resolved to a file on another file system (something mounted since over its path) is stale (§7).

So every file an export hands out shares its root's file system, and fileids are its inode numbers. A nested export on another file system shows its own beneath its parent's, so a client crossing into it from the parent's mount sees two file systems' fileids: Linux's client takes the changed `fsid` (the device number) for a mount of its own (inferred), and others may see two files share a fileid (a `Limit:` in [docs/reference.md](docs/reference.md)).

---

## 6. NFS procedures and sync: [nfs.zig](src/libnfsd/nfs.zig)

### Sizes

FSINFO's values are in [docs/reference.md](docs/reference.md#protocol). `wtpref` 64 KiB steers macOS past a stall, as macOS lowers any larger `wsize` to it; Linux takes it when `wsize` is unset, and gets `wsize=1048576` if it asks; Windows keeps 1 MiB. macOS clients write slowly with WRITEs past 128 KiB against any server, as their client holds each WRITE's 16 KiB mbuf clusters until the reply and sleeps seconds when its pool runs short; without `wsize`, macOS writes 32 KiB.

### Writes

Writes asked for as FILE_SYNC or DATA_SYNC reach storage (`fsync`) before the reply; UNSTABLE ones are left to COMMIT, which syncs the whole file (on Linux, after each starts its writeback with `sync_file_range`, so the disk keeps up with the network), as Linux's kernel server does for `sync` exports, opened for writing, else, when that's refused for want of permission or as a program running (Linux's `ETXTBSY`), for reading. WRITE's wcc has no pre-op attributes, as the handle's lookup isn't atomic with the write. The write verifier changes at each start, so clients resend whatever a restart may have lost.

### Directory changes and new files

Changes to directories (CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME, and LINK) sync the directory before the reply, RENAME both when they differ, as RFC 1813 §1.6 requires. The directory is opened for lookups only (`O_PATH`, `O_SEARCH`), so its write and search permission suffice, as with Linux's server, without read (0300); macOS syncs that descriptor, but Linux's `fsync` refuses `O_PATH`, so there it's opened again for reading to sync it, else, lacking read, its file system is synced, as for SETATTR's links (below), which means each change in such a directory flushes all the file system's dirty data (a `Limit:` in [docs/reference.md](docs/reference.md)). CREATE and MKDIR sync the new file or directory first; MKDIR's is made owner-readable until its mode is set, so it opens. New files and directories belong to the daemon's user, with the mode the client sent, whatever owner CREATE, MKDIR, SYMLINK, or MKNOD asks for, as a client creating as root sends its own. Every mode a client sets, SETATTR's too, loses set-UID and set-GID (`Options.clientMode`) unless its rule gives `setid`, as the OS lets the daemon set them on its own files, a group being one of its own, so a writer could make a program that runs as the daemon's user or in its groups. CREATE UNCHECKED of an existing file, for a writer, applies only the size and syncs only its truncation; a retransmitted EXCLUSIVE CREATE syncs its directory again. A new link, device, or FIFO, and LINK's file, can't be opened safely (a link can't be opened at all, opening a device or FIFO has effects, and the daemon may lack read permission), so it reaches storage with its directory's sync, which journaling file systems carry.

### Attribute changes

SETATTR syncs what it changed, as Linux's server's `commit_metadata` does; truncation alone syncs only the file. A file is opened as for COMMIT (owner override included, §8); a directory for reading; links, devices, FIFOs, and what neither can open, through their file system: `syncfs` on Linux, their directory's sync on macOS, which has none, as a directory left unchanged carries nothing with its own sync on Linux. `syncfs` refuses a directory opened for lookups only, so it takes the directory opened for reading, else, lacking read permission, its nearest readable ancestor on the same file system. Owner and time changes go through the file's directory (`fchownat`, `utimensat`, neither following links), opened for lookups only (`O_PATH`, `O_SEARCH`), so they need its search permission, not read, nor the file open at all; LINK opens the file's directory so too. Mode changes go to the file itself, as the owner override's do (§8). An owner or group other than the file's goes to the OS (`fchownat` through the directory, following no link) before the mode, as a change of owner can clear set-ID bits, so its refusal (`EPERM`, PERM) comes before anything else changes; one equal to the file's is left out, so `cp -p` and `rsync -a` succeed where owners already match, clearing no set-ID bit.

---

## 7. File handles: [fh.zig](src/libnfsd/fh.zig), [files.zig](src/libnfsd/files.zig), [volumes.zig](src/libnfsd/volumes.zig)

### Format

```
version │ kernel handle's type, flags, length
│ export ID │ filesystem ID │ inode │ generation
│ kernel handle
```

Handles name a file without its path, so they survive renames; they're 64 bytes, NFS v3's most, zero-padded, the last 36 for the kernel's own handle. The format version is 2; a handle of another version or length, or with a kernel handle past 36 bytes, is answered BADHANDLE (`fh.Handle.decode`). Nothing about handles is stored, so nothing about them must reach the disk before a reply.

### Filesystem IDs and fileids

A file system is named by an ID from its UUID where it has one, so handles outlive reboots and remounts that renumber devices (Btrfs's renumber at each mount), as Linux's nfsd's `uuid` fsids do: Linux's `f_fsid` for ext2, 3, and 4, Btrfs (each subvolume its own), ZFS, and F2FS, which derive it from their UUIDs; XFS's UUID (`FS_IOC_GETFSUUID`, hashed); macOS's volume UUID (`ATTR_VOL_UUID`, hashed); else the device number. As an export holds one file system (§5), that's its root's. IDs are worked out once per device and mount (Linux's unique mount ID, never reused, so a reused device number is told apart), for up to 4096 file systems, then afresh each time, so a file system remounted, under another device number too, gets its ID again. macOS keys file systems by device number alone, so there IDs of devices no longer mounted (`getfsstat`) are dropped when a handle is made, at most once a second, as a volume mounted later at an export's root may reuse the number; one mounted before that takes the old volume's ID (a `Limit:` in [docs/reference.md](docs/reference.md)). File systems sharing a UUID (cloned disk images) share an ID; their handles differ by export, and resolve only on their export root's file system.

Fileids are inode numbers, unique within the one file system an export holds.

### Generation

A handle's generation tells a file from a later one given its inode number. On Linux it's a hash of the birth time from `statx`, 0 when unreported, which reports no generation but needs no open; ext4 and XFS reuse a removed file's inode number at once, so without it a handle would reach the new file. Linux stamps new inodes from a coarse clock, of jiffy resolution, unless a fine-grained time was handed out since, so a file remade within one tick could keep the generation (not observed). `FS_IOC_GETVERSION` would tell them apart, but needs a file opened for reading, which LOOKUP and READDIRPLUS needn't open, devices and FIFOs can't safely, and the daemon may lack read permission for. On macOS it's 0, for a root `serve` too, so handles don't depend on the user serving: `st_gen` is reported to root only, and APFS and HFS+ never reuse inode numbers anyway; FAT and exFAT do, and have no generation.

### Resolution

A handle resolves, always within its own export and on the file system its root is on (§5), in three steps, else `NFS3ERR_STALE`:

1. **The last-known path,** kept per export (so a file reached through two exports, by hard links, say, keeps each one's rules), recorded in memory by MNT, LOOKUP, READDIRPLUS, creation, and resolution, and moved by NFS renames: used if the file there is still the handle's (filesystem ID, inode, and generation), on its export root's file system, and in the export. Paths live in two generations of at most 65536 paths and 16 MiB each: those recorded or used go in the newer, and when it fills, the older is dropped, so clients can't grow the cache; a rename lengthening the paths beneath it drops those that would push their generation past 16 MiB, as aging would, counting each out as it's removed, so the count is what's held even when an allocation fails partway, and walks both generations, at most 131072 paths, under the cache's lock. RENAME updates the cache best-effort, out of memory ignored, as resolution caches what it finds, so a rename done still syncs its directories and answers by its own result.
2. **The export root** the handle names, always recognized.
3. **The kernel.** On Linux, `open_by_handle_at` (`O_PATH`) with the kernel's handle, taken by `name_to_handle_at` whenever a handle is made, if it fits 36 bytes, through the handle's export root opened for reading, for each lookup and never held, so its file system stays free to unmount, then the path the kernel gives the descriptor in `/proc/self/fd`. On macOS, `fsgetpath` with the export root's volume's `f_fsid` and the inode; macOS has no kernel handle. Either way, the path, its export roots respelled as their rules spell them (§5), as the kernel spells names as the disk does, must lie in the handle's export, not be deleted, and stat as the handle's file, and it becomes the last-known path.

The kernel's handles are connectable (`AT_HANDLE_CONNECTABLE`, Linux 6.13+: ext4, XFS, Btrfs, not tmpfs) where it offers them, encoding the file's directory, since a plain handle to a file the kernel no longer caches (after a reboot, or under memory pressure) opens with no path to check; a file moved to another directory since goes stale, and tmpfs keeps every file cached. `open_by_handle_at` needs `CAP_DAC_READ_SEARCH`, which root has and a service manager can grant an unprivileged `serve` alone (systemd's `AmbientCapabilities=`). Held in the effective set, it would let every access read and search past modes, readers' READs too, so `Files.init` lowers it, keeping it permitted (`sys.lowerReadSearch`, `capset` on the calling thread, before znfsd starts any thread, so each inherits the lowered set), and `sys.openByHandle` raises it in its thread around `open_by_handle_at` alone, lowering it after; nothing between waits, so the call stays on one thread, as capabilities are per thread. znfsd tries it and, refused (`EPERM`), finds files by last-known path only, so its clients look files up again after a restart, a rename on the server, or a path aged out of memory. `fsgetpath` needs no privilege (as observed on macOS 27.2).

---

## 8. Identity and access: [nfs.zig](src/libnfsd/nfs.zig), [sys.zig](src/libnfsd/sys.zig), [daemon.zig](src/znfsd/daemon.zig)

### One user

`serve` runs as the user who starts it, or as `--run-as`'s USER (below), and accesses every file as that user: once serving, it never changes its credentials, per thread or process, so the OS checks every access against the daemon's user, new files are that user's, and no task's identity depends on which thread it's on (§11). It never serves as root: started as root (`sys.isRoot`) without `--run-as`, it exits 2 before binding anything, telling the user to run it as the exports' owner (systemd's `User=`, launchd's `UserName`) or give `--run-as` (`daemon.runAs`), as a root server would let writers make set-ID root programs and device nodes and read past file modes, so a client could take the server over; Linux's nfsd squashes root by default (`root_squash`) for the same reason. This follows Samba's `force user` with `write list` and `read list`, and macOS File Sharing's "Ignore ownership".

`--run-as USER` is resolved by `users.runAs` ([users.zig](src/znfsd/users.zig)), shared with `znfsd portmap --run-as`: USER is looked up (`getpwnam`; a name no user has exits 2, as does a user whose UID is 0, root by any name); without root, USER the process's own user changes nothing and another exits 2, as switching users needs root. As root, `serve` binds every port, probes and registers with the portmapper (from a reserved port, so on Linux the registrations are the superuser's, §4), then, in `Config.after_bind`, before any request is served, drops root for good: `initgroups` for USER's supplementary groups, `setgid`, and `setuid`, which as root sets the real, effective, and saved IDs, in every thread (libc broadcasts them). It then checks that `setuid(0)` fails, and `setgid(0)` too unless USER's GID is 0 (Alpine's `sync`), which it may always set, that the real and effective IDs are USER's, and, on Linux, that no capability is permitted or effective (`capget`); otherwise `serve` stops, exiting 1. `portmap` started as root drops root the same way, once bound, for `nobody` without `--run-as`, as `rpcbind` runs as a user of its own; a USER whose UID is 0 exits 2 there too, as does, started as another user, a real UID of 0, or on Linux a saved one (`users.retained`), so neither serves as root; `portmap` keeps capabilities, as binding port 111 without root needs one.

Started as another user, `serve` refuses (exit 2), before binding, root kept otherwise (`users.retained`): a real UID of 0, and on Linux a saved one (`getresuid`), from which `setuid(0)` would take root back, or a permitted capability but `CAP_DAC_READ_SEARCH` (`capget`; ambient ones are permitted too), such as `CAP_CHOWN` or `CAP_FSETID` from a service manager, with which writers could do as root could. Unregistering at exit reuses the registration's socket, still bound to its reserved port. Root gives up `CAP_DAC_READ_SEARCH` with the rest, so files are found by last-known path only (§7).

The UID lists (§5) then sort callers into writers, readers, and others. Owners are shown as stored, not mapped; creation ignores any owner asked for (§6), and SETATTR passes an owner or group other than the file's to the OS, which lets the daemon's user change a group only to one of its own, answering PERM to the rest, as a silent no-op would mislead `cp -p`. Every access is one user's, so writers share everything: any can change or remove any file, sticky directories included (a `Limit:` in [docs/reference.md](docs/reference.md)).

### Owner override

znfsd opens files whose mode denies their owner, as Linux's kernel server's owner override does: when refused on a file the daemon's user owns, for a writer, it briefly grants the owner read and write to open it, through its directory opened for lookups only, so a directory the owner may search but not list (0711) serves, then restores the mode, checking the inode throughout. Both changes, and SETATTR's mode, go to the file itself, not its name (`sys.Held`), so a rename or swap meanwhile (`renameat2`'s `RENAME_EXCHANGE`, `renameatx_np`'s `RENAME_SWAP`) can't carry either to another file, such as a hard link to one of the daemon's files outside the export: on Linux through an `O_PATH` descriptor taken on the file and checked by device and inode (`fchmodat2` with `AT_EMPTY_PATH`, needing no permission on the file); on macOS, which can't open a file its owner can't read, through the volume's lookup by ID (`/.vol/DEV/INODE`), else, on volumes without one, by name after a stat shows it still names the file (a `Limit:` in [docs/reference.md](docs/reference.md)); and the restore goes through the descriptor just opened, where that's the file. Overrides, and SETATTR's mode changes, hold the file's lock from reading the mode to restoring it, so two at once can't restore the mode the other set for the moment, nor undo a SETATTR made meanwhile; the locks are 64 stripes keyed by device and inode, each found by a stat before it's taken and checked by another after, so an open that blocks despite being nonblocking (a regular file on a hung network or FUSE file system) holds up only the files sharing its stripe, not every client's overrides. Readers get only what modes allow, as nothing may change a mode for them, and on Linux `CAP_DAC_READ_SEARCH` is effective only around `open_by_handle_at` (§7). SETATTR's sync opens a file as COMMIT does, owner override included (§6).

---

## 9. Exports on the command line: [arguments.zig](src/znfsd/arguments.zig), [daemon.zig](src/znfsd/daemon.zig)

`serve`'s arguments are its whole configuration: each export `PATH[:OPTIONS[:CLIENTS]]`, split at unescaped colons (so IPv6 clients, last, need no escaping); a client that isn't a CIDR, an address, or `*` exits 2, naming the argument. Paths are made canonical with `realpath` once, at start, so a missing path exits 2, naming the argument.

UID lists are parsed by libnfsd (`Uids.parse`), the one grammar: nothing, or IDs joined by `+`, an ID `*` (all, whatever else is listed), digits only a UID, and any other a user name, which libnfsd hands to znfsd's `Uids.Names` to look up in the server's user database (`getpwnam`: Directory Services on macOS, NSS with glibc, `/etc/passwd` alone in static musl builds), once, at start, before anything is bound; a name no user has exits 2, naming it. No keyword means "none", as a user could be named it, so an empty list is written as nothing. A list given twice in one rule is merged (`Options.given`): the first replaces the default, and each repeat adds its IDs, `*` making it all and nothing adding nothing, rather than silently replacing the earlier or refusing. An export without `writers=` gets the daemon's user's UID (`--run-as`'s, else `geteuid`), and without `readers=`, none. Once the table is built, `serve` logs each rule as resolved (`arguments.writeRules`): `znfsd: PATH CLIENT: writers LIST; readers LIST`, then `; setid` and `; insecure` if given, `all` for `*`, `none` for nothing, each UID beside its name where the database has one, and after each rule letting every host (`*`, `0.0.0.0/0`, or `::/0`) write, a warning. The table is checked whole before anything is bound: a repeated rule (path and canonical client) exits 2, naming the argument and the earlier one. With no exports at all, `serve` logs that it exports nothing and serves, refusing every MNT. Nothing is written anywhere: there's no config file, state file, lock file, or socket, so no stored state can disagree with a running daemon, and several `serve`s on one host, each its user's, keep apart by their ports alone (§4).

Changing exports means restarting `serve`. Clients see the server go and come back, retrying in the meantime (hard mounts, the default, wait; soft ones fail calls after their timeout); handles survive (§7), as does data written UNSTABLE, which the new write verifier makes clients resend (§6). Mount records start empty, as RFC 1813 §5.2.2 allows. A service manager restarts it in a second or two; registering again with the portmapper is part of that.

---

## 10. Stopping

SIGINT and SIGTERM end `serve`: `sigwait` in the main task wakes, the service's group is canceled, connections close, and NFS and MOUNT are unregistered before it exits 0. `serve` takes SIGHUP in the same `sigwait` and goes on, rather than ending as by default, as there's nothing to reload. `znfsd portmap` waits for SIGINT and SIGTERM alike, canceling its listeners and exiting 0. A process started with SIGINT ignored, as a non-interactive shell starts a `&` job, keeps it ignored, as POSIX intends for background jobs, so only SIGTERM stops it (a `Limit:` in [docs/reference.md](docs/reference.md)): SIGINT is then left out of the blocked and waited set, as Linux hands `sigwait` a blocked signal though it's ignored, where macOS discards it. Each blocks its signals before binding, so one sent once a port listens is waited for, not taken by its default action. A signal is the only way to stop either; a second `serve` on the same ports finds them taken and exits 1.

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

Everything that waits (networking, waiting, concurrency) goes through `std.Io`, so libnfsd runs on whatever implementation its embedder chooses. libnfsd's file-system calls go through libc in [sys.zig](src/libnfsd/sys.zig) (stats, link-free opens, the `*at` calls, directory reading, reads and writes, sync, capacity, `realpath`, `name_to_handle_at`, `open_by_handle_at`, and `fsgetpath`), since `std.Io`'s file model lacks owners, modes, and link-free resolution; they return errno values for mapping to protocol statuses, and under `std.Io.Threaded` these blocking calls run on worker threads like any other. Linux system calls are made directly where libc's don't exist. As the server never changes its credentials, a task may run on any thread and wait anywhere.

Handlers run with cancelation blocked (`server.dispatch`): they answer `error.Canceled` with a status, as with any failure, and `std.Io` reports a cancelation once, so one a handler saw would be lost, and UDP's loop, or a TCP reader answering a call itself for want of a task, would serve on, and stopping would wait for good. Blocked, a cancelation waits for the handler to return (none waits on a client), then ends the loop at its next wait.

Tasks canceled to stop allocate, free, and start tasks, which `std.Io` allocates, only with cancelation blocked ([uncancelable.zig](src/libnfsd/uncancelable.zig)): in Zig 0.17.1, `DebugAllocator` on macOS takes a cancelable lock while capturing a stack trace and drops the cancelation it gets there ([fixed](https://codeberg.org/ziglang/zig/pulls/36010) after 0.17.1), after which `std.Io` makes every wait of that task uncancelable, so a listener would stay in `accept`, a connection reading, and `service.run` in its group's `await`, for good. Blocked, the cancelation waits for the task's next cancelable wait. So the listeners start connections' tasks, and connections calls', through `uncancelable.groupConcurrent`, as `service.run` starts its listeners; `service.run`'s arena allocates through `uncancelable.Allocator`; and calls' buffers and UDP's are allocated blocked (§4). Release builds take libc's `malloc`, which never waits on `std.Io`, but embedders may give libnfsd any allocator. Likewise a task seeing `error.Canceled` passes it on rather than going on, since nothing reports it again: the portmapper probe returns it.

znfsd's own `Io` and allocator are build rules (§14).

---

## 12. Error handling

- **Parsing never trusts lengths:** [xdr.zig](src/libnfsd/xdr.zig)'s `Decoder` checks each length before taking it, failing with `Truncated` or `TooLong`, which a program answers GARBAGE_ARGS; another RPC version is RPC_MISMATCH, bad credentials AUTH_BADCRED (AUTH_NONE's with a body too), a flavor other than AUTH_SYS and AUTH_NONE AUTH_TOOWEAK, an unserved version PROG_MISMATCH.
- **Server-side failures:** a reply that can't be encoded, or memory that runs out, answers SYSTEM_ERR for that call.
- **File-system errors:** each call in [sys.zig](src/libnfsd/sys.zig) returns an errno, mapped to an NFS status (`Status.fromErrno`); a failed sync answers IO.
- **Refusals:** strangers, paths outside admitting exports, and callers not in a rule's UID lists get ACCES; owner changes the OS refuses PERM; full mount records SERVERFAULT.
- **Connections:** framing errors, records past their limit, and timeouts close one connection; accepting backs off while descriptors or memory run out.
- **CLI:** exit 0 on success, 1 on failure (a port taken, a registration refused, and errors no command reports itself, such as running out of memory), 2 on a usage error with that command's synopsis, its lines of the usage text (`cli.writeUsageError`), or a bad value (an export, a `--bind`, `--run-as` naming no user, or, without root, another, or, for `serve`, a user whose UID is 0) naming it; `serve` refusing root, or root kept otherwise, exits 2 too, without the synopsis (§8).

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

- **Entry points:** `zig build`, `zig build run -- ARGS` (znfsd with arguments), `zig build test` (`-Dtest-filter=NAME`, repeatable, for tests whose names contain it), `zig build process` (the process tests alone, which `test` runs too) and `zig build process-build` (their binary, for containers), `zig build torture`, `zig build perf` (`perf-server` and `perf-client`, the performance baseline's guest tools), `zig build interop`, and `zig build check`; Windows and Android aren't hosts.
- **Runtime:** znfsd runs on `std.Io.Threaded`, with `std.heap.c_allocator` (libc's malloc), except Debug builds' checking one, which finds leaks; switching `Io` later touches only znfsd's `main`.
- **Version:** from [build.zig.zon](build.zig.zon) alone; [build.zig](build.zig) passes it as `build_options.version`, which `znfsd --version` and `znfst --version` print.
- **Type checks:** `zig build check` type-checks libnfsd, bench, znfsd, `znfst`, and their tests, the process tests, and the guest tools ([`perf-server` and `perf-client`](tools/perf/README.md), [`interop`](test/interop/README.md)), for `aarch64-macos`, `x86_64-macos`, and Linux with musl and glibc on `aarch64` and `x86_64`, emitting nothing, so code for another OS breaks there first.
- **Unit tests:** `zig build test` runs libnfsd's, bench's, and znfsd's tests, loopback tests running libnfsd in-process, the fuzz targets' fixed inputs, [layering.zig](src/layering.zig), `znfst`'s self-tests: every case against libnfsd in-process, and the guest tools' and [guest.zig](tools/guest.zig)'s parsing and arithmetic.
- **Process tests:** [test/process/](test/process/README.md), in `zig build test` and alone as `zig build process`, run the built `znfsd` as processes of their own, unprivileged, for what needs a real `serve`: SIGHUP ignored, SIGINT and SIGTERM exiting 0, SIGINT ignored when started so (for `serve` and `znfsd portmap`), the write verifier across a restart, UID lists with a real client (a writer, a reader, another UID, the defaults, `writers=*`, empty lists, a user name, and UID 0), reserved ports (`insecure`, and `*` leaving out loopback), the owner override, SETATTR's PERM for another owner from a user's daemon, a bad export's exit 2, `serve` and `znfsd portmap` exiting 1 on a taken port, `serve` warning and serving without a portmapper, `serve` with no exports, AUTH_NONE as UID 65534, `znfsd portmap` ignoring SIGHUP and exiting 0 on SIGINT and SIGTERM, and, with `RLIMIT_NOFILE` lowered by `fork` and `setrlimit` before `execve`, the connection cap and accepting's back-off. Each daemon gets loopback ports the OS reports free (retried if another process takes one first) and `--no-portmap`, so test binaries run at once; each is stopped or killed and reaped before its test returns, and on Linux dies with its test process. Root cases run only on Linux as root with `ZNFSD_PROCESS_ROOT=1` (CI's containers set it) and nothing at `127.0.0.1:111`: `serve` refusing root (without `--run-as`, and with `--run-as root`), and a real UID of 0 or an ambient capability but `CAP_DAC_READ_SEARCH` (serving with that one), exiting 2 before binding, `serve --run-as nobody` dropping root in every thread and registering and unregistering, `serve --run-as` a user whose GID is 0, `serve` registering NFS and MOUNT only, and `znfsd portmap` refusing a real UID of 0, and on port 111, with `--run-as` and without, as `nobody`.
- **Guest tools:** what runs in a test VM is a static Zig binary built on the host, not a script: the [performance](tools/perf/README.md) and [interoperability](test/interop/README.md) tools, which share [guest.zig](tools/guest.zig) and import nothing else of the project.
- **Fuzzing:** every parser of untrusted input has a target in [fuzz.zig](src/libnfsd/fuzz.zig), but bench's, in [root.zig](src/bench/root.zig), listed in [SECURITY.md](SECURITY.md); [DEVELOPMENT.md](DEVELOPMENT.md#fuzzing) says how to run them.
- **`znfst`:** `zig build torture` makes it ([test/torture/](test/torture/README.md)), an NFS and MOUNT client whose cases each cite the line or RFC section they check; it sees libnfsd only through [wire.zig](src/libnfsd/wire.zig) (XDR and RPC), as [build.zig](build.zig) gives it no other module, so it can't share the server's mistakes. `znfst --server zig-out/bin/znfsd` tests a znfsd of its own, unprivileged with `--no-portmap`; `--target` requires `--profile` (`znfsd` or `linux`, Linux's kernel nfsd). Judging znfsd, cases of open findings ([known.zig](test/torture/known.zig)) are expected failures, and one passing fails the run.
- **Interoperability:** `interop` ([test/interop/](test/interop/README.md)), built by `zig build interop`, as root on Linux: a real `znfsd serve`, run as an unprivileged user with UID lists, in a network namespace of its own with `znfsd portmap`, driven by the kernel's NFS client (with `nolock`) and `znfst --server` and `--target`. Kernel groups skip without an NFS client, or fail with `INTEROP_REQUIRE_KERNEL=1`.
- **CI** ([ci.yml](.github/workflows/ci.yml)): Fedora and Alpine (x86_64 and aarch64), each in a privileged container on a runner that loaded `nfs` and `nfsv3`: `zig build test`, `check`, `build`, `torture`, `znfsd --version`, and the interoperability tests with the kernel's required; macOS: `test`, `build`, `torture`, `znfsd --version`, and `znfst --server`; fuzzing as root on Fedora, ReleaseSafe, `--fuzz=100K` per push and `20M` weekly (Mondays at 05:23 UTC, stopped at 5 hours), keeping the fuzzer's inputs as an artifact on failure. Pushes and pull requests changing only docs (`*.md` but ARCHITECTURE.md, docs/reference.md, and libnfsd's guide, which tests read; `docs/`; LICENSE) skip it, and tags never do.
- **Supply chain:** actions pinned by commit, container images by digest, Zig (0.17.1, `ZIG_VERSION` in [ci.yml](.github/workflows/ci.yml)) by SHA-256 per platform in [.github/zig.sh](.github/zig.sh), from ziglang.org's index, minisign-checked when pinned; the token is read-only outside the release job, and no checkout keeps it in `.git/config` (`persist-credentials: false`), the release job's included, as `gh` takes `GH_TOKEN`.
- **Releases:** a `vX.Y.Z` tag fails unless it's [build.zig.zon](build.zig.zon)'s version and [CHANGELOG.md](CHANGELOG.md) has its section. Once every check passes, it builds ReleaseSafe archives, each smoke-tested: Linux static musl and glibc 2.34+, macOS 13+, each on x86_64 and aarch64, as `znfsd-VERSION-PLATFORM.tar.gz` (`bin/znfsd`, README.md, LICENSE, CHANGELOG.md); then a GitHub Release with the section as notes, `SHA256SUMS`, and build provenance.

### How

- **Tests:** what each tier covers, and the commands, are in [DEVELOPMENT.md](DEVELOPMENT.md#test-tiers).
- **Runtime:** `std.Io.Threaded` is the only implementation in Zig 0.17 that can run a server: `std.Io.Evented` stubs TCP listen and accept on Linux (io_uring) and also UDP bind on macOS (Grand Central Dispatch). The allocator isn't std's for ReleaseSafe, which never reuses memory, nor `std.heap.smp_allocator`, which grows without bound when blocks are freed on other threads than allocated them, as call buffers are.
- **Guest tools:** [guest.zig](tools/guest.zig) holds system commands with timeouts that kill the command's process group, timing, the Fedora guests' network fix, and dropping to the test user.
- **Interoperability:** `interop` runs the workloads (`mount`, `cp -a`, `rsync`, `git`, `dd`, `ip`) as commands, each with a timeout, and checks what they did itself, comparing trees and files, so guests need no Python or shell beyond the workloads.
- **Releases:** [.github/dist.sh](.github/dist.sh) builds each archive on its platform's own runner and smoke-tests it: `--version` must print [build.zig.zon](build.zig.zon)'s version, and `help` succeed.

---

## 15. Status

Everything in sections 2 to 13 is built. Deferred work (NFS v4 and file-system backends) is in [docs/reference.md](docs/reference.md#status) and [DEVELOPMENT.md](DEVELOPMENT.md). Each result names the commit it was taken at; those before `60fb088` ran a root daemon acting as each caller, with network locking, and are kept where they still bear on serving, until rerun.

| Check | Result |
| --- | --- |
| Unit tests, fuzz targets' fixed inputs, `znfst` self-tests, process tests | `zig build test`, in CI on Fedora, Alpine, and macOS |
| `znfst` | Against znfsd in CI; open findings' cases in [known.zig](test/torture/known.zig) |
| Linux interop | [interop](test/interop/interop.zig) in CI on Fedora and Alpine, kernel groups required; at `4e0a2f7` and `dcba740` in a Fedora 45 VM, all 15 tests passed. At `dcba740`: a Linux client couldn't make a missing nested export root (by `mkdir`, `touch`, `ln -s`, `mkfifo`, or `mv`, the last of a directory holding it too), mounted it once the host made it, and the server couldn't mount its own `*` export through its LAN address |
| Connectathon, by hand | At `4e0a2f7` and `dcba740`, against an unprivileged `serve` with UID lists: Linux 7.2 (Fedora 45) passed basic, general, special, and lock (local locks), as root and as a user; macOS 27.2 basic, special, and lock (local locks), as a user |
| Handles across restarts, by hand | At `4e0a2f7`, from a Linux client: a held file and directory read after a restart with the file and its directory renamed on the host, under [docs/guide.md](docs/guide.md#systemd)'s unit with `AmbientCapabilities=CAP_DAC_READ_SEARCH`, and stale without it; at `dcba740`, the same with it. At `e9c4ce7`: a remade file's old handle went stale |
| Windows 11, by hand | At `4e0a2f7`: mounted from reserved ports, created, copied, renamed, and deleted; changed no existing file until its anonymous UID was the daemon's (a `Limit:` in [docs/reference.md](docs/reference.md)); at `dcba740`, with it the daemon's, created, changed an existing file, renamed, and deleted; at `e9c4ce7`, listed a 20,000-entry directory whole |
| macOS 27.2 and OpenRC, by hand | At `4e0a2f7`: macOS mounted with `resvport` as root and through an `insecure` rule as a user, refused without either; `/net` failed, asking MOUNT version 1's EXPORT, served since ([docs/reference.md](docs/reference.md#exports)). At `9c2d5b2`: `showmount -e` and `-a` listed by version 1, and `/net` mounted by MNT version 3, read, and wrote, given `locallocks` (and `resvport` or an `insecure` rule) in its options; its `umount` sends UMNT in version 1, served since: at `7783886`, `showmount -a` dropped the Mac's record at each `umount`. At `dcba740`: mounted with `resvport` as root and through an `insecure` rule as a user, `/net` with `locallocks,resvport`, and each `umount`, a user's included, dropped its record. Alpine 3.24's OpenRC ran [docs/guide.md](docs/guide.md#openrc-alpine)'s script, both variants |
| Crash consistency | Audited at `84486ca`, findings fixed; its tool is to be rebuilt ([DEVELOPMENT.md](DEVELOPMENT.md#crash-consistency)) |
| Performance | Baseline at `7783886`, against Linux's kernel nfsd and the spot check at `4c9e0fc`; findings open ([DEVELOPMENT.md](DEVELOPMENT.md#performance-findings)) |
| Spec traceability | At `9ce5d1f`: each claim's code and checks reviewed; [findings](DEVELOPMENT.md#traceability-findings) open |
