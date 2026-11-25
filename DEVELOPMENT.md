# Development

How to work on znfsd. [AGENTS.md](AGENTS.md) is the specification; [README.md](README.md) explains it for users, and [ARCHITECTURE.md](ARCHITECTURE.md) describes the design.

So far, `serve` runs the portmapper logic, MOUNT, all of NFS v3, and locking (NLM and NSM, with restart recovery), with stored and ephemeral exports and groups; Linux 6.18 has mounted it read-write and locked, blocked, and reclaimed after a restart. Maps and `--run-as` work too. The `export`, `group`, `map`, `mount`, `lock`, and `stop` commands work, through the control socket when the daemon runs, so changes apply at once. Running as root, each request acts as its caller. macOS 27.2 and Windows 11 have mounted it too, read-write and locking. The activity monitor serves at `127.0.0.1:8049`. Each TCP connection answers up to 16 calls at once, and embedders can hand libnfsd connections they accepted themselves, such as vsock.

## Requirements

* Zig 0.17+
* A Linux or macOS host

SQLite is vendored as its C amalgamation in [vendor/sqlite](vendor/sqlite/README.md) and built by `zig build`; there are no other external dependencies.

## Routine

Each covers only what changed since the commit it last looked at.

| Task | Scope | Last done | Commit |
| --- | --- | --- | --- |
| Code review | libnfsd and znfsd: correctness, clarity, and conformance to [AGENTS.md](AGENTS.md) and the [specifications](docs/specifications/README.md) | 2026-11-23 | `ee622cc` |
| Security review | Untrusted AUTH_SYS clients, export confinement and symbolic-link races, identity switching and `--run-as`, NLM and NSM, resource limits, the control socket, and the web monitor | 2026-11-24 | `10ea5df` |

## Layout

| Path | Contents |
| --- | --- |
| `src/libnfsd/` | Embeddable server: RPC, XDR, NFS v3, MOUNT, NLM, NSM, portmapper, and state-storage hooks; [guide](src/libnfsd/README.md) |
| `src/znfsd/` | CLI daemon: arguments (`cli.zig`), ephemeral exports (`ephemeral.zig`), SQLite storage (`db.zig`), commands (`commands.zig`), the control socket (`control.zig`), the daemon (`daemon.zig`), and the activity monitor (`activity.zig`, `web.zig`, and its page in `web/`) |
| `vendor/sqlite/` | The SQLite amalgamation; see its [README.md](vendor/sqlite/README.md) |
| `src/znfsd/usage.txt` | `help` output; a copy of the Usage block in [AGENTS.md](AGENTS.md), kept identical |
| `docs/specifications/` | Copies of the external specifications, indexed in its [README.md](docs/specifications/README.md) |

## Building and testing

```sh
zig build                 # build zig-out/bin/znfsd
zig build test            # run unit tests
zig build test -Dtest-filter=NAME   # only tests whose names contain NAME
zig build run -- help     # run znfsd with arguments
zig fmt build.zig src     # format
```

Cross-compile static Linux binaries for test machines:

```sh
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe --prefix /tmp/znfsd-linux
```

## Fuzzing

`src/libnfsd/fuzz.zig` feeds untrusted bytes to TCP record marking and to `server.dispatch`, with all five programs over a scratch export whose options (read-only, squash, map) vary per input. Each input makes up to eight calls, raw or built from parts: file handles taken from earlier replies, likely names, numbers, and bytes. An input fails on a panic, a leak, or an error log. NLM's `_MSG` procedures are skipped, since their callbacks wait on the caller's portmapper. `zig build test` replays 300 fixed pseudorandom inputs per target; to search:

```sh
zig build test --fuzz=1M -Doptimize=ReleaseSafe -Dtest-filter="fuzz dispatch"
```

Run it on Linux as root too (a throwaway VM), where acting as callers, `openat2`, and `fchmodat2` come into play. Smith replays inputs eight bytes per value and maps out-of-range values to the minimum, so the harness draws whole `u64`s and reduces them itself, with zero (exhausted input) meaning the common choice.

## Test tiers

