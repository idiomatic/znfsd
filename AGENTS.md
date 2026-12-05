# znfsd

NFS v3 server daemon with few options and sensible defaults.

## Scope

* **Services:** NFS v3, mountd, statd, and lockd, all integrated; a portmapper in a process of its own (`znfsd portmap`), for hosts without one
* **Hosts:** recent Linux and macOS
* **Clients:** macOS 15.8+, Linux 6.12+, Windows 10+
* **`libnfsd`:** embeddable implementation with state-storage hooks
* **`znfsd`:** CLI daemon built on `libnfsd`
* **Adopted connections:** libnfsd's `server.serveConnection` serves a stream the embedder accepted (any address family), every given program on it, until the peer closes it or the task is canceled, then closes it; AUTH_SYS taken as given
* **Trust:** untrusted: network hosts, their AUTH_SYS claims past what export rules admit, hosts answering the server's calls, mount points' names, and local users other than the daemon's user and root; trusted: those two, the CLI, the config file, the state file as znfsd's own (its names as clients gave them), embedders, and the kernel; [SECURITY.md](SECURITY.md) lists each parser of untrusted input with its bounds and fuzz target

## Network and portmapper

* **Ports:** fixed, not portmapper-assigned; defaults nfs 2049, mount 20048, stat 32765, lock 32803
* **`--bind`:** repeatable; default `0.0.0.0` and `::`
* **Host NFS services** (macOS `nfsd`, Linux kernel `nfsd` and `lockd`): fail on any port or RPC registration collision
* **Registration:** `serve` registers with a portmapper a probe finds at `127.0.0.1:111`, else fails, naming the system's `rpcbind`, `znfsd portmap`, and `--no-portmap`; it never serves one, so it holds no port 111 and needs no root for it
* **macOS probe:** first wake launchd's on-demand `rpcbind` by connecting to `/var/run/portmap.socket`, then retry briefly
* **`--no-portmap`:** don't register; clients must name ports, and NLM and NSM are off
* **`portmap`:** serves portmapper v2 (RFC 1833) on UDP and TCP at each `--bind` address, port 111 unless `--port`, until SIGINT or SIGTERM, exiting 0; nothing else of the daemon's (no control socket, config, or state); binding 111 needs root
* **`portmap` refusal:** exit 1 if a portmapper already answers at `127.0.0.1:PORT` (probed as `serve` probes, waking macOS's `rpcbind` for 111), as two would split registrations, or if a port is taken
* **`portmap` table:** in memory only; SET and UNSET only from loopback; at most 1024 mappings, SET past them answering false, so DUMP fits 64 KiB; maps itself, as `rpcbind` does
* **`portmap` TCP:** the TCP connection limits below; records at most 64 KiB
* **`portmap --run-as USER`:** drops root once its ports are bound; gives USER nothing
* **Limit:** a restarted `znfsd portmap` has forgotten `serve`'s registrations, so restart `serve` after it; `rpcbind` keeps them only with `-w`, and a warm start would need a file of its own
* **Outgoing calls** (portmapper queries and registrations, NLM and NSM callbacks): random XIDs; replies count only from the address called

## Exports and access

* **Exports:** always sync, crossmnt, no subtree check, AUTH_SYS
* **Strangers** (hosts no rule covers): ACCES from MNT and for any NFS handle, before resolving anything
* **MNT:** ACCES unless the path lies, reached without links, inside an export admitting the caller, so it tells nothing of other paths
* **MOUNT EXPORT and DUMP:** only the caller's: exports admitting it, each with its rule's client, and its own mount records
* **Rule matching:** the most specific CLIENT wins, whole, without merging: host, longest CIDR, longest `*.domain`, `@GROUP`, `*`
* **CLIENT keys:** stored canonical, CIDRs with host bits cleared, so `10.0.0.1`, `10.0.0.1/32`, and `::ffff:10.0.0.1` name one rule or member, as do `10.0.0.1/8` and `10.0.0.0/8`
* **Host and `*.domain` CLIENTs:** refused by new rules and groups, as no caller has a name until name matching is built (planned in [DEVELOPMENT.md](DEVELOPMENT.md)), so they'd match no one
* **Nested exports:** a path's export is the longest exported path holding it; export roots are known by device and inode, read fresh, so another spelling (case-insensitive file systems) reaches one only under its own rules
* **Export roots:** RENAME and RMDIR of one, or of a directory holding one, and RENAME or LINK onto one's place, answer ACCES, as Linux does for a root that's a mount point
* **Paths from clients or handles:** opened, stated, read as links, and queried for capacity through descriptors that follow no symbolic link in any component, so none reaches outside its export
* **Acting as callers:** as root, each NFS request's thread acts as its caller (after squash and maps); on Linux, with none of root's effective capabilities unless the caller is root, failing the request if they can't be dropped
* **Owner override:** an owner opens their file whatever its mode by briefly granting the owner read and write; read-write exports only, so nothing changes a read-only export's modes
* **Maps:** at most one per export rule, via `map=MAP`; UIDs and GIDs translate independently; requests map REMOTE to LOCAL, replies LOCAL to its first REMOTE; local names resolve to numbers on `add`, and in the config file each time it's read
* **Map references:** a stored rule must name a stored map (not only a running daemon's `--map`, which the next start may lack), an ephemeral one either; `map del` refuses to leave a map that stored rules, or the daemon's, name with no entries
* **Anon:** a map's REMOTE-less entry; unmapped IDs and squash use it; without one, unmapped IDs pass through and squash uses the host's `nobody`

## NFS procedures

* **READDIR and READDIRPLUS:** `NFS3ERR_TOOSMALL` when no entry fits `maxcount`; `dircount` is a hint the first entry may exceed; a continuation's cookie verifier taken as sent or byte-reversed, as Windows returns it
* **FSINFO:** `rtmax`, `rtpref`, and `wtmax` 1 MiB, `wtpref` 64 KiB, `rtmult` and `wtmult` 4096, `dtpref` 64 KiB, `maxfilesize` 2^63−1, `time_delta` 1 ns; properties LINK, SYMLINK, HOMOGENEOUS, and CANSETTIME
* **Write size:** `wtpref` 64 KiB steers macOS past its stall (below), as macOS lowers any larger `wsize` to it; Linux takes it when `wsize` is unset, and gets `wsize=1048576` if it asks; Windows keeps 1 MiB
* **Limit:** macOS clients write slowly with WRITEs past 128 KiB, against any server, as their client holds each WRITE's 16 KiB mbuf clusters until the reply and sleeps seconds when its pool runs short; `wtpref` keeps them at 64 KiB against znfsd, and without `wsize` macOS writes 32 KiB, so [README.md](README.md) says to mount with `rsize=1048576,wsize=65536`
* **CREATE UNCHECKED of an existing file:** applies only the size, as Linux does, if the caller may write the file or owns it, as for WRITE; else ACCES
* **Link targets:** up to the host's `PATH_MAX`; READLINK and SYMLINK answer NAMETOOLONG past it
* **Names** (filename3): decoded at any length; NAMETOOLONG past `NAME_MAX` (255); MOUNT's dirpaths past MNTPATHLEN (1024) are GARBAGE_ARGS, as its protocol bounds them
* **fileid:** the inode on the export root's file system; elsewhere, the inode with the filesystem ID folded in (the device number's until the ID is known, which finding the file makes it)

## Writes and sync

* **Writes:** UNSTABLE ones reach storage by COMMIT, others before the reply; WRITE's wcc has no pre-op attributes, as Linux's server's has none, since the handle's lookup isn't atomic with the write
* **Directory changes** ([RFC 1813](docs/specifications/rfc1813.txt) §1.6): CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME, and LINK sync their directory before the reply, RENAME both when they differ; a failed sync answers IO
* **New files:** CREATE and MKDIR sync the new file or directory first (MKDIR's made owner-readable until its mode is set, so it opens); CREATE UNCHECKED of an existing file syncs only its truncation; a retransmitted EXCLUSIVE CREATE syncs its directory again
* **Limit:** a new symbolic link, device, or FIFO, and LINK's file, aren't synced themselves, as none opens safely, so they reach storage only as the directory's sync carries them, which journaling file systems do (inferred; unverified on APFS)
* **Attribute changes** (SETATTR, RFC 1813 §4.7): synced before the reply, as Linux's server's `commit_metadata` does; truncation alone syncs only the file; a failed sync answers IO, with wcc data
* **SETATTR's sync:** a file opened as for COMMIT (owner override included); a directory as the caller, else as the server, as only the sync needs it open; links, devices, FIFOs, and what neither can open, through their file system (`syncfs` on Linux, their directory's sync on macOS)
* **Limit:** on macOS, which has no `syncfs`, a link's, device's, or FIFO's changed attributes reach storage with their directory's sync only if APFS commits the volume with it (inferred; unverified), as none opens safely

## File handles

* **Format:** 64 bytes: format version (2; version 1's went stale once), the kernel handle's type, flags, and length, export ID, filesystem ID, inode, generation, and the kernel handle, zero-padded
* **Generation:** Linux's a hash of `statx`'s birth time, 0 when unreported, so a file removed and remade with its inode number reused is a different file; macOS's 0, as `st_gen` is reported to root only, and APFS and HFS+ never reuse inode numbers
* **Limit:** on macOS, volumes that reuse inode numbers (FAT, exFAT) let a handle to a removed file reach a new one given its number, as they have no generation
* **Limit:** a file remade within the same clock tick as the removed one was born keeps its generation (inferred; not observed), as `FS_IOC_GETVERSION`, which would tell them apart, needs a file opened for reading ([ARCHITECTURE.md](ARCHITECTURE.md))
* **Filesystem ID:** from the file system's UUID where it has one, so it's stable across reboots and device renumbering, as Linux's nfsd's `uuid` fsids are: Linux's `f_fsid` for ext2, 3, and 4, Btrfs (each subvolume its own), ZFS, and F2FS, which derive it from their UUIDs; XFS's UUID (`FS_IOC_GETFSUUID`, hashed); macOS's volume UUID (`ATTR_VOL_UUID`, hashed); else the device number
* **Filesystem ID cache:** worked out once per device and mount (Linux's unique mount ID, so a reused device number is told apart), for up to 4096 file systems, then afresh each time
* **Filesystem ID collisions:** the first file system seen with an ID keeps it; a later one with the same (a cloned disk image) gets its device number
* **Limit:** which of two file systems sharing a UUID keeps it follows the order they're seen, which a restart can change, so their handles may go stale, or, for identical clones, reach the other clone's copy of a file
* **Kernel handle:** Linux's `name_to_handle_at`, wherever a handle is made, connectable (`AT_HANDLE_CONNECTABLE`, Linux 6.13+: ext4, XFS, Btrfs, not tmpfs) where offered, else plain, if it fits 36 bytes; none on macOS
* **Resolution:** confined to the handle's export, in order: the last-known path, kept per export (a file reached through two keeps each one's rules), if its filesystem ID, inode, and generation match and it lies in the export; the export root the handle names; where the kernel finds the file; else `NFS3ERR_STALE`
* **Last-known paths:** in memory only; recorded by MNT, LOOKUP, READDIRPLUS, creation, and resolution, moved by NFS renames; two generations of at most 65536 paths and 16 MiB each, paths recorded or used going in the newer, the older dropped when the newer fills, so clients can't grow them
* **Kernel resolution, Linux:** as the server, `open_by_handle_at` (`O_PATH`) through a directory of the handle's file system opened for reading (export roots and the mounts beneath them, from `/proc/self/mountinfo`; else, for a Btrfs subvolume with no mount of its own, the export root's), then the file's path from `/proc/self/fd`
* **Kernel resolution, macOS:** as the server, `fsgetpath` by inode with the volume's `f_fsid` (export roots' volumes and those mounted beneath, from `getfsstat`)
* **Mount scans:** when a handle's filesystem ID isn't among those known, at most once a second
* **Kernel's paths:** must lie in the handle's export, not be deleted, and be the handle's file, as for a last-known path, and become the last-known path
* **Kernel resolution's privilege:** Linux's needs `CAP_DAC_READ_SEARCH`, which root has, and `--run-as` and unprivileged servers lack (keeping it under `--run-as` is deferred, in [DEVELOPMENT.md](DEVELOPMENT.md)); macOS's `fsgetpath` needs none
* **Limit:** a Linux server without `CAP_DAC_READ_SEARCH` finds files only by last-known path, so after a restart, a rename on the server, or a path aged out of memory, handles to all but export roots are stale until clients look the files up again
* **Limit:** Linux finds a file the kernel no longer caches (after a reboot, or under memory pressure) only through the directory its connectable handle names, so one moved to another directory since goes stale, as does any such file with a plain handle, which gives no path; tmpfs keeps every file cached

