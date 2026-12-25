# znfsd reference

What znfsd does, completely: its scope, protocol, identity and access, exports, file handles, portmapper, files, command line, `serve`, `bench`, limits, and status, with exact values, decisions, and accepted weaknesses as `Limit:` lines. [README.md](../README.md) and [guide.md](guide.md) are the users' guides, with examples; [ARCHITECTURE.md](../ARCHITECTURE.md) holds the mechanisms, cited here by section (§); [SECURITY.md](../SECURITY.md) the trust boundaries; and [libnfsd's guide](../src/libnfsd/README.md) the library.

## Scope
* **Scope:** NFS v3 and mountd, integrated; no NLM or NSM, so clients lock locally; a portmapper in a process of its own (`znfsd portmap`), for hosts without one
* **Hosts and clients:** hosts recent Linux and macOS; clients macOS 15.8+, Linux 6.12+, and Windows 10+, mounting without network locks (`nolock`, `locallocks`, `-o nolock`)
* **Release floors:** release archives run on glibc 2.34 or later, musl, and macOS 13 or later

## Usage

`znfsd help` prints this, and `--help` too ([src/znfsd/usage.txt](../src/znfsd/usage.txt), which a test holds identical to this block).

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
* **Limit:** macOS clients write slowly with WRITEs past 128 KiB, against any server (their mbuf clusters run short, §6); `wtpref` keeps them at 64 KiB, and [guide.md](guide.md#mounting) says to mount with `rsize=1048576,wsize=65536`
* **CREATE UNCHECKED of an existing file:** applies only the size, as Linux does, for writers
* **Link targets:** up to the host's `PATH_MAX`, READLINK and SYMLINK answering NAMETOOLONG past it
* **Names:** decoded at any length; NAMETOOLONG past `NAME_MAX` (255); MOUNT dirpaths past MNTPATHLEN (1024) GARBAGE_ARGS
* **Writes:** UNSTABLE ones reach storage by COMMIT, others before the reply; WRITE's wcc has no pre-op attributes, as Linux's has none
* **Writeback:** on Linux, each UNSTABLE WRITE starts its data's writeback (`sync_file_range` with `SYNC_FILE_RANGE_WRITE`) without waiting for it, so the disk works while the network does, and COMMIT doesn't wait for gigabytes the kernel held dirty; elsewhere the kernel's own writeback; prior art: zsmbd's, its `ccfc578`[^user-writeback]
* **Limit:** a file written and removed within the kernel's writeback delay (30 s on Linux) still reaches the disk, and a WRITE can wait while the disk's queue is full[^user-writeback]
* **Write verifier:** the start time, so it changes at each start and clients resend UNSTABLE writes a restart may have lost (§6)
* **Directory changes:** CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME (both directories), and LINK sync their directory before the reply ([RFC 1813](specifications/rfc1813.txt) §1.6); a failed sync answers IO
* **New files:** a new file or directory is synced before the reply, a retransmitted EXCLUSIVE CREATE syncing its directory again (§6)
* **Attribute changes** (RFC 1813 §4.7): SETATTR is synced before the reply, as Linux's `commit_metadata` does; a failed sync answers IO, with wcc data (§6)
* **Limit:** a new symbolic link, device, or FIFO, and LINK's file, reach storage only with their directory's sync, as none opens safely; journaling file systems carry them (inferred; unverified on APFS)
* **Limit:** on Linux, a change in a directory the daemon may not read (0300) is synced by `syncfs` of the whole file system, flushing every process's dirty data on it (the host's root file system, if the export is on it), as `fsync` refuses a directory opened for lookups only; a writer can make each CREATE or REMOVE there cost that (inferred)
* **Limit:** on macOS, which has no `syncfs`, a link's, device's, or FIFO's changed attributes reach storage with their directory's sync only if APFS commits the volume with it (inferred; unverified)

