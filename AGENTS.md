# znfsd

NFS v3 server daemon with few options and sensible defaults. This file holds the rules; [ARCHITECTURE.md](ARCHITECTURE.md) holds the mechanisms, cited by section (§).

## Requirements
* **Scope:** NFS v3, mountd, statd, and lockd, all integrated; a portmapper in a process of its own (`znfsd portmap`), for hosts without one
* **Hosts and clients:** hosts recent Linux and macOS; clients macOS 15.8+, Linux 6.12+, and Windows 10+
* **`libnfsd`:** embeddable implementation with state-storage hooks ([guide](src/libnfsd/README.md)); `znfsd`, the CLI daemon, is built on it
* **Adopted connections:** libnfsd's `server.serveConnection` serves a stream the embedder accepted (any address family), every given program on it, until the peer closes it or the task is canceled, then closes it; AUTH_SYS taken as given
* **Trust:** untrusted: network hosts, their AUTH_SYS claims past what export rules admit, hosts answering the server's calls, mount points' names, and local users other than the daemon's user and root; trusted: those two, the CLI, the config file, the state file as znfsd's own (its names as clients gave them), embedders, and the kernel; [SECURITY.md](SECURITY.md) lists each parser of untrusted input with its bounds and fuzz target
* **Agent hazards:** on the Mac, run znfsd on its fixed ports or register with its `rpcbind` only under the `nfs-ports` lock (`.coordination/README.md`); kernel clients and root servers run in VMs or containers ([DEVELOPMENT.md](DEVELOPMENT.md#test-tiers)), prepared clients saved as new layers
* **Docs:** keep this file, [README.md](README.md), [DEVELOPMENT.md](DEVELOPMENT.md), [ARCHITECTURE.md](ARCHITECTURE.md), and [CHANGELOG.md](CHANGELOG.md) current with each change; copy specifications to `docs/specifications/` and index them in its [README.md](docs/specifications/README.md)

## Build
* **Language:** Zig 0.17+, libc linked; I/O through `std.Io` (libnfsd takes an `Io` from its embedder), file-system and identity calls it lacks through `std.c`, `std.posix`, or Linux system calls where libc's act process-wide or don't exist; znfsd uses `std.heap.c_allocator` (Debug builds: the checking one, for leaks) and `std.Io.Threaded`, until `std.Io.Evented` supports TCP listen and UDP bind (§12)
* **Identity belongs to the OS thread:** libnfsd needs an `Io` that runs a task acting as a caller on one thread with no other task interleaved there; it starts no task while acting (asserted) (§12)
* **Cancelation:** tasks canceled to stop allocate, free, and start tasks with cancelation blocked ([uncancelable.zig](src/libnfsd/uncancelable.zig)), as Zig 0.17.1's `DebugAllocator` can swallow one, and pass on any `error.Canceled` they see, as `std.Io` reports one only once; tested with its `Swallowing` allocator (§12)
* **Layering:** modules depend one way, znfsd on libnfsd and never the reverse, each file importing only those listed above it in [ARCHITECTURE.md](ARCHITECTURE.md#module-dependencies)'s list, tests' imports included; [layering.zig](src/layering.zig) fails `zig build test` on any other edge
* **Entry points:** `zig build`, `zig build test`, `zig build process` (the process tests alone, which `test` runs too) and `zig build process-build` (their binary, for containers), `zig build torture`, `zig build locktest` (`locker`, a guest tool for timing lock grants), `zig build perf` and `zig build crash` (`perf-server`, `perf-client`, `crash-server`, and `crash-client`, the performance baseline's and crash audit's guest tools), `zig build interop` (`interop`, the interoperability tests' guest tool), and `zig build check`, which type-checks libnfsd, znfsd, `znfst`, and their tests, the process tests, and the guest tools, for macOS and Linux (musl and glibc) on x86_64 and aarch64; Windows and Android aren't hosts
* **Protocol tests:** `znfst` ([test/torture/](test/torture/README.md)), whose cases each cite the line or RFC section they check, sees libnfsd only through [wire.zig](src/libnfsd/wire.zig); `--target` requires `--profile` (`znfsd` or `linux`); judging znfsd, open findings' cases ([known.zig](test/torture/known.zig)) are expected failures, and one passing fails the run (§15)
* **Process tests:** [test/process/](test/process/README.md), run by `zig build test`: the built `znfsd` as processes of its own, unprivileged, on loopback ports the OS reports free, with `--no-portmap` and a run directory under `/tmp`, for what needs a real `serve` (signals, restarts, the state file, the descriptor limit); never the fixed ports, nor registering with a portmapper; every daemon stopped and reaped (§15)
* **Root process tests:** only on Linux as root with `ZNFSD_PROCESS_ROOT=1`, set only in throwaway containers (CI's, and [DEVELOPMENT.md](DEVELOPMENT.md#test-tiers)'s command), and while nothing answers at `127.0.0.1:111`, else skipped (saying why only when opted in); they run `znfsd portmap` on port 111 so `serve` serves NLM and NSM, and commands as `nobody`, for the grace period, restart notices, `--run-as`, the control socket's peers, and root's file owners; never on macOS
* **Interoperability tests:** `interop` ([test/interop/](test/interop/README.md)), a guest tool run as root on Linux, the workloads (`mount`, `cp`, `rsync`, `git`, `dd`, `ip`) as commands with timeouts: a real znfsd with `znfsd portmap` in a network namespace, driven by the kernel's NFS client, the CLI, and `znfst`; kernel groups skip without an NFS client, or fail with `INTEROP_REQUIRE_KERNEL=1` (§15)
* **CI:** [.github/workflows/ci.yml](.github/workflows/ci.yml): Fedora and Alpine (x86_64 and aarch64) as root, the interoperability tests' kernel groups required; macOS; fuzzing, `--fuzz=100K` per push and `20M` weekly (stopped at 5 hours); docs-only changes skip it, save [ARCHITECTURE.md](ARCHITECTURE.md) and this file, which tests read, and tags never do (§15); actions pinned by commit, container images by digest, Zig by SHA-256 per platform in [.github/zig.sh](.github/zig.sh) (minisign-checked when pinned); the token is read-only outside the release job
* **Version:** semantic, in [build.zig.zon](build.zig.zon) only, read as `build_options.version` by `znfsd --version` and `znfst --version`
* **Releases:** a [CHANGELOG.md](CHANGELOG.md) section and a `vX.Y.Z` tag, which fails unless it's the version and the section exists; ReleaseSafe archives, `znfsd-VERSION-PLATFORM.tar.gz` (`bin/znfsd`, README.md, LICENSE, CHANGELOG.md, `examples/znfsd.conf`), for Linux static musl and glibc 2.34+ and macOS 13+, x86_64 and aarch64, published with `SHA256SUMS` and build provenance ([.github/dist.sh](.github/dist.sh), §15)

## Decisions

### Network and portmapper
* **Ports:** fixed, not portmapper-assigned: nfs 2049, mount 20048, stat 32765, lock 32803, each on TCP and UDP at every `--bind` (repeatable; default `0.0.0.0` and `::`, which together bind one dual-stack `::` socket) (§4)
* **Host NFS services** (macOS `nfsd`, Linux kernel `nfsd` and `lockd`): fail on any port or RPC registration collision
* **Registration:** `serve` registers with a portmapper found at `127.0.0.1:111` (waking macOS's on-demand `rpcbind` first, §4), else fails, naming the system's `rpcbind`, `znfsd portmap`, and `--no-portmap`; it never serves one, so needs no port 111 nor root for it; as root, it registers from a reserved port (512 to 1023, kept until it unregisters), so a portmapper takes the registrations as the superuser's; `--no-portmap` doesn't register, so clients must name ports, and NLM and NSM are off, monitored hosts kept, untold, for the next start with them
* **`portmap`:** portmapper v2 (RFC 1833) on UDP and TCP at each `--bind`, port 111 unless `--port`, until SIGINT or SIGTERM, exiting 0; none of the daemon's socket, config, or state; `--run-as USER` drops root once bound, giving USER nothing; exit 1 if a portmapper answers at `127.0.0.1:PORT` (probed as `serve` probes), as two would split registrations, or if a port is taken
* **`portmap` table:** in memory; SET and UNSET only from loopback; DUMP over UDP only to loopback, as a forged source would make it an amplifier (others ask over TCP); at most 1024 mappings, the last 64 the superuser's, SET past them answering false, so DUMP fits a 64 KiB record; maps itself, as `rpcbind` does; CALLIT answers PROC_UNAVAIL, relaying no calls; TCP limited as the daemon's (below)
* **`portmap` owners:** as Linux's `rpcbind` (`is_localroot`): a loopback call from a reserved port (below 1024) is the superuser's, others `unknown`'s, and on macOS every call `unknown`'s, as any user there can bind a reserved port on a wildcard address and call loopback from it; SET over any mapping answers false, and UNSET of one another owns answers false unless from the superuser, so local users can't undo or replace a root `serve`'s registrations
* **Limit:** an unprivileged `serve`'s registrations are `unknown`'s, so only as safe as the host's local users, as under `rpcbind`, where non-root registrations are `unknown`'s too (FreeBSD's takes none over loopback IP without `-L`, and then only from a reserved port); and any local user can register NFS's programs before `serve` starts, which then exits finding them registered
* **Limit:** on macOS, a root `serve`'s registrations with `znfsd portmap` are `unknown`'s, so only as safe as the host's local users, as an unprivileged `serve`'s are everywhere, as macOS (10.14+) lets any user bind a port below 1024 on a wildcard address; Linux hosts whose `net.ipv4.ip_unprivileged_port_start` is below 1024 (container runtimes often set 0) are the same, and aren't detected; peer credentials over a Unix socket would fix both ([DEVELOPMENT.md](DEVELOPMENT.md#portmapper-peer-credentials))
* **Limit:** a restarted `znfsd portmap` has forgotten `serve`'s registrations, so restart `serve` after it; `rpcbind` keeps them only with `-w`
* **Outgoing calls** (portmapper, NLM and NSM callbacks): random XIDs; replies count only from the address called

### Exports and access
* **Exports:** always sync, crossmnt, no subtree check, AUTH_SYS
* **Strangers** (hosts no rule covers): ACCES from MNT and for any NFS handle, before resolving anything
* **MNT:** ACCES unless the path lies, reached without links, inside an export admitting the caller, so it tells nothing of other paths (§5)
* **MOUNT versions:** 1 to 3; MNT in version 3 only, versions 1 and 2 answering it NOTSUPP
* **`..` at an export root:** LOOKUP answers the root itself, so no name leads above an export
* **MOUNT EXPORT and DUMP:** only the caller's: exports admitting it, each with its rule's client, and its own mount records
* **Rule matching:** the most specific CLIENT wins, whole, without merging: host, longest CIDR, longest `*.domain`, `@GROUP`, `*`; CLIENT keys canonical, CIDRs with host bits cleared, so `10.0.0.1`, `10.0.0.1/32`, and `::ffff:10.0.0.1` are one, as are `10.0.0.1/8` and `10.0.0.0/8`
* **Host and `*.domain` CLIENTs:** refused by new rules and groups, as no caller has a name until name matching is built ([DEVELOPMENT.md](DEVELOPMENT.md#to-do))
* **Nested exports:** a path's export is the longest exported path holding it; another spelling of an export root (case-insensitive file systems) reaches it only under its own rules (§5)
* **Export roots:** RENAME and RMDIR of one, or of a directory holding one, and RENAME or LINK onto one's place, answer ACCES, as Linux does for a root that's a mount point
* **Paths from clients or handles:** reached through descriptors following no symbolic link in any component, so none reaches outside its export (§5)
* **Acting as callers:** as root, each NFS request acts as its caller (after squash and maps), on Linux without root's effective capabilities unless the caller is root, failing if they can't be dropped (§9)
* **Owner override:** an owner opens their file whatever its mode, by briefly granting the owner read and write; read-write exports only, so nothing changes a read-only export's modes (§9)
* **Maps:** at most one per rule (`map=MAP`); UIDs and GIDs translate independently, REMOTE to LOCAL in requests, LOCAL to its first REMOTE in replies; local names resolve on `add`, and in the config file each read; a stored rule must name a stored map, not a `--map` the next start may lack, and `map del` won't leave a named map empty (§5)
* **Anon:** a map's REMOTE-less entry, for unmapped IDs and squash; without one, unmapped IDs pass through and squash uses the host's `nobody`

### NFS procedures
* **READDIR and READDIRPLUS:** `NFS3ERR_TOOSMALL` when no entry fits `maxcount`; `dircount` a hint the first entry may exceed; a cookie verifier taken as sent or byte-reversed, as Windows returns it
* **FSINFO:** `rtmax`, `rtpref`, and `wtmax` 1 MiB, `wtpref` 64 KiB, `rtmult` and `wtmult` 4096, `dtpref` 64 KiB, `maxfilesize` 2^63−1, `time_delta` 1 ns; LINK, SYMLINK, HOMOGENEOUS, and CANSETTIME
* **Limit:** macOS clients write slowly with WRITEs past 128 KiB, against any server (their mbuf clusters run short, §6); `wtpref` keeps them at 64 KiB, and [README.md](README.md) says to mount with `rsize=1048576,wsize=65536`
* **CREATE UNCHECKED of an existing file:** applies only the size, as Linux does, if the caller may write the file or owns it; else ACCES
* **Link targets:** up to the host's `PATH_MAX`, READLINK and SYMLINK answering NAMETOOLONG past it
* **Names:** decoded at any length; NAMETOOLONG past `NAME_MAX` (255); MOUNT dirpaths past MNTPATHLEN (1024) GARBAGE_ARGS

### Writes and sync
* **Writes:** UNSTABLE ones reach storage by COMMIT, others before the reply; WRITE's wcc has no pre-op attributes, as Linux's has none
* **Write verifier:** the start time, so it changes at each start and clients resend UNSTABLE writes a restart may have lost (§6)
* **Directory changes:** CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME (both directories), and LINK sync their directory before the reply ([RFC 1813](docs/specifications/rfc1813.txt) §1.6); a failed sync answers IO
* **New files:** a new file or directory is synced before the reply, a retransmitted EXCLUSIVE CREATE syncing its directory again (§6)
* **Attribute changes** (RFC 1813 §4.7): SETATTR is synced before the reply, as Linux's `commit_metadata` does; a failed sync answers IO, with wcc data (§6)
* **Limit:** a new symbolic link, device, or FIFO, and LINK's file, reach storage only with their directory's sync, as none opens safely; journaling file systems carry them (inferred; unverified on APFS)
* **Limit:** on Linux, an unprivileged or `--run-as` server, which can't open a directory it may not read (0300) as root would, syncs a change there by `syncfs` of the whole file system, flushing every process's dirty data on it (the host's root file system, if the export is on it), as `fsync` refuses a directory opened for lookups only; an admitted client with write access to such a directory can make each CREATE or REMOVE there cost that (inferred)
* **Limit:** on macOS, which has no `syncfs`, a link's, device's, or FIFO's changed attributes reach storage with their directory's sync only if APFS commits the volume with it (inferred; unverified)

### File handles
* **File handles:** 64 bytes, format version 2 (version 1's went stale once); they name a file without its path, so survive renames and restarts; fileids are unique per export across the file systems it crosses (§7)
* **Generation:** a file removed and remade with its inode number reused is a different file, its old handle stale and its locks not the new file's (§7, §8)
* **Filesystem ID:** from the file system's UUID where it has one, so handles survive reboots and device renumbering, as Linux nfsd's `uuid` fsids do; else the device number (§7)
* **Resolution:** confined to the handle's export, by last-known path, export root, or the kernel (§7); else `NFS3ERR_STALE`
* **Last-known paths:** in memory only, moved by NFS renames, bounded so clients can't grow them: two generations of at most 65536 paths and 16 MiB each (§7)
* **Kernel resolution:** Linux's needs `CAP_DAC_READ_SEARCH`, which root has, and `--run-as` and unprivileged servers lack (deferred, [DEVELOPMENT.md](DEVELOPMENT.md#opening-by-handle)); macOS's needs none
* **Limit:** on macOS, volumes that reuse inode numbers (FAT, exFAT) let a handle to a removed file reach a new one given its number, as they have no generation
* **Limit:** a file remade within the same clock tick as the removed one was born keeps its generation (inferred; not observed), as telling them apart needs the file opened for reading (§7)
* **Remounts:** a file system unmounted and mounted again under another device number keeps its ID, the earlier device's being forgotten once it's no longer mounted; on macOS, which keys file systems by device number alone, those of devices no longer mounted are forgotten when a handle is made, at most once a second, so a volume reusing one is learned afresh
* **Limit:** on macOS, a volume mounted under a device number another's unmount freed takes that one's ID if no handle was made between, or within the second, as telling them apart would mean reading every volume's UUID; a restart corrects it
* **Limit:** of two file systems sharing a UUID (cloned disk images) and mounted at once, the first seen keeps it, which a restart can change, so handles may go stale, or reach the other clone's copy
* **Limit:** a Linux server without `CAP_DAC_READ_SEARCH` finds files only by last-known path, so after a restart, a server-side rename, or a path aged out, handles to all but export roots are stale until clients look them up again, and after a restart their locks are lost: a reclaim answers `NLM4_STALE_FH`, and the client's process runs on believing it holds the lock; the deferred capability fixes both
* **Limit:** Linux finds a file the kernel no longer caches only through the directory its connectable handle names (Linux 6.13+; not tmpfs, which caches everything), so one moved to another directory since goes stale, as does any with a plain handle

### Locking
* **NLM access:** as Linux's server opens a file to lock it: exclusive locks need write permission and a read-write export, shared ones read, TEST either, owners whatever the mode; by AUTH_SYS after squash and maps (anon without them); refused with `NLM4_FAILED`
* **NLM callbacks:** at most 64 at once, 8 per address, the last 16 for addresses with under 2; for 30 s after a host's portmapper doesn't answer, `_RES` callbacks to it are dropped at once, grants still sent; their warnings each at most once a second, the next counting those left out; GRANTED_MSG resent until GRANTED_RES confirms it or the request repeats; released after five sends, a refusal of its only send, or a CANCEL; a refused resend is kept, as the client may hold an earlier send whose confirmation was lost; a client's lock-manager port remembered 30 s, or until its SM_NOTIFY or FREE_ALL (§8)
* **Limit:** a client refusing a grant whose refusal of the first send was lost keeps the lock until it unlocks, frees, or restarts, as nothing tells it from a client that holds it
* **SM_NOTIFY and FREE_ALL:** monitored hosts are keyed by name and address together, each pair notified and released on its own; release only what the names they give hold from their address, FREE_ALL whether monitored or not (NM_LOCK's locks never are); SM_NOTIFY's name matches ignoring case, and by first label unless an address literal; an address with one monitored name releases it whatever's given
* **SM_MON and SM_UNMON:** clients' SM_MON answers `stat_fail` and SM_UNMON changes nothing, as statd is built in
* **Limit:** a neighbor at the same address can still give another's name, which AUTH_SYS can't tell apart
* **Restart:** advance the NSM state number to the next odd one, odd while up, as statd's; once every service is bound and registered, send SM_NOTIFY to monitored hosts, 64 at once, in up to five rounds 2 s apart
* **Grace period:** only lock reclaims, until ~90 s after the first round of notices ends, at most 150 s; only when hosts were monitored before the start, unlike Linux's lockd, as only told hosts reclaim; at its end, drop the hosts monitored before the start, told or not, unless monitored again since, so a restart before they reclaim tells them again

### Limits on clients
* **Per address:** IPv6 by /64, IPv4-mapped as IPv4; an unspecified address (an adopted connection's) counts in none; the last few of each lock and mount total are kept for addresses holding little, so a few can't shut out the rest
* **Per IPv6 /48:** for locks, blocked requests, monitored hosts, and mount records, a /48's /64s together hold at most four addresses' limits, and take from a reserve only while holding under four addresses' share of it, as one subscriber may hold a /48 (RIPE's largest end-site assignment; Hurricane Electric's free tunnels) and fill a reserve one small /64 at a time
* **Locks:** 2048 per address and 32768 in all, the last 8192 for addresses with under 32; **blocked requests** (granted ones awaiting confirmation included): 64 and 1024, the last 256 for under 4; **monitored hosts:** 16 names per address and 16384 in all, the last 2048 for addresses with none
* **Past a lock limit:** `denied_nolocks`; locks counted as a request leaves them, after splitting and joining, so joining is never refused and an UNLOCK splitting one past a limit is; the server undoing its own grant, never
* **Mount records:** in memory only, this run's, as RFC 1813 §5.2.2 lets them go stale; MNT's and UMNT's paths canonical, but a stranger's UMNT, or one whose path no longer resolves, only trims trailing slashes, touching no file system; 256 per address and 16384 in all, the last 2048 for addresses with under 16; past them, MNT of a path not yet recorded answers SERVERFAULT; ones an embedder restores exempt
* **TCP connections,** accepted or adopted: up to 1024 in all, half the descriptor limit (raised to its hard limit at start), and 128 per address; accepting backs off while descriptors run out; up to 16 calls at once per connection, replies matched by XID in any order
* **TCP timeouts:** closed when a reply takes over 2 minutes to write, a record part or a new connection's first waits over 30 s for its next bytes, or after 6 minutes idle
* **Wire bounds:** TCP records at most 1 MiB + 4 KiB (`znfsd portmap`'s 64 KiB); UDP datagrams 65535 bytes, one call at a time per socket; AUTH_SYS machine names at most 255 bytes and 16 groups, credentials and verifiers 400 bytes, other flavors AUTH_TOOWEAK; NLM and NSM names, and NLM netobjs, at most 1024 bytes ([SECURITY.md](SECURITY.md))
* **Logs:** connections' and datagrams' warnings and closings, which strangers cause before any export check, each logged at most once a second, the next counting those left out
* **Buffer budget:** 256 MiB process-wide, 64 MiB per address; buffers grow as bytes arrive and are sized by what calls ask (§4)
* **Limit:** many addresses can still fill the connection caps (8 at 128 each, or 8 IPv6 /64s), each idling 6 minutes, and bytes trickled under 30 s apart hold the budget, as the server layer, serving any program, can't tell admitted hosts from strangers
* **Limit:** over UDP, a source address can be forged, so what's keyed by address (lock owners, releases, quotas) holds only as far as the network stops spoofing, as for any NFS v3 server

### Daemon and commands
* **Exit status:** 0 on success, 1 on failure, 2 on a usage error (`stop`, `activity`, and `help` take no arguments), which prints that command's synopsis, before any command the global options', for an unknown command the whole usage; a bad value (a `--bind` that isn't an address, `--run-as` not as root or naming no user, an ephemeral entry that doesn't parse or whose path doesn't resolve) exits 2 naming it, without the synopsis
* **Commands:** `add` is idempotent and merges options into an existing rule, `set` replaces a rule's options, and exits 1 without one, naming `export add`; `export add` and `set` need PATH to exist, `list` and `del` take it as given; `export`, `group`, and `map` go through the control socket when the daemon runs, applying at once, else edit the config file
* **`lock` and `mount` commands:** need the daemon (without it, `list` is empty and `del` fails); `mount del HOST` and `lock del HOST` also drop HOST, by name or address, from the monitor list, and `mount del HOST PATH` only once it has no mount records and holds no locks; lists escape control characters (C0, DEL, C1), bytes that aren't UTF-8, and `\`, as `\xNN` and `\\`, since clients chose the names and paths they show
* **`serve` ephemera:** exports `PATH[:OPTIONS[:CLIENTS]]` (`\:` escapes `:` in PATH; lists comma-separated; CLIENTS defaults to `*`), `--group`, and `--map`, unstored and read-only; `--group` and `--map` repeat, one entry each, merging by name
* **Ephemeral keys:** none may take a stored entry's key (an export's path and canonical CLIENT key, a group's or map's name), so none hides one; `serve` exits 1 naming the clash and the stored line, before changing anything stored; nor may two take one key, a rule or a map's anon or REMOTE given twice, which `serve` refuses with exit 2, naming both arguments, as the config file's lines are checked
* **Ephemera and commands:** through the daemon, lists show ephemeral entries marked `ephemeral`; `add`, `set`, and `del` of one (`export del PATH` included, if it would reach one) exit 1, saying it's ephemeral; a stored rule may name only a stored map; ephemeral rules may name stored maps and groups, which `map del` and `group del` through the daemon won't take away, and a reread of a file without them, a hand edit's or a command's without the daemon, isn't put in force, naming the rule
* **Limit:** a stored entry that later takes an ephemeral entry's key, by a hand edit or a command without the daemon (which can't see its ephemera), is left out of the rules in force and of lists through the daemon, with a warning naming its `PATH:LINE` at each reread, until `serve` restarts, when the clash stops it; nothing checks such edits against a running `serve`, as in zsmbd
* **`--run-as USER`:** drops root after binding low ports, then accesses the host as USER; disables maps; gives USER the state and config files and each one's directory (made if missing) only if it holds nothing but those, their lock and temporary files, and the control socket; the config file's lock file too
* **Limit:** under `--run-as`, every new file and directory belongs to USER and access is checked against the caller, so callers with another UID can't use what they make unless its mode admits all; acting as each caller needs root, which `--run-as` gives up, and maps are off, so it suits clients whose users share USER's UID
* **Control socket:** a Unix socket at `--socket`, default `CONFIG.sock`, as zsmbd's, beside the file it applies; mode 0600, its directory made if missing; requests at most 4096 words of at most 16 MiB each; at most 103 bytes (macOS) or 107 (Linux), longer refused with exit 2, naming `--socket PATH` and `--socket none`, as running without one should be chosen
* **Socket peers and claim:** the daemon answers only its user and root, and a command trusts a socket and peer only as theirs, so nobody else's can pass for the daemon; `serve` claims the socket before changing stored state, so a second `serve` changes nothing, and replaces only a stale socket, checking, removing, and binding under `SOCKET.lock` (as config edits lock), so two can't both claim one (§11); peers get 5 s to send and 5 s to take the reply
* **`--socket none`:** no socket: commands edit the config file, and the daemon picks it up as for a hand edit; `stop` and `activity` fail
* **Limit:** without a control socket, nothing stops a second `serve` changing stored state (advancing the NSM state number) before its ports collide
* **`activity`:** a JSON snapshot from the daemon: clients, calls by procedure with timing, the latest calls, exports (each with `ephemeral`, true for `serve`'s, as lists mark them), mounts, and locks, bounded whatever callers send: the latest 200 calls, the 1024 clients heard from latest, and a program's unknown procedures in one row (§11); errors include programs' own failing statuses; no web monitor (deferred, [DEVELOPMENT.md](DEVELOPMENT.md#web-admin))

### Config and state files
* **Storage:** exports, groups, and maps in the config file (`--config`); the NSM state number and monitor list in the state file (`--state`); locks, mount records, and handles' paths not stored; an earlier build's SQLite database ignored
* **`--config` default:** root `/etc/znfsd/znfsd.conf` on both (macOS's own server reads `/etc/exports`; `/etc` is root's and outside SIP); else on Linux `$XDG_CONFIG_HOME/znfsd/znfsd.conf`, `$XDG_CONFIG_HOME` defaulting to `~/.config`, and on macOS, which has no XDG directories, `~/Library/Application Support/znfsd/znfsd.conf`
* **`--state` default:** root `/var/lib/znfsd/state` (Linux), `/var/db/znfsd/state` (macOS); else on Linux `$XDG_STATE_HOME/znfsd/state`, `$XDG_STATE_HOME` defaulting to `~/.local/state`, and on macOS `~/Library/Application Support/znfsd/state`
* **File writes:** each file replaced whole, so a crash leaves the old or the new (§10); mode kept (new: config 0644, state 0600), and as root its owner; each must be a regular file with no other name, as a rename would turn a link into a copy; temporary files a killed write left (exactly `NAME.tmp-` and 16 lowercase hex digits) are unlinked, never followed, where no live writer can own one: the state file's at `serve`'s start once it claims the socket, the config file's by each edit under its lock (§10)
* **Config format:** a line per rule, group, or map, in the commands' words: `export PATH CLIENT [OPTION ...]`, `group GROUP CLIENT ...`, `map MAP LOCAL [REMOTE ...]` (no REMOTE: the anon); a group's or map's lines merge; `#` starts a comment where a word would; CRLF reads as LF; a word holding whitespace, `"`, or `\`, or starting with `#`, is written `"..."` with `\\`, `\"`, and `\n`, so any path reads back
* **Parsing:** strict and whole, at most 16 MiB, each problem as `PATH:LINE: message`, refusing the file: unknown keywords, bad words, relative paths, host and `*.domain` clients, groups in groups, a second rule for one path and CLIENT key, a second entry for one REMOTE or anon, and unknown maps; paths canonical when they exist; no file is an empty config
* **Edits:** under an exclusive `flock` of `CONFIG.lock` beside it (mode 0600, its user's, never a link, made by root for the directory's owner), waiting at most 5 s for another edit's, so no other user can hold edits up; read fresh, written only if changed and only if it reads back; changed lines rewritten canonically keeping trailing comments, other lines byte for byte (§10); a command through the daemon puts the file in force as written, hand edits included
* **Hand edits:** never overwritten: under the `flock`, a command writes only if the file still holds the bytes it read, else exits 1 saying the file changed, as editors take no lock (§10)
* **Rereading:** hand edits apply without a restart: when a request (MOUNT, NFS, NLM) or `activity` next needs the rules, the daemon compares the file's inode, size, and modification time with those it last read, requests at most once a second, and rereads it if they differ; checked on need, not on a timer, so an idle daemon does nothing (§10)
* **Bad file:** a reread finding problems logs each as `PATH:LINE: message` to the daemon's stderr, once per change, and the rules in force stay; commands refuse the file the same way
* **SIGHUP:** ignored, rather than ending the daemon as by default, as nothing needs a reload; no `reload` command
* **Limit:** `serve` and `portmap` started with SIGINT ignored, as a non-interactive shell starts a `&` job, keep it ignored, as POSIX intends for background jobs (and `nohup` for SIGHUP), so SIGINT doesn't stop them; SIGTERM and `stop` do
* **Limit:** a hand edit saved in the instant between a command's last check and its rename is lost, as no rename compares first; the window is a read's length, not the command's
* **State format:** a `#` comment line, `state N`, then `monitor NAME ADDRESS` per host; NAME as the client gave it, `%`, space, and bytes outside printable ASCII as `%XX`; ADDRESS as `nsm.addressText` writes it; read once, at start, at most 64 MiB; no file is state 0 with no hosts; any line znfsd doesn't write refuses the start, rather than risk repeating a state number
* **Durable at once:** the state number at each start before anything is served, and each newly monitored host before its LOCK's lock is taken (as Linux's lockd monitors first) or its blocked lock's grant is sent, so a crash can't lose a host holding a lock; written with no NSM or NLM lock held, so other hosts' calls don't wait on storage, and writes at once shared; a host that can't be written is refused its lock with `denied_nolocks`, as Linux refuses one its statd can't monitor, or its blocked lock's grant released, unheard of, and the next write retries (§10)
* **Dropped hosts:** marked, not written, going with the next write, so a host unlocking and locking again writes nothing; `forget` writes at once (§10)
* **Limit:** a crash before a dropped host is written keeps it, so it hears the next notice and opens a grace period for nothing, harmless and rare
* **Limit:** each write rewrites every host, so with 16384 hosts of 1024-byte names, each new host costs about 50 MB written, and clients giving a new name with each LOCK make each one such a write, though no other host's call waits on it; a file per host, as Linux's `statd` keeps, would make each small, but changes the state file's format, so it waits for a need

## Usage

```
znfsd --version | --help
znfsd [--socket PATH|none] [--run-as USER] [--bind ADDR ...]
      [--config PATH] [--state PATH]
    serve [--{nfs,mount,stat,lock}-port PORT]
          [--no-portmap]
          [--group GROUP:CLIENT[,CLIENT ...] ...]
          [--map MAP:LOCAL=[REMOTE[,REMOTE ...]] ...]
          [PATH[:OPTION[,OPTION ...][:CLIENT[,CLIENT ...]]] ...]
    portmap [--port PORT]                      # for hosts without rpcbind
    stop
    activity                                   # live activity, as JSON

    export list [PATH]
    export add  PATH CLIENT [OPTION ...]
    export set  PATH CLIENT OPTION ...
    export del  PATH [CLIENT]

    group  list [GROUP]
    group  add  GROUP CLIENT ...
    group  del  GROUP [CLIENT ...]

    map    list [MAP]
    map    add  MAP LOCAL [REMOTE ...]         # no REMOTE: anon
    map    del  MAP [REMOTE ...]

    mount  list [PATH]
    mount  del  HOST [PATH]                    # forgets mount records

    lock   list [PATH]
    lock   del  HOST [PATH]                    # releases locks

    help

Aliases  list: ls    del: delete, rm

CLIENT   host | *.domain | CIDR | @GROUP | *
OPTION   rw | ro                               # default rw
         squash=root|all|none                  # default root
         map=MAP
LOCAL    [UID|USER][:GID|:GROUP]
REMOTE   [UID][:GID]
```

## Status
* **Status:** built, save host-name matching ([DEVELOPMENT.md](DEVELOPMENT.md#to-do)); results in [ARCHITECTURE.md](ARCHITECTURE.md) §16
* **Deferred, supported by design:** NFS v4.0, v4.1, and v4.2; retro clients (macOS 10.15.7+); admin users and passwords, stored hashed; pluggable file-system backends in libnfsd, the local file system being one
* **Unresolved:** none
