# Development

How to work on znfsd. [AGENTS.md](AGENTS.md) is the specification; [README.md](README.md) explains it for users, and [ARCHITECTURE.md](ARCHITECTURE.md) describes the design.

Everything [AGENTS.md](AGENTS.md) specifies is built, save what [To do](#to-do) lists: host-name matching and opening by handle. At `0c1cdd0`, Linux 7.2 (Fedora 45) passed Connectathon's basic, general, special, and lock suites, as root and as a user, and recovered its locks after a server restart and a client crash; macOS 27.2 passed basic, special, and lock, but its own `rpc.statd` drops a restart's notice, so it doesn't reclaim; Windows 11 mounted, wrote, locked, and shared; its large-directory listings, cut short then, are fixed since (untested on Windows). The code and security reviews' findings are all fixed or accepted as limits (noted in [AGENTS.md](AGENTS.md)). A [performance baseline](#performance) at `a9f47b2` left [findings](#performance-findings) open, among them unsynced directory changes; the [Routine](#routine) table's crash-consistency and other tasks haven't been done.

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
| [tools/perf/](tools/perf/README.md) | Performance baseline scripts, for VMs; see its [README.md](tools/perf/README.md) |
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
* **Write:** 64 MiB in 15.4 s (4.2 MiB/s); 875 MiB in 150 s (5.8 MiB/s) before a timeout stopped `dd`; see [Performance findings](#performance-findings)
* **Read:** not measured; see below

Profiles (`perf record --call-graph dwarf` on znfsd ReleaseSafe, run B; znfsd's own frames don't unwind through `compiler_rt`):

* **Seq read:** self time `__arch_copy_to_user` 18.7% (`pread` from the page cache), `__pi_clear_page` 14.8% (8.3% page-cache readahead, 5.0% anonymous faults), `compiler_rt.fastMemset` 12.3%, `el0_da` (user page faults) 5.6%, `__arch_copy_from_user` 5.4% (`sendmsg`), `memcpy` 2.7%; including callees, `pread` 36.8%, anonymous page faults 17.1%, `sendmsg` 10.6%
* **Randread 4 KiB, qd16:** `heap.SafeAllocator.alloc` 34.7% self, 70% of it in `acquireThread`'s `tryLock` loop; futex 7.5%, page faults 6.9%, `sendmsg` 6.6%, `openat2` 4.8% (each READ opens the file), `prepare_creds` 4.5% (acting as the caller), `fastMemset` 2.3%
* **Untar:** latency-bound: the server was busy 3 CPU seconds in 20 s, at about 44 entries a second, each a CREATE, then WRITE and COMMIT, whose `fsync` (7.7%) goes through ext4's journal on the loop device; `openat2` 11.4%, `sendmsg` 8.8%, `pwrite` 6.1%, `recvmsg` 6.1%
* **`nconnect=4`:** `SafeAllocator.alloc` self time 21.0%, against 4.8% on one connection, at 10,341 against 16,144 IOPS

Unmeasured, and why:

* **macOS read, and macOS against the kernel's nfsd:** after the server switched to the kernel's nfsd under the Mac's `hard` mount, the mount hung, and with it every later `exec` through terrarium's helper; stopped after two tries
* **Kernel nfsd:** fio randwrite, `nconnect`, `git`, and its own profile (time); its `rm -rf` stopped at 300 s
* **ReleaseFast:** metadata work (untar, `find`, `rm`) and round trips
* **The Routine's other scope:** `rsync`, and latency by connection count past `nconnect=4`
* **Scripts:** [tools/perf](tools/perf/README.md)'s `prep`, `dirops`, `syncs`, and `trim` commands were written after run B from the commands it ran by hand; they're syntax-checked only

## Performance findings

Found by the [Performance](#performance) baseline; none fixed yet.

* **ReleaseSafe's allocator:** [main.zig](src/znfsd/main.zig#L31) passes `init.gpa`, which Zig 0.17.1 makes `std.heap.SafeAllocator` over `page_allocator` in ReleaseSafe (`use_safe_allocator` in `std/start.zig`). It never reuses memory, so every READ's data buffer ([nfs.zig:625](src/libnfsd/nfs.zig#L625)) and reply buffer ([server.zig:411](src/libnfsd/server.zig#L411)), 1 MiB each at full size, is a fresh `mmap`, faulted in, cleared by the kernel, filled with `undefined`'s 0xAA, and unmapped. Its per-CPU slots (4 here) make threads spin on `tryLock` when more of them allocate than there are CPUs: 34.7% of server CPU at qd16. ReleaseFast, which uses libc's `malloc`, ran 18,914 IOPS against 10,715 at qd16, and 12,145 against 7,323 at qd1 × 16 jobs, side by side. Remedy: pass znfsd's daemon a production allocator (`std.heap.smp_allocator` or `c_allocator`) in every mode, keeping ReleaseSafe's other checks.
* **READ copies twice:** READ reads into a buffer of its own, then copies that into the reply, both allocated per call; with ReleaseFast it still used 2.2–2.6 server CPU seconds per GiB against the kernel's 0.9–1.1. Inferred, not profiled under ReleaseFast: reading straight into the reply buffer, and keeping reply buffers with their slots, would remove the copy and most page faults (musl's `malloc` maps large blocks fresh too).
* **Directory changes aren't synced:** CREATE, MKDIR, SYMLINK, MKNOD, REMOVE, RMDIR, RENAME, and LINK reply without syncing the directory or the new file's inode; only WRITE (stable), COMMIT, and SETATTR's truncation call `sys.sync` ([nfs.zig:961](src/libnfsd/nfs.zig#L961), [1043](src/libnfsd/nfs.zig#L1043), [1081](src/libnfsd/nfs.zig#L1081)). `strace` of znfsd during 20 creates, 21 MKDIRs, and 41 removes saw 20 `fsync` calls, all on files written and committed, and none on a directory. [RFC 1813](docs/specifications/rfc1813.txt) §1.6 names all eight as synchronous, their changes on stable storage when they reply, and [AGENTS.md](AGENTS.md) says exports are always sync, so a server crash can lose files and names a client was told exist. This is most of why znfsd's untar took 455 s against the kernel's 1472 s, and its `rm -rf` 12.7 s against over 300 s. Remedy: `fsync` the directory, and a created file, before replying, or record async metadata as a `Limit:`; either way, the numbers above move.
* **`nconnect=4` slower, inconsistently:** run A's `nconnect=4` ran 15,000–16,000 IOPS with p99 near 32 ms, where one connection ran 18,000–26,000; in run B, 10,341 against 16,144, with the allocator's self time 21.0% against 4.8%, but a later paired run had it faster (13,244 against 7,323). Inferred: more connections mean more threads allocating at once, which the allocator's spin above punishes; per-address caps (128 connections, 64 MiB of buffers) are far above 4 connections × 16 jobs of 4 KiB reads, so they're unlikely. Recheck once the allocator is fixed.
* **Reads on `sync` mounts:** run A read at 370–391 MiB/s with 3.9–4.7 CPU seconds, against the kernel's 829 MiB/s with 0.8; cause unknown, not profiled.
* **macOS writes slowly:** 4–6 MiB/s with 1 MiB writes, though raw TCP from the Mac to the server ran 82 MiB/s (512 MiB in 6.25 s), and the server spent about 0.4 s of a 15.4 s write on 64 WRITEs (6.6 ms each, COMMIT 69 ms); so the time goes elsewhere, between the client's WRITEs (inferred). Unknown whether the kernel's nfsd fares better; compare it next.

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