## Identity and access
* **One user:** `serve` runs as the user who starts it, or as `--run-as`'s USER, and every file access is that user's; it never acts as a caller; prior art: Samba's `force user` with `write list` and `read list`, and macOS File Sharing's "Ignore ownership"
* **UID lists:** each rule's `writers` and `readers` list client UIDs (AUTH_SYS) or user names, joined by `+`, `*` for all (alone or among IDs: `*+501` is all), or nothing (`readers=`) for none, as a keyword could be a user's name; a list repeated in a rule adds to the first (`writers=501,writers=502` is both; `*` in either makes it all; nothing adds nothing), as a repeat is harmless; a writer is a reader too; UID 0 is an ordinary UID; GIDs are ignored
* **Default lists:** `writers` the daemon's user's UID (after `--run-as`) and `readers` empty, so an export is its user's alone
* **User names:** an ID of digits only is a UID, any other a name, looked up once, at start, in the server's user database (`getpwnam`: macOS's Directory Services, Linux's NSS), and taken as that UID; a name no user has exits 2, naming it
* **Limit:** a name stands for its UID on the server, matched against the UID the client sends, so it means the same user only where hosts share UIDs (one directory, or accounts made alike); macOS numbers users from 501 and Linux from 1000
* **Limit:** Linux's static musl builds look names up in `/etc/passwd` alone, without NSS, so directory users (LDAP, `sssd`) are found only by the glibc builds
* **Procedures:** NULL, GETATTR, ACCESS, FSINFO, FSSTAT, and PATHCONF answer any caller the host rule admits, as clients mount as root; LOOKUP, READ, READLINK, READDIR, and READDIRPLUS need a reader; SETATTR, WRITE, CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME, LINK, and COMMIT need a writer; else ACCES
* **ACCESS:** READ, LOOKUP, and EXECUTE for readers, and MODIFY, EXTEND, and DELETE too for writers, each only as the daemon's own access to the file allows; nothing for other callers
* **Owners:** shown as stored; new files and directories belong to the daemon's user, with the mode the client sent, less set-ID bits (below)
* **Set-ID bits:** CREATE, MKDIR, MKNOD, and SETATTR clear set-UID and set-GID (`0o6000`) from the mode a client sends, directories' set-GID too, unless the rule's options include `setid`, as a set-UID program would run as the daemon's user and a set-GID one in its groups; the sticky bit is kept; prior art: Samba's default `create mask` (0744) and `directory mask` (0755)
* **Limit:** without `setid`, a client can't give a directory set-GID, so on Linux what's made in it takes the daemon's group, not the directory's (macOS always takes the directory's), and `cp -p` or `rsync -a` of a set-ID file stores it without the bit
* **Owner changes:** SETATTR of an owner or group other than the file's goes to the OS (`fchownat`, following no link), answering what it returns (`EPERM` as PERM), so the daemon may change a file's group to one of its own, and other owner changes answer PERM; the file's own owner or group changes nothing, so `cp -p` and `rsync -a` work where owners already match
* **Owner override:** the daemon opens a file it owns whatever its mode, by briefly granting itself read and write, for writers only, so a writer keeps writing a file it made read-only, as Linux's server lets an owner (§8)
* **Mode changes:** the override's grant and restore, and SETATTR's mode, go to the file itself, not its name (Linux's `O_PATH` descriptor, macOS's lookup by ID, `/.vol`), so a name renamed or swapped meanwhile can't carry them to another file
* **Limit:** on macOS volumes without lookup by ID (inferred: FAT, exFAT, and network volumes; checked only on APFS), they go by name, checked just before, so a local user swapping the name in that instant can still carry one to another of the daemon's files on that volume
* **Limit:** every access is one user's, so any writer can change or remove any file in the export, sticky directories included, and exports of trees owned by several users (home directories) aren't served as their owners would see them; per-user quotas and permissions between client users aren't enforced
* **AUTH_NONE:** served as UID 65534 and GID 65534 (`nobody`), as Linux's nfsd maps it to its anonymous user, so admitted where a list holds 65534 or `*`; a non-empty body answers AUTH_BADCRED
* **Other flavors:** MNT's reply lists AUTH_SYS alone; NFS answers other flavors (AUTH_DH, RPCSEC_GSS, unknown) AUTH_TOOWEAK, as none can be checked, and MOUNT reads no credentials
* **Limit:** Windows' client judges access itself, from a file's owner and mode bits, and owners are shown as stored, so with its default anonymous UID (4294967294) every existing file looks read-only to it, whatever the UID lists say (seen with Windows 11); set its `AnonymousUid` and `AnonymousGid` registry values to the daemon user's UID and GID ([guide.md](guide.md#mounting))
* **Limit:** UID lists trust AUTH_SYS, so a host the rule admits can claim a writer's UID; the host rule is the boundary, with its reserved ports (below), as for every NFS v3 server with AUTH_SYS

## Exports
* **Exports:** on `serve`'s command line only, `PATH[:OPTIONS[:CLIENTS]]` (`\:` escapes `:` in PATH; lists comma-separated; CLIENTS defaults to `*`); nothing stored, so changing them means restarting, which costs clients a pause (§9)
* **`*`:** every address but the host's own, so a rule admits the server's own processes only by naming the address they call from, or a CIDR holding it (§5): loopback (127.0.0.0/8, `::1`, and IPv4-mapped), the address the connection reached, and its interfaces' (a link-local one only on its interface), as a process on the host calls from whichever of them it reaches
* **The host's addresses:** read from its interfaces at the first connection, and again when a caller isn't among them, at most once a second, so other hosts can't make the server read them more often
* **Limit:** a caller from an address the host gained in the last second, or past the first 1024 its interfaces hold, counts as another host's unless it reached that address itself, as rereading on every miss would let any host make the server reread them
* **Reserved ports:** NFS (but NULL) and MOUNT's MNT take calls only from a reserved source port (below 1024), as Linux's server and `rpc.mountd` do, other MOUNT procedures going by address, which on Linux only root binds, so a host's unprivileged users can't claim UIDs; a call from another port is refused as a stranger's, unless its rule is `insecure`; prior art: Linux's `secure` default ([exports(5)](https://man7.org/linux/man-pages/man5/exports.5.html))
* **`insecure`:** a rule option taking calls from any source port, for hosts whose users are trusted as their root is, or whose clients call from unreserved ones
* **Limit:** `insecure` lets any process on the rule's hosts claim any UID, writers' included
* **Limit:** on macOS, any user can bind a reserved port on a wildcard address, so the check holds only for Linux clients, and not for calls from a macOS server itself, which only rules naming its addresses take (`*`, above)
* **Clients' ports:** Linux's client calls from a reserved port by default (`resvport`); Windows 11's does too, over TCP; macOS 27.2's only with `resvport`, even as root (all observed at `4e0a2f7`), so mount with it, or give macOS clients' rules `insecure`, which loses nothing there, as above
* **Checks:** PATH must exist and is made canonical; a CLIENT that isn't a CIDR, an address, or `*`, and a second rule for one path and canonical CLIENT key, exit 2, naming the argument (and the earlier one, for a repeat)
* **No exports:** `serve` given none runs, logging that it exports nothing, and answers every MNT ACCES, as every host is a stranger
* **Export options:** always sync, no crossmnt, no subtree check, `secure` unless `insecure`, AUTH_SYS (and AUTH_NONE, as `nobody`)
* **File systems:** an export covers the file system its root is on (its device, and on Linux its mount, so a bind mount is another), as Linux's nfsd does without `crossmnt` or `nohide` (§5)
* **Mount points inside an export:** LOOKUP of one of another file system answers ACCES, unless it's an exported path, reached then under its own rule; MNT of a path on another file system answers ACCES
* **Listing mount points:** READDIR lists its name, and READDIRPLUS lists it without attributes or handle, as an entry it can't reach; Linux's nfsd shows the directory beneath instead, which a server reaching files by path can't (§5)
* **Limit:** clients list such a mount point's name but can't stat or enter it, so `ls -l` shows an error for it (inferred: unit tests and `znfst` check the replies; no kernel client was run)
* **Limit:** a Btrfs subvolume beneath an export root is a file system of its own (its device, and its ID, §7), so it's refused unless exported, where Linux's nfsd, as subvolumes aren't mounts, serves it (inferred; not run on Btrfs)
* **Strangers** (hosts no rule covers, or calls from a source port no rule covering them takes): ACCES from MNT and for any NFS handle, before resolving anything
* **Handles refused:** a handle whose export's rule covers the caller's host but doesn't admit its UID for the procedure, or its source port, answers ACCES before it's resolved, so whether its file exists is told only to callers the rule admits; one naming no export, or an export no rule for the caller's host covers, answers STALE, so a forged handle doesn't confirm a guessed path as another host's export (export IDs hash paths, §7)
* **MNT:** a path not inside an export admitting the caller's host, by its components as named (`.` and `..` taken by name, and names compared ignoring ASCII case, as a case-insensitive file system may take them, other bytes exactly[^user-review-96c6371]), answers ACCES before anything of it is looked up, so it tells nothing of other paths and triggers no automount; inside, it's reached following no link, a link answering ACCES, so a link mounts only by its target's own path; UID lists don't apply, as clients mount as root (§5)
* **Limit:** MNT of a path whose export components hold bytes past ASCII must spell those bytes as the rule does (another case or Unicode normalization answers ACCES), as admitting every name a file system might fold into them would look up names outside the export[^user-review-96c6371]
* **MNT paths:** as the export's is spelled in its rule, canonical (as `serve` logs it), so on macOS `/private/tmp/x`, not `/tmp/x`
* **MOUNT versions:** 1 to 3, each registered with the portmapper; NFS v3 clients mount with version 3 ([RFC 1813](specifications/rfc1813.txt) Appendix I), so MNT is served in it alone, and other versions answer PROG_MISMATCH (low 1, high 3)
* **Versions 1 and 2:** all but MNT, answering as version 3's, whose arguments and replies share their layout ([RFC 1094](specifications/rfc1094.txt) Appendix A), so macOS's `showmount` (`-e` and `-a`) and `/net` automounter, which ask version 1, list exports and mounts, and its `umount`, which sends version 1's UMNT, drops its record (seen at the server, macOS 27.2); their MNT, whose handles can't carry NFS v3's, and procedures past UMNTALL answer PROC_UNAVAIL
* **macOS `/net`:** mounts by MNT version 3, never asking MNT in versions 1 or 2 (seen at the server, macOS 27.2), given `locallocks` in its options in `/etc/auto_master`, and `resvport` unless the rule is `insecure`: without `locallocks`, its `mount_nfs` asks the portmapper for NSM, which znfsd lacks, and fails with "RPC prog. not avail"; without `resvport`, MNT comes from a reserved port but NFS calls don't, so they answer ACCES
* **`..` at an export root:** LOOKUP answers the root itself, so no name leads above an export
* **MOUNT EXPORT and DUMP:** only the caller's: exports admitting it, each with its rule's client, and its own mount records; EXPORT by address alone, whatever the source port, as Linux's `rpc.mountd`, so any user's `showmount -e` lists them
* **Rule matching:** the most specific CLIENT wins, whole, without merging: the longest CIDR (an address being a /32 or /128), then `*`; its port check too, so a call from an unreserved port that rule refuses is refused, whatever other rules take
* **CLIENT keys:** canonical, CIDRs with host bits cleared, so `10.0.0.1`, `10.0.0.1/32`, and `::ffff:10.0.0.1` are one, as are `10.0.0.1/8` and `10.0.0.0/8`
* **Nested exports:** a path's export is the longest exported path holding it; another spelling of an export root (case-insensitive file systems) reaches it only under its own rules (§5)
* **Nested export roots:** LOOKUP of one answers ACCES, and READDIRPLUS lists it without attributes or handle, unless its own rule admits the caller's host and UID as a reader, so its parent's rule tells nothing of it
* **Limit:** a nested export on another file system shows its own fileids beneath its parent's, so a client that doesn't take a changed `fsid` for a mount of its own may see two files share a fileid (inferred; Linux's client mounts it apart, macOS's unknown)
* **Export roots:** RENAME and RMDIR of one, or of a directory holding one, and RENAME or LINK onto one's place, answer ACCES, as Linux does for a root that's a mount point; so do CREATE, MKDIR, SYMLINK, and MKNOD in a missing nested root's place, and RENAME onto a directory's place on the way to one that's missing, or onto one holding a root, so a parent export's writer can't make what its rule would then serve; MKDIR there makes an empty directory, in which the root then can't be made[^user-review-96c6371]
* **Paths from clients or handles:** reached through descriptors following no symbolic link in any component, so none reaches outside its export (§5)

## File handles
* **File handles:** 64 bytes, format version 2 (other versions answer BADHANDLE); they name a file without its path, so survive renames and restarts; fileids are inode numbers (§7)
* **Generation:** a file removed and remade with its inode number reused is a different file, its old handle stale (§7)
* **Limit:** on macOS, volumes that reuse inode numbers (FAT, exFAT) let a handle to a removed file reach a new one given its number, as they have no generation
* **Limit:** a file remade within the same clock tick as the removed one was born keeps its generation (inferred; not observed), as telling them apart needs the file opened for reading (§7)
* **Filesystem ID:** each export's file system's, from its UUID where it has one, so handles survive reboots and device renumbering, as Linux nfsd's `uuid` fsids do; else the device number; file systems sharing a UUID (cloned disk images) share it, their handles told apart by export (§7)
* **Resolution:** confined to the handle's export and the file system its root is on, by last-known path, export root, or the kernel through the export root (§7); else `NFS3ERR_STALE`
* **Last-known paths:** in memory only, moved by NFS renames, bounded so clients can't grow them: two generations of at most 65536 paths and 16 MiB each, held to it when memory runs out too (§7); kept as memory allows, so a RENAME whose paths can't be moved still answers, and syncs, as done, its files found again by lookup
* **Kernel resolution:** macOS's needs nothing; Linux's needs `CAP_DAC_READ_SEARCH`, used when the process has it, as a service manager can grant it alone (systemd's `AmbientCapabilities=`); `--run-as` gives it up with root
* **Capability in use:** on Linux, `CAP_DAC_READ_SEARCH` is lowered from the effective set at start and raised, in the calling thread only, around each lookup by kernel handle (`open_by_handle_at`), so every other access (READ, READDIR, LOOKUP) is the daemon's user's own, as modes allow (§7)
* **Limit:** a Linux server without `CAP_DAC_READ_SEARCH` finds files only by last-known path, so after a restart, a server-side rename, or a path aged out, handles to all but export roots are stale until clients look them up again
* **Limit:** Linux finds a file the kernel no longer caches only through the directory its connectable handle names (Linux 6.13+; not tmpfs, which caches everything), so one moved to another directory since goes stale, as does any with a plain handle
* **Remounts:** a file system unmounted and mounted again, under another device number too, keeps its ID, worked out afresh for each device and mount
* **Remounts on macOS:** macOS keys file systems by device number alone, so those of devices no longer mounted are forgotten when a handle is made, at most once a second, and a volume reusing one is learned afresh
* **Limit:** on macOS, a volume mounted under a device number another's unmount freed takes that one's ID if no handle was made between, or within the second, as telling them apart would mean reading every volume's UUID; a restart corrects it

## Portmapper
* **Registration:** `serve` registers NFS and MOUNT with a portmapper found at `127.0.0.1:111` (waking macOS's on-demand `rpcbind` first, §4); it never serves a portmapper
* **No portmapper:** finding none, `serve` warns, naming the system's `rpcbind`, `znfsd portmap`, and `--no-portmap`, and serves unregistered, as with `--no-portmap`, which neither registers nor warns; clients of an unregistered `serve` must name ports
* **Multiple instances:** each user may run a `serve` of their own on other ports; only one per host can register, as a portmapper holds one port per program, so the others run with `--no-portmap`, and Windows clients, which can't name ports, reach only the registered one (inferred)
* **`portmap`:** portmapper v2 (RFC 1833) on UDP and TCP at each `--bind`, port 111 unless `--port`, until SIGINT or SIGTERM, exiting 0
* **`portmap --run-as USER`:** as root, once bound, takes USER's UID, primary GID, and supplementary groups for good, keeping no capability and giving USER nothing more; without root, as `serve`'s `--run-as` without root
* **`portmap` never serves as root:** started as root without `--run-as`, it runs as `nobody`, as `rpcbind` runs as a user of its own (`-u rpc`), exiting 2 where no user is named `nobody`; a USER whose UID is 0 exits 2, naming the argument, as root is needed only to bind, and a mapping's owner is told by its caller's port, not by the portmapper's user; started as another user, it exits 2 before binding anything if its real UID, or on Linux its saved UID, is 0, as `serve` does[^user-review-96c6371], keeping any capabilities granted, as binding port 111 without root needs `CAP_NET_BIND_SERVICE`, and it opens no file[^agent]
* **`portmap` exits 1:** if a portmapper answers at `127.0.0.1:PORT` (probed as `serve` probes), as two would split registrations, or if a port is taken
* **`portmap` table:** in memory; at most 1024 mappings, the last 64 the superuser's, SET past them answering false, so DUMP fits a 64 KiB record; maps itself, as `rpcbind` does
* **`portmap` calls:** SET and UNSET only from loopback; DUMP over UDP only to loopback, as a forged source would make it an amplifier (others ask over TCP); CALLIT answers PROC_UNAVAIL, relaying no calls; TCP limited as the daemon's (below)
* **`portmap` owners:** as Linux's `rpcbind` (`is_localroot`): a loopback call from a reserved port (below 1024) is the superuser's, others `unknown`'s; SET over any mapping answers false, and UNSET of one another owns answers false unless from the superuser
* **`portmap` on macOS:** every call is `unknown`'s, as any user there can bind a reserved port on a wildcard address and call loopback from it
* **Registering as root:** `serve` started as root registers from a reserved port (before dropping root, with `--run-as`), so on Linux its registrations are the superuser's and can't be undone; the port is on loopback, from 512 to 1023, skipping those `/etc/bindresvport.blacklist` lists, as libtirpc's `bindresvport` does, or without it 514, 520, 546, 547, 623, 631, 636, 664, 749, 750, 873, 993, and 995, lest it hold one a host service binds later
* **Limit:** `serve` started as its user registers as `unknown`, as under `rpcbind`, where non-root registrations are `unknown`'s too (FreeBSD's takes none over loopback IP without `-L`), so it's only as safe as the host's local users: any can undo its registrations, or register NFS's programs before it starts, which then exits finding them registered; peer credentials over a Unix socket would fix this ([DEVELOPMENT.md](../DEVELOPMENT.md#portmapper-peer-credentials))
* **Limit:** a restarted `znfsd portmap` has forgotten `serve`'s registrations, so restart `serve` after it; `rpcbind` keeps them only with `-w`
* **Outgoing calls** (to the portmapper): from loopback when the portmapper is on it, as `serve`'s always is, so no other host's datagrams reach the client; random XIDs; replies count only from the address called; each attempt waits until one deadline (1 s for registrations, 300 ms for probes), however many stray datagrams arrive, and is sent twice

## Files
* **Storage:** none: no config, state, lock, or socket file; mount records and handles' paths live in memory; only `bench` writes files, in the directories it's given ([bench](#bench))[^agent]

## CLI
* **Exit status:** 0 on success, 1 on failure (a port taken, a registration refused, a `bench` step), 2 on a usage error, which prints that command's synopsis, before any command the global options', for an unknown command the whole usage; `serve` and `portmap` refusing root exit 2 too, without the synopsis
* **Bad values:** a `--bind` that isn't an address, an export that doesn't parse or whose path doesn't resolve, `--run-as` naming no user, or another user without root, or a user whose UID is 0, or a user name no user has exits 2 naming it, without the synopsis
* **Stopping:** SIGINT or SIGTERM ends `serve` and `portmap`, exiting 0, `serve` once it has unregistered; SIGHUP is ignored, rather than ending the daemon as by default; no control socket, so no `stop`, no live view, and nothing to reload
* **Limit:** `serve` and `portmap` started with SIGINT ignored, as a non-interactive shell starts a `&` job, keep it ignored, as POSIX intends for background jobs (and `nohup` for SIGHUP), so SIGINT doesn't stop them; SIGTERM does

## serve
* **Ports:** fixed, not portmapper-assigned: nfs 2049, mount 20048, each over TCP alone at every `--bind` (repeatable; default `0.0.0.0` and `::`, which together bind one dual-stack `::` socket), and registered for TCP alone (§4)
* **No UDP:** NFS and MOUNT aren't served over UDP, where a forged source would make large replies (READ, READDIRPLUS) a flood aimed at others; every supported client mounts over TCP by default (observed at `4e0a2f7`, Windows 11 included), as Linux's `rpc.nfsd` serves none by default (`nfs.conf`'s `udp=n`; inferred); the portmapper keeps UDP
* **Host NFS services** (macOS `nfsd`, Linux kernel `nfsd`): fail on any port or RPC registration collision
* **Privilege:** none needed, as its ports are above 1024
* **Not root:** `serve` never serves as root: started as root without `--run-as USER`, it exits 2 before binding anything, saying to run it as the exports' owner (systemd's `User=`, launchd's `UserName`) or give `--run-as`; as root, writers could make set-ID root programs and device nodes and read past file modes, so a client could take over the server; prior art: Linux's nfsd squashes root by default (`root_squash`)
* **Root kept otherwise:** started as another user, `serve` exits 2 likewise, before binding anything, if its real UID is 0, or on Linux its saved UID (`getresuid`), saying to start it as the exports' owner alone or as root with `--run-as`; or if on Linux it holds any permitted capability but `CAP_DAC_READ_SEARCH` (ambient ones from a service manager included), saying to grant only that one, as `CAP_CHOWN`, `CAP_FOWNER`, `CAP_FSETID`, `CAP_MKNOD`, or `CAP_DAC_OVERRIDE` would let writers do as root could
* **`--run-as USER`:** as root, `serve` binds every port, then takes USER's UID, primary GID, and supplementary groups for good, before serving anything, keeping no capability, and registering with the portmapper as root first; a USER whose UID is 0 (root, or another name for it) exits 2, naming the argument
* **`--run-as` without root:** naming the daemon's own user changes nothing, and naming another exits 2, as switching users needs root; naming no user exits 2
* **Start:** `serve` logs each rule as resolved, its path, client, writers, readers, `setid`, and `insecure`, names beside their UIDs, so a default or a name is never a surprise
* **Open writers:** after each rule whose client admits every host, `*` or a zero-length prefix (`0.0.0.0/0`, `::/0`), and whose writers aren't none, `serve` logs `znfsd: warning: PATH: WHO may write as a writer's UID; give its clients as CIDRs or addresses`, WHO being `every host but this one` for `*`, `every IPv4 host, this one included,` for `0.0.0.0/0`, and `every IPv6 host, this one included,` for `::/0`, as any host reaching the port can claim a UID (AUTH_SYS); `*` stays the default client, as Linux's `exportfs` exports a path given no client to every host, warning likewise

## bench
* **Purpose:** times an NFS client, through the OS's file APIs, against an export it has mounted, from any server, so a user can measure their own network and compare servers; prior art: [zsmbd's `bench`](https://github.com/idiomatic/zsmbd/blob/main/docs/reference.md#bench), whose measurements, names, units, order, bounds, exit codes, and output it keeps, so results compare across the two[^user-bench]
* **seed DIR [--mib N]:** on the server host, makes DIR (and its parents) if missing and writes `DIR/znfsd-bench.bin`, N MiB (default 1,024) of bytes from a fixed seed, replacing it; DIR is the export's directory, so the read crosses the network instead of coming from the client's cache, which a file the client just wrote would[^user-bench]
* **Server facts:** `seed` also writes `DIR/znfsd-bench.txt`, `NAME VALUE` lines about its host: `build` (program, version, target, and optimize mode), `os` (uname's system, release, and machine), `cpu` (model where the OS gives one, and threads), `fs` (DIR's file system type and free GiB), and `seeded-at` (UTC); a DIR in memory (tmpfs, ramfs) gets a warning on stderr, as `write-seq` wouldn't reach a disk[^user-bench]
* **run ROOT [--mib N] [--block KiB] [--files N]:** on a client, works in `ROOT/znfsd-bench`, removing one an interrupted run left, and removes it after; defaults 1,024 MiB, 1,024 KiB, and 1,000 files[^user-bench]
* **Bounds:** `--mib` 1 to 65,536; `--block` 4 to 16,384 KiB; `--files` 1 to 100,000; each flag at most once, and `seed` takes only `--mib`; anything else is a usage error (exit 2, with bench's synopsis); a failed step prints `znfsd: bench: STEP: WHY` and exits 1[^user-bench]
* **Facts:** `run` first prints the export's `znfsd-bench.txt` as `server-NAME VALUE` lines (a note on stderr if it's missing), then its own host's as `client-build`, `client-os`, `client-cpu`, and `client-mount`: on Linux, the mount's type and those of its `vers`, `proto`, `rsize`, `wsize`, `nconnect`, `acregmin`, `acregmax`, `acdirmin`, `acdirmax`, `noac`, `nolock`, `local_lock`, and `sec` options that `/proc/self/mountinfo` shows (`actimeo=0` shows as the four `ac` times); on macOS, its type; no host, user, or path names, as results are shared[^user-bench]
* **Untrusted facts:** whoever serves the export writes `znfsd-bench.txt`, so `run` reads at most 4,096 bytes and 32 lines of it, keeps only `NAME VALUE` lines whose NAME is at most 32 lowercase letters, digits, and `-`, and escapes anything in VALUE but printable ASCII (`\xNN`, `\\`)[^user-bench]
* **Measurements:** one `NAME VALUE UNIT` line each, one decimal, in this order:[^user-bench]
  * `write-seq` (MiB/s): N MiB written in `--block` writes, then synced
  * `read-seq` (MiB/s): `znfsd-bench.bin` read in `--block` reads; without it, a note on stderr instead
  * `create-small`, `stat-small` (files/s): `--files` files of 4 KiB
  * `list-small` (entries/s): listing their directory
  * `read-small`, `delete-small` (files/s): the same files
  * `stat-latency-p50`, `stat-latency-p99` (us): 1,000 stats of one file
* **No privilege:** `bench` opens nothing of libnfsd's, binds nothing, and runs no other program, so it runs as any user, root included, unlike `serve`, and `--bind` changes nothing[^agent]
* **Repeating:** run `seed` again (or remount) before each repeat, so the client's cache, which keeps `znfsd-bench.bin` until the file changes, doesn't answer `read-seq`[^agent]
* **Limit:** the client's attribute cache answers stats unless the export is mounted with `actimeo=0` or `noac`, so without them the stat lines measure the client, not the server (Linux 7.2: `stat-latency-p50` 1.4 µs by default, 372.5 µs with `actimeo=0`)[^user-bench]
* **Limit:** only Linux says how the client mounted; on macOS, `client-mount` gives the type alone, and `nfsstat -m` gives the rest, as `bench` runs no other program[^agent]
* **Limit:** the `server-` lines describe the host as `seed` found it, whatever then serves the export, the kernel's nfsd included[^agent]

## Resource limits
* **Per address:** IPv6 by /64, IPv4-mapped as IPv4; an unspecified address (an adopted connection's) counts in none
* **Per IPv6 /48:** mount records of a /48's /64s together hold at most four addresses' limits, and take from the reserve only while holding under four addresses' share of it, as one subscriber may hold a /48 (RIPE's largest end-site assignment; Hurricane Electric's free tunnels)
* **Mount records:** in memory only, this run's, as RFC 1813 §5.2.2 lets them go stale; MNT's and UMNT's paths by name, export roots respelled as their rules spell them; UMNT respells only a path MNT would look up for the caller's address, whatever its port, taking others by name, or if `..` takes one above `/`, only trimming trailing slashes, touching no file system[^user-review-96c6371]
* **Mount record limits:** 256 per address and 16384 in all, the last 2048 for addresses with under 16, so a few addresses can't shut out the rest; past them, MNT of a path not yet recorded answers SERVERFAULT; ones an embedder restores exempt
* **TCP connections:** accepted or adopted, up to 1024 in all, half the descriptor limit (raised to its hard limit at start), and 128 per address; accepting backs off while descriptors run out; up to 16 calls at once per connection, replies matched by XID in any order
* **TCP timeouts:** closed when a reply takes over 2 minutes to write, a record part or a new connection's first waits over 30 s for its next bytes, or after 6 minutes idle
* **Wire bounds:** TCP records at most 1 MiB + 4 KiB (`znfsd portmap`'s 64 KiB); UDP datagrams (`znfsd portmap`'s, and an embedder's) 65535 bytes, one call at a time per socket; AUTH_SYS machine names at most 255 bytes and 16 groups, AUTH_NONE bodies empty, credentials and verifiers 400 bytes, other flavors AUTH_TOOWEAK ([SECURITY.md](../SECURITY.md))
* **Logs:** connections' and datagrams' warnings and closings, which strangers cause before any export check, each logged at most once a second, the next counting those left out
* **Buffer budget:** 256 MiB process-wide, 64 MiB per address; buffers grow as bytes arrive and are sized by what calls ask (§4)
* **Limit:** many addresses can still fill the connection caps (8 at 128 each, or 8 IPv6 /64s), each idling 6 minutes, and bytes trickled under 30 s apart hold the budget, as the server layer, serving any program, can't tell admitted hosts from strangers
* **Limit:** over UDP, which only `znfsd portmap` serves, a source address can be forged, so what it keys by address (SET and UNSET from loopback) holds only as far as the network stops spoofing

## Status
* **Status:** built; results in [ARCHITECTURE.md](../ARCHITECTURE.md) §15
* **Deferred, supported by design:** NFS v4.0, v4.1, and v4.2 (whose locking is in the protocol); pluggable file-system backends in libnfsd, the local file system being one
* **Removed** (2026-12-08): NLM and NSM, the config and state files, the control socket and its commands (`export`, `group`, `map`, `mount`, `lock`, `stop`, `activity`), acting as callers, squash, maps, `ro` and `rw`, `--group` and `@GROUP` clients, host and `*.domain` clients, MNT in MOUNT versions 1 and 2, and crossmnt; see [CHANGELOG.md](../CHANGELOG.md)
* **Unresolved:** none

[^user-review-96c6371]: The user's request (2026-12-20): fix the findings of the code review of `8072f78..96c6371`, recorded in DEVELOPMENT.md until fixed.
[^user-bench]: The user's request, 2026-12-24: a portable benchmark copied from zsmbd's, with the same measurements, and NFS mount facts.
[^user-writeback]: The user's request, 2026-12-25, to optimize write speed as zsmbd had: over 2.5 GbE into an N150's ext4, `write-seq` ran 137–146 MiB/s, the kernel holding the data dirty until COMMIT (DEVELOPMENT.md, Homelab at `a1db658`).
[^agent]: Suggested by an agent, with no source.
