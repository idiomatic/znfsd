# znfsd reference

What znfsd does, with exact values, decisions, and accepted weaknesses as `Limit:` lines. Users' guides: [README.md](../README.md) and [guide.md](guide.md); mechanisms, cited by section (§): [ARCHITECTURE.md](../ARCHITECTURE.md); trust: [SECURITY.md](../SECURITY.md); the library: [libnfsd's guide](../src/libnfsd/README.md).

## Scope
* **Scope:** NFS v3 and mountd, integrated; no NLM or NSM, so clients lock locally; a portmapper in a process of its own (`znfsd portmap`), for hosts without one
* **Hosts and clients:** hosts recent Linux and macOS; clients macOS 15.8+, Linux 6.12+, and Windows 10+, mounting without network locks (`nolock`, `locallocks`, `-o nolock`)
* **Release floors:** release archives run on glibc 2.34 or later, musl, and macOS 13 or later
* **Limit:** an archive holds README.md, the guide, and this reference, whose links into the rest of the repository (ARCHITECTURE.md, DEVELOPMENT.md, SECURITY.md, libnfsd's guide, the RFCs) resolve only there; README.md's go to GitHub[^user-archive-links]

## Usage
* **Help:** `znfsd help`, `--help`, and `znfsd` with no command (global options alone included) print this to stdout and exit 0; it is [usage.txt](../src/znfsd/usage.txt), which a test holds identical

```
znfsd --version | --help
znfsd [--bind ADDR ...]
    serve [--nfs-port PORT] [--mount-port PORT] [--no-portmap]
          [--run-as USER]
          [PATH[:OPTION[,OPTION ...][:CLIENT[,CLIENT ...]]] ...]
    portmap [--port PORT] [--run-as USER]    # for hosts without rpcbind
    bench seed DIR [--mib N]                 # on the server
    bench run ROOT [--mib N] [--block KiB]   # on a client
              [--files N]
    help

CLIENT   CIDR | *                            # an address: a /32 or /128
                                             # *: all but this host
OPTION   writers=[ID[+ID ...]|*]             # default: serve's user
         readers=[ID[+ID ...]|*]             # default: none, save writers
         setid                               # keep set-ID mode bits
         insecure                            # any source port
ID       UID | user name
```

## Protocol
* **READDIR and READDIRPLUS:** `NFS3ERR_TOOSMALL` when no entry fits `maxcount`; `dircount` a hint the first entry may exceed; a cookie verifier taken as sent or byte-reversed, as Windows returns it
* **FSINFO:** `rtmax`, `rtpref`, and `wtmax` 1 MiB, `wtpref` 64 KiB, `rtmult` and `wtmult` 4096, `dtpref` 64 KiB, `maxfilesize` 2^63−1, `time_delta` 1 ns; LINK, SYMLINK, HOMOGENEOUS, and CANSETTIME
* **Limit:** macOS clients write slowly with WRITEs past 128 KiB, against any server (§6); `wtpref` keeps them at 64 KiB, and [guide.md](guide.md#mounting) says to mount with `rsize=1048576,wsize=65536`
* **CREATE UNCHECKED of an existing file:** applies only the size, as Linux does, for writers
* **Link targets:** up to the host's `PATH_MAX`, READLINK and SYMLINK answering NAMETOOLONG past it
* **Names:** decoded at any length; NAMETOOLONG past `NAME_MAX` (255); MOUNT dirpaths past MNTPATHLEN (1024) GARBAGE_ARGS
* **Writes:** UNSTABLE ones reach storage by COMMIT, others before the reply; WRITE's wcc has no pre-op attributes, as Linux's has none
* **Writeback:** on Linux, each UNSTABLE WRITE starts its writeback (`sync_file_range`, `SYNC_FILE_RANGE_WRITE`) without waiting, so the disk keeps up with the network and COMMIT finds little dirty; prior art: zsmbd's `ccfc578`[^user-writeback]
* **Limit:** a file written and removed within the kernel's writeback delay (30 s on Linux) still reaches the disk, and a WRITE can wait while the disk's queue is full[^user-writeback]
* **Write verifier:** the start time, so clients resend UNSTABLE writes a restart may have lost (§6)
* **Directory changes:** CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME (both directories), and LINK sync their directory before the reply ([RFC 1813](specifications/rfc1813.txt) §1.6); a failed sync answers IO
* **New files:** synced before the reply, a retransmitted EXCLUSIVE CREATE syncing its directory again (§6)
* **Attribute changes** (RFC 1813 §4.7): SETATTR is synced before the reply, as Linux's `commit_metadata` does; a failed sync answers IO, with wcc data (§6)
* **Limit:** a new symbolic link, device, or FIFO, and LINK's file, reach storage only with their directory's sync; journaling file systems carry them (inferred; unverified on APFS)
* **Limit:** on Linux, a change in a directory the daemon may not read (0300) is synced by `syncfs` of its file system, flushing every process's dirty data there (inferred)
* **Limit:** on macOS, a link's, device's, or FIFO's changed attributes reach storage with their directory's sync only if APFS commits the volume with it (inferred)

## Identity and access
* **One user:** `serve` runs as the user who starts it, or `--run-as`'s USER, and every file access is that user's, never a caller's; prior art: Samba's `force user`, `write list`, and `read list`, and macOS File Sharing's "Ignore ownership"
* **UID lists:** `writers` and `readers` list client UIDs (AUTH_SYS) or user names, joined by `+`; `*` for all (`*+501` is all); nothing (`readers=`) for none; a repeated list adds to the first (`writers=501,writers=502` is both); a writer is a reader too; UID 0 is ordinary; GIDs are ignored
* **Default lists:** `writers` the daemon's user's UID (after `--run-as`), `readers` empty
* **User names:** an ID of digits only is a UID, any other a name, looked up once at start (`getpwnam`); a name no user has exits 2, naming it
* **Limit:** a name means its UID on the server, matched against the client's, so the same user only where hosts share UIDs
* **Limit:** static musl builds look names up in `/etc/passwd` alone, so directory users (LDAP, `sssd`) need the glibc builds
* **Procedures:** NULL, GETATTR, ACCESS, FSINFO, FSSTAT, and PATHCONF answer any caller the host rule admits; LOOKUP, READ, READLINK, READDIR, and READDIRPLUS need a reader; SETATTR, WRITE, CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME, LINK, and COMMIT a writer; else ACCES
* **ACCESS:** READ, LOOKUP, and EXECUTE for readers, plus MODIFY, EXTEND, and DELETE for writers, each as the daemon's own access allows; nothing for others
* **Owners:** shown as stored; new files belong to the daemon's user, with the client's mode less set-ID bits
* **Set-ID bits:** CREATE, MKDIR, MKNOD, and SETATTR clear set-UID and set-GID (`0o6000`) unless the rule gives `setid`, as a set-UID program would run as the daemon's user; the sticky bit is kept; prior art: Samba's `create mask` (0744) and `directory mask` (0755)
* **Limit:** without `setid`, on Linux what's made in a directory takes the daemon's group, not the directory's, and `cp -p` or `rsync -a` of a set-ID file drops the bit
* **Owner changes:** SETATTR of an owner or group other than the file's goes to `fchownat` (following no link), `EPERM` answering PERM, so the daemon may set a group of its own; setting the file's own changes nothing, so `cp -p` and `rsync -a` work where owners match
* **Owner override:** for writers, the daemon opens a file it owns whatever its mode, briefly granting itself read and write, as Linux's server lets an owner (§8)
* **Mode changes:** the override's and SETATTR's go to the file itself, not its name (Linux's `O_PATH`, macOS's `/.vol`), so a name swapped meanwhile can't redirect them
* **Limit:** on macOS volumes without lookup by ID (inferred: FAT, exFAT, network volumes), they go by a name checked just before, so a local user swapping it in that instant can redirect one to another of the daemon's files
* **Limit:** every access is one user's, so any writer can change or remove any file in the export, sticky directories included, and per-user ownership, quotas, and permissions aren't kept
* **AUTH_NONE:** served as UID and GID 65534 (`nobody`), as Linux's nfsd does; a non-empty body answers AUTH_BADCRED
* **Other flavors:** MNT's reply lists AUTH_SYS alone; NFS answers others (AUTH_DH, RPCSEC_GSS, unknown) AUTH_TOOWEAK; MOUNT reads no credentials
* **Limit:** Windows' client judges access from owner and mode, so with its default anonymous UID (4294967294) every file looks read-only; set its `AnonymousUid` and `AnonymousGid` to the daemon user's ([guide.md](guide.md#mounting))
* **Limit:** UID lists trust AUTH_SYS, so an admitted host can claim a writer's UID; the host rule, with its reserved ports, is the boundary

## Exports
* **Exports:** on `serve`'s command line only, `PATH[:OPTIONS[:CLIENTS]]` (`\:` escapes `:` in PATH; lists comma-separated; CLIENTS defaults to `*`); changing them means a restart, a pause for clients (§9)
* **`*`:** every address but the host's own (§5): loopback (127.0.0.0/8, `::1`, IPv4-mapped), the address the connection reached, and its interfaces' (a link-local one on its interface); the host's processes need a rule naming their address
* **The host's addresses:** read from its interfaces at the first connection, and again, at most once a second, when a caller isn't among them
* **Limit:** an address gained in the last second, or past the first 1024, counts as another host's unless the connection reached it, so no host can force rereads
* **Reserved ports:** NFS (but NULL) and MNT take calls only from a port below 1024 (on Linux, root's alone), else as a stranger's unless the rule is `insecure`; other MOUNT procedures go by address; prior art: Linux's `secure` ([exports(5)](https://man7.org/linux/man-pages/man5/exports.5.html))
* **`insecure`:** a rule option taking any source port, for hosts whose users are trusted as their root is
* **Limit:** `insecure` lets any process on the rule's hosts claim any UID; on macOS any user can bind a reserved port, so the check holds only for Linux clients
* **Clients' ports:** Linux's and Windows 11's clients use reserved ports by default, macOS 27.2's only with `resvport` (observed at `4e0a2f7`), so mount macOS with it or give its rules `insecure`
* **Checks:** PATH must exist and is made canonical; a bad CLIENT, or a second rule for one path and canonical CLIENT, exits 2, naming the argument
* **No exports:** `serve` runs, logging that it exports nothing, and answers every MNT ACCES
* **Export options:** always sync, no crossmnt, no subtree check, `secure` unless `insecure`, AUTH_SYS (and AUTH_NONE as `nobody`)
* **File systems:** an export covers its root's file system (its device, and on Linux its mount), as Linux's nfsd without `crossmnt` (§5)
* **Mount points inside an export:** LOOKUP or MNT of one answers ACCES unless it's exported, then under its own rule; READDIR lists it, READDIRPLUS without attributes or handle (§5)
* **Limit:** clients list such a mount point but can't stat or enter it; a Btrfs subvolume is one (§7), though Linux's nfsd serves it (inferred)
* **Strangers** (hosts no rule covers, or calls from a port no covering rule takes): ACCES from MNT and for any handle, before resolving anything
* **Handles refused:** ACCES, before resolving, where the export's rule covers the host but not the caller's UID or port; STALE where no rule for the host covers it, or it names no export, so a forged handle can't confirm a guessed path (§7)
* **MNT:** a path outside every export admitting the caller's host, by components as named (`.` and `..` as names, ASCII case ignored[^user-review-96c6371]), answers ACCES before any lookup; inside, a link answers ACCES; UID lists don't apply (§5)
* **Limit:** export components past ASCII must be spelled as the rule does (another case or normalization answers ACCES)[^user-review-96c6371]
* **MNT paths:** canonical, as `serve` logs them (on macOS `/private/tmp/x`, not `/tmp/x`)
* **MOUNT versions:** 1 to 3, each registered; MNT in version 3 alone ([RFC 1813](specifications/rfc1813.txt) Appendix I); others PROG_MISMATCH (low 1, high 3)
* **Versions 1 and 2:** all but MNT, answering as version 3 ([RFC 1094](specifications/rfc1094.txt) Appendix A), for macOS's `showmount`, `/net`, and `umount`; MNT and procedures past UMNTALL answer PROC_UNAVAIL
* **macOS `/net`:** needs `locallocks` in `/etc/auto_master`'s options, lest `mount_nfs` ask for NSM ("RPC prog. not avail"), and `resvport` unless the rule is `insecure`
* **`..` at an export root:** LOOKUP answers the root itself
* **MOUNT EXPORT and DUMP:** only the caller's exports, each with its rule's client, and its own mount records; EXPORT by address alone, as Linux's `rpc.mountd`
* **Rule matching:** the most specific CLIENT wins, whole, port check included: the longest CIDR, then `*`
* **CLIENT keys:** canonical, host bits cleared, so `10.0.0.1`, `10.0.0.1/32`, and `::ffff:10.0.0.1` are one, as are `10.0.0.1/8` and `10.0.0.0/8`
* **Nested exports:** a path's export is the longest holding it, another spelling of a root reaching it only under its own rules (§5); a nested root is ACCES to LOOKUP, and listed without attributes or handle, unless its rule admits the caller as a reader
* **Limit:** a nested export on another file system shows its own fileids, so a client not mounting it apart may see two files share one (inferred)
* **Export roots:** RENAME and RMDIR of one or of a directory holding one, and RENAME or LINK onto one's place, answer ACCES[^user-review-96c6371]
* **Missing nested roots:** CREATE, MKDIR, SYMLINK, and MKNOD in one's place, and RENAME onto a directory on the way to or holding one, answer ACCES, lest a parent's writer make what another rule serves; MKDIR on the way makes a directory in which the root can't be made[^user-review-96c6371]
* **Paths from clients or handles:** reached through descriptors following no symbolic link in any component (§5)

## File handles
* **File handles:** 64 bytes, format version 2 (others BADHANDLE), naming a file without its path, so surviving renames and restarts; fileids are inode numbers (§7)
* **Generation:** a file remade with a reused inode number is a different file, its old handle stale (§7)
* **Limit:** on macOS volumes without generations (FAT, exFAT), a removed file's handle can reach a new one with its number, as anywhere can one remade within the clock tick the removed one was born in (inferred, §7)
* **Filesystem ID:** from the file system's UUID, as Linux nfsd's `uuid` fsids, else its device number, so handles survive reboots; file systems sharing a UUID are told apart by export (§7)
* **Resolution:** within the handle's export and its root's file system, by last-known path, export root, or the kernel (§7); else `NFS3ERR_STALE`
* **Last-known paths:** in memory, moved by NFS renames, two generations of at most 65536 paths and 16 MiB each (§7); a RENAME whose paths can't be moved still answers as done
* **Kernel resolution:** macOS's needs nothing; Linux's needs `CAP_DAC_READ_SEARCH`, grantable alone (systemd's `AmbientCapabilities=`); `--run-as` gives it up with root
* **Capability in use:** on Linux, `CAP_DAC_READ_SEARCH` is effective only around each `open_by_handle_at`, in its thread, so every other access is the daemon's user's own (§7)
* **Limit:** without `CAP_DAC_READ_SEARCH`, Linux handles to all but export roots go stale after a restart, a server-side rename, or a path aged out, until clients look them up again
* **Limit:** Linux finds an uncached file only through the directory its connectable handle names (6.13+; not tmpfs), so one moved since goes stale, as does any with a plain handle
* **Remounts:** a file system mounted again, under another device number too, keeps its ID; macOS, keying by device number, forgets unmounted ones at most once a second
* **Limit:** on macOS, a volume taking a freed device number within that second takes the old one's ID until a restart

## Portmapper
* **Registration:** `serve` registers NFS and MOUNT at `127.0.0.1:111`, waking macOS's on-demand `rpcbind` (§4); it never serves one
* **No portmapper:** `serve` warns, naming `rpcbind`, `znfsd portmap`, and `--no-portmap`, and serves unregistered, as `--no-portmap` does unwarned; its clients must name ports
* **Multiple instances:** each user may run a `serve` on other ports; only one per host registers, the rest with `--no-portmap`, unreachable for Windows clients (inferred)
* **`portmap`:** portmapper v2 (RFC 1833) on UDP and TCP at each `--bind`, port 111 unless `--port`, until SIGINT or SIGTERM, exiting 0
* **`portmap --run-as USER`:** as root, once bound, takes USER's UID, GID, and groups for good, keeping no capability; without root, as `serve`'s
* **`portmap` never serves as root:** started as root without `--run-as`, it runs as `nobody` (exiting 2 if none); a UID 0 USER exits 2; started as another user with a real or (Linux) saved UID of 0, it exits 2 before binding[^user-review-96c6371]; it keeps granted capabilities, for port 111[^agent]
* **`portmap` exits 1:** if a portmapper answers at `127.0.0.1:PORT`, or a port is taken
* **`portmap` table:** in memory; at most 1024 mappings, the last 64 the superuser's, SET past them answering false; it maps itself
* **`portmap` calls:** SET and UNSET only from loopback; DUMP over UDP only to loopback, lest it amplify; CALLIT PROC_UNAVAIL; TCP limited as the daemon's
* **`portmap` owners:** as `rpcbind`'s `is_localroot`: a loopback call from a reserved port is the superuser's, others `unknown`'s (on macOS, all); SET over a mapping answers false, as does UNSET of another's but by the superuser
* **Registering as root:** `serve` started as root registers from a loopback port in 512 to 1023, skipping those `/etc/bindresvport.blacklist` lists (as libtirpc), else 514, 520, 546, 547, 623, 631, 636, 664, 749, 750, 873, 993, and 995, so on Linux they're the superuser's
* **Limit:** `serve` started as its user registers as `unknown`, so any local user can undo or preempt its registrations; peer credentials would fix it ([DEVELOPMENT.md](../DEVELOPMENT.md#portmapper-peer-credentials))
* **Limit:** a restarted `znfsd portmap` forgets registrations, so restart `serve` after it
* **Outgoing calls:** from loopback to a loopback portmapper; random XIDs; replies only from the address called; each attempt sent twice within one deadline (1 s to register, 300 ms to probe)

## Files
* **Storage:** none: no config, state, lock, or socket file; mount records and paths live in memory; only `bench` writes files, where it's told[^agent]

## CLI
* **Exit status:** 0 on success, 1 on failure (a port taken, a registration refused, a `bench` step), 2 on a usage error, printing that command's synopsis (the global options' before a command; the whole usage for an unknown one); refusing root exits 2 without it
* **Bad values:** a `--bind` that isn't an address, an export that doesn't parse or resolve, a `--run-as` naming no user, another user without root, or UID 0, and a user name no user has exit 2 naming it, without the synopsis
* **Stopping:** SIGINT or SIGTERM ends `serve` (once unregistered) and `portmap`, exiting 0; SIGHUP is ignored; no control socket, so no `stop` or reload
* **Limit:** started with SIGINT ignored (a script's `&` job), `serve` and `portmap` keep it ignored, as POSIX intends; SIGTERM stops them

## serve
* **Ports:** nfs 2049, mount 20048, over TCP alone at every `--bind` (repeatable; default `0.0.0.0` and `::`, one dual-stack socket), registered for TCP alone (§4)
* **No UDP:** a forged source would aim large replies at others; every supported client mounts over TCP (observed at `4e0a2f7`), and Linux's `rpc.nfsd` serves no UDP by default (inferred); the portmapper keeps UDP
* **Host NFS services** (macOS `nfsd`, Linux kernel `nfsd`): `serve` fails on any port or registration collision
* **Privilege:** none needed, as its ports are above 1024
* **Not root:** started as root without `--run-as USER`, `serve` exits 2 before binding, saying to run as the exports' owner (systemd's `User=`, launchd's `UserName`) or give `--run-as`, as root writers could take over the server; prior art: Linux's `root_squash`
* **Root kept otherwise:** started as another user, `serve` exits 2 before binding if its real or (Linux) saved UID is 0, or on Linux it holds any permitted capability but `CAP_DAC_READ_SEARCH`, as `CAP_CHOWN` or `CAP_DAC_OVERRIDE`, say, would act as root
* **`--run-as USER`:** as root, `serve` binds and registers, then takes USER's UID, GID, and groups for good, keeping no capability; a UID 0 USER exits 2; without root, the daemon's own user changes nothing, another exits 2
* **Start:** `serve` logs each rule as resolved: path, client, writers, readers, `setid`, and `insecure`, names beside UIDs
* **Open writers:** each rule with writers and a client of `*`, `0.0.0.0/0`, or `::/0` logs `znfsd: warning: PATH: WHO may write as a writer's UID; give its clients as CIDRs or addresses`, WHO `every host but this one`, `every IPv4 host, this one included,` or `every IPv6 host, this one included,`

## bench
* **Purpose:** times an NFS client against a mounted export from any server, through the OS's file APIs; prior art: [zsmbd's `bench`](https://github.com/idiomatic/zsmbd/blob/main/docs/reference.md#bench), whose measurements, names, units, order, bounds, exit codes, and output it keeps[^user-bench]
* **seed DIR [--mib N]:** on the server, makes DIR (and parents) if missing and writes `DIR/znfsd-bench.bin`, N MiB (default 1,024) from a fixed seed, replacing it, so the read crosses the network[^user-bench]
* **Server facts:** `seed` also writes `DIR/znfsd-bench.txt`: `build` (program, version, target, optimize mode), `os` (uname's system, release, machine), `cpu` (model, threads), `fs` (type, free GiB), and `seeded-at` (UTC); a DIR in memory gets a warning on stderr[^user-bench]
* **run ROOT [--mib N] [--block KiB] [--files N]:** on a client, works in `ROOT/znfsd-bench`, removing any left over, and removes it after; defaults 1,024 MiB, 1,024 KiB, and 1,000 files[^user-bench]
* **Bounds:** `--mib` 1 to 65,536; `--block` 4 to 16,384 KiB; `--files` 1 to 100,000; each flag once, `seed` taking only `--mib`; else exit 2 with bench's synopsis; a failed step prints `znfsd: bench: STEP: WHY` and exits 1[^user-bench]
* **Facts:** `run` prints `znfsd-bench.txt` as `server-NAME VALUE` lines (a note on stderr if missing), then `client-build`, `client-os`, `client-cpu`, and `client-mount`; no host, user, or path names[^user-bench]
* **`client-mount`:** the mount's type and, on Linux, its `vers`, `proto`, `rsize`, `wsize`, `nconnect`, `acregmin`, `acregmax`, `acdirmin`, `acdirmax`, `noac`, `nolock`, `local_lock`, and `sec` options[^user-bench]
* **Untrusted facts:** `run` reads at most 4,096 bytes and 32 lines of `znfsd-bench.txt`, keeps `NAME VALUE` lines with NAME at most 32 of `[a-z0-9-]`, and escapes VALUE's bytes but printable ASCII (`\xNN`, `\\`)[^user-bench]
* **No links followed:** `run` follows no symbolic link in ROOT (`znfsd-bench.txt`, `znfsd-bench.bin`, and `znfsd-bench` and its files), as an NFS link resolves on the client, where a server could aim it at the client's own files; one fails the run[^agent]
* **Measurements:** one `NAME VALUE UNIT` line each, one decimal, in this order:[^user-bench]
  * `write-seq` (MiB/s): N MiB written in `--block` writes, then synced
  * `read-seq` (MiB/s): `znfsd-bench.bin` read in `--block` reads; without it, a note on stderr instead
  * `create-small`, `stat-small` (files/s): `--files` files of 4 KiB
  * `list-small` (entries/s): listing their directory
  * `read-small`, `delete-small` (files/s): the same files
  * `stat-latency-p50`, `stat-latency-p99` (us): 1,000 stats of one file
* **No privilege:** `bench` opens nothing of libnfsd's, binds nothing, and runs no other program, so any user may run it; `--bind` changes nothing[^agent]
* **Repeating:** `seed` again (or remount) before each repeat, lest the client's cache answer `read-seq`[^agent]
* **Limit:** without `actimeo=0` or `noac`, the client's attribute cache answers the stat lines (Linux 7.2: `stat-latency-p50` 1.4 µs, 372.5 µs with `actimeo=0`)[^user-bench]
* **Limit:** on macOS, `client-mount` gives the type alone (`nfsstat -m` the rest)[^agent]
* **Limit:** the `server-` lines describe the host as `seed` found it, whatever then serves the export[^agent]

## Resource limits
* **Per address:** IPv6 by /64, IPv4-mapped as IPv4; an unspecified address (an adopted connection's) counts in none
* **Per IPv6 /48:** its /64s' mount records together hold at most four addresses' limits and share of the reserve, as one subscriber may hold a /48
* **Mount records:** in memory, this run's (RFC 1813 §5.2.2), by name, export roots as their rules spell them; UMNT respells only paths MNT would look up for the caller's address, others by name (with `..` above `/`, only trimmed of trailing slashes), touching no file[^user-review-96c6371]
* **Mount record limits:** 256 per address and 16384 in all, the last 2048 for addresses with under 16; past them, MNT of a new path answers SERVERFAULT; ones an embedder restores exempt
* **TCP connections:** up to 1024 in all, half the descriptor limit (raised to its hard limit at start), and 128 per address; accepting backs off while descriptors run out; up to 16 calls at once each, replies in any order
* **TCP timeouts:** a reply taking over 2 minutes to write, a record part or a new connection's first bytes over 30 s, or 6 minutes idle closes the connection
* **Wire bounds:** TCP records at most 1 MiB + 4 KiB (`znfsd portmap`'s 64 KiB); UDP datagrams 65535 bytes, one call at a time per socket; AUTH_SYS machine names at most 255 bytes and 16 groups, credentials and verifiers 400 bytes ([SECURITY.md](../SECURITY.md#parsers-of-untrusted-input))
* **Logs:** connections' and datagrams' warnings and closings, each at most once a second, the next counting those left out
* **Buffer budget:** 256 MiB process-wide, 64 MiB per address; buffers grow as bytes arrive (§4)
* **Limit:** a few addresses (8 at 128, or 8 IPv6 /64s) can fill the connection caps, idling 6 minutes each, and bytes trickled under 30 s apart hold the budget, as the server layer can't tell admitted hosts from strangers
* **Limit:** over UDP (only `znfsd portmap`'s) a source can be forged, so its loopback checks hold only as far as the network stops spoofing

## Status
* **Status:** built; results in [DEVELOPMENT.md](../DEVELOPMENT.md#routine)
* **Deferred, supported by design:** NFS v4.0, v4.1, and v4.2; pluggable file-system backends in libnfsd
* **Removed** (2026-12-08): NLM and NSM, config and state files, the control socket, acting as callers, squash, maps, `ro` and `rw`, groups, host and `*.domain` clients, MNT in MOUNT versions 1 and 2, and crossmnt
* **Unresolved:** none

[^user-review-96c6371]: The user's request (2026-12-20): fix the findings of the code review of `8072f78..96c6371`, recorded in DEVELOPMENT.md until fixed.
[^user-bench]: The user's request, 2026-12-24: a portable benchmark copied from zsmbd's, with the same measurements, and NFS mount facts.
[^user-archive-links]: The user's choice, 2026-12-26, from the documentation audit of `e972cdf..9ff5816`: README.md's links absolute, the reference's left as citations for developers.
[^user-writeback]: The user's request, 2026-12-25, to optimize write speed as zsmbd had: over 2.5 GbE into an N150's ext4, `write-seq` ran 137–146 MiB/s, the kernel holding the data dirty until COMMIT (DEVELOPMENT.md, Homelab at `a1db658`).
[^agent]: Suggested by an agent, with no source.
