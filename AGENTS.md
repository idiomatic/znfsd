# znfsd

NFS v3 server daemon with few options and sensible defaults: run as one user, exports on its command line, nothing stored. This file holds the rules; [ARCHITECTURE.md](ARCHITECTURE.md) holds the mechanisms, cited by section (§).

## Requirements
* **Scope:** NFS v3 and mountd, integrated; no NLM or NSM, so clients lock locally; a portmapper in a process of its own (`znfsd portmap`), for hosts without one
* **Hosts and clients:** hosts recent Linux and macOS; clients macOS 15.8+, Linux 6.12+, and Windows 10+, mounting without network locks (`nolock` or `local_lock=all`, `locallocks`, `-o nolock`)
* **`libnfsd`:** embeddable implementation ([guide](src/libnfsd/README.md)), on which `znfsd`, the CLI daemon, is built; its export options default to empty UID lists, sharing nothing until the embedder says, and it takes UIDs only, leaving names to its embedder
* **Adopted connections:** libnfsd's `server.serveConnection` serves a stream the embedder accepted (any address family), every given program on it, until the peer closes it or the task is canceled, then closes it; AUTH_SYS taken as given
* **Untrusted:** network hosts, their AUTH_SYS claims and AUTH_NONE calls, hosts answering the server's calls, and local users other than the daemon's user and root; [SECURITY.md](SECURITY.md) lists each parser of untrusted input with its bounds and fuzz target
* **Trusted:** the daemon's user and root, the command line, embedders, and the kernel
* **Agent hazards:** on the Mac, run znfsd on its fixed ports or register with its `rpcbind` only under the `nfs-ports` lock (`.coordination/README.md`); kernel clients and root portmappers run in VMs or containers ([DEVELOPMENT.md](DEVELOPMENT.md#test-tiers)), prepared clients saved as new layers
* **Docs:** keep this file, [README.md](README.md), [DEVELOPMENT.md](DEVELOPMENT.md), [ARCHITECTURE.md](ARCHITECTURE.md), and [CHANGELOG.md](CHANGELOG.md) current with each change; copy specifications to `docs/specifications/` and index them in its [README.md](docs/specifications/README.md)

## Build
* **Language:** Zig 0.17+, libc linked; I/O through `std.Io` (libnfsd takes an `Io` from its embedder), file-system calls it lacks through `std.c`, `std.posix`, or Linux system calls
* **znfsd's runtime:** `std.heap.c_allocator` (Debug builds: the checking one, for leaks) and `std.Io.Threaded`, until `std.Io.Evented` supports TCP listen and UDP bind (§11)
* **Cancelation:** tasks canceled to stop allocate, free, and start tasks with cancelation blocked ([uncancelable.zig](src/libnfsd/uncancelable.zig)), as Zig 0.17.1's `DebugAllocator` can swallow one, and pass on any `error.Canceled` they see, as `std.Io` reports one only once; tested with its `Swallowing` allocator (§11)
* **Layering:** modules depend one way, znfsd on libnfsd and never the reverse, each file importing only those listed above it in [ARCHITECTURE.md](ARCHITECTURE.md#module-dependencies)'s list, tests' imports included; [layering.zig](src/layering.zig) fails `zig build test` on any other edge
* **Entry points:** `zig build`, `zig build test`, `zig build process` (the process tests alone, which `test` runs too) and `zig build process-build` (their binary, for containers), `zig build torture`, `zig build perf` (`perf-server` and `perf-client`, the performance baseline's guest tools), `zig build interop` (`interop`, the interoperability tests' guest tool), and `zig build check`, which type-checks libnfsd, znfsd, `znfst`, and their tests, the process tests, and the guest tools, for macOS and Linux (musl and glibc) on x86_64 and aarch64; Windows and Android aren't hosts
* **Protocol tests:** `znfst` ([test/torture/](test/torture/README.md)), whose cases each cite the line or RFC section they check, sees libnfsd only through [wire.zig](src/libnfsd/wire.zig); `--target` requires `--profile` (`znfsd` or `linux`); judging znfsd, open findings' cases ([known.zig](test/torture/known.zig)) are expected failures, and one passing fails the run (§14)
* **Process tests:** [test/process/](test/process/README.md), run by `zig build test`: the built `znfsd` as processes of its own, unprivileged, on loopback ports the OS reports free, with `--no-portmap` and a run directory under `/tmp`, for what needs a real `serve` (signals, restarts, UID lists, the descriptor limit); never the fixed ports, nor registering with a portmapper; every daemon stopped and reaped (§14)
* **Root process tests:** only on Linux as root with `ZNFSD_PROCESS_ROOT=1`, set only in throwaway containers (CI's, and [DEVELOPMENT.md](DEVELOPMENT.md#test-tiers)'s command), and while nothing answers at `127.0.0.1:111`, else skipped (saying why only when opted in): `serve` as root refused without `--run-as` and with a UID 0 USER, `serve --run-as`, and `portmap --run-as` on port 111; never on macOS
* **Interoperability tests:** `interop` ([test/interop/](test/interop/README.md)), a guest tool run as root on Linux, the workloads (`mount`, `cp`, `rsync`, `git`, `dd`, `ip`) as commands with timeouts: a real znfsd, run as an unprivileged user, with `znfsd portmap` in a network namespace, driven by the kernel's NFS client and `znfst`; kernel groups skip without an NFS client, or fail with `INTEROP_REQUIRE_KERNEL=1` (§14)
* **CI:** [.github/workflows/ci.yml](.github/workflows/ci.yml): Fedora and Alpine (x86_64 and aarch64) as root, the interoperability tests' kernel groups required; macOS; fuzzing, `--fuzz=100K` per push and `20M` weekly (stopped at 5 hours)
* **CI triggers:** docs-only changes skip CI, save [ARCHITECTURE.md](ARCHITECTURE.md), this file, and libnfsd's [guide](src/libnfsd/README.md), which tests read; tags never do (§14)
* **Supply chain:** actions pinned by commit, container images by digest, Zig by SHA-256 per platform in [.github/zig.sh](.github/zig.sh) (minisign-checked when pinned); the token is read-only outside the release job
* **Version:** semantic, in [build.zig.zon](build.zig.zon) only, read as `build_options.version` by `znfsd --version` and `znfst --version`
* **Releases:** a [CHANGELOG.md](CHANGELOG.md) section and a `vX.Y.Z` tag, which fails unless it's the version and the section exists
* **Release archives:** ReleaseSafe, `znfsd-VERSION-PLATFORM.tar.gz` (`bin/znfsd`, README.md, LICENSE, CHANGELOG.md), for Linux static musl and glibc 2.34+ and macOS 13+, x86_64 and aarch64, published with `SHA256SUMS` and build provenance ([.github/dist.sh](.github/dist.sh), §14)

## Decisions

### Network and portmapper
* **Ports:** fixed, not portmapper-assigned: nfs 2049, mount 20048, each on TCP and UDP at every `--bind` (repeatable; default `0.0.0.0` and `::`, which together bind one dual-stack `::` socket) (§4)
* **Host NFS services** (macOS `nfsd`, Linux kernel `nfsd`): fail on any port or RPC registration collision
* **Registration:** `serve` registers NFS and MOUNT with a portmapper found at `127.0.0.1:111` (waking macOS's on-demand `rpcbind` first, §4); it never serves a portmapper
* **No portmapper:** finding none, `serve` warns, naming the system's `rpcbind`, `znfsd portmap`, and `--no-portmap`, and serves unregistered, as with `--no-portmap`, which neither registers nor warns; clients of an unregistered `serve` must name ports
* **Multiple instances:** each user may run a `serve` of their own on other ports; only one per host can register, as a portmapper holds one port per program, so the others run with `--no-portmap`, and Windows clients, which can't name ports, reach only the registered one (inferred)
* **`portmap`:** portmapper v2 (RFC 1833) on UDP and TCP at each `--bind`, port 111 unless `--port`, until SIGINT or SIGTERM, exiting 0; `--run-as USER` drops root once bound, giving USER nothing
* **`portmap` exits 1:** if a portmapper answers at `127.0.0.1:PORT` (probed as `serve` probes), as two would split registrations, or if a port is taken
* **`portmap` table:** in memory; at most 1024 mappings, the last 64 the superuser's, SET past them answering false, so DUMP fits a 64 KiB record; maps itself, as `rpcbind` does
* **`portmap` calls:** SET and UNSET only from loopback; DUMP over UDP only to loopback, as a forged source would make it an amplifier (others ask over TCP); CALLIT answers PROC_UNAVAIL, relaying no calls; TCP limited as the daemon's (below)
* **`portmap` owners:** as Linux's `rpcbind` (`is_localroot`): a loopback call from a reserved port (below 1024) is the superuser's, others `unknown`'s; SET over any mapping answers false, and UNSET of one another owns answers false unless from the superuser
* **`portmap` on macOS:** every call is `unknown`'s, as any user there can bind a reserved port on a wildcard address and call loopback from it
* **Registering as root:** `serve` started as root registers from a reserved port (before dropping root, with `--run-as`), so on Linux its registrations are the superuser's and can't be undone; the port is on loopback, from 512 to 1023, skipping those `/etc/bindresvport.blacklist` lists, as libtirpc's `bindresvport` does, or without it 514, 520, 546, 547, 623, 631, 636, 664, 749, 750, 873, 993, and 995, lest it hold one a host service binds later
* **Limit:** `serve` started as its user registers as `unknown`, as under `rpcbind`, where non-root registrations are `unknown`'s too (FreeBSD's takes none over loopback IP without `-L`), so it's only as safe as the host's local users: any can undo its registrations, or register NFS's programs before it starts, which then exits finding them registered; peer credentials over a Unix socket would fix this ([DEVELOPMENT.md](DEVELOPMENT.md#portmapper-peer-credentials))
* **Limit:** a restarted `znfsd portmap` has forgotten `serve`'s registrations, so restart `serve` after it; `rpcbind` keeps them only with `-w`
* **Outgoing calls** (to the portmapper): from loopback when the portmapper is on it, as `serve`'s always is, so no other host's datagrams reach the client; random XIDs; replies count only from the address called; each attempt waits until one deadline (1 s for registrations, 300 ms for probes), however many stray datagrams arrive, and is sent twice

### Identity and access
* **One user:** `serve` runs as the user who starts it, or as `--run-as`'s USER, and every file access is that user's; it never acts as a caller; prior art: Samba's `force user` with `write list` and `read list`, and macOS File Sharing's "Ignore ownership"
* **Not root:** `serve` never serves as root: started as root without `--run-as USER`, it exits 2 before binding anything, saying to run it as the exports' owner (systemd's `User=`, launchd's `UserName`) or give `--run-as`; as root, writers could make set-ID root programs and device nodes and read past file modes, so a client could take over the server; prior art: Linux's nfsd squashes root by default (`root_squash`)
* **Privilege:** none needed, as its ports are above 1024
* **`--run-as USER`:** as root, `serve` binds every port, then takes USER's UID, primary GID, and supplementary groups for good, before serving anything, keeping no capability, and registering with the portmapper as root first; a USER whose UID is 0 (root, or another name for it) exits 2, naming the argument; `portmap --run-as` likewise, but takes a UID 0 USER, keeping root, as it serves no files
* **`--run-as` without root:** naming the daemon's own user changes nothing, and naming another exits 2, as switching users needs root; naming no user exits 2; for `serve` and `portmap` alike
* **UID lists:** each rule's `writers` and `readers` list client UIDs (AUTH_SYS) or user names, joined by `+`, `*` for all (alone or among IDs: `*+501` is all), or nothing (`readers=`) for none, as a keyword could be a user's name; a list repeated in a rule adds to the first (`writers=501,writers=502` is both; `*` in either makes it all; nothing adds nothing), as a repeat is harmless; a writer is a reader too; UID 0 is an ordinary UID; GIDs are ignored
* **Default lists:** `writers` the daemon's user's UID (after `--run-as`) and `readers` empty, so an export is its user's alone
* **User names:** an ID of digits only is a UID, any other a name, looked up once, at start, in the server's user database (`getpwnam`: macOS's Directory Services, Linux's NSS), and taken as that UID; a name no user has exits 2, naming it
* **Start:** `serve` logs each rule as resolved, its path, client, writers, and readers, names beside their UIDs, so a default or a name is never a surprise
* **Limit:** a name stands for its UID on the server, matched against the UID the client sends, so it means the same user only where hosts share UIDs (one directory, or accounts made alike); macOS numbers users from 501 and Linux from 1000
* **Limit:** Linux's static musl builds look names up in `/etc/passwd` alone, without NSS, so directory users (LDAP, `sssd`) are found only by the glibc builds
* **Procedures:** NULL, GETATTR, ACCESS, FSINFO, FSSTAT, and PATHCONF answer any caller the host rule admits, as clients mount as root; LOOKUP, READ, READLINK, READDIR, and READDIRPLUS need a reader; SETATTR, WRITE, CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME, LINK, and COMMIT need a writer; else ACCES
* **ACCESS:** READ, LOOKUP, and EXECUTE for readers, and MODIFY, EXTEND, and DELETE too for writers, each only as the daemon's own access to the file allows; nothing for other callers
* **Owners:** shown as stored; new files and directories belong to the daemon's user, with the mode the client sent
* **Owner changes:** SETATTR of an owner or group other than the file's goes to the OS (`fchownat`, following no link), answering what it returns (`EPERM` as PERM), so the daemon may change a file's group to one of its own, and other owner changes answer PERM; the file's own owner or group changes nothing, so `cp -p` and `rsync -a` work where owners already match
* **Owner override:** the daemon opens a file it owns whatever its mode, by briefly granting itself read and write, for writers only, so a writer keeps writing a file it made read-only, as Linux's server lets an owner (§8)
* **Limit:** every access is one user's, so any writer can change or remove any file in the export, sticky directories included, and exports of trees owned by several users (home directories) aren't served as their owners would see them; per-user quotas and permissions between client users aren't enforced
* **AUTH_NONE:** served as UID 65534 and GID 65534 (`nobody`), as Linux's nfsd maps it to its anonymous user, so admitted where a list holds 65534 or `*`; a non-empty body answers AUTH_BADCRED
* **Other flavors:** MNT's reply lists AUTH_SYS alone; NFS answers other flavors (AUTH_DH, RPCSEC_GSS, unknown) AUTH_TOOWEAK, as none can be checked, and MOUNT reads no credentials
* **Limit:** UID lists trust AUTH_SYS, so a host the rule admits can claim a writer's UID; the host rule is the boundary, as for every NFS v3 server with AUTH_SYS

### Exports
* **Exports:** on `serve`'s command line only, `PATH[:OPTIONS[:CLIENTS]]` (`\:` escapes `:` in PATH; lists comma-separated; CLIENTS defaults to `*`); nothing stored, so changing them means restarting, which costs clients a pause (§9)
* **Checks:** PATH must exist and is made canonical; a CLIENT that isn't a CIDR, an address, or `*`, and a second rule for one path and canonical CLIENT key, exit 2, naming the argument (and the earlier one, for a repeat)
* **No exports:** `serve` given none runs, logging that it exports nothing, and answers every MNT ACCES, as every host is a stranger
* **Export options:** always sync, no crossmnt, no subtree check, AUTH_SYS (and AUTH_NONE, as `nobody`)
* **File systems:** an export covers the file system its root is on (its device, and on Linux its mount, so a bind mount is another), as Linux's nfsd does without `crossmnt` or `nohide` (§5)
* **Mount points inside an export:** LOOKUP of one of another file system answers ACCES, unless it's an exported path, reached then under its own rule; MNT of a path on another file system answers ACCES
* **Listing mount points:** READDIR lists its name, and READDIRPLUS lists it without attributes or handle, as an entry it can't reach; Linux's nfsd shows the directory beneath instead, which a server reaching files by path can't (§5)
* **Limit:** clients list such a mount point's name but can't stat or enter it, so `ls -l` shows an error for it (inferred: unit tests and `znfst` check the replies; no kernel client was run)
* **Limit:** a Btrfs subvolume beneath an export root is a file system of its own (its device, and its ID, §7), so it's refused unless exported, where Linux's nfsd, as subvolumes aren't mounts, serves it (inferred; not run on Btrfs)
* **Strangers** (hosts no rule covers): ACCES from MNT and for any NFS handle, before resolving anything
* **MNT:** the path's links resolved first, ACCES unless the result lies inside an export admitting the caller's host, so it tells nothing of other paths; UID lists don't apply, as clients mount as root (§5)
* **MOUNT versions:** 3 only, the only one registered with the portmapper; calls in any other version answer PROG_MISMATCH (low 3, high 3), as NFS v3 clients mount with version 3 ([RFC 1813](docs/specifications/rfc1813.txt) Appendix I)
* **Limit:** macOS's `showmount` asks version 1 unless given `-3` (its manual, macOS 27.2), so there it's `showmount -3 -e`; whether macOS's automounter (`/net`) asks version 1 is unknown
* **`..` at an export root:** LOOKUP answers the root itself, so no name leads above an export
* **MOUNT EXPORT and DUMP:** only the caller's: exports admitting it, each with its rule's client, and its own mount records
* **Rule matching:** the most specific CLIENT wins, whole, without merging: the longest CIDR (an address being a /32 or /128), then `*`
* **CLIENT keys:** canonical, CIDRs with host bits cleared, so `10.0.0.1`, `10.0.0.1/32`, and `::ffff:10.0.0.1` are one, as are `10.0.0.1/8` and `10.0.0.0/8`
* **Nested exports:** a path's export is the longest exported path holding it; another spelling of an export root (case-insensitive file systems) reaches it only under its own rules (§5)
* **Limit:** a nested export on another file system shows its own fileids beneath its parent's, so a client that doesn't take a changed `fsid` for a mount of its own may see two files share a fileid (inferred; Linux's client mounts it apart, macOS's unknown)
* **Export roots:** RENAME and RMDIR of one, or of a directory holding one, and RENAME or LINK onto one's place, answer ACCES, as Linux does for a root that's a mount point
* **Paths from clients or handles:** reached through descriptors following no symbolic link in any component, so none reaches outside its export (§5)

### NFS procedures
* **READDIR and READDIRPLUS:** `NFS3ERR_TOOSMALL` when no entry fits `maxcount`; `dircount` a hint the first entry may exceed; a cookie verifier taken as sent or byte-reversed, as Windows returns it
* **FSINFO:** `rtmax`, `rtpref`, and `wtmax` 1 MiB, `wtpref` 64 KiB, `rtmult` and `wtmult` 4096, `dtpref` 64 KiB, `maxfilesize` 2^63−1, `time_delta` 1 ns; LINK, SYMLINK, HOMOGENEOUS, and CANSETTIME
* **Limit:** macOS clients write slowly with WRITEs past 128 KiB, against any server (their mbuf clusters run short, §6); `wtpref` keeps them at 64 KiB, and [README.md](README.md) says to mount with `rsize=1048576,wsize=65536`
* **CREATE UNCHECKED of an existing file:** applies only the size, as Linux does, for writers
* **Link targets:** up to the host's `PATH_MAX`, READLINK and SYMLINK answering NAMETOOLONG past it
* **Names:** decoded at any length; NAMETOOLONG past `NAME_MAX` (255); MOUNT dirpaths past MNTPATHLEN (1024) GARBAGE_ARGS

### Writes and sync
* **Writes:** UNSTABLE ones reach storage by COMMIT, others before the reply; WRITE's wcc has no pre-op attributes, as Linux's has none
* **Write verifier:** the start time, so it changes at each start and clients resend UNSTABLE writes a restart may have lost (§6)
* **Directory changes:** CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME (both directories), and LINK sync their directory before the reply ([RFC 1813](docs/specifications/rfc1813.txt) §1.6); a failed sync answers IO
* **New files:** a new file or directory is synced before the reply, a retransmitted EXCLUSIVE CREATE syncing its directory again (§6)
* **Attribute changes** (RFC 1813 §4.7): SETATTR is synced before the reply, as Linux's `commit_metadata` does; a failed sync answers IO, with wcc data (§6)
* **Limit:** a new symbolic link, device, or FIFO, and LINK's file, reach storage only with their directory's sync, as none opens safely; journaling file systems carry them (inferred; unverified on APFS)
* **Limit:** on Linux, a change in a directory the daemon may not read (0300) is synced by `syncfs` of the whole file system, flushing every process's dirty data on it (the host's root file system, if the export is on it), as `fsync` refuses a directory opened for lookups only; a writer can make each CREATE or REMOVE there cost that (inferred)
* **Limit:** on macOS, which has no `syncfs`, a link's, device's, or FIFO's changed attributes reach storage with their directory's sync only if APFS commits the volume with it (inferred; unverified)

### File handles
* **File handles:** 64 bytes, format version 2 (other versions answer BADHANDLE); they name a file without its path, so survive renames and restarts; fileids are inode numbers (§7)
* **Generation:** a file removed and remade with its inode number reused is a different file, its old handle stale (§7)
* **Filesystem ID:** each export's file system's, from its UUID where it has one, so handles survive reboots and device renumbering, as Linux nfsd's `uuid` fsids do; else the device number; file systems sharing a UUID (cloned disk images) share it, their handles told apart by export (§7)
* **Resolution:** confined to the handle's export and the file system its root is on, by last-known path, export root, or the kernel through the export root (§7); else `NFS3ERR_STALE`
* **Last-known paths:** in memory only, moved by NFS renames, bounded so clients can't grow them: two generations of at most 65536 paths and 16 MiB each (§7)
* **Kernel resolution:** macOS's needs nothing; Linux's needs `CAP_DAC_READ_SEARCH`, used when the process has it, as a service manager can grant it alone (systemd's `AmbientCapabilities=`); `--run-as` gives it up with root
* **Limit:** on macOS, volumes that reuse inode numbers (FAT, exFAT) let a handle to a removed file reach a new one given its number, as they have no generation
* **Limit:** a file remade within the same clock tick as the removed one was born keeps its generation (inferred; not observed), as telling them apart needs the file opened for reading (§7)
* **Remounts:** a file system unmounted and mounted again, under another device number too, keeps its ID, worked out afresh for each device and mount
* **Remounts on macOS:** macOS keys file systems by device number alone, so those of devices no longer mounted are forgotten when a handle is made, at most once a second, and a volume reusing one is learned afresh
* **Limit:** on macOS, a volume mounted under a device number another's unmount freed takes that one's ID if no handle was made between, or within the second, as telling them apart would mean reading every volume's UUID; a restart corrects it
* **Limit:** a Linux server without `CAP_DAC_READ_SEARCH` finds files only by last-known path, so after a restart, a server-side rename, or a path aged out, handles to all but export roots are stale until clients look them up again
* **Limit:** Linux finds a file the kernel no longer caches only through the directory its connectable handle names (Linux 6.13+; not tmpfs, which caches everything), so one moved to another directory since goes stale, as does any with a plain handle

### Limits on clients
* **Per address:** IPv6 by /64, IPv4-mapped as IPv4; an unspecified address (an adopted connection's) counts in none
* **Per IPv6 /48:** mount records of a /48's /64s together hold at most four addresses' limits, and take from the reserve only while holding under four addresses' share of it, as one subscriber may hold a /48 (RIPE's largest end-site assignment; Hurricane Electric's free tunnels)
* **Mount records:** in memory only, this run's, as RFC 1813 §5.2.2 lets them go stale; MNT's and UMNT's paths canonical, but a stranger's UMNT, or one whose path no longer resolves, only trims trailing slashes, touching no file system
* **Mount record limits:** 256 per address and 16384 in all, the last 2048 for addresses with under 16, so a few addresses can't shut out the rest; past them, MNT of a path not yet recorded answers SERVERFAULT; ones an embedder restores exempt
* **TCP connections,** accepted or adopted: up to 1024 in all, half the descriptor limit (raised to its hard limit at start), and 128 per address; accepting backs off while descriptors run out; up to 16 calls at once per connection, replies matched by XID in any order
* **TCP timeouts:** closed when a reply takes over 2 minutes to write, a record part or a new connection's first waits over 30 s for its next bytes, or after 6 minutes idle
* **Wire bounds:** TCP records at most 1 MiB + 4 KiB (`znfsd portmap`'s 64 KiB); UDP datagrams 65535 bytes, one call at a time per socket; AUTH_SYS machine names at most 255 bytes and 16 groups, AUTH_NONE bodies empty, credentials and verifiers 400 bytes, other flavors AUTH_TOOWEAK ([SECURITY.md](SECURITY.md))
* **Logs:** connections' and datagrams' warnings and closings, which strangers cause before any export check, each logged at most once a second, the next counting those left out
* **Buffer budget:** 256 MiB process-wide, 64 MiB per address; buffers grow as bytes arrive and are sized by what calls ask (§4)
* **Limit:** many addresses can still fill the connection caps (8 at 128 each, or 8 IPv6 /64s), each idling 6 minutes, and bytes trickled under 30 s apart hold the budget, as the server layer, serving any program, can't tell admitted hosts from strangers
* **Limit:** over UDP, a source address can be forged, so what's keyed by address (mount records, quotas) holds only as far as the network stops spoofing, as for any NFS v3 server

### Daemon
* **Stopping:** SIGINT or SIGTERM ends `serve` and `portmap`, exiting 0 once they've unregistered; SIGHUP is ignored, rather than ending the daemon as by default; no control socket, so no `stop`, no live view, and nothing to reload
* **Limit:** `serve` and `portmap` started with SIGINT ignored, as a non-interactive shell starts a `&` job, keep it ignored, as POSIX intends for background jobs (and `nohup` for SIGHUP), so SIGINT doesn't stop them; SIGTERM does
* **Storage:** none: no config, state, lock, or socket file; mount records and handles' paths live in memory
* **Exit status:** 0 on success, 1 on failure (a port taken, a registration refused), 2 on a usage error, which prints that command's synopsis, before any command the global options', for an unknown command the whole usage; `serve` refusing root exits 2 too, without the synopsis
* **Bad values:** a `--bind` that isn't an address, an export that doesn't parse or whose path doesn't resolve, `--run-as` naming no user, or another user without root, or, for `serve`, a user whose UID is 0, or a user name no user has exits 2 naming it, without the synopsis

## Usage

```
znfsd --version | --help
znfsd [--bind ADDR ...]
    serve [--nfs-port PORT] [--mount-port PORT] [--no-portmap]
          [--run-as USER]
          [PATH[:OPTION[,OPTION ...][:CLIENT[,CLIENT ...]]] ...]
    portmap [--port PORT] [--run-as USER]    # for hosts without rpcbind
    help

CLIENT   CIDR | *                            # an address: a /32 or /128
OPTION   writers=[ID[+ID ...]|*]             # default: serve's user
         readers=[ID[+ID ...]|*]             # default: none, save writers
ID       UID | user name
```

## Status
* **Status:** built; results in [ARCHITECTURE.md](ARCHITECTURE.md) §15
* **Deferred, supported by design:** NFS v4.0, v4.1, and v4.2 (whose locking is in the protocol); pluggable file-system backends in libnfsd, the local file system being one
* **Removed** (2026-12-08): NLM and NSM, the config and state files, the control socket and its commands (`export`, `group`, `map`, `mount`, `lock`, `stop`, `activity`), acting as callers, squash, maps, `ro` and `rw`, `--group` and `@GROUP` clients, host and `*.domain` clients, MOUNT versions 1 and 2, and crossmnt; see [CHANGELOG.md](CHANGELOG.md)
* **Unresolved:** none