## Locking

* **NLM access:** as Linux's server opens a file to lock it: exclusive locks need write permission and a read-write export, shared ones read permission, TEST either, owners whatever the mode; by the call's AUTH_SYS credentials after squash and maps (anon without them); refused with `NLM4_FAILED`
* **NLM callbacks:** sent in the background, at most 64 at once; clients' ports remembered 30 s; GRANTED_MSG, with a random cookie of the server's own, resent at doubling intervals until GRANTED_RES returns it from where it went, or the request repeated; released after five sends, a refusal, or a CANCEL
* **Monitored hosts:** keyed by name and address together, each pair notified and released on its own
* **SM_NOTIFY and FREE_ALL:** release only what the names they give hold from their address, FREE_ALL whether monitored or not (NM_LOCK's locks never are); SM_NOTIFY's name matches ignoring case, and by first label unless an address literal; an address with one monitored name releases it whatever's given
* **Limit:** a neighbor at the same address can still give another's name, which AUTH_SYS can't tell apart
* **Restart:** increment the NSM state number; once every service is bound and registered, send SM_NOTIFY to monitored hosts, 64 at once, in up to five rounds 2 s apart for those not answering
* **Grace period:** grant only lock reclaims from then until ~90 s after the first round of notices ends, at most 150 s in all; only when hosts were monitored before the start, unlike Linux's lockd, as only told hosts reclaim and every host holding locks is monitored (save NM_LOCK's, which no notice reaches)
* **Grace period's end:** only then drop the hosts monitored before the start, told or not, unless monitored again since, so a restart before they reclaim tells them again

