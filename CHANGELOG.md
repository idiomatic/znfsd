# Changelog

All notable changes to znfsd are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## Unreleased

### Added

* `zig build check` type-checks libnfsd, znfsd, and their tests for macOS and Linux (musl and glibc) on x86_64 and aarch64 from any one host, emitting nothing
* [DEVELOPMENT.md](DEVELOPMENT.md)'s deferred web admin takes zsmbd's console as its template: a separate process, a random token in a Jupyter-style link traded for a session cookie, a required custom header on changes, and everything through the control socket
* [examples/znfsd.conf](examples/znfsd.conf): an annotated config file with exports, a group, and a map with its anon, explaining each option and default; `zig build test` parses it
* Module dependencies go one way, listed in [ARCHITECTURE.md](ARCHITECTURE.md#module-dependencies), and `zig build test` fails on any import the list doesn't name ([layering.zig](src/layering.zig)); libnfsd's `nfs.statusName` moves to `server.statusName`, so MOUNT no longer imports NFS, and the test of MOUNT and NFS over an adopted connection moves from `server` to `nfs`, so `server` imports neither
* [SECURITY.md](SECURITY.md): who and what znfsd trusts, how to report a vulnerability, and every parser of untrusted input with its bounds and fuzz target; new fuzz targets for replies to the server's own calls (now read by one function, `rpc.decodeReply`), Linux's mount points, and the state file

### Changed

* Exports, groups, and maps live in a config file (`--config`, default `/etc/znfsd/znfsd.conf` as root), one to a line in the commands' words, `#` comments allowed, rather than in the database. It's parsed strictly and whole, every problem reported with its line number, and a bad file is refused. `export`, `group`, and `map` commands edit it in place, rewriting only the lines they change and keeping comments and other lines as written, through a temporary file that's synced, renamed over it, and its directory synced. New `reload` command, and SIGHUP, reread it after hand edits, keeping the rules in force if it's bad. `--run-as` gives USER the config file and its directory too. Rules, groups, and maps in an existing database aren't carried over (unreleased); add them again
* The NSM state number and monitored hosts live in a small text state file (`--state`, replacing `--db`; default `/var/lib/znfsd/state` on Linux and `/var/db/znfsd/state` on macOS as root), replaced whole through a synced temporary file, rename, and directory sync: the state number at each start, and each new host before its LOCK's reply, as before; dropped hosts reach it with the next write, at the grace period's end, or at exit, so unlocking costs no sync. SQLite is gone, and with it the vendored amalgamation (about 285,000 lines of C) and the schema migrations; an earlier build's database isn't migrated (unreleased), so the next start begins at state 1 with no monitored hosts. `--run-as` gives USER the state file and its directory in the database's place
* Mount records live only in memory, no longer stored, so DUMP (`showmount -a`) and `mount list` show this run's mounts, as no client depends on that list, which RFC 1813 lets go stale; `mount list` and `mount del` need the running daemon, as `lock` commands do
* The control socket lives beside the config file, at its path plus `.sock` (`/etc/znfsd/znfsd.conf.sock` as root), as zsmbd's does, rather than in `/var/run`, `$XDG_RUNTIME_DIR`, or `$TMPDIR`, so each config file has its own daemon; `serve` makes its directory if missing; `--socket none` runs without one; a too-long default path is refused, as a given one is. A command trusts a socket in its owner's own directory, as `--run-as` gives the config file's directory to its user
* `serve` no longer starts a portmapper of its own as root when none answers: it registers with the host's, and exits if there's none, naming the system's `rpcbind`, `znfsd portmap`, and `--no-portmap`, so it never holds port 111 and runs alike as root or not. libnfsd's `service.Config.portmap_port` is gone, and `service.run` never serves a portmapper

### Removed

* The web activity monitor (`--web`, default `127.0.0.1:8049`) and its page: `znfsd activity` prints the same snapshot as JSON through the control socket, readable only by the daemon's user and root, so the daemon no longer serves HTTP, checks `Host` against DNS rebinding, or warns when bound beyond loopback; a web admin, deferred, would be a separate process reading the control socket

### Fixed

* `serve`'s option errors (an unknown option, a missing value, a bad port) print its synopsis with the exit status 2, rather than only the error's name
* File handles' last-known paths live only in memory, bounded (two generations of at most 65536 paths and 16 MiB each), and are no longer stored: the kernel finds files by handle instead, so CREATE, MKDIR, SYMLINK, MKNOD, and RENAME no longer sync the database's WAL before replying, and the crash windows between a change and its stored path are gone. The database drops its `file_handles` table (schema version 9); libnfsd's `files.Store` hook is gone. On Linux, a server without `CAP_DAC_READ_SEARCH` (`--run-as`, or not root) now loses its handles' paths at a restart
* File handles find their files through the kernel when their last-known path fails, so they survive renames made on the server itself and, as root, restarts: on Linux by the kernel's own handle (`open_by_handle_at`, connectable on Linux 6.13+), on macOS by inode (`fsgetpath`), confined to the handle's export as before. Handles name a file system by an ID from its UUID (ext4, XFS, Btrfs, ZFS, F2FS, APFS, HFS+), not its device number, so they and crossmnt fileids survive reboots and device renumbering (Btrfs gave each mount a new device number at boot, staling every handle). Handles are now 64 bytes, format version 2, so older ones go stale once and clients remount. On macOS, handles no longer carry `st_gen`, which only root reads, so a root server acting as a caller could make a handle unresolvable; libnfsd's `Mount.init` takes the `Files`, and `exportId` moved to `exports`
* SETATTR syncs what it changed before replying, as RFC 1813 asks and Linux's server does: the file or directory, or for a link, device, or FIFO, its file system (Linux) or directory (macOS), so a server crash no longer reverts modes, owners, and times a client was told were set, nor leaves a file made by EXCLUSIVE CREATE with the verifier as its mtime; a failed sync answers IO
* A newly monitored host reaches the disk (a WAL checkpoint) before its LOCK's reply, so a server crash right after no longer loses it, leaving the client holding a lock the restarted server forgot and never telling it to reclaim; once per host
* SETATTR syncs what it changed before replying, as RFC 1813 asks and Linux's server does: the file or directory, or for a link, device, or FIFO, its file system (Linux) or directory (macOS), so a server crash no longer reverts modes, owners, and times a client was told were set, nor leaves a file made by EXCLUSIVE CREATE with the verifier as its mtime; a failed sync answers IO
* A newly monitored host reaches the disk (a WAL checkpoint) before its LOCK's reply, so a server crash right after no longer loses it, leaving the client holding a lock the restarted server forgot and never telling it to reclaim; once per host. On macOS, checkpoints (this one, the NSM state number's at each start, and SQLite's own) sync past the drive's cache (`checkpoint_fullfsync`), as files' syncs do
* After a restart, hosts monitored before stay in the database until the grace period ends, told or not, rather than going as each answers its notice, so if znfsd stops before they reclaim, its next start tells them again and opens another grace period, rather than letting another client take their locks first; libnfsd's `Nlm.awaitGraceEnd` says when to drop them
* On Linux, a file handle's generation is a hash of the file's birth time, not 0, so a handle to a removed file no longer reaches a new file given its inode number (as ext4 and XFS do at once, at the same path or another); handles issued before go stale once, so clients remount
* WRITE replies carry no pre-op attributes, as Linux's server sends none: they were the handle's lookup, taken before the write, so with WRITEs in flight together they needn't have been the file's state just before this one, as RFC 1813 asks
* FSINFO prefers 64 KiB writes (`wtpref`), keeping 1 MiB as the most, so macOS clients asking for 1 MiB write at 64 KiB and skip their client's stall: 1 GiB in about 3 s rather than 207 s from a macOS 27.2 VM. Linux clients without a `wsize` now write 64 KiB too, as fast in tests but at about twice the server's CPU; `wsize=1048576` keeps 1 MiB. Windows is unchanged
* The README mounts macOS with `wsize=65536`, not 1 MiB: macOS's client stalls for seconds at a time waiting for network buffers when its WRITEs pass 128 KiB, against any server, so 1 MiB writes ran 5 MiB/s from a macOS 27.2 VM and 64 KiB ones 200–470 MiB/s
* READ reads file data straight into its reply, rather than into a buffer of its own allocated per call and then copied, using about 40% less CPU per GiB read (in-process, 1 MiB READs on macOS); a READ larger than its reply's room is cut to whole words that fit
* ReleaseSafe and ReleaseFast builds of znfsd allocate with libc's malloc; ReleaseSafe used std's checking allocator, which maps every call's buffers afresh, spent a third of the server's CPU on random reads, and made threads spin (`std.heap.smp_allocator`, tried instead, grew without bound when buffers were freed on other threads than allocated them, by hundreds of MB per GiB written at 64 KiB)
* CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME, and LINK sync their directories, and CREATE and MKDIR their new file or directory, before replying, as RFC 1813 requires of them, so a server crash can no longer lose files and names a client was told exist; a failed sync answers IO. Metadata-heavy work (untar, `rm -rf`) is slower for it
* The activity monitor counts NFS errors, MNT's, and NLM refusals as errors, and names them as calls' outcomes, so a client looping on one shows; before, only RPC failures counted
* znfsd's own messages and its log lines no longer overwrite each other when output goes to a file opened without appending (`> FILE 2>&1`)
* Windows lists large directories whole: a continued READDIR takes the cookie verifier byte-reversed, as Windows sends it back, rather than answering BAD_COOKIE after the first reply
* UMNT from a host no rule covers removes its record without resolving the path, so it can't make the server block on a dead network mount
* CIDRs are parsed with their host bits cleared, so `10.0.0.1/8` and `10.0.0.0/8` name one rule or group member rather than two; the database (schema version 8) rekeys stored ones, keeping the rule already canonical where two meet
* `export add` and `export set` refuse `map=` naming a map that isn't stored, even one the running daemon's `--map` provides, so the next start without that `--map` no longer fails on the stored rule
* Lock limits count the locks a request leaves, once the owner's are split and joined, so a host at its limit can still take a lock that joins or replaces its own, and an UNLOCK that would split one past the limit answers `denied_nolocks`, so unlocking the middles of a lock can no longer grow a host's locks without end; libnfsd's `Locks.release` can fail with `TooManyLocks`, and `Locks.revoke` releases whatever the limits
* A TCP call's reply buffer is as large as its program bounds the call's results (`server.Program.reply_bound`; NFS's are 1 KiB, plus what READ, READDIR, and READDIRPLUS ask for and READLINK's path), rather than a whole record's, so each NFS call in flight holds about what its reply needs from the buffer budget, not a megabyte
* Names past 1024 bytes in LOOKUP, CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME, and LINK answer NAMETOOLONG, as shorter ones past 255 bytes do, rather than GARBAGE_ARGS; libnfsd's `nfs.max_path` is gone
* `mount del HOST PATH` forgets the host's statd monitor only once it has no mount records left and holds no locks, so a host still using other mounts or locks still hears of a restart
* At exit, the daemon removes its control socket through the directory it was bound in, and only if it's still the file bound, by device and inode, so a file swapped in at the path meanwhile is left alone
* `serve` binds its control socket first, and only if the path is taken checks and removes a stale socket there through its directory, opened once, so swapping the path's directories between the check and the removal can no longer make it remove another file
* The control socket checks peers' credentials both ways: the daemon answers only its own user and root, and a command refuses a socket owned by anyone else unless only its user or root could have put it there, and a peer that isn't its user, root, or the socket's owner, so a socket planted in a shared directory can no longer pass for the daemon
* The web monitor answers only requests whose `Host` names its bound address and port, or `localhost` and the port where loopback reaches it, wherever it's bound, so off loopback a web page can no longer read the snapshot by DNS rebinding; on loopback, `localhost` with another port is refused too; bound beyond loopback, `serve` warns that it has no login
* A `--socket` path too long for a Unix socket address (over 103 bytes on macOS, 107 on Linux) is refused with an error, by `serve` and every command, rather than panicking in std's address conversion
* FREE_ALL frees what its name holds from its address whether monitored or not, so it frees NM_LOCK's locks (Windows' client's), which are never monitored
* Portmapper queries and callbacks use random XIDs, and the portmapper client takes replies only from the address it called, as callbacks already did, so another host can no longer forge a client's GETPORT reply and aim its callbacks elsewhere for 30 seconds
* READ and COMMIT on read-only exports skip the owner override, and COMMIT there opens only for reading, so a client of a read-only export can no longer briefly change the modes of files its caller owns; ACCESS there no longer promises owners reads their modes deny
* NLM locks need the access Linux's server opens a file with, judged by the call's AUTH_SYS credentials after squashing and maps: exclusive ones write permission on a read-write export, shared ones read permission, and TEST either, owners exempt, answering `NLM4_FAILED` otherwise, so a squashed or read-only client can no longer take exclusive locks on anything it can reach; libnfsd's `Nfs.locate` takes the credentials and an `Nfs.LockUse`
* The path cache keeps a file's path per export, in memory and in the database (whose `file_handles` rows gain an export ID; older rows serve any export until replaced), and a handle resolves only to a path in its own export, so a file reached through two exports (hard links, say) keeps each one's rules rather than taking whichever was looked up last; libnfsd's `files.Store` takes a `files.Key`
* Mount records are limited to 256 per address (IPv6 by /64) and 16384 in all, the last 2048 kept for addresses with under 16 (`Mount.limits`), so one host MNTing every subdirectory can no longer grow memory and the database without end; past them, MNT of a path not yet recorded answers SERVERFAULT, and DUMP sends only what fits
* MOUNT's EXPORT lists only the exports the caller may mount, each with the client of the rule it gets, and DUMP only the caller's own mounts, so `showmount` no longer shows any host every export's rules and every client that mounted
* MNT and NFS refuse hosts no rule covers with ACCES before resolving anything, so a stranger can no longer make the server run `realpath` as root (which can block on a dead network mount, stalling MOUNT over UDP) or tell stale handles from live ones
* MNT of a symbolic link whose target is missing answers ACCES, as for one whose target exists, rather than IO, so a client that can make links in an export can no longer probe which server paths exist
* A request acting as its caller waits for the path cache's lock as the server, and keeps the caller's groups with the task rather than the thread while paused, so an embedder's `Io` that switches tasks at waits can't run another request, or part of this one, under the wrong identity; debug builds assert that no task starts while acting and that handlers return as the server
* The activity monitor's tables stay bounded: procedures past a program's share one "other" row, as do programs not served, and only the 1024 clients heard from latest are kept, so calls with made-up numbers or from sprayed addresses no longer grow the daemon's memory without end; snapshots sort after copying, so calls don't wait on them
* Lock limits count IPv6 addresses by /64, as connection caps do, and keep the last of each total for addresses holding little (8192 locks for those with under 32, 256 blocked requests for those with under 4, and 2048 monitored names for those with none), so a few addresses can no longer fill the lock table for everyone; an address may hold 2048 locks, not 4096. libnfsd's limits are `quota.Limits`, its `per_host` now `per_address`
* Restart notices go to up to 64 hosts at once, rather than one at a time, and the grace period lasts until 90 seconds after their first round ends (150 seconds at most), so a few silent hosts can no longer hold up real clients' notices past its end; libnfsd's `nsm.notify` takes a `callback.Caller` and marks which hosts answered, and `Nlm.noticesSent` starts the last 90 seconds
* CREATE UNCHECKED of an existing file truncates it only if the caller may write it or owns it, as WRITE requires, and answers ACCES otherwise, so when znfsd runs unprivileged or with `--run-as`, a client can no longer empty another user's read-only file in a shared directory
* GRANTED_MSG carries a random cookie of the server's own, not the request's, and GRANTED_RES must return it, so another client sharing the address can't guess the cookie and confirm or refuse the grant
* After telling a host of a restart, the daemon drops its stored monitor only if the host hasn't locked again meanwhile, rather than every monitor of its name, so a host that reclaims quickly is still told of the next restart
* SM_NOTIFY releases only the names it gives (ignoring case, and matching `art` with `art.example.com`), unless its address has just one, so one client behind a NAT restarting no longer frees its neighbors' locks
* Hosts are monitored by name and address together, in memory and in the database (whose `monitors` rows are rekeyed), so a host locking first under another's name no longer takes that host's restart notices and keeps its SM_NOTIFY from freeing anything; each pair is notified and released on its own
* A TCP record's buffer grows as its bytes arrive, and its reply's is taken once it's read, so a peer announcing large records it never sends holds none of the 256 MiB budget; a record part read, or a new connection's first, that waits over 30 s for its next bytes (`ConnectionOptions.record_timeout`) closes its connection; and each address (IPv6 by /64) gets at most 128 connections and 64 MiB of the budget (`Pool.max_connections_per_address`, `Pool.max_bytes_per_address`), so one host can't starve the rest. Adopted connections (`serveConnection`) count in their pool's caps too, an unspecified address in no address's
* On Linux, a thread acting as a caller other than root drops all root's effective capabilities, not just the file-system ones, so `CAP_SYS_RESOURCE` no longer lets a squashed or mapped caller write past quotas and root's reserved blocks; it gets them back when done
* Nested exports keep their own rules: export roots are recognized by device and inode, so on a case-insensitive file system a parent export's client can't reach one under the parent's rules by another spelling (`SECRET` for `secret`) in LOOKUP, READDIRPLUS, or MNT; and RENAME, RMDIR, and LINK refuse with ACCES to move or remove a root, or a directory holding one, or to put a file in a root's place
* `server.dispatch` asserts that `out` holds its largest status reply, `server.max_status_reply` bytes, not just a success header, so a smaller buffer fails at the assertion rather than mid-reply
* UMNT canonicalizes its path as MNT does, so unmounting `/srv/share/` or a since-removed directory forgets its mount record
* On Linux, a thread done acting as a caller gets back all the server's supplementary groups, not just the first 32, and file-system IDs that follow its effective ones rather than root's
* A request whose thread can't act as its caller again after a path-cache database write fails, rather than going on as the server
* FSSTAT reports files available to unprivileged users (`f_favail`) as `afiles` on Linux, not the free count; macOS, which has no such count, still reports the free one
* READLINK and SYMLINK take link targets up to the host's `PATH_MAX`, not 1024 bytes, and answer NAMETOOLONG past it, rather than READLINK truncating the target and SYMLINK answering GARBAGE_ARGS
* CREATE UNCHECKED of an existing file applies only the size, as Linux's server does, rather than reapplying the mode (and, on macOS, the group), which refused non-owners with PERM
* READDIR and READDIRPLUS answer `NFS3ERR_TOOSMALL` when no entry fits `maxcount`, and send one entry even past `dircount`, so a client is never sent an empty, unfinished listing to ask for again forever
* MNT answers ACCES for any path not inside an export admitting the caller without links, so it no longer tells which paths exist elsewhere
* Handles' stats, link reads, and file-system queries refuse symbolic links mid-path, as opens do, so a client racing a RENAME and SYMLINK can't read metadata outside its export
* The web monitor serves at most 64 connections at once and closes each after 10 seconds, so idle connections can't pile up when it listens beyond loopback
* The control socket replaces only a stale socket, not whatever file is at `--socket`, and drops a peer that doesn't send its request or take its reply within 5 seconds, rather than letting it block every command
* Repeated `--group` for one group merges its clients, as `--map` does, rather than keeping only the last
* Rules and group members are keyed by the client's canonical form, so `10.0.0.1`, `10.0.0.1/32`, and `::ffff:10.0.0.1` are one rule; existing rows are rekeyed, the already canonical one kept where two meet
* `lock list` without the daemon prints nothing and succeeds, as there are no locks; only `lock del` needs the daemon
* `mount del HOST` without the daemon drops HOST, by name or address, from the stored statd monitor list too, as it does with the daemon
* SM_NOTIFY and the grace period start once every service is bound and registered, not after a fixed 2 seconds and before binding, so clients told of a restart find NLM and NSM, and the grace period isn't spent waiting for macOS's portmapper
* `export add|set` refuse `map=` for a map that doesn't exist, and `map del` refuses to empty a map rules name, so the running daemon never maps nothing and the next start doesn't fail
* A second `serve` exits before changing anything stored, rather than advancing the running daemon's NSM state number and, with `--no-portmap`, deleting its monitored hosts
* TCP listeners share one cap of 1024 connections (`Pool.max_connections`, which replaces `ConnectionOptions.max_connections`), held to half the descriptor limit, which znfsd raises to its hard limit at start; connections idle for 6 minutes (`ConnectionOptions.idle_timeout`) are closed; and accepting backs off while descriptors run out, rather than spinning
* TCP calls size their buffers to the record once it arrives and free them when they end, from a 256 MiB budget shared by every connection (`server.Pool`), so idle connections hold almost nothing; a reply that takes over 2 minutes to write (`ConnectionOptions.write_timeout`) closes its connection, so a peer that stops reading can't hold its slots
* A registration the portmapper refuses undoes those already made, so the next start doesn't fail with `AlreadyRegistered`; canceling a start with a portmapper of its own is no longer reported as a refusal
* Locks, blocked requests, and monitored hosts are limited per client address and in all (`locks.Limits`, `nlm.Limits`, and `nsm.Limits`), answering `denied_nolocks` past them, so no client can exhaust the server's memory or fill the database; locks are indexed by file, so taking one no longer scans, and coalesces, every lock the server holds
* `GRANTED_MSG` is resent, at doubling intervals, until the client confirms it with `GRANTED_RES` (from the address it was sent to) or asks for the lock again; one never confirmed, refused, or canceled is released after five sends (about 30 seconds), so a lost datagram no longer leaves a lock its client doesn't know it holds
* A lock holder's downgrade grants what waited on it; a failure granting leaves the remaining waiters queued, not stranded; and an UNLOCK can't unmonitor a host that just took another lock
* NLM's `_RES` results go back in the background, as `GRANTED_MSG` does, with clients' ports remembered for 30 seconds, so a client whose portmapper is slow no longer holds up NLM over UDP
* NLM callbacks carry `GRANTED_MSG`'s largest arguments, and accept replies only from the address called; FREE_ALL takes names of at most 1024 bytes, as other NLM calls do
* `--run-as` gives USER only the database's own files, and its directory only if that holds nothing else; database files that are links are refused, so none can hand USER, or aim root's writes at, another file
* Lock owners include the caller's address, so a client giving another's name and process can't release its locks, and can't take over its monitoring or its FREE_ALL
* Renaming a directory forgets cached paths it grows past the path limit, rather than crashing the daemon when they're next used
* An IPv4-mapped CLIENT (`::ffff:10.1.2.3`, or a CIDR of at least `/96`) is IPv4; one no longer crashes the daemon at the next IPv4 request
* TCP listeners serve at most 1024 connections (`ConnectionOptions.max_connections`), and the web monitor drops requests with over 100 header lines
* Owner overrides work for files directly under `/`; CREATE UNCHECKED doesn't open an existing device or FIFO
* READ replies carry the attributes and end-of-file seen at the read; ACCESS grants owners read and write as READ and WRITE do; FSSTAT sizes saturate

* `export add|set`, `group add`, and ephemeral exports and groups refuse host and `*.domain` clients until name matching is built, so a restrictive host rule can't be bypassed by a broader one

* READDIR and READDIRPLUS answer `NFS3ERR_BAD_COOKIE` when the directory changed since the listing began, so no entries are skipped
* `squash=root` squashes group 0 too: as the primary group it becomes the anon's, and from the supplementary groups it is dropped
* macOS syncs with `F_FULLFSYNC`
* The path cache doesn't hold its lock while storing; the database commits with `synchronous=NORMAL`, checkpointing the NSM state number

* COMMIT opens files for writing and reports sync failures
* MNT hides which paths exist from callers outside every export
* Database writes wait for a batch's transaction, so its rollback can't undo them
* Monitored hosts stay in the database until told of a restart, with no 256-host limit
* NLM UNLOCK, CANCEL, and the `_MSG` callbacks answer only hosts an export covers; FREE_ALL and SM_NOTIFY act only for a host at its monitored address
* A failed switch to a caller's identity restores the server's on Linux

### Added

* Specification in [AGENTS.md](AGENTS.md): NFS v3 with integrated mountd, statd, lockd, and portmapper; stored and ephemeral exports, groups, and maps; SQLite state; restart recovery; and the activity monitor
* Build scaffold: `libnfsd` module, `znfsd` executable, `zig build test`, and command-line parsing with `help`
* XDR and ONC RPC codec in `libnfsd`: call headers, replies, AUTH_SYS, and TCP record marking
* RPC serving over UDP and TCP; a portmapper of our own, or registration with the host's (waking macOS's on-demand `rpcbind`)
* `serve` options parsing; `serve` runs until SIGINT or SIGTERM, then unregisters
* Export rules: clients by host, `*.domain`, CIDR, `@GROUP`, or `*`, the most specific winning; IPv4-mapped peers match IPv4 rules
* File handles (36 bytes: export, filesystem, inode, generation)
* MOUNT versions 1 through 3: MNT (version 3), DUMP, UMNT, UMNTALL, and EXPORT; paths are canonicalized, so `..` and symbolic links can't leave an export
* NFS v3: all 22 procedures; UNSTABLE writes wait for COMMIT, others are `FILE_SYNC`; EXCLUSIVE CREATE keeps its verifier in the file's times, and sticky directories are honored
* File access through descriptors opened without following links in any component, checked against each handle
* `serve` ephemeral exports and `--group`, laid over stored ones
* State in SQLite (vendored 3.54.1) at `--db` or the default path: export rules, groups, and mount records, restored at startup
* `export list|add|set|del`, `group list|add|del`, and `mount list|del`, on the database
* Control socket (mode 0600): commands reach a running daemon and apply at once; `stop`
* Locking: NLM 4 (synchronous and `_MSG` procedures, blocking locks granted by callback, `FREE_ALL`) and NSM 1; after a restart, the NSM state advances, monitored clients are notified, and a 90-second grace period admits only reclaims
* `lock list|del` on the live locks
* File handles' paths kept in the database, so handles survive restarts; a READDIRPLUS reply's paths are written in one transaction
* Maps: `map list|add|del` and `serve --map`, applied to callers, squashing, owners in replies, and owners set by clients
* `--run-as USER`: drops root once every port is bound and registered; disables maps
* RPC calls logged at debug level
* Fuzz tests of record marking and request dispatch, and `-Dtest-filter`
* Activity monitor at `--web [ADDR:]PORT` (default `127.0.0.1:8049`): clients, procedures with timing, exports, mounts, locks, and recent calls, live; `znfsd activity` prints the snapshot as JSON
* Owner override: files are opened for their owner whatever their mode, as a program keeps using a file it opened before a chmod; SETATTR changes modes, owners, and times through the directory
* As root, each NFS request acts as its caller (per-thread credentials: `setfsuid`/`setfsgid`/`setgroups` on Linux, `pthread_setugid_np` on macOS)
* `serve --no-portmap`, for running without root or a portmapper
* Fileids unique across the file systems an export crosses into
* Concurrent calls on each TCP connection, up to 16 (`Config.max_calls`), replies matched by XID
* libnfsd adopted connections: `server.serveConnection` serves a stream the embedder accepted (vsock, say), every given program on it, with no listener or portmapper
* [README.md](README.md), [libnfsd's guide](src/libnfsd/README.md), [DEVELOPMENT.md](DEVELOPMENT.md), [ARCHITECTURE.md](ARCHITECTURE.md), [LICENSE](LICENSE) (BSD 3-Clause), the [specifications](docs/specifications/README.md) index, and this changelog
* `znfsd portmap [--port PORT]`: a portmapper in a process of its own, for hosts without `rpcbind` (Alpine containers), at the `--bind` addresses on port 111 until SIGINT or SIGTERM; it refuses to start where one already answers, takes registrations only from loopback, holds at most 1024 mappings, maps itself as `rpcbind` does, and with `--run-as USER` drops root once bound. libnfsd's `service.Portmapper` (`bind`, then `serve`) runs one for embedders
