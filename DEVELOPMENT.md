# Development

How to work on znfsd. [AGENTS.md](AGENTS.md) is the specification; [README.md](README.md) explains it for users, and [ARCHITECTURE.md](ARCHITECTURE.md) describes the design.

Everything [AGENTS.md](AGENTS.md) specifies is built, save what [To do](#to-do) lists: host-name matching and opening by handle. At `0c1cdd0`, Linux 7.2 (Fedora 45) passed Connectathon's basic, general, special, and lock suites, as root and as a user, and recovered its locks after a server restart and a client crash; macOS 27.2 passed basic, special, and lock, but its own `rpc.statd` drops a restart's notice, so it doesn't reclaim; Windows 11 mounted, wrote, locked, and shared, but lists only the first reply of a large directory ([Interoperability findings](#interoperability-findings)). The code and security reviews' findings are all fixed or accepted as limits (noted in [AGENTS.md](AGENTS.md)). The [Routine](#routine) table's performance, crash-consistency, and other tasks haven't been done.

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
| Documentation audit | [README.md](README.md), [ARCHITECTURE.md](ARCHITECTURE.md), [libnfsd's guide](src/libnfsd/README.md), and this file against current behavior and [AGENTS.md](AGENTS.md) | 2026-11-25 | `85de354` |
| Interoperability | Connectathon (`cthon04`) and lock recovery (server restart, client crash) from current macOS, Linux, and Windows clients, per [Test tiers](#test-tiers) | 2026-11-25 | `0c1cdd0` |
| Performance baseline | Sequential read and write throughput (UNSTABLE writes included), metadata-heavy work (untar, `git status`, `rsync`), and latency by connection count, from Linux and macOS clients; profile the hot paths; record the numbers here | Never | |
| Crash consistency | Kill the daemon at many points (mid-batch, mid-migration, during restart notices); check the database, the NSM state number, stored paths, and lock recovery afterward | Never | |
| Fuzzing campaign | Long ReleaseSafe `--fuzz` runs of every target ([Fuzzing](#fuzzing)), on macOS and as root on Linux; triage and fix what's found | Never | |
| Spec traceability | Each [AGENTS.md](AGENTS.md) line to the code that implements it and a test that checks it; behavior with no line | Never | |
| libnfsd API review | The public surface embedders use (Humboldt first): minimal, consistent, documented, and stable | Never | |

## Layout

| Path | Contents |
| --- | --- |
| [src/libnfsd/](src/libnfsd) | Embeddable server: RPC, XDR, NFS v3, MOUNT, NLM, NSM, portmapper, limits, and state-storage hooks; file-system calls in [sys.zig](src/libnfsd/sys.zig), fuzzing in [fuzz.zig](src/libnfsd/fuzz.zig); [guide](src/libnfsd/README.md) |
| [src/znfsd/](src/znfsd) | CLI daemon: arguments ([cli.zig](src/znfsd/cli.zig)), ephemeral exports ([ephemeral.zig](src/znfsd/ephemeral.zig)), SQLite storage ([db.zig](src/znfsd/db.zig)), commands ([commands.zig](src/znfsd/commands.zig)), the control socket ([control.zig](src/znfsd/control.zig)), the daemon ([daemon.zig](src/znfsd/daemon.zig)), and the activity monitor ([activity.zig](src/znfsd/activity.zig), [web.zig](src/znfsd/web.zig), and its page in [web/](src/znfsd/web)) |
| [vendor/sqlite/](vendor/sqlite) | The SQLite amalgamation; see its [README.md](vendor/sqlite/README.md) |
| [src/znfsd/usage.txt](src/znfsd/usage.txt) | `help` output; a copy of the Usage block in [AGENTS.md](AGENTS.md), kept identical |
| [docs/specifications/](docs/specifications/README.md) | Copies of the external specifications, indexed in its [README.md](docs/specifications/README.md) |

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

[fuzz.zig](src/libnfsd/fuzz.zig) feeds untrusted bytes to TCP record marking, to `server.serveConnection`, and to `server.dispatch`. Connections get records over a socket pair, split into fragments at random, some lying about their lengths or cut short, from peers whose addresses vary, with a small pool so calls wait on each other; once a connection closes, its pool must hold nothing. Dispatch runs with all five programs over a scratch export whose options (read-only, squash, map) vary per input; each of its inputs makes up to eight calls, raw or built from parts: file handles taken from earlier replies, likely names, numbers, and bytes. An input fails on a panic, a leak, or an error log. NLM's `_MSG` procedures are skipped, since their callbacks wait on the caller's portmapper. `zig build test` replays 300 fixed pseudorandom inputs per target; to search:

```sh
zig build test --fuzz=1M -Doptimize=ReleaseSafe -Dtest-filter="fuzz dispatch"   # or "fuzz connection"
```

Run it on Linux as root too (a throwaway VM), where acting as callers, `openat2`, and `fchmodat2` come into play. Smith replays inputs eight bytes per value and maps out-of-range values to the minimum, so the harness draws whole `u64`s and reduces them itself, with zero (exhausted input) meaning the common choice.

## Test tiers

1. **`zig build test`**, no root: unit tests, loopback tests that run libnfsd in-process on ephemeral ports against an in-project RPC client, and the fuzz targets' fixed inputs. On a Mac, also run libnfsd's tests on Linux as root, where acting as callers, capabilities, `openat2`, and `fchmodat2` come into play: `zig test src/libnfsd/root.zig -target aarch64-linux-musl -mcpu apple_m1 -lc --test-no-exec -femit-bin=DIR/libnfsd-test`, then `container run --rm -v DIR:/t alpine:latest /t/libnfsd-test` (after `container system start`).
2. **Unprivileged daemon with kernel clients:** `znfsd serve` on the host as yourself. Every `rpcbind` tested (macOS 27.2; Alpine, Ubuntu, and Fedora) accepts registrations from non-root over loopback, and macOS's on-demand `rpcbind` starts when any user connects to `/var/run/portmap.socket`. Where no portmapper is available, use `--no-portmap` and mount with explicit ports and `nolock` (see [README.md](README.md)).
3. **Full stack as root, isolated:** znfsd as root in an Apple `container` (static `aarch64-linux-musl` build), which has its own kernel, binds every port, and is reachable from the host and every VM on `192.168.64.0/24`. Kernel clients run in terrarium VMs. Container kernels have no NFS client, and terrarium VMs can't reach each other, so neither can stand in for the other's role. terrarium's named networks (`terrarium network znfsd --subnet CIDR --reserve client1=IP`, then `start --network znfsd:client1`) let VMs reach each other and the Mac (at the subnet's `.1`), so znfsd can also run on the Mac or as root in a VM serving client VMs. Alpine guests may get a default route via their own named-network address; delete it for internet access. As of 2026-11-25, VMs' NAT addresses (`192.168.65.0/24`) can't reach the container, so the server runs as root in an Alpine VM (`alpine-3.24.4-aarch64-cloudinit-r0`, 2 GB) on the `znfsd` named network (`192.168.213.0/24`), whose reserved roles are `server` (.10), `fedora` (.20), `mac` (.30), and `win` (.40). Redirect its log with `>>`: without `O_APPEND`, messages overwrite each other (see the [findings](#interoperability-findings)). The monitor's `errors` and `outcome` count RPC failures, not NFS statuses, so look for those with `tcpdump -vv` on the server. Suites: Connectathon (`cthon04`) from Linux and macOS clients, server-restart and client-reboot lock recovery, and a Windows smoke test.

macOS clients ask before an app reads a network volume, and a background process like terrarium's helper can't be asked, so its reads block, then fail with "Operation not permitted". Run macOS client tests from Terminal in the VM's GUI (`exec` of `open -a Terminal SCRIPT` runs one there), allowing its prompt once, and write results to a local file for `exec` to read; a script can wait on a local flag file for the next step. The VM has no Python without developer tools, so build lock holders (`fcntl` `F_SETLKW`, then sleep) on the host. macOS doesn't reclaim after a server restart, with Linux's kernel server too: its `rpc.statd` gets the notice but logs "Failed to call rpc.statd client at host localhost", so its `rpc.lockd` never hears. macOS handles `flock()` on NFS within the client; use `fcntl()` locks to test NLM. Debug builds log every RPC call (`debug(libnfsd)`), which shows what a client sent.

Connectathon: clone `git://git.linux-nfs.org/projects/steved/cthon04.git` on a Linux client with `gcc`, `make`, `libtirpc-devel`, `nfs-utils`, and `time` (general needs `/usr/bin/time`), build with `make`, then run `./server -a -o vers=3,proto=tcp -p EXPORT -m MOUNTPOINT SERVER` as root; it unmounts when it passes, so remount before the user's runs. To cover acting as an unprivileged caller, run each suite as a user: `cd SUITE && NFSTESTDIR=MOUNTPOINT/DIR ./runtests -t`. Fedora's Cloud Base Generic image (`terrarium start --provision cloud-init`) serves as both client and root server; Ubuntu's desktop ISO as a client with `--provision cloud-init --tweak ubuntu-no-welcome` (its live session needs `pkg-config` too). Copy the tree for the user with `cp -a`: newer timestamps make a suite rebuild, which fails under `dash`. For macOS clients, which lack developer tools, build on the host: in `tests.init.sh`'s MacOSX case, add `-DSTDARG` (without it, `tlock` crashes on arm64, whose variadic calling convention differs) and `-std=gnu89` with clang's newer errors downgraded, then `make FSTYPE=nfs OS=MacOSX` (`tools/` fails to build and isn't needed, but stops the build before `lock/`, so run `make` there too) and send the built tree to the VM as a tarball. In the VM, mount as the user with `mount_nfs -o vers=3,tcp`, then run basic and lock with `runtests -t` (lock with `PATH=.:$PATH`, as `tests.init` sets no PATH for macOS), and special by copying its built directory into its test directory and running `sh runtests` there. macOS's lock tests 1.9, 2.9, and 6.5 warn that the client returned EOVERFLOW, not EINVAL; the suite accepts it. General compiles code on the mount, so it needs the developer tools in the VM. On Linux clients, lock test 13.1 warns that `mmap` of a locked file succeeded; the client decides that, and the suite accepts it. Linux and macOS clients refuse names past 255 bytes themselves, from PATHCONF, so they never send znfsd one; the loopback tests cover NAMETOOLONG.

Lock recovery: hold a lock from a client (`fcntl.lockf` in a sleeping Python process) and check `znfsd lock list`. Server restart: restart znfsd; the client reclaims at once, a new lock from it waits out the grace period, and one after the grace period succeeds. Client crash: `echo b > /proc/sysrq-trigger` in the client; at boot its `sm-notify` tells znfsd, which drops the lock (the client's `/var/lib/nfs/statd/sm.bak` empties once acknowledged), and the client can lock again after remounting. Verify an uploaded binary's checksum in the VM before restarting the server: an upload can send a stale file.

Windows needs the Client for NFS feature (`Enable-WindowsOptionalFeature -Online -FeatureName ServicesForNFS-ClientOnly,ClientForNFS-Infrastructure -All`; Pro or better), which the `windows11` layer lacks; it needs no restart. Its `umount` returns before it sends UMNT, a few seconds later. `mount -o anon` sends UID and GID 4294967294, which a map can make a host user. It writes back lazily, so changes reach the server a while after a command returns, and it locks with NLM's NM_LOCK, unmonitored, plus SHARE and UNSHARE.

If a VM gets only a `169.254.x` address, the host's DHCP isn't answering; give it a static address on `192.168.64.0/24` with gateway `192.168.64.1` and DNS `1.1.1.1`.

Test against each supported client: macOS 15.8+, Linux 6.12+, and Windows 10+. Boot install media from `~/Developer/Images` read-only, run VMs without audio, and save prepared clients as new layers rather than changing shared ones.

## Interoperability findings

From the 2026-11-25 run at `0c1cdd0`; unfixed.

* **Windows 11 lists only a large directory's first reply.** `Get-ChildItem` and `dir` of a 20,000-entry directory show 347 entries, silently. Windows sends the cookie verifier back byte-reversed: the server issued `6b06a8a3058e9943` (the directory's mtime, 0x6b06a8a3 s and 0x058e9943 ns, [nfs.zig:775](src/libnfsd/nfs.zig:775)) and got `43998e05a3a8066b`, so the exact comparison ([nfs.zig:783](src/libnfsd/nfs.zig:783)) answers every continuation `NFS3ERR_BAD_COOKIE`, and Windows stops. Linux's server returns a zero verifier, which survives the reversal. Nothing is logged; `tcpdump -vv` on the server shows:
  ```
  NFS request xid 5228 132 readdirplus fh 0,1/2594160131 65536 bytes @ 349 max 65536 verf 43998e05a3a8066b
  NFS reply xid 5228 reply ok 116 readdirplus ERROR: READDIR/READDIRPLUS cookie is stale POST: DIR 755 ids 0/0 sz 1177600 ...
  ```
* **Log lines overwrite each other when stderr is a file opened without `O_APPEND`.** `znfsd serve > FILE 2>&1` (Linux, as root) left `ogin: anyone who reaches it can read clients, exports, mounts, and locks` after the portmapper's line: the activity monitor's warning, written through [main.zig:25](src/znfsd/main.zig:25)'s positional `Io.File.Writer.init(.stderr(), …)` at its own offset 0, was overwritten by `std.log`'s line. With `>>` both lines appear. A streaming writer would keep them.
* **The monitor counts no NFS errors.** A procedure's `errors` and a call's `outcome` record only RPC failures ([activity.zig:94](src/znfsd/activity.zig:94)), so the BAD_COOKIE replies above showed as `"errors":0` and `"outcome":"success"`; the NFS status, at least whether it was OK, would make such loops visible.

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
* Locks and fileid folding: by filesystem ID and inode; the path cache by export too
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

Deferred. File-system calls already pass through one narrow layer, [sys.zig](src/libnfsd/sys.zig) (about 40 operations: stat, safe open, the `*at` calls, directory reading, reads and writes, sync, capacity, and identity switching), which is where a `libnfsd.Fs` interface would go, letting embedders serve synthesized file systems (in memory for tests, SQLite or object stores, generated content, overlays). `std.Io` isn't the place: libnfsd uses it only for networking, waiting, and concurrency, and its file model lacks owners, modes, inodes, links, devices, and file-system IDs.

* The backend supplies file identity (file-system ID, inode, generation) and resolves handles; the path cache and the no-links `*at` rules become the local backend's own.
* Calls take the caller's credentials: the local backend acts as the caller, a virtual one checks access its own way.
* NFS's procedures, MOUNT's root lookup, and NLM's handle lookup move behind the interface; RPC, protocol logic, locking, maps, and squashing stay as they are.
* An in-memory backend comes with it, to prove the interface and speed up tests.

## Web admin

The activity monitor is a znfsd module ([web.zig](src/znfsd/web.zig), [activity.zig](src/znfsd/activity.zig)) in the daemon's process; libnfsd only offers the observer hook it feeds on. That suits today's monitor: read-only, loopback only, GET only, small.

The deferred admin features (users and passwords, changes from the web, perhaps TLS or non-loopback access) should move it into its own process, so HTTP parsing, password checks, and sessions never run in the NFS daemon, possibly as root:

* The snapshot is already a control-socket request (`znfsd activity`), so a separate web process needs nothing new.
* `serve` starts `znfsd web` as a child, unprivileged, and gives it one end of a socket pair: no file permissions involved, and the daemon answers only what that channel allows (read-only until admin features exist).
* Admin changes are the CLI's commands over that channel, so the web side never reimplements them.
* Live updates: polling the snapshot each second, or a streaming `watch` request.

## Documentation

With each change, update [AGENTS.md](AGENTS.md), [README.md](README.md), this file, [ARCHITECTURE.md](ARCHITECTURE.md), and [CHANGELOG.md](CHANGELOG.md). Copy each external specification the code relies on into [docs/specifications/](docs/specifications/README.md) and index it there.