1. **`zig build test`**, no root: unit tests, plus loopback tests that run libnfsd in-process on ephemeral ports against an in-project RPC client.
2. **Unprivileged daemon with kernel clients:** `znfsd serve` on the host as yourself. Every `rpcbind` tested (macOS 27.2; Alpine, Ubuntu, and Fedora) accepts registrations from non-root over loopback, and macOS's on-demand `rpcbind` starts when any user connects to `/var/run/portmap.socket`. Where no portmapper is available, use `--no-portmap` and mount with explicit ports and `nolock` (see [README.md](README.md)).
3. **Full stack as root, isolated:** znfsd as root in an Apple `container` (static `aarch64-linux-musl` build), which has its own kernel, binds every port, and is reachable from the host and every VM on `192.168.64.0/24`. Kernel clients run in terrarium VMs. Container kernels have no NFS client, and terrarium VMs can't reach each other, so neither can stand in for the other's role. terrarium's named networks (`terrarium network znfsd --subnet CIDR --reserve client1=IP`, then `start --network znfsd:client1`) let VMs reach each other and the Mac (at the subnet's `.1`), so znfsd can also run on the Mac or as root in a VM serving client VMs. Alpine guests may get a default route via their own named-network address; delete it for internet access. Suites: Connectathon (`cthon04`) from Linux and macOS clients, server-restart and client-reboot lock recovery, and a Windows smoke test.

macOS clients ask before an app reads a network volume, and a background process like terrarium's helper can't be asked, so its reads block, then fail with "Operation not permitted". Run macOS client tests from Terminal in the VM's GUI, allowing its prompt once, and write results to a local file for `exec` to read. macOS handles `flock()` on NFS within the client; use `fcntl()` locks to test NLM. Debug builds log every RPC call (`debug(libnfsd)`), which shows what a client sent.