## Limits on clients

* **Per address:** in every per-address cap and limit, IPv6 by /64, IPv4-mapped as IPv4; an unspecified address (an adopted connection's, standing for other address families) counts in none
* **Reserves:** the last few of each lock and mount total are kept for addresses holding little, so a few can't shut out the rest
* **Locks:** 2048 per address and 32768 in all, the last 8192 for addresses with under 32
* **Blocked lock requests** (granted ones awaiting confirmation included): 64 and 1024, the last 256 for under 4
* **Monitored hosts:** 16 names per address and 16384 in all, the last 2048 for addresses with none
* **Past a lock limit:** `denied_nolocks`; locks counted as a request leaves them, after splitting and joining, so joining is never refused and an UNLOCK splitting one past a limit is; the server undoing its own grant, never
* **Mount records:** 256 per address and 16384 in all, the last 2048 for addresses with under 16; past them, MNT of a path not yet recorded answers SERVERFAULT (the server's want, not the caller's); ones an embedder restores exempt
* **TCP connections,** accepted or adopted: up to 1024 in all, half the descriptor limit (which starts raised to its hard limit), and 128 per address; accepting backs off while descriptors run out
* **TCP calls:** each connection up to 16 at once; replies in any order, matched by XID
* **TCP timeouts:** closed when a reply takes over 2 minutes to write, a record part read or a new connection's first waits over 30 s for its next bytes, or after 6 minutes idle
* **Call buffers:** a record's grows as its bytes arrive, at most doubling them, so announcing a record holds nothing; a reply's is taken once its record is read, sized by its program's bound for the call (NFS: 1 KiB, plus what READ, READDIR, and READDIRPLUS ask for and READLINK's path), else a whole record's; both held only while the call runs
* **Buffer budget:** 256 MiB process-wide, 64 MiB per address, which calls wait on while a call not waiting holds some
* **Limit:** many addresses can still fill the connection caps (8 at 128 each, or 8 IPv6 /64s, which one /48 has 65536 of), each sending a call and idling 6 minutes, and bytes trickled under 30 s apart hold the budget, as telling admitted hosts from strangers there would need export knowledge the server layer, serving any program, lacks
* **Limit:** over UDP, a source address can be forged, so what's keyed by address (lock owners, SM_NOTIFY and FREE_ALL releases, UNLOCK, quotas) holds only as far as the network stops spoofing; inherent to AUTH_SYS over UDP, as for any NFS v3 server

