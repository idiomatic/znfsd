# Development

How to work on znfsd. [AGENTS.md](AGENTS.md) is the specification; [README.md](README.md) explains it for users, and [ARCHITECTURE.md](ARCHITECTURE.md) describes the design.

Everything [AGENTS.md](AGENTS.md) specifies is built, save what [To do](#to-do) lists: host-name matching and opening by handle. At `0c1cdd0`, Linux 7.2 (Fedora 45) passed Connectathon's basic, general, special, and lock suites, as root and as a user, and recovered its locks after a server restart and a client crash; macOS 27.2 passed basic, special, and lock, but its own `rpc.statd` drops a restart's notice, so it doesn't reclaim; Windows 11 mounted, wrote, locked, and shared; its large-directory listings, cut short then, are fixed since (untested on Windows). The code and security reviews' findings are all fixed or accepted as limits (noted in [AGENTS.md](AGENTS.md)). A [performance baseline](#performance) at `a9f47b2` left [findings](#performance-findings) open, among them unsynced directory changes (since fixed), and a [crash-consistency audit](#crash-consistency) at `84486ca` left [findings](#crash-consistency-findings) open; the [Routine](#routine) table's other tasks haven't been done.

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
| Performance baseline | Sequential read and write throughput (UNSTABLE writes included), metadata-heavy work (untar, `git status`, `rsync`), and latency by connection count, from Linux and macOS clients; profile the hot paths; record the numbers in [Performance](#performance) | 2026-12-01 | `a9f47b2` |
| Crash consistency | Kill the daemon at many points (mid-batch, mid-migration, during restart notices); check the database, the NSM state number, stored paths, and lock recovery afterward; crash the server's VM after replies and check what's on disk | 2026-12-04 | `84486ca` |
| Fuzzing campaign | Long ReleaseSafe `--fuzz` runs of every target ([Fuzzing](#fuzzing)), on macOS and as root on Linux; triage and fix what's found | Never | |
| Spec traceability | Each [AGENTS.md](AGENTS.md) line to the code that implements it and a test that checks it; behavior with no line | Never | |
| libnfsd API review | The public surface embedders use (Humboldt first): minimal, consistent, documented, and stable | Never | |

## Layout

| Path | Contents |
| --- | --- |
| [src/libnfsd/](src/libnfsd) | Embeddable server: RPC, XDR, NFS v3, MOUNT, NLM, NSM, portmapper, limits, and state-storage hooks; file-system calls in [sys.zig](src/libnfsd/sys.zig), fuzzing in [fuzz.zig](src/libnfsd/fuzz.zig); [guide](src/libnfsd/README.md) |
| [src/znfsd/](src/znfsd) | CLI daemon: arguments ([cli.zig](src/znfsd/cli.zig)), ephemeral exports ([ephemeral.zig](src/znfsd/ephemeral.zig)), SQLite storage ([db.zig](src/znfsd/db.zig)), commands ([commands.zig](src/znfsd/commands.zig)), the control socket ([control.zig](src/znfsd/control.zig)), the daemon ([daemon.zig](src/znfsd/daemon.zig)), and the activity monitor ([activity.zig](src/znfsd/activity.zig), [web.zig](src/znfsd/web.zig), and its page in [web/](src/znfsd/web)) |
| [vendor/sqlite/](vendor/sqlite) | The SQLite amalgamation; see its [README.md](vendor/sqlite/README.md) |
| [tools/perf/](tools/perf/README.md) | Performance baseline scripts, for VMs; see its [README.md](tools/perf/README.md) |
| [tools/crash/](tools/crash/README.md) | Crash-consistency scripts, for VMs; see its [README.md](tools/crash/README.md) |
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
3. **Full stack as root, isolated:** znfsd as root in an Apple `container` (static `aarch64-linux-musl` build), which has its own kernel, binds every port, and is reachable from the host and every VM on `192.168.64.0/24`. Kernel clients run in terrarium VMs. Container kernels have no NFS client, and terrarium VMs can't reach each other, so neither can stand in for the other's role. terrarium's named networks (`terrarium network znfsd --subnet CIDR --reserve client1=IP`, then `start --network znfsd:client1`) let VMs reach each other and the Mac (at the subnet's `.1`), so znfsd can also run on the Mac or as root in a VM serving client VMs. Alpine guests may get a default route via their own named-network address; delete it for internet access. As of 2026-11-25, VMs' NAT addresses (`192.168.65.0/24`) can't reach the container, so the server runs as root in an Alpine VM (`alpine-3.24.4-aarch64-cloudinit-r0`, 2 GB) on the `znfsd` named network (`192.168.213.0/24`), whose reserved roles are `server` (.10), `fedora` (.20), `mac` (.30), and `win` (.40). The monitor's `errors` and `outcome` show NFS statuses as well as RPC failures; `tcpdump -vv` on the server shows the rest. Suites: Connectathon (`cthon04`) from Linux and macOS clients, server-restart and client-reboot lock recovery, and a Windows smoke test.

macOS clients ask before an app reads a network volume, and a background process like terrarium's helper can't be asked, so its reads block, then fail with "Operation not permitted". Run macOS client tests from Terminal in the VM's GUI (`exec` of `open -a Terminal SCRIPT` runs one there), allowing its prompt once, and write results to a local file for `exec` to read; a script can wait on a local flag file for the next step. The VM has no Python without developer tools, so build lock holders (`fcntl` `F_SETLKW`, then sleep) on the host. macOS doesn't reclaim after a server restart, with Linux's kernel server too: its `rpc.statd` gets the notice but logs "Failed to call rpc.statd client at host localhost", so its `rpc.lockd` never hears. macOS handles `flock()` on NFS within the client; use `fcntl()` locks to test NLM. Debug builds log every RPC call (`debug(libnfsd)`), which shows what a client sent.

Connectathon: clone `git://git.linux-nfs.org/projects/steved/cthon04.git` on a Linux client with `gcc`, `make`, `libtirpc-devel`, `nfs-utils`, and `time` (general needs `/usr/bin/time`), build with `make`, then run `./server -a -o vers=3,proto=tcp -p EXPORT -m MOUNTPOINT SERVER` as root; it unmounts when it passes, so remount before the user's runs. To cover acting as an unprivileged caller, run each suite as a user: `cd SUITE && NFSTESTDIR=MOUNTPOINT/DIR ./runtests -t`. Fedora's Cloud Base Generic image (`terrarium start --provision cloud-init`) serves as both client and root server; Ubuntu's desktop ISO as a client with `--provision cloud-init --tweak ubuntu-no-welcome` (its live session needs `pkg-config` too). Copy the tree for the user with `cp -a`: newer timestamps make a suite rebuild, which fails under `dash`. For macOS clients, which lack developer tools, build on the host: in `tests.init.sh`'s MacOSX case, add `-DSTDARG` (without it, `tlock` crashes on arm64, whose variadic calling convention differs) and `-std=gnu89` with clang's newer errors downgraded, then `make FSTYPE=nfs OS=MacOSX` (`tools/` fails to build and isn't needed, but stops the build before `lock/`, so run `make` there too) and send the built tree to the VM as a tarball. In the VM, mount as the user with `mount_nfs -o vers=3,tcp`, then run basic and lock with `runtests -t` (lock with `PATH=.:$PATH`, as `tests.init` sets no PATH for macOS), and special by copying its built directory into its test directory and running `sh runtests` there. macOS's lock tests 1.9, 2.9, and 6.5 warn that the client returned EOVERFLOW, not EINVAL; the suite accepts it. General compiles code on the mount, so it needs the developer tools in the VM. On Linux clients, lock test 13.1 warns that `mmap` of a locked file succeeded; the client decides that, and the suite accepts it. Linux and macOS clients refuse names past 255 bytes themselves, from PATHCONF, so they never send znfsd one; the loopback tests cover NAMETOOLONG.

Lock recovery: hold a lock from a client (`fcntl.lockf` in a sleeping Python process) and check `znfsd lock list`. Server restart: restart znfsd; the client reclaims at once, a new lock from it waits out the grace period, and one after the grace period succeeds. Client crash: `echo b > /proc/sysrq-trigger` in the client; at boot its `sm-notify` tells znfsd, which drops the lock (the client's `/var/lib/nfs/statd/sm.bak` empties once acknowledged), and the client can lock again after remounting. Verify an uploaded binary's checksum in the VM before restarting the server: an upload can send a stale file.

Windows needs the Client for NFS feature (`Enable-WindowsOptionalFeature -Online -FeatureName ServicesForNFS-ClientOnly,ClientForNFS-Infrastructure -All`; Pro or better), which the `windows11` layer lacks; it needs no restart. Its `umount` returns before it sends UMNT, a few seconds later. `mount -o anon` sends UID and GID 4294967294, which a map can make a host user. It writes back lazily, so changes reach the server a while after a command returns, and it locks with NLM's NM_LOCK, unmonitored, plus SHARE and UNSHARE.

If a VM gets only a `169.254.x` address, the host's DHCP isn't answering; give it a static address on `192.168.64.0/24` with gateway `192.168.64.1` and DNS `1.1.1.1`.

Test against each supported client: macOS 15.8+, Linux 6.12+, and Windows 10+. Boot install media from `~/Developer/Images` read-only, run VMs without audio, and save prepared clients as new layers rather than changing shared ones.

## Performance

Baseline at `a9f47b2`, from two runs: A on 2026-11-30, and B on 2026-12-01, which filled A's gaps (profiles, ReleaseFast, more kernel comparisons, macOS). [tools/perf](tools/perf/README.md) holds the scripts and how to rerun them.

* **Host:** Apple M2, 8 cores, 24 GB, macOS 27.2; terrarium named network `znfsd` (192.168.213.0/24)
* **VMs:** Fedora Cloud Base Generic 45-1.4 aarch64 (kernel 7.2.11-300.fc45), 4 vCPUs each, server .10 and client .20; A at 2048 MB each, B at 4096 MB with the client booted `selinux=0`; nfs-utils 2.9.2, fio 3.42, perf 7.3.6
* **Storage:** ext4 on a 3 GiB (A) or 4 GiB (B) loop device (`losetup --direct-io=on`) over a no-copy-on-write file on the server's btrfs root (virtio disk)
* **znfsd:** `zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe` (B also ReleaseFast), as root, `serve /srv/perf:rw:192.168.213.0/24` (default squash), registered with the VM's `rpcbind`; workloads ran as UID and GID 501
* **Kernel nfsd:** `/srv/perf 192.168.213.0/24(rw,sync,no_subtree_check,insecure)`, 16 threads, `max_block_size` 1 MiB (its default at 2 GB is 256 KiB)
* **Mounts:** `vers=3,proto=tcp`; both servers negotiated `rsize=1048576,wsize=1048576` by default (`/proc/mounts`), so explicit 1 MiB is the same mount on Linux (A: 745 and 706 MiB/s writes, 747 and 617 reads)
* **Method:** sequential runs used `dd bs=1M conv=fsync` (UNSTABLE writes, then COMMIT), with caches dropped on both sides and a remount between write and read; "CPU" is the server's busy CPU seconds across its 4 vCPUs (`/proc/stat`); the tree is [zig-0.17.1.tar.xz](https://ziglang.org/download/0.17.1/zig-0.17.1.tar.xz) (SHA-256 `1e89bf06610b769a8c77676c6c8d54b093a0db60f4891f2f91014829012f0e24`): 23,420 entries, 246 MiB, untarred from an uncompressed local copy
* **Directory syncs:** both runs predate syncing directory changes before replying (CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME, and LINK), so znfsd's untar, `git`, and `rm -rf` numbers below are faster than it runs now; the kernel's nfsd already synced them, so rerun these before comparing
* **Variance:** B's VMs ran round trips at about half A's speed (stat 972 µs against 477 µs), and repeats within B varied up to 2× (randread qd1 × 16 jobs: 16,144 then 7,323 IOPS); compare within a run, side by side

Run A, Linux client:

| Test | znfsd ReleaseSafe | Kernel nfsd |
| --- | --- | --- |
| Seq write 2 GiB | 674, 826 MiB/s (CPU 2.7, 2.5 s) | 833, 953 MiB/s (CPU 3.7, 2.1 s) |
| Seq read 2 GiB | 794, 694 MiB/s (CPU 2.4 s) | 767, 737 MiB/s (CPU 1.0, 0.9 s) |
| Seq write, `sync` mount | 39, 50 MiB/s | 64, 65 MiB/s |
| Seq read, `sync` mount | 370, 391 MiB/s (CPU 3.9, 4.7 s) | 829 MiB/s (CPU 0.8 s) |
| Untar | 455 s (CPU 50 s) | 1472 s (CPU 98 s) |
| `git init`, `add`, `commit` of the tree | 396 s | over 3600 s (stopped) |
| `git status`, cold and warm | 1.65 s, 0.49 s | not measured |
| `find`, cold | 2.44 s | not measured |
| `rm -rf`, cold | 11.84 s (CPU 6.4 s) | not measured |
| fio randread 4 KiB, qd1 | 2,530 IOPS, 385 µs (a 5 s run: 5,781) | not measured |
| fio randread 4 KiB, qd16 | 21,749 IOPS, p99 2.7 ms (CPU 32.6 s in 15 s) | not measured |
| fio randread qd1 × 4, 16, 64 jobs | 8,499, 18,268, 26,485 IOPS (p99 0.9, 2.8, 9.8 ms) | not measured |
| Same, `nconnect=4`: × 16, × 64 jobs; qd16 × 4 | 16,127, 14,997, 15,433 IOPS (p99 3.5, 31.9, 32.9 ms) | not measured |
| fio randwrite 4 KiB, qd1, qd16, qd1 × 16 jobs | 85, 698, 690 IOPS | not measured |
| `stat`, `actimeo=0` (GETATTR) | 477 µs | not measured |
| Missing names, `lookupcache=none` (LOOKUP) | 345 µs | not measured |

Run B, Linux client, the same VMs throughout:

| Test | znfsd ReleaseSafe | znfsd ReleaseFast | Kernel nfsd |
| --- | --- | --- | --- |
| Seq write 1 GiB | 358, 687 MiB/s (CPU 2.8, 2.5 s) | 563, 683 MiB/s (CPU 2.3, 2.2 s) | 613, 853 MiB/s (CPU 1.9, 1.1 s) |
| Seq read 1 GiB | 278, 344 MiB/s (CPU 3.0, 2.5 s) | 244, 278 MiB/s (CPU 2.6, 2.2 s) | 405, 346 MiB/s (CPU 0.9, 1.1 s) |
| fio randread 4 KiB, qd16, 10 s | 12,263 IOPS (CPU 15.6 s, ~128 µs a read); paired with ReleaseFast: 10,715 (CPU 14.5 s) | 18,914 IOPS (CPU 12.1 s) | 16,307 IOPS |
| fio randread qd1 × 16 jobs | 16,144 IOPS; paired: 7,323 (CPU 11.5 s) | 12,145 IOPS (CPU 9.2 s) | 21,257 IOPS |
| Same, `nconnect=4` | 10,341 IOPS; paired: 13,244 (CPU 15.3 s) | 12,668 IOPS (CPU 11.3 s) | not measured |
| `stat`, `actimeo=0` | 972 µs | not measured | 730 µs |
| Missing names, `lookupcache=none` | 728 µs | not measured | 547 µs |
| `find`, cold (tree untarred on the server) | 4.55 s | not measured | 2.13 s |
| `rm -rf`, cold | 12.68 s | not measured | over 300 s (stopped with 18,055 of 23,421 entries gone) |

macOS 27.2 client (`macos-27.2-quiet`, 4096 MB, .30), against znfsd ReleaseSafe in run B:

* **1 MiB transfers:** `mount_nfs -o vers=3,tcp,rsize=1048576,wsize=1048576` is accepted, and `nfsstat -m` shows `rsize=1048576,wsize=1048576,readahead=16,dsize=32768,rdirplus`; with only `vers=3,tcp`, it negotiates `rsize=32768,wsize=32768`
* **Write:** 64 MiB in 15.4 s (4.2 MiB/s); 875 MiB in 150 s (5.8 MiB/s) before a timeout stopped `dd`; diagnosed on 2026-12-02 as macOS's client, below

macOS writes, diagnosed on 2026-12-02 at `a182a4b`: the same VMs and client, znfsd ReleaseSafe and the kernel's nfsd taking turns on one server VM (the Mac unmounted between them), 1 GiB `dd bs=1m` of zeros then `umount`, timed together (the data was all on the server when `umount` returned; `sync` returns at once on macOS NFS):

| `wsize` | znfsd | Kernel nfsd |
| --- | --- | --- |
| 32 KiB | 3.3 s (310 MiB/s) | not measured |
| 64 KiB | 5.0 s, 2.3 s (205, 445 MiB/s) | 1.3 s (790 MiB/s) |
| 128 KiB | 2.0 s (510 MiB/s) | not measured |
| 256 KiB | 91.5 s (11 MiB/s) | not measured |
| 512 KiB | 182 s (5.6 MiB/s) | not measured |
| 1 MiB | 207 s (4.9 MiB/s); 512 MiB in 126, 152 s | 56 s (18 MiB/s); 512 MiB in 1 s, then 56 s |

* **Wire** (`tcpdump` on the server, 512 MiB at 1 MiB, `tshark`): 512 UNSTABLE WRITEs of 1 MiB, one write verifier throughout, 3 COMMITs (86–146 ms), one TCP connection, no retransmissions, zero windows, or duplicate ACKs; the Mac ACKed at once, and no reply waited on Nagle (no 40 or 200 ms gaps; each reply is one write). WRITEs came in bursts exactly 5.00 s apart, 12–15 a burst once settled, each burst answered within 20 ms, then nothing outstanding until the next: no call was outstanding for 125.1 s of 125.9 s. The kernel's nfsd showed the same 5 s gaps, with bursts of 85–274 WRITEs, in a 512 MiB run at 48 MiB/s.
* **Where the client waits:** `spindump` of `dd` in a gap, against both servers: every sample in `nfs_vnop_write` → `nfs3_write_rpc_async` → `nfsm_chain_new_mbuf` → `mbuf_getcluster`. Apple's client ([`nfsm_subs.h`](https://github.com/apple-oss-distributions/NFS/blob/main/kext/nfsm_subs.h) `nfsm_mbuf_getcluster`) builds any WRITE payload past 4 KiB from 16 KiB clusters, allocated `MBUF_WAITOK`, and keeps a request's mbufs until its reply, so each 1 MiB WRITE in flight holds 64. `netstat -m` in the Mac showed 1248 of at most 2048 16 KiB clusters in use before, between, and after runs, unmounted too (inferred: the VM's two NICs' receive rings), and the pool shrank to 1305–1377 after slow runs, leaving 50–800 for NFS, or about 12 WRITEs of 1 MiB: the burst size. When the pool runs dry, the allocation sleeps seconds (inferred: until a periodic retry, as frees didn't wake it); its exact timer is unknown.
* **Why 64 KiB escapes:** the client keeps at most 128 async WRITEs in flight (`vfs.generic.nfs.client.max_async_writes`), which at 64 KiB hold at most 512 clusters
* **Ruled out in znfsd:** the server was idle between bursts (2.7 CPU seconds in a 48 s write of 1 GiB); WRITE replies' pre-op attributes, which the kernel's omit (a build omitting them was as slow, 146 s for 512 MiB); verifier changes, connection stalls, and TCP options
* **znfsd's share:** 1 MiB WRITEs took the server 6.4 ms (median; 10.6 ms p90) against the kernel's 1.2 ms, so the Mac holds more in flight and stalls sooner: 207 s against 56 s at 1 MiB; see [Performance findings](#performance-findings)
* **Read:** rsize 1 MiB, the server's cache dropped: 1 GiB in 1.55 s (660 MiB/s); 64 KiB, 2.67 s (385 MiB/s)
* **Unmeasured:** a Mac with more memory, or a physical one, whose pool may be larger; macOS 15

FSINFO `wtpref` 64 KiB (`wtmax` 1 MiB), measured on 2026-12-02 against `20be8c7` plus the change, znfsd ReleaseSafe as root in a Fedora 45 VM (2048 MB, .10) on the `znfsd` network, each client in turn; 1 GiB writes, znfsd's RSS 4–5 MB throughout:

* **macOS 27.2** (`macos-27.2-quiet`, 4096 MB): `wsize=1048576` became 65536 (`nfsstat -m`), and 1 GiB `dd` through `umount` took 3.50, 3.20, and 3.13 s (207 s at 1 MiB before); with no `wsize`, 32768, taking 4.45, 5.14, and 5.80 s
* **Linux** (Fedora 45, kernel 7.2.11, `selinux=0`), `dd conv=fsync`, alternating with `main`'s build: unset `wsize` became 65536 (`/proc/mounts`), 692, 542, 579, 636, 661, and 656 MiB/s at 2.4–2.5 server CPU seconds each; `main`'s default 1 MiB, 582, 636, 632, 731, 759, and 636 MiB/s at 1.1–1.2; `wsize=1048576` with the change kept 1 MiB: 890, 716, and 806 MiB/s
* **Windows 11** (`windows11-quiet`, 4096 MB, Client for NFS): `mount` showed `rsize=1048576, wsize=1048576` with and without the change; 1 GiB `Copy-Item`, warm, 11.1, 11.8, 10.1, and 9.1 s, against `main`'s 11.6, 11.9, 11.5, and 7.3 s

Profiles (`perf record --call-graph dwarf` on znfsd ReleaseSafe, run B; znfsd's own frames don't unwind through `compiler_rt`):

* **Seq read:** self time `__arch_copy_to_user` 18.7% (`pread` from the page cache), `__pi_clear_page` 14.8% (8.3% page-cache readahead, 5.0% anonymous faults), `compiler_rt.fastMemset` 12.3%, `el0_da` (user page faults) 5.6%, `__arch_copy_from_user` 5.4% (`sendmsg`), `memcpy` 2.7%; including callees, `pread` 36.8%, anonymous page faults 17.1%, `sendmsg` 10.6%
* **Randread 4 KiB, qd16:** `heap.SafeAllocator.alloc` 34.7% self, 70% of it in `acquireThread`'s `tryLock` loop; futex 7.5%, page faults 6.9%, `sendmsg` 6.6%, `openat2` 4.8% (each READ opens the file), `prepare_creds` 4.5% (acting as the caller), `fastMemset` 2.3%
* **Untar:** latency-bound: the server was busy 3 CPU seconds in 20 s, at about 44 entries a second, each a CREATE, then WRITE and COMMIT, whose `fsync` (7.7%) goes through ext4's journal on the loop device; `openat2` 11.4%, `sendmsg` 8.8%, `pwrite` 6.1%, `recvmsg` 6.1%
* **`nconnect=4`:** `SafeAllocator.alloc` self time 21.0%, against 4.8% on one connection, at 10,341 against 16,144 IOPS

Unmeasured, and why:

* **macOS read, and macOS against the kernel's nfsd, in run B:** after the server switched to the kernel's nfsd under the Mac's `hard` mount, the mount hung, and with it every later `exec` through terrarium's helper; stopped after two tries (measured on 2026-12-02, above, unmounting first)
* **Kernel nfsd:** fio randwrite, `nconnect`, `git`, and its own profile (time); its `rm -rf` stopped at 300 s
* **ReleaseFast:** metadata work (untar, `find`, `rm`) and round trips
* **The Routine's other scope:** `rsync`, and latency by connection count past `nconnect=4`
* **Scripts:** [tools/perf](tools/perf/README.md)'s `prep`, `dirops`, `syncs`, and `trim` commands were written after run B from the commands it ran by hand; they're syntax-checked only

## Performance findings

Found by the [Performance](#performance) baseline; fixed ones leave this list.

* **Reply buffers allocated per call:** each TCP call allocates its reply buffer and frees it when it ends, and large blocks are mapped afresh (musl's malloc maps blocks past about 128 KiB from the OS, as `smp_allocator` did past 32 KiB), so each 1 MiB READ faults in its pages anew. READ no longer copies through a buffer of its own; in-process 1 MiB READs on macOS (ReleaseFast) took 0.36 CPU seconds per GiB before that and 0.22 after, and 0.12 with one reply buffer reused throughout, so reuse would halve what's left (measured in-process only, not over the network). Not done, as it doesn't fit the pool simply: a buffer kept by an idle slot either escapes the budget (16 slots × 1024 connections × 1 MiB) or holds budget no call will free, which a call waiting for room would wait on; it needs a cache the pool can reclaim from when a call waits.
* **`nconnect=4` slower, inconsistently:** run A's `nconnect=4` ran 15,000–16,000 IOPS with p99 near 32 ms, where one connection ran 18,000–26,000; in run B, 10,341 against 16,144, with the allocator's self time 21.0% against 4.8%, but a later paired run had it faster (13,244 against 7,323). Inferred: more connections mean more threads allocating at once, which the allocator's spin above punishes; per-address caps (128 connections, 64 MiB of buffers) are far above 4 connections × 16 jobs of 4 KiB reads, so they're unlikely. Recheck once the allocator is fixed.
* **Reads on `sync` mounts:** run A read at 370–391 MiB/s with 3.9–4.7 CPU seconds, against the kernel's 829 MiB/s with 0.8; cause unknown, not profiled.
* **1 MiB WRITEs slower than the kernel's:** from the Mac, 6.4 ms each at the server (median, about 13 in flight), against the kernel's nfsd's 1.2 ms, and 1 GiB at 64 KiB in 2.3–5.0 s against 1.3 s; not profiled. Candidates: the record buffer growing by doubling as bytes arrive (copying, and fresh pages from the allocator), and opening the file and acting as the caller per call. It made macOS's [client limit](AGENTS.md) bite harder (207 s against 56 s for 1 GiB at 1 MiB). Linux clients wrote at 674–826 MiB/s in run A, so it shows mostly as latency.

## Crash consistency

Audited on 2026-12-04 at `84486ca`; [tools/crash](tools/crash/README.md) holds the scripts and how to rerun them.

* **VMs:** Fedora Cloud Base Generic 45-1.4 aarch64 (kernel 7.2.11-300.fc45), 3072 MB and 4 vCPUs each, server .10 and client .20 on the `znfsd` network, the client booted `selinux=0`
* **znfsd:** `84486ca`, `zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe`, as root, registered with the VM's `rpcbind`, serving `/srv/crash` and `/srv/ext` read-write (default squash); for the migration, `a44563d` (schema version 6) built the same way
* **Storage:** `/srv/crash` on the server's btrfs root (`/dev/vda2`, the virtio disk; no loop device), for the VM crashes; `/srv/ext` ext4 on a loop device over a file there, for inode reuse, in kills only
* **Kills:** SIGKILL by `strace` fault injection at the Nth write or sync of a database file (`pwrite64` or `fsync` with `-P`), or by `kill -9` right after the client's replies; **crashes:** `echo b > /proc/sysrq-trigger` in the server right after the client's last reply, with a file written on the server just before and never synced as a control (lost every time, so the crash beat writeback)
* **Checks:** after each, on a copy of the files as left: `PRAGMA integrity_check`, `user_version`, the NSM state number, monitors, mount records, and stored handles; then znfsd's next start, the client's 2,500–20,500 held descriptors reread through their handles, its fcntl lock in `znfsd lock list`, and the changes on disk

The database passed `integrity_check` after every kill and crash, and the NSM state number advanced by 2 at each start and stayed odd (1021 through 1191). By point:

| Point | How | Outcome |
| --- | --- | --- |
| Schema migration 6 → 8 (402,505 handle rows; one transaction of 12,248 WAL frames, then a checkpoint) | WAL write 2, 12,000, and 24,497 (the commit frame) | Held: schema 6 intact, WAL frames discarded; the next start migrated (rules and group members rekeyed canonical, handles kept as any export's) |
| Same, committed | The WAL's sync before the checkpoint; checkpoint write 6,000 of 12,248; the database's sync after | Held: schema 8 at once; the next start ran on |
| READDIRPLUS batches of stored paths, 3,000 new entries a listing | WAL write 10, 40, 100, 200, and 330 of about 354 | Held: stored rows rose by 1, 1, 524, 1,320, and 2,514, the batch in progress rolled back (inferred: each is one transaction); the client's listing finished after the restart, storing the rest |
| The NSM state advancing | The checkpoint's sync, with two hosts monitored | Held: 1149, then 1151 stored, then 1153; monitors kept; the lock reclaimed |
| Restart notices | SIGKILL 4 s in, the client told but its NLM blocked | Failed: the told client was already dropped from the database, so the next start didn't tell it; [finding](#crash-consistency-findings) |
| After CREATE, MKDIR, RENAME, REMOVE, a FILE_SYNC WRITE, and COMMIT | SIGKILL after the replies | Held: all on disk, held handles resolved, lock reclaimed |
| A directory RENAME | The first, then the third, WAL write after `renameat` | Children's handles stale (never another file), as their stored paths still named the old directory; the client's retransmitted RENAME answered NOENT; [finding](#crash-consistency-findings) |
| UMNT, MNT | SIGKILL after the reply | Held: the record gone, then present |
| VM crash after CREATE (EXCLUSIVE), MKDIR, RENAME, REMOVE, a FILE_SYNC WRITE, and UNSTABLE WRITEs then COMMIT | Twice | Held: each change on disk, the data whole |
| VM crash after SETATTR (mode and mtime), and after the EXCLUSIVE CREATE's SETATTR | Once each | Failed: the mode and times reverted; [finding](#crash-consistency-findings) |
| VM crash: handles from those replies | Twice | Failed: their stored paths were lost; and after the second and third reboots every handle on `/srv/crash` was stale, the mount root's too; [findings](#crash-consistency-findings) |
| VM crash right after a lock was granted | Once | Failed: the new monitor was lost, so no notice; [finding](#crash-consistency-findings) |
| Monitors and mount records written over 30 s before a VM crash | Each crash | Held, and the lock reclaimed after the first |

Unverified: a host power loss (the host's cache under the VM's disk); macOS and Windows clients; ext4 or XFS under a VM crash; the window between a CREATE's directory sync and its stored path, by injection.

## Crash consistency findings

Found by the [Crash consistency](#crash-consistency) audit; fixed ones leave this list. None changes the database's integrity, which held throughout.

* **Handles don't survive a reboot on btrfs:** a handle's filesystem ID is the device number, and btrfs gives each mount an anonymous one that changed at boot (38, then 37, then 39), so after two of three VM reboots every handle on `/srv/crash` was stale, the client's mount root included (`ls: cannot access '/mnt/crash': Stale file handle`), until the client remounted; the ext4 loop export's 7:0 held. Linux's nfsd identifies file systems by UUID for this reason. [Opening by handle](#opening-by-handle)'s filesystem ID (`f_fsid` from the UUID) fixes it; not small.
* **Stored paths aren't durable:** with `synchronous = NORMAL`, a commit reaches the disk only at a checkpoint or writeback, so a VM crash right after replies lost every path stored for them (none of either crash's new files' rows remained), though the files were on disk; handles from those replies then resolve no longer (inferred from resolution; the second crash's 4 held descriptors went stale, but its device number changed too). [db.zig](src/znfsd/db.zig) accepts losing the last commits, but [AGENTS.md](AGENTS.md) doesn't say so. Either sync the WAL before replying to CREATE, MKDIR, SYMLINK, MKNOD, LINK, and RENAME, which already sync a directory, or add a `Limit:` line; opening by handle removes the dependence.
* **Monitors aren't durable:** the monitor a LOCK records was in the database before a VM crash (`fedora|192.168.213.20`) and gone after, so the restart told no one (and, with no monitors, opened no grace period), and the client's process went on holding a lock the server no longer had, which another client could take (inferred; one client here). Small and certain for the daemon's own connection: checkpoint after inserting a monitor (`PRAGMA wal_checkpoint(FULL)`, as `advanceNsmState` does), before the LOCK reply; monitors are recorded once per host.
* **SETATTR isn't synced:** only truncation is; a mode change (600 to 640) and `touch -m` were on the server before a VM crash and reverted after, and a file made by EXCLUSIVE CREATE came back with mode 0600 and a 1970 mtime (the verifier), its SETATTR lost. RFC 1813 §4.7 makes every data-modifying procedure synchronous, and Linux's `nfsd_setattr` calls `commit_metadata` before replying. Fix: sync the file after `chmod`, `chown`, and `utimensat`, opening it as COMMIT does (owner override), and the directory for links, devices, and FIFOs, as for their creation; small, but the opening needs care.
* **Restart notices drop told hosts at once:** `notifyRestart` removes each host from the database as soon as it answers SM_NOTIFY, before it reclaims; killed then (4 s in, with the client's NLM port blocked), the database held no monitors, so the next start told no one and, with no other host monitored, opened no grace period: a new lock was granted in 5.5 s, against 97.6 s when another host was still monitored. Linux's lockd retried its reclaim and got the lock back (znfsd grants reclaims outside grace), but another client could have taken it first. Linux's lockd opens a grace period at every start. Fix: drop told hosts only once the grace period ends, unless monitored again; small.
* **Linux handles carry no generation:** `sys.Attr.gen` is 0 on Linux (`statx` has none, and musl's `stat` no `st_gen`), so a file removed and remade at the same path with its inode number reused, as ext4 does at once, is reached by the old file's handles: 13 replaced files on `/srv/ext` (inode 32780 kept, generation 2240971697 then 325352281 by `lsattr -v`) read back the new contents through the old descriptors, with and without a restart. Not crash-specific. Fix: the [planned](#opening-by-handle) incarnation (the generation by `FS_IOC_GETVERSION`, or a hash of `statx`'s birth time), which changes every handle once.
* **A directory RENAME's children lose their stored paths in a crash:** the rename happens, then its own path and its children's are stored in two statements; killed before either, or between them, the children's handles were stale after the restart (5 of 5 each time). One transaction for both narrows it, but the window from `renameat` to the commit stays while handles resolve by path; opening by handle closes it. The client's retransmitted RENAME then answered NOENT, as no server keeps its duplicate-request cache across restarts.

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