Connectathon: clone `git://git.linux-nfs.org/projects/steved/cthon04.git` on a Linux client with `gcc`, `make`, `libtirpc-devel`, and `nfs-utils`, build with `make`, then run `./server -a -o vers=3,proto=tcp -p EXPORT -m MOUNTPOINT SERVER` as root. To cover acting as an unprivileged caller, run each suite as a user: `cd SUITE && NFSTESTDIR=MOUNTPOINT/DIR ./runtests -t`. Fedora's Cloud Base Generic image (`terrarium start --provision cloud-init`) serves as both client and root server; Ubuntu's desktop ISO as a client with `--provision cloud-init --tweak ubuntu-no-welcome` (its live session needs `pkg-config` too). Copy the tree for the user with `cp -a`: newer timestamps make a suite rebuild, which fails under `dash`. For macOS clients, which lack developer tools, build on the host: in `tests.init.sh`'s MacOSX case, add `-DSTDARG` (without it, `tlock` crashes on arm64, whose variadic calling convention differs) and `-std=gnu89` with clang's newer errors downgraded, then `make FSTYPE=nfs OS=MacOSX` (`tools/` fails to build and isn't needed) and stage special's files with `make copy DESTDIR=DIR`. In the VM, mount as the user with `mount_nfs -o vers=3,tcp`, then run basic and lock with `runtests -t`, and special by copying the staged files into its test directory and running `sh runtests` there. General compiles code on the mount, so it needs the developer tools in the VM. On Linux clients, lock test 13.1 warns that `mmap` of a locked file succeeded; the client decides that, and the suite accepts it.

Lock recovery: hold a lock from a client (`fcntl.lockf` in a sleeping Python process) and check `znfsd lock list`. Server restart: restart znfsd; the client reclaims at once, a new lock from it waits out the grace period, and one after the grace period succeeds. Client crash: `echo b > /proc/sysrq-trigger` in the client; at boot its `sm-notify` tells znfsd, which drops the lock (the client's `/var/lib/nfs/statd/sm.bak` empties once acknowledged), and the client can lock again after remounting. Verify an uploaded binary's checksum in the VM before restarting the server: an upload can send a stale file.

Windows needs the Client for NFS feature (`Enable-WindowsOptionalFeature -Online -FeatureName ServicesForNFS-ClientOnly,ClientForNFS-Infrastructure -All`; Pro or better). `mount -o anon` sends UID and GID 4294967294, which a map can make a host user. It writes back lazily, so changes reach the server a while after a command returns, and it locks with NLM's NM_LOCK, unmonitored, plus SHARE and UNSHARE.

If a VM gets only a `169.254.x` address, the host's DHCP isn't answering; give it a static address on `192.168.64.0/24` with gateway `192.168.64.1` and DNS `1.1.1.1`.

Test against each supported client: macOS 15.8+, Linux 6.12+, and Windows 10+. Boot install media from `~/Developer/Images` read-only, run VMs without audio, and save prepared clients as new layers rather than changing shared ones.

## Review findings

From the code review of `ee622cc` and its fixes; each leaves this list when fixed or accepted as a limit.

### Low

* **`mount del HOST PATH` forgets the host's statd monitor** even while it has other mounts or locks; forget it only once none remain.
* **Spec ahead of code:** [AGENTS.md](AGENTS.md) states host and `*.domain` matching by forward-confirmed reverse DNS as built; it isn't (see To do).
* **Names past 1024 bytes** in LOOKUP and other procedures answer GARBAGE_ARGS (`nfs.max_path`), not NAMETOOLONG.
* **Reply buffers:** every call reserves a full `max_record` reply buffer, even GETATTR; size them per procedure.
* **Adopted connections** (`serveConnection`) don't count against the connection cap.
* **Lock limits:** a host at its limit can't take a lock that would merge with its own; splitting a lock can exceed it by one.
* **Maps:** a stored rule can name a map only the daemon's `--map` provides, so starting without it fails.
* **CIDR keys** don't mask host bits, so `10.0.0.1/8` and `10.0.0.0/8` are separate rules.
* **`portmap.Client.call`** accepts replies from any address, unlike callbacks.
* **`control.listen`** checks the file type, then unlinks, so the file can be swapped between.
* **Anti-patterns:** nullable-means-all in [db.zig](src/znfsd/db.zig)'s `mounts(?path)` and `deleteMapEntries(?remote)`.
* **Tests:** nothing covers a failed `resume` through `Files` and a request (needs fault injection); the control socket's silent-peer test adds 5 s to `zig build test`.

## Security findings

From the security review of `10ea5df`, each shown by an attack (a scratch test unless marked read); each leaves this list when fixed or accepted as a limit.

### High

* **Renaming a nested export's root moves it under the parent's rule:** RENAME checks only that both directories share an export ([nfs.zig:1303](src/libnfsd/nfs.zig:1303)), and rules follow the current path, so a client renames `/srv/secret` and reaches it through `/srv`'s rule. Refuse RENAME and RMDIR of a path that is or holds an export root.
* **Case-variant names get around nested exports:** on case-insensitive file systems, LOOKUP `SECRET` reaches `/srv/secret` under `/srv`'s rule ([nfs.zig:441](src/libnfsd/nfs.zig:441), [exports.zig:310](src/libnfsd/exports.zig:310)), and RENAME's and LINK's same-export checks and NLM's `locate` compare the same strings. Identify export roots by device and inode, or match on the name on disk.
* **Acting as a caller keeps root's other capabilities (Linux):** `setfsuid` drops only file-system capabilities ([sys.zig:462](src/libnfsd/sys.zig:462)); `CAP_SYS_RESOURCE` lets `nobody` write past quotas and root's reserved blocks (14 MB where `nobody` stops at 5.6). Clear the thread's effective capabilities while acting.
* **Header-only records starve every client:** a host outside every export opens ~128 connections, each announcing a 1 MiB fragment and sending nothing more; each reserves ~2 MiB of the 256 MiB pool at once ([server.zig:353](src/libnfsd/server.zig:353)) and holds it until the 6-minute idle timeout; 1024 silent connections take the connection cap the same way. Reserve as bytes arrive, give partial records a short deadline, and cap connections and bytes per address (per /64).
* **SM_NOTIFY from a shared address drops every lock held from it:** the notice's name is ignored ([nsm.zig:210](src/libnfsd/nsm.zig:210)), so one client behind a NAT, rebooting or lying, frees its neighbors' locks while they think they hold them; FREE_ALL likewise for a guessed name. Release only the names the notice gives, unless the address has one.

### Medium

* **CREATE UNCHECKED truncates unwritable files when not root:** `truncateExisting` checks no permission ([nfs.zig:1103](src/libnfsd/nfs.zig:1103)), and unprivileged or `--run-as` libnfsd is the only gate. Require write permission or ownership, as WRITE does.
* **Squatting a name keeps a host from being monitored:** monitors are keyed by name, and a held name doesn't move ([nlm.zig:306](src/libnfsd/nlm.zig:306), [nsm.zig:93](src/libnfsd/nsm.zig:93)), so locking first as `art` sends art's restart notices to the squatter, and art's own SM_NOTIFY frees nothing. Key monitors by name and address.
* **Restart notices can outlast the grace period:** hosts are told one at a time, ~4 s each when silent, in name order ([daemon.zig:588](src/znfsd/daemon.zig:588)), so a few silent addresses with early names delay real clients past 90 s. Notify concurrently; start the grace period after the first round.
* **Eight addresses fill the lock table:** 4096 per address of 32768 in all ([locks.zig:182](src/libnfsd/locks.zig:182)); waiters and monitored names likewise, and IPv6 gives unlimited addresses. Count IPv6 per /64; keep room for addresses holding nothing.
* **GRANTED_RES matches by cookie and address only** ([nlm.zig:552](src/libnfsd/nlm.zig:552); read): a client sharing the address guesses the cookie and releases another's grant. Send each grant a random cookie of the server's own.
* **Activity tables grow without bound:** every call, admitted or not, adds a permanent entry per procedure number and source address ([activity.zig:74](src/znfsd/activity.zig:74); read), and snapshots sort them under the lock every call takes. Fold unknown procedures into one row; bound clients.
* **Identity belongs to the OS thread** (latent; read): an embedder's `Io` that moves tasks between threads could run part of a request as root or as another caller ([sys.zig:434](src/libnfsd/sys.zig:434), waits at [files.zig:58](src/libnfsd/files.zig:58)). Document that `Nfs` needs one thread per task, or hold no `Io` wait while acting.

### Low

* **MNT tells whether a server path exists:** through a symbolic link in a writable export, ACCES means it exists and IO means it doesn't ([mount.zig:218](src/libnfsd/mount.zig:218)). Answer ACCES both ways.
* **Strangers' MNT and handles cost work before refusal:** `realpath` runs as root on any path, possibly blocking on a dead network mount and stalling MOUNT over UDP ([mount.zig:218](src/libnfsd/mount.zig:218)); `find` resolves handles, telling STALE from ACCES, before matching ([nfs.zig:385](src/libnfsd/nfs.zig:385)). Check `admits` first.
* **MOUNT EXPORT and DUMP answer any host** ([mount.zig:164](src/libnfsd/mount.zig:164), [mount.zig:186](src/libnfsd/mount.zig:186)): every export, rule, and mounted client. Answer only admitted hosts.
* **Mount records grow without bound:** one host MNTs every subdirectory; past the reply buffer, DUMP fails for everyone ([mount.zig:249](src/libnfsd/mount.zig:249); read). Cap per address and in all.
* **One client changes the rule another's handle gets:** the path cache keeps one path per inode ([files.zig:34](src/libnfsd/files.zig:34)), so a file reached by two paths takes the last one's rule. Key paths by export too.
* **NLM locks ignore ro exports and permissions** ([nlm.zig:392](src/libnfsd/nlm.zig:392); read): a squashed or ro client takes exclusive locks on anything. Require write access for exclusive locks, read for shared.
* **ro exports get modes changed briefly:** READ's owner override and COMMIT (no `read_only` check) chmod caller-owned files ([nfs.zig:537](src/libnfsd/nfs.zig:537), [nfs.zig:965](src/libnfsd/nfs.zig:965); read). Skip both on ro rules.
* **GETPORT replies are forgeable:** the XID is always 2 and any source is taken ([portmap.zig:219](src/libnfsd/portmap.zig:219)), redirecting callbacks for 30 s. Random XIDs; check the source.
* **`notifyRestart` deletes monitors by name** after telling them ([daemon.zig:600](src/znfsd/daemon.zig:600)), removing one a host just re-created. Delete the exact row.
* **The web monitor off loopback has no Host check** and exposes the snapshot to the network and to DNS rebinding; on loopback any local user reads what the 0600 control socket withholds; 64 renewed connections keep it unavailable ([web.zig:53](src/znfsd/web.zig:53); read). Always check Host; consider a token.
* **The control socket doesn't check the peer's UID** (read): with `--socket` in a shared directory, a planted socket can fake the daemon. Check peer credentials both ways.
* **Threads started while acting inherit the caller's credentials** (latent): none is started today. Assert `acting == null` around spawns.
* **Fuzzing skips the connection code:** nothing exercises `readRecord`, slots, or the pool. Fuzz `serveConnection` with random fragments, asserting the pool empties.
* **UDP source spoofing defeats owner addresses** (SM_NOTIFY, UNLOCK after TEST, quotas): inherent to AUTH_SYS over UDP; accept as a limit, noted beside [AGENTS.md](AGENTS.md)'s lock-owner line.

## To do

* Host-name matching: forward-confirmed reverse DNS, cached and resolved asynchronously, for `host` and `*.domain` clients
* Opening by handle: see [below](#opening-by-handle)

## Opening by handle

Planned, so handles outlive restarts (Humboldt's guests keep no path cache across one) and changes made on the server itself. When it ships, these replace [AGENTS.md](AGENTS.md)'s File handles and Handle resolution lines.

* File handles: ≤64 bytes: format version (1), flags (1), export ID (4), filesystem ID (8), inode (8), incarnation (4), and, where available, the kernel's handle: type (1), length (1), bytes (≤34); format version 1 dropped
* Filesystem ID: the first available of: Linux `f_fsid` where derived from the file system's UUID (ext4, XFS, Btrfs, ZFS); the GPT partition GUID; the HFS+ volume UUID; macOS the volume UUID, hashed; the device number
* Filesystem ID collisions: the first mounted keeps the ID; later ones use their device numbers
* Incarnation: the generation where readable, else a hash of the birth time, else 0
* Kernel handle: `name_to_handle_at` with flags 0, wherever a handle is made
* File systems: each export's root and every mount beneath it, by filesystem ID: Linux a descriptor through the mount beneath the export; macOS its `fsid_t`; found at start and on export changes, and rescanned on a miss
* Handle resolution, confined to the handle's export: the last-known path, cached or stored, if inode and incarnation match; else `open_by_handle_at` (Linux, as root) or `fsgetpath` (macOS), then the file's current path, which, unless deleted, becomes the last-known path; else `NFS3ERR_STALE`
* Locks, the path cache, and fileid folding: by filesystem ID and inode
* Handles survive replugging only at the same export path, and, without kernel handles (Linux HFS+), restarts only through stored paths

### Deferred

* `--run-as` on Linux: keep `CAP_DAC_READ_SEARCH` to open by handle

### Testing

* Linux, as root, with nested mounts (ZFS or loop-mounted ext4) in an export: after a restart every handle resolves; a deleted and recreated file's old handle is stale
* Removable GPT media with ext4 and HFS+ partitions, on Linux and macOS: after replugging under another device name, handles resolve

### Unresolved

* Linux `hfsplus`: does `f_fsid` follow the device number; does it support `name_to_handle_at`; does it report birth time?
* The GPT partition GUID without udev: sysfs `PARTUUID`?

## File-system backends

Deferred. File-system calls already pass through one narrow layer, `sys.zig` (about 30 operations: stat, safe open, the `*at` calls, directory reading, reads and writes, sync, capacity, and identity switching), which is where a `libnfsd.Fs` interface would go, letting embedders serve synthesized file systems (in memory for tests, SQLite or object stores, generated content, overlays). `std.Io` isn't the place: libnfsd uses it only for networking, and its file model lacks owners, modes, inodes, links, devices, and file-system IDs.

* The backend supplies file identity (file-system ID, inode, generation) and resolves handles; the path cache and the no-links `*at` rules become the local backend's own.
* Calls take the caller's credentials: the local backend acts as the caller, a virtual one checks access its own way.
* NFS's procedures, MOUNT's root lookup, and NLM's handle lookup move behind the interface; RPC, protocol logic, locking, maps, and squashing stay as they are.
* An in-memory backend comes with it, to prove the interface and speed up tests.

## Web admin

The activity monitor is a znfsd module (`web.zig`, `activity.zig`) in the daemon's process; libnfsd only offers the observer hook it feeds on. That suits today's monitor: read-only, loopback only, GET only, small.

The deferred admin features (users and passwords, changes from the web, perhaps TLS or non-loopback access) should move it into its own process, so HTTP parsing, password checks, and sessions never run in the NFS daemon, possibly as root:

* The snapshot is already a control-socket request (`znfsd activity`), so a separate web process needs nothing new.
* `serve` starts `znfsd web` as a child, unprivileged, and gives it one end of a socket pair: no file permissions involved, and the daemon answers only what that channel allows (read-only until admin features exist).
* Admin changes are the CLI's commands over that channel, so the web side never reimplements them.
* Live updates: polling the snapshot each second, or a streaming `watch` request.

## Documentation

With each change, update [AGENTS.md](AGENTS.md), [README.md](README.md), this file, [ARCHITECTURE.md](ARCHITECTURE.md), and [CHANGELOG.md](CHANGELOG.md). Copy each external specification the code relies on into `docs/specifications/` and index it there.