## Daemon and commands

* **Commands:** `add` is idempotent and merges options into an existing rule, `set` replaces a rule's options, and changes apply immediately
* **Through the daemon:** `export`, `group`, and `map` go through the control socket when the daemon runs (which edits the config file, then puts it into force), else edit the config file directly
* **`lock` and `mount` commands:** need the daemon, as locks and mount records live in it; without it, `list` is empty and `del` fails
* **`mount del HOST` and `lock del HOST`:** also drop the host, by name or address, from the statd monitor list; `mount del HOST PATH` only once the host has no mount records left and holds no locks
* **`serve` ephemera:** exports, `--group`, and `--map` shadow stored rules, groups, and maps of the same key while serving, without being stored; `--group` and `--map` repeat, one entry each, merging by name
* **Ephemeral export:** `PATH[:OPTIONS[:CLIENTS]]`; escape `:` in PATH as `\:`; OPTIONS and CLIENTS comma-separated; CLIENTS defaults to `*`
* **`--run-as USER`:** drops root after binding low ports, then accesses the host as USER; disables maps
* **`--run-as` files:** gives USER the state file, which the daemon rewrites, and the config file, which commands through the daemon edit, and each one's directory (made if missing, as replacing a file needs its directory writable) only if it holds nothing but those files, their temporary files, and the control socket
* **`--socket` default:** `CONFIG.sock`, the config file's path plus `.sock`, as zsmbd's is, so the socket lives with the file it applies, in a directory that's znfsd's own; `--socket PATH` overrides
* **`--socket none`:** `serve` runs without a control socket; commands then reach no daemon: `export`, `group`, and `map` edit the config file, which a daemon puts in force on SIGHUP; `stop`, `reload`, and `activity` fail; `lock` and `mount` act as without the daemon
* **Limit:** without a control socket, nothing stops a second `serve` changing stored state (advancing the NSM state number) before its ports collide, as the socket's claim is what tells a running daemon
* **Control socket:** a Unix socket at `--socket`, mode 0600, its directory made if missing, its path at most `sockaddr_un`'s less its NUL (103 bytes on macOS, 107 on Linux)
* **Too-long socket paths:** refused (exit 2), defaults included, naming `--socket PATH` and `--socket none`, rather than running without a socket with a warning as zsmbd does, since a daemon without one loses `stop`, `reload`, `activity`, changes applied at once, and the second-`serve` check, which should be chosen, not fallen into
* **Socket peers:** the daemon answers only peers running as its user or root; a command uses a socket, and its peer, only as itself, root, or the socket's owner when the socket's directory is the command's user's, root's, or the socket owner's (the config file's directory `--run-as` gave its user, whose owner can rewrite the config file commands trust anyway) and others can't write it, so nobody else's socket can pass for the daemon
* **Socket claim:** `serve` claims it before changing stored state, so a second `serve` changes nothing; replaces only a stale socket, nothing else, binding first and checking and removing what's there through its directory opened once; at exit, removes it through that directory only if still the file bound (device and inode)
* **Socket timeouts:** a peer has 5 s to send its request, and 5 s to take the reply
* **`activity`:** a snapshot of live activity as JSON, from the running daemon through the control socket: clients, calls by procedure with their timing, the latest calls, exports, mounts, and locks; no web monitor (a web admin, deferred, would be a separate process reading it, in [DEVELOPMENT.md](DEVELOPMENT.md))
* **Activity tables:** bounded whatever callers send: procedures past a program's in one row per program, programs not served in one; the 1024 clients heard from latest
* **Activity errors:** RPC failures and programs' own failing statuses (NFS errors, MNT's, NLM refusals), each call's outcome naming it

## Config and state files

* **State:** the config file at `--config` (exports, groups, maps) and the state file at `--state` (NSM state number, statd monitor list); locks, mount records, and file handles' paths aren't stored; an earlier build's SQLite database is ignored, not migrated (unreleased)
* **Mount records:** in memory only, so DUMP, `showmount`, and `mount list` show this run's mounts, as no client depends on the list, which RFC 1813 §5.2.2 lets go stale; MNT's canonical paths; UMNT canonicalizes too, else trims trailing slashes
* **Writes:** each file replaced whole: written to `NAME.tmp-` and 16 random hex digits beside it, created exclusively, synced (macOS: `F_FULLFSYNC`), renamed over it, then its directory synced, so a crash leaves the old file or the new; the file's mode kept (new: config 0644, state 0600), and as root its owner
* **Files of their own:** each a regular file with no other name, not a symbolic or hard link, since a rename would turn a link into a copy and `--run-as` gives the file away; their directories' paths are followed as given

## Config file

* **Format:** one line per rule, group, or map, in the commands' words: `export PATH CLIENT [OPTION ...]`, `group GROUP CLIENT ...`, `map MAP LOCAL [REMOTE ...]` (no REMOTE: the anon); a group's or map's lines merge; `#` starts a comment where a word would; CRLF reads as LF
* **Quoting:** a word holding whitespace, `"`, or `\`, or starting with `#`, is quoted, `"..."` with `\\`, `\"`, and `\n` inside; written so by commands, so any path reads back
* **Parsing:** strict and whole, at most 16 MiB; every problem reported as `PATH:LINE: message`, and a file with any is refused: unknown keywords, missing or bad words, relative paths, host and `*.domain` clients, groups in groups, a second rule for one path and CLIENT key, a second entry for one map's REMOTE or anon, and rules naming maps the file lacks
* **Paths:** canonical when they exist (as commands write them), else as written; no file at `--config` is an empty config
* **Edits:** under an exclusive `flock` of the file's directory; the file read fresh, hand edits included, and written only if changed
* **Edited lines:** a changed line is rewritten canonically (CLIENT keys, every option, IDs as numbers), keeping its trailing comment; a new line goes after the last for its path, group, or map, else of its kind, else at the end; a line left with no members or REMOTEs goes; comments, blank lines, and other lines stay byte for byte
* **`--config` default:** root `/etc/znfsd/znfsd.conf` on both (macOS's own NFS server reads `/etc/exports`; `/etc` is root's and outside SIP); else `$XDG_CONFIG_HOME/znfsd/znfsd.conf`, `$XDG_CONFIG_HOME` defaulting to `~/.config` (Linux), `~/Library/Application Support/znfsd/znfsd.conf` (macOS)
* **Reload:** `reload` and SIGHUP make the daemon reread the file; a bad one is reported (to the command, or the daemon's stderr) and the rules in force stay; a command through the daemon puts the file in force as written, hand edits included
* **Limit:** a hand edit saved while a command edits the file can be lost, as editors take no lock; reload after editing by hand

## State file

* **Contents:** a `#` comment line, `state N`, then a `monitor NAME ADDRESS` line per monitored host; NAME as the client gave it, with `%`, the space, and bytes outside printable ASCII written `%XX`; ADDRESS as `nsm.addressText` writes it; written only by znfsd
* **Reading:** once, at `serve`'s start, at most 64 MiB; no file is state 0 with no hosts; any line znfsd doesn't write (no `state` line or a second, an unknown keyword, a bad escape, extra words) refuses the start, rather than risk repeating a state number
* **Durable at once:** the NSM state number at each start, before anything is served, and each newly monitored host before its LOCK's reply or its blocked lock's grant (once per host), so a server crash can't lose a host holding a lock, which would hear of no restart
* **Dropped hosts** (unlocked, or dropped at the grace period's end): written with the next write, when the grace period ends, and at exit, so unlocking costs no sync; `forget` (`lock del`, `mount del`) writes at once
* **Limit:** a crash before a dropped host is written keeps it, so it hears the next restart's notice and opens a grace period for nothing to reclaim, harmless and rare
* **Limit:** each write rewrites every host's line, so with 16384 hosts of 1024-byte names (the most NSM's limits and NLM's names allow) a new host costs about 50 MB written; only that many hosts locking can make it so
* **`--state` default:** root `/var/lib/znfsd/state` (Linux), `/var/db/znfsd/state` (macOS); else `$XDG_STATE_HOME/znfsd/state`, `$XDG_STATE_HOME` defaulting to `~/.local/state` (Linux), `~/Library/Application Support/znfsd/state` (macOS)

## Code

* **Language:** Zig 0.17+
* **Layering:** modules depend one way, znfsd on libnfsd and never the reverse, each file importing only those listed above it in [ARCHITECTURE.md](ARCHITECTURE.md#module-dependencies)'s list, tests' imports included; [layering.zig](src/layering.zig) fails `zig build test` on any other edge
* **I/O:** through `std.Io`; libnfsd takes an `Io` from its embedder
* **Identity belongs to the OS thread:** libnfsd needs an `Io` that runs a task acting as a caller on one thread with no other task interleaved there; it waits on nothing while acting except as the server (pausing, then resuming, around the wait), and starts no task while acting (asserted)
* **libc:** linked; file-system and identity calls `std.Io` lacks go through `std.c` and `std.posix`, or Linux system calls directly where libc's would act process-wide or don't exist
* **znfsd's allocator:** `std.heap.c_allocator` (libc's malloc), except Debug builds' checking one, which finds leaks; not std's for ReleaseSafe (never reuses memory) nor `std.heap.smp_allocator` (grows without bound when blocks are freed on other threads than allocated them, as call buffers are)
* **znfsd's `Io`:** `std.Io.Threaded`; revisit `std.Io.Evented` once it supports TCP listen and UDP bind
* **Version:** semantic, in [build.zig.zon](build.zig.zon) only; [build.zig](build.zig) passes it to the code as `build_options.version`, which `znfsd --version` and `znfst --version` print; releases get a [CHANGELOG.md](CHANGELOG.md) section and a `vX.Y.Z` tag
* **Entry points:** `zig build`, `zig build test`, `zig build torture`, and `zig build check`, which type-checks libnfsd, znfsd, `znfst`, and their tests for macOS and Linux (musl and glibc) on x86_64 and aarch64; Windows and Android aren't hosts
* **Protocol tests:** `zig build torture` makes `znfst` ([test/torture/](test/torture/README.md)), an NFS, MOUNT, NLM, and NSM client whose cases each cite the line or RFC section they check; it sees libnfsd only through [wire.zig](src/libnfsd/wire.zig) (XDR and RPC), as build.zig gives it no other module; its self-tests run every case against libnfsd in-process in `zig build test`; `znfst --server zig-out/bin/znfsd` tests a znfsd of its own, unprivileged with `--no-portmap` (`--locking` registers at `127.0.0.1:111`, for NLM and NSM); `--target` requires `--profile` (`znfsd` or `linux`, Linux's kernel nfsd); judging znfsd, cases of open findings ([known.zig](test/torture/known.zig)) are expected failures, and one passing fails the run
* **Interoperability tests:** [test/interop/run.sh](test/interop/README.md), POSIX `sh`, as root on Linux: a real `znfsd serve` in a network namespace of its own with `znfsd portmap`, so the kernel client's `lockd` and `rpc.statd` don't collide with its NLM and NSM, driven by the kernel's NFS client (`nolock` and `lock`), the CLI, and `znfst --server` and `--target`; kernel groups skip without an NFS client, or fail with `INTEROP_REQUIRE_KERNEL=1`
* **CI:** [.github/workflows/ci.yml](.github/workflows/ci.yml): Fedora and Alpine (x86_64 and aarch64), each in a privileged container on a runner that loaded `nfs` and `nfsv3`: `zig build test`, `check`, `build`, `torture`, and the interoperability tests with the kernel's required; macOS: test, build, and `znfst --server`; fuzzing as root on Fedora, ReleaseSafe, `--fuzz=100K` per push and `20M` weekly (stopped at 5 hours), keeping the fuzzer's inputs as an artifact on failure; pushes and pull requests changing only docs (`*.md` but [ARCHITECTURE.md](ARCHITECTURE.md), which a test reads; `docs/`; LICENSE) skip it, and tags never do
* **Supply chain:** actions pinned by commit, Zig by SHA-256 per platform in [.github/zig.sh](.github/zig.sh) (from ziglang.org's index, minisign-checked when pinned); the token is read-only outside the release job
* **Releases:** a `vX.Y.Z` tag fails unless it's build.zig.zon's version and CHANGELOG.md has its section; once every check passes, [.github/dist.sh](.github/dist.sh) builds ReleaseSafe archives on each platform's own runner, smoke-testing `--version`: Linux static musl and glibc 2.34+, macOS 13+, each on x86_64 and aarch64, as `znfsd-VERSION-PLATFORM.tar.gz` (`bin/znfsd`, README.md, LICENSE, CHANGELOG.md, `examples/znfsd.conf`); then a GitHub Release with the section as notes, `SHA256SUMS`, and build provenance

## Docs

* **Keep current:** this file, [README.md](README.md), [DEVELOPMENT.md](DEVELOPMENT.md), [ARCHITECTURE.md](ARCHITECTURE.md), and [CHANGELOG.md](CHANGELOG.md), with each change
* **Specifications:** copy to `docs/specifications/` and index in its [README.md](docs/specifications/README.md)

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
    reload                                     # rereads the config file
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

## Deferred, supported by design

* NFS v4.0, v4.1, and v4.2
* Retro clients: macOS 10.15.7+
* Admin users and passwords, stored hashed
* Pluggable file-system backends in libnfsd, the local file system being one

## Unresolved

None.
