# Development

How to work on znfsd. [AGENTS.md](AGENTS.md) is the specification; [README.md](README.md) explains it for users, and [ARCHITECTURE.md](ARCHITECTURE.md) describes the design.

Everything [AGENTS.md](AGENTS.md) specifies is built, save what [To do](#to-do) lists: host-name matching. At `e9c4ce7`, Linux 7.2 (Fedora 45) passed Connectathon's basic, general, special, and lock suites, as root and as a user, recovered its locks after a server restart and a client crash, and kept its handles across a restart and renames on the server, a removed and remade file's old handle going stale; macOS 27.2 passed basic, special, and lock (its own `rpc.statd` drops a restart's notice, so it doesn't reclaim, as found at `0c1cdd0`; not retested); Windows 11 mounted, wrote, locked, shared, and listed a 20,000-entry directory whole. The code and security reviews' findings are all fixed or accepted as limits (noted in [AGENTS.md](AGENTS.md)). A [performance baseline](#performance) at `a9f47b2` left [findings](#performance-findings) open, among them unsynced directory changes (since fixed), and a [crash-consistency audit](#crash-consistency) at `84486ca` left [findings](#crash-consistency-findings), fixed since; a documentation audit at `6ade490` left [findings](#documentation-findings); the fuzzing campaign, spec traceability, and libnfsd API review haven't been done.

## Requirements

* Zig 0.17+
* A Linux or macOS host

There are no external dependencies.

## Routine

Each covers only what changed since the commit it last looked at.

| Task | Scope | Last done | Commit |
| --- | --- | --- | --- |
| Code review | libnfsd and znfsd: correctness, clarity, and conformance to [AGENTS.md](AGENTS.md) and the [specifications](docs/specifications/README.md) | 2026-12-04 | `6ade490` |
| Security review | Untrusted AUTH_SYS clients, export confinement and symbolic-link races, identity switching and `--run-as`, NLM and NSM, resource limits, and the control socket | 2026-12-04 | `6ade490` |
| Documentation audit | [README.md](README.md), [ARCHITECTURE.md](ARCHITECTURE.md) and its figure, [SECURITY.md](SECURITY.md), [CHANGELOG.md](CHANGELOG.md), the component guides ([libnfsd](src/libnfsd/README.md), [znfst](test/torture/README.md), [interop](test/interop/README.md), [tools](tools/perf/README.md)), [examples/znfsd.conf](examples/znfsd.conf), and this file against current behavior and [AGENTS.md](AGENTS.md) | 2026-12-04 | `6ade490` |
| Interoperability | Connectathon (`cthon04`) and lock recovery (server restart, client crash) from current macOS, Linux, and Windows clients, per [Test tiers](#test-tiers) | 2026-12-04 | `e9c4ce7` |
| Performance baseline | Sequential read and write throughput (UNSTABLE writes included), metadata-heavy work (untar, `git status`, `rsync`), and latency by connection count, from Linux and macOS clients; profile the hot paths; record the numbers in [Performance](#performance) | 2026-12-01 | `a9f47b2` |
| Crash consistency | Kill the daemon at many points (mid-write of the state and config files, during restart notices); check the state file, the config file, the NSM state number, handles, and lock recovery afterward; crash the server's VM after replies and check what's on disk | 2026-12-04 | `84486ca` |
| Fuzzing campaign | Long ReleaseSafe `--fuzz` runs of every target ([Fuzzing](#fuzzing)), on macOS and as root on Linux; triage and fix what's found | Never | |
| Spec traceability | Each [AGENTS.md](AGENTS.md) line to the code that implements it and a test that checks it; behavior with no line | Never | |
| libnfsd API review | The public surface embedders use (Humboldt first): minimal, consistent, documented, and stable | Never | |

## Layout

| Path | Contents |
| --- | --- |
| [src/libnfsd/](src/libnfsd) | Embeddable server: RPC, XDR, NFS v3, MOUNT, NLM, NSM, portmapper, limits, and state-storage hooks; file-system calls in [sys.zig](src/libnfsd/sys.zig), fuzzing in [fuzz.zig](src/libnfsd/fuzz.zig); [guide](src/libnfsd/README.md) |
| [src/znfsd/](src/znfsd) | CLI daemon: arguments ([cli.zig](src/znfsd/cli.zig)), ephemeral exports ([ephemeral.zig](src/znfsd/ephemeral.zig)), the config file ([config.zig](src/znfsd/config.zig)), atomic file replacement ([durable.zig](src/znfsd/durable.zig)), the state file ([state.zig](src/znfsd/state.zig)), commands ([commands.zig](src/znfsd/commands.zig)), the control socket ([control.zig](src/znfsd/control.zig)), the daemon ([daemon.zig](src/znfsd/daemon.zig)), `znfsd portmap` ([portmapper.zig](src/znfsd/portmapper.zig)), and activity for `znfsd activity` ([activity.zig](src/znfsd/activity.zig)) |
| [test/torture/](test/torture/README.md) | `znfst`, the protocol test client, and its suites; see its [README.md](test/torture/README.md) |
| [test/interop/](test/interop/README.md) | `run.sh`, the interoperability tests: Linux's NFS client, the CLI, and `znfst` against a running znfsd; see its [README.md](test/interop/README.md) |
| [.github/](.github/workflows/ci.yml) | CI ([ci.yml](.github/workflows/ci.yml)), Zig pinned by SHA-256 ([zig.sh](.github/zig.sh)), and release archives ([dist.sh](.github/dist.sh)); see [Releases](#releases) |
| [src/layering.zig](src/layering.zig) | The test holding modules to [ARCHITECTURE.md](ARCHITECTURE.md#module-dependencies)'s dependency list, run by `zig build test` |
| [examples/znfsd.conf](examples/znfsd.conf) | An annotated config file, which a test in [config.zig](src/znfsd/config.zig) parses so it can't rot |
| [tools/perf/](tools/perf/README.md) | Performance baseline scripts, for VMs; see its [README.md](tools/perf/README.md) |
| [tools/crash/](tools/crash/README.md) | Crash-consistency scripts, for VMs; see its [README.md](tools/crash/README.md) |
| [tools/stop/](tools/stop/README.md) | `loop.sh`, which starts and stops znfsd repeatedly, unprivileged, counting `stop`s that fail or hang; see its [README.md](tools/stop/README.md) |
| [src/znfsd/usage.txt](src/znfsd/usage.txt) | `help` output; a copy of the Usage block in [AGENTS.md](AGENTS.md), kept identical |
| [docs/specifications/](docs/specifications/README.md) | Copies of the external specifications, indexed in its [README.md](docs/specifications/README.md) |

## Building and testing

```sh
zig build                 # build zig-out/bin/znfsd
zig build test            # run unit tests
zig build test -Dtest-filter=NAME   # only tests whose names contain NAME
zig build check           # type-check every host target
zig build torture         # build zig-out/bin/znfst, the protocol tests
zig-out/bin/znfst --server zig-out/bin/znfsd   # run them against znfsd
sudo sh test/interop/run.sh   # Linux: kernel client, CLI, and znfst
zig build run -- help     # run znfsd with arguments
zig fmt build.zig src     # format
```

`zig build check` compiles libnfsd, znfsd, `znfst`, and their test binaries for `aarch64-macos`, `x86_64-macos`, and Linux with musl and glibc on `aarch64` and `x86_64`, emitting nothing, so code for another OS than the one at hand breaks here first; it takes under two minutes from cold caches on an M2, seconds after a change. Windows and Android aren't hosts of znfsd's, so it skips them.

Cross-compile static Linux binaries for test machines:

```sh
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe --prefix /tmp/znfsd-linux
```

## Fuzzing

Every parser of untrusted input has a target, listed with its bounds in [SECURITY.md](SECURITY.md#parsers-of-untrusted-input):

| Target | Where | Feeds |
| --- | --- | --- |
| `fuzz record marking` | [fuzz.zig](src/libnfsd/fuzz.zig) | `rpc.record.read`: fragments of any length against a random record limit |
| `fuzz connection` | [fuzz.zig](src/libnfsd/fuzz.zig) | `server.serveConnection`: records over a socket pair, split into fragments at random, some lying about their lengths or cut short, from peers whose addresses vary, with a small pool so calls wait on each other; once a connection closes, its pool must hold nothing |
| `fuzz dispatch` | [fuzz.zig](src/libnfsd/fuzz.zig) | `server.dispatch` over TCP and UDP, with all five programs over a scratch export whose options (read-only, squash, map) vary per input; each input makes up to eight calls, raw or built from parts: file handles taken from earlier replies, likely names, numbers, and bytes. NLM's `_MSG` procedures are skipped, since their callbacks wait on the caller's portmapper |
| `fuzz replies` | [fuzz.zig](src/libnfsd/fuzz.zig) | `rpc.decodeReply`, as the portmapper client and NSM's notices read replies to the server's calls, at times with the awaited XID and a SUCCESS header, then GETPORT's and SET's results |
| `fuzz mount points` | [fuzz.zig](src/libnfsd/fuzz.zig) | `sys.unescapeMountPoint`: any text, and any path escaped as Linux's `/proc/self/mountinfo` escapes it, which must read back as itself |
| `fuzz state file` | [state.zig](src/znfsd/state.zig) | The state file: hosts with any names (up to 1024 bytes) and addresses must read back as written, and any text is read or refused |

An input fails on a panic, a leak, or an error log. `zig build test` replays 300 fixed pseudorandom inputs per target; to search, name one:

```sh
zig build test --fuzz=1M -Doptimize=ReleaseSafe -Dtest-filter="fuzz dispatch"
```

CI fuzzes every target in turn as root on Fedora, ReleaseSafe: `--fuzz=100K` on each push, `20M` weekly (stopped at 5 hours), keeping `.zig-cache/f` (the corpus and the input in progress) and the log as an artifact when one fails. Run `fuzz dispatch` and `fuzz connection` on Linux as root too (a throwaway VM), where acting as callers, `openat2`, and `fchmodat2` come into play. Smith replays inputs eight bytes per value and maps out-of-range values to the minimum, so the harness draws whole `u64`s and reduces them itself, with zero (exhausted input) meaning the common choice.

## Test tiers

1. **`zig build test`**, no root: unit tests, loopback tests that run libnfsd in-process on ephemeral ports against an in-project RPC client, the fuzz targets' fixed inputs, and [znfst](test/torture/README.md)'s self-tests: every case against libnfsd in-process, but those failing for [findings](#protocol-test-findings) still open. On a Mac, also run libnfsd's tests on Linux as root, where acting as callers, capabilities, `openat2`, and `fchmodat2` come into play: `zig test src/libnfsd/root.zig -target aarch64-linux-musl -mcpu apple_m1 -lc --test-no-exec -femit-bin=DIR/libnfsd-test`, then `container run --rm --memory 1g -v DIR:/t alpine:latest /t/libnfsd-test` (after `container system start`). Alpine has no `rpcbind`, so a root `serve` there needs `znfsd portmap &` started first; a small `portmap.Client` program (GETPORT for 100003, 100005, 100021, and 100024) shows registration while `serve` runs and unregistration after it stops.
2. **Protocol tests:** [znfst](test/torture/README.md) against a znfsd of its own, unprivileged on loopback (`zig build torture && zig-out/bin/znfst --server zig-out/bin/znfsd`), adding `--locking` for NLM and NSM where a portmapper answers at `127.0.0.1:111` (on the Mac, under the `nfs-ports` lock; it unregisters at `stop`) and `--slow` for the record timeout. Each case sends what a kernel client wouldn't (forged and stale handles, names past 255 bytes, tiny READDIR counts, odd record marking) and checks the status RFC 1813 or [AGENTS.md](AGENTS.md) gives, so it finds what tier 1's handler-level tests and tier 3's clients both miss: a removed file's locks held on a new file given its inode, found first as root in a container, where inode numbers are reused. Run it as root on Linux too, where owners, squashing, and inode reuse show: build `zig build -Dtarget=aarch64-linux-musl --prefix DIR torture install`, then `container run --rm --memory 1g -v DIR/bin:/t alpine:latest sh -c 'cd /tmp && (/t/znfsd portmap &) && sleep 1 && /t/znfst --server /t/znfsd --locking'`; its self-tests there as root build with `zig test -target aarch64-linux-musl -mcpu apple_m1 --test-no-exec -femit-bin=DIR/bin/torture-test --dep wire=libnfsd --dep libnfsd -Mroot=test/torture/selftest.zig -lc -Mlibnfsd=src/libnfsd/root.zig`. `--target` with `--profile linux` judges Linux's kernel nfsd for comparison.
3. **Unprivileged daemon with kernel clients:** `znfsd serve` on the host as yourself. Every `rpcbind` tested (macOS 27.2; Alpine, Ubuntu, and Fedora) accepts registrations from non-root over loopback, and macOS's on-demand `rpcbind` starts when any user connects to `/var/run/portmap.socket`. Where no portmapper is available, use `--no-portmap` and mount with explicit ports and `nolock` (see [README.md](README.md)).
4. **Full stack as root, isolated:** znfsd as root in an Apple `container`, with `znfsd portmap &` started before `serve`, as Alpine has no `rpcbind` (static `aarch64-linux-musl` build), which has its own kernel, binds every port, and is reachable from the host and every VM on `192.168.64.0/24`. Kernel clients run in terrarium VMs. Container kernels have no NFS client, and terrarium VMs can't reach each other, so neither can stand in for the other's role. terrarium's named networks (`terrarium network znfsd --subnet CIDR --reserve client1=IP`, then `start --network znfsd:client1`) let VMs reach each other and the Mac (at the subnet's `.1`), so znfsd can also run on the Mac or as root in a VM serving client VMs. Alpine guests may get a default route via their own named-network address; delete it for internet access. As of 2026-11-25, VMs' NAT addresses (`192.168.65.0/24`) can't reach the container, so the server runs as root in an Alpine VM (`alpine-3.24.4-aarch64-cloudinit-r0`, 2 GB; `znfsd portmap &` first, or `apk add rpcbind`) on the `znfsd` named network (`192.168.213.0/24`), whose reserved roles are `server` (.10), `fedora` (.20), `mac` (.30), and `win` (.40). `znfsd activity`'s `errors` and `outcome` show NFS statuses as well as RPC failures; `tcpdump -vv` on the server shows the rest. Suites: Connectathon (`cthon04`) from Linux and macOS clients, server-restart and client-reboot lock recovery, and a Windows smoke test. On 2026-12-04 the server ran as root in a Fedora 45 VM instead ([tools/perf](tools/perf/README.md)'s `server.sh prep`), under `systemd-run`, with Fedora's `rpcbind` and its exports in `/etc/znfsd/znfsd.conf`; once with `znfsd portmap` in `rpcbind`'s place (`systemctl stop rpcbind.socket rpcbind` first), queried with `rpcinfo -p 127.0.0.1`, as a bare `rpcinfo -p` tries `rpcbind`'s Unix socket and is refused. Prepared layers from that run: `znfsd-fedora45-server` (prepared, with that day's build at `/usr/local/bin/znfsd`; reinstall), `znfsd-fedora45-client` (`client.sh prep` and `user`, rebooted `selinux=0`, named `fedora`, cthon04 built in `/root/cthon04`), and `znfsd-windows11-nfs` (Client for NFS enabled).

**CI** ([ci.yml](.github/workflows/ci.yml)) runs tiers 1 and 2 on Fedora and Alpine, x86_64 and aarch64, as root in privileged containers, and on macOS unprivileged, then [test/interop/run.sh](test/interop/README.md) on Linux: the kernel's NFS client, `nolock` and `lock`, against a root znfsd in a network namespace of its own with `znfsd portmap`, the CLI through the control socket, and znfst against both a znfsd of its own and the running server. That's the share of tier 4 one Linux machine can do; macOS and Windows clients, Connectathon, and lock recovery across restarts and reboots stay manual. On a Mac, the script runs in Apple's `container` (its README says how), but that kernel has no NFS client (6.18, `CONFIG_NFS_FS` unset, no modules; checked on 2026-12-04), so its kernel groups skip there and run only in CI's VMs or a Linux VM (terrarium).

macOS clients ask before an app reads a network volume, and a background process like terrarium's helper can't be asked, so its reads block, then fail with "Operation not permitted". Run macOS client tests from Terminal in the VM's GUI (`exec` of `open -a Terminal SCRIPT` runs one there), allowing its prompt once, and write results to a local file for `exec` to read; a script can wait on a local flag file for the next step. The VM has no Python without developer tools, so build lock holders (`fcntl` `F_SETLKW`, then sleep) on the host. macOS doesn't reclaim after a server restart, with Linux's kernel server too: its `rpc.statd` gets the notice but logs "Failed to call rpc.statd client at host localhost", so its `rpc.lockd` never hears. macOS handles `flock()` on NFS within the client; use `fcntl()` locks to test NLM. Debug builds log every RPC call (`debug(libnfsd)`), which shows what a client sent.

Connectathon: clone `git://git.linux-nfs.org/projects/steved/cthon04.git` on a Linux client with `gcc`, `make`, `libtirpc-devel`, `nfs-utils`, and `time` (general needs `/usr/bin/time`), build with `make`, then run `./server -a -o vers=3,proto=tcp -p EXPORT -m MOUNTPOINT SERVER` as root; it unmounts when it passes, so remount before the user's runs. To cover acting as an unprivileged caller, run each suite as a user: `cd SUITE && NFSTESTDIR=MOUNTPOINT/DIR ./runtests -t`, with DIR made by that user in a world-writable export (`runuser -u perf -- mkdir`), as root is squashed and can't give it away. General's summary reads 0.0 s throughout, as its compiles take 0.1–0.4 s; its `.time` files on the mount show them. Fedora's Cloud Base Generic image (`terrarium start --provision cloud-init`) serves as both client and root server; Ubuntu's desktop ISO as a client with `--provision cloud-init --tweak ubuntu-no-welcome` (its live session needs `pkg-config` too). Copy the tree for the user with `cp -a`: newer timestamps make a suite rebuild, which fails under `dash`. For macOS clients, which lack developer tools, build on the host: in `tests.init.sh`'s MacOSX case, add `-DSTDARG` (without it, `tlock` crashes on arm64, whose variadic calling convention differs) and `-std=gnu89` with clang's newer errors downgraded (`-Wno-error=` for `implicit-function-declaration`, `implicit-int`, `int-conversion`, `incompatible-function-pointer-types`, `incompatible-pointer-types`, and `return-type`), then `make FSTYPE=nfs OS=MacOSX` (`tools/` fails to build and isn't needed, but stops the build before `lock/`, so run `make` there too) and send the built tree to the VM as a tarball. In the VM, mount as the user with `mount_nfs -o vers=3,tcp`, then run basic and lock with `runtests -t` (lock with `PATH=.:$PATH`, as `tests.init` sets no PATH for macOS), and special by copying its built directory into its test directory and running `sh runtests` there. macOS's lock tests 1.9, 2.9, and 6.5 warn that the client returned EOVERFLOW, not EINVAL; the suite accepts it. General compiles code on the mount, so it needs the developer tools in the VM. On Linux clients, lock test 13.1 warns that `mmap` of a locked file succeeded; the client decides that, and the suite accepts it. Linux and macOS clients refuse names past 255 bytes themselves, from PATHCONF, so they never send znfsd one; the loopback tests cover NAMETOOLONG.

Lock recovery: hold a lock from a client (`fcntl.lockf` in a sleeping Python process) and check `znfsd lock list`. Server restart: restart znfsd; the client reclaims at once, a new lock from it waits out the grace period, and one after the grace period succeeds. Client crash: `echo b > /proc/sysrq-trigger` in the client; at boot its `sm-notify` tells znfsd, which drops the lock (the client's `/var/lib/nfs/statd/sm.bak` empties once acknowledged), and the client can lock again after remounting. Verify an uploaded binary's checksum in the VM before restarting the server: an upload can send a stale file.

Windows needs the Client for NFS feature (`Enable-WindowsOptionalFeature -Online -FeatureName ServicesForNFS-ClientOnly,ClientForNFS-Infrastructure -All`; Pro or better), which the `windows11` layer lacks; it needs no restart. Its `umount` returns before it sends UMNT, a few seconds later. `mount -o anon` sends UID and GID 4294967294, which a map can make a host user: map them both ways (`map win perf:perf 4294967294:4294967294`), as an anon-only entry, with no REMOTE, leaves replies showing the local owner, so Windows takes the files as read-only and refuses deleting them or opening them for writing itself, sending nothing. The `windows11-quiet` guest's clock ran 8 hours ahead (inferred: Pacific time read from a UTC clock), so copies carried future modification times. It writes back lazily, so changes reach the server a while after a command returns, and it locks with NLM's NM_LOCK, unmonitored, plus SHARE and UNSHARE.

If a VM gets only a `169.254.x` address, the host's DHCP isn't answering; give it a static address on `192.168.64.0/24` with gateway `192.168.64.1` and DNS `1.1.1.1`.

Test against each supported client: macOS 15.8+, Linux 6.12+, and Windows 10+. Boot install media from `~/Developer/Images` read-only, run VMs without audio, and save prepared clients as new layers rather than changing shared ones.

## Releases

Bump the version in [build.zig.zon](build.zig.zon) and rename [CHANGELOG.md](CHANGELOG.md)'s Unreleased section to `## X.Y.Z - YYYY-MM-DD` in the release's commit, then push a `vX.Y.Z` tag (only when the user asks for that tag). CI's `release-check` refuses a tag that isn't the version or has no section; once every other job passes, [.github/dist.sh](.github/dist.sh) builds and smoke-tests the archives on each platform's runner, and the `release` job attests their provenance and publishes them, with `SHA256SUMS` and the section as notes. Try `dist.sh` locally for the host's platform, as `sh .github/dist.sh aarch64-macos -Dtarget=aarch64-macos.13.0`; its output goes to the ignored `dist/`.

A new Zig release needs [.github/zig.sh](.github/zig.sh)'s sums: take them from `https://ziglang.org/download/index.json`, check each tarball's `.minisig` against the key on `https://ziglang.org/download/`, and set `ZIG_VERSION` in [ci.yml](.github/workflows/ci.yml).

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

Audited on 2026-12-04 at `84486ca`; [tools/crash](tools/crash/README.md) holds the scripts and how to rerun them. znfsd kept its state in SQLite then; it has since moved to a config file and a state file, each replaced whole through a synced temporary file and rename, and mount records to memory, none of which this audit covered: the next should kill between the temporary file's sync, the rename, and the directory's sync, for both files.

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
| Restart notices | SIGKILL 4 s in, the client told but its NLM blocked | Failed: the told client was already dropped from the database, so the next start didn't tell it; fixed since: hosts stay stored until the grace period ends |
| After CREATE, MKDIR, RENAME, REMOVE, a FILE_SYNC WRITE, and COMMIT | SIGKILL after the replies | Held: all on disk, held handles resolved, lock reclaimed |
| A directory RENAME | The first, then the third, WAL write after `renameat` | Children's handles stale (never another file), as their stored paths still named the old directory; the client's retransmitted RENAME answered NOENT; fixed since: paths aren't stored, and the kernel finds the children by handle |
| UMNT, MNT | SIGKILL after the reply | Held: the record gone, then present |
| VM crash after CREATE (EXCLUSIVE), MKDIR, RENAME, REMOVE, a FILE_SYNC WRITE, and UNSTABLE WRITEs then COMMIT | Twice | Held: each change on disk, the data whole |
| VM crash after SETATTR (mode and mtime), and after the EXCLUSIVE CREATE's SETATTR | Once each | Failed: the mode and times reverted; fixed since: SETATTR syncs |
| VM crash: handles from those replies | Twice | Failed: their stored paths were lost (fixed since: the WAL is synced before those replies, and the kernel finds files by handle); and after the second and third reboots every handle on `/srv/crash` was stale, the mount root's too, as Btrfs gave the mount a new device number at each boot (38, then 37, then 39), the handles' filesystem ID then; fixed since: filesystem IDs come from UUIDs (rechecked on 2026-12-04, below) |
| VM crash right after a lock was granted | Once | Failed: the new monitor was lost, so no notice; fixed since: new monitors are checkpointed before the reply |
| Monitors and mount records written over 30 s before a VM crash | Each crash | Held, and the lock reclaimed after the first |

Fixes since, measured in-process on 2026-12-04, 300 creates a round, three rounds: a WAL sync (SQLite's `xSync`, full) after storing a path, on top of a CREATE's file and directory syncs and its insert, took a CREATE's server-side work from 222–311 µs to 462–572 µs on ext4 (Apple `container`, Alpine, kernel 6.18), and from 4.1–5.0 ms to 8.1–9.1 ms on the Mac's APFS, where each `F_FULLFSYNC` costs about 2–4 ms (an `F_FULLFSYNC` of the WAL through a descriptor of znfsd's own took as long, 8.9 ms); a `wal_checkpoint(FULL)` instead took 803–859 µs on ext4. One sync more for each of CREATE, MKDIR, SYMLINK, MKNOD, and RENAME, each already syncing one or two, was taken as modest; neither measured over the network. Superseded since: paths aren't stored, as the kernel finds files by handle, so those syncs are gone.

Unverified: a host power loss (the host's cache under the VM's disk); macOS and Windows clients; ext4 or XFS under a VM crash.

## Crash consistency findings

Found by the [Crash consistency](#crash-consistency) audit; fixed ones leave this list. None changed the SQLite database's integrity, which held throughout.

None open.

## Protocol test findings

Found by [znfst](test/torture/README.md); each leaves this list when fixed or accepted as a limit, and its case then leaves [known.zig](test/torture/known.zig), whose cases the self-tests skip meanwhile and `znfst`, judging znfsd, reports as expected failures (`XFAIL`), failing the run if one passes (`XPASS`). Found on 2026-12-04 at `65d39e4` plus znfst: on the Mac, unprivileged on APFS (107 passed, 1 failed, 5 skipped with `--locking`: the cases of owners, inode reuse, and the 30 s record timeout, which passed alone with `--slow`), and as root in an Alpine container on ext4 (Apple `container`; 110 passed, 2 failed, 1 skipped with `--locking`).

None open.

## Interoperability findings

Found by the [Interoperability](#routine) routine; fixed ones leave this list. On 2026-12-04, at `e9c4ce7`, no client test failed; none open.


## Review findings

From the code review and security audit of `6ade490` (proven by a scratch test unless marked inferred); fixed ones leave this list. Security findings stay unpublished until fixed or accepted.

### High

* **MNT doesn't record the path it mounts:** [mount.zig:287](src/libnfsd/mount.zig:287) makes the handle but never calls `files.remember`, against AGENTS.md's Last-known paths; on a Linux server without `CAP_DAC_READ_SEARCH` (`--run-as`, unprivileged), a mounted subdirectory's handle is stale at the client's first call. Remember it after `handleOf`.
* **Local users can hijack `znfsd portmap`'s registrations:** SET and UNSET are taken from any loopback address and port, with no owner ([portmap.zig:134](src/libnfsd/portmap.zig:134), [portmap.zig:162](src/libnfsd/portmap.zig:162)), so an unprivileged user UNSETs NFS, MOUNT, NLM, and NSM and SETs their own ports, and clients finding ports through the portmapper go to them; or pre-registers or fills the table so `serve` can't start. Record owners as `rpcbind` does: a reserved source port is the superuser's, and others can't UNSET or SET over its mappings; a root `serve` registers from a reserved port.
* **macOS refuses every GRANTED_MSG** (inferred from Apple's NFS source): the server's cookie is 8 bytes, the size of macOS's own message ID (`la_xid`), so its `rpc.lockd` takes it as one, finds no request, and answers GRANTED_RES denied, releasing the grant; the blocked process retries after 30 s ([nlm.zig:43](src/libnfsd/nlm.zig:43), [nlm.zig:669](src/libnfsd/nlm.zig:669)). Use another length, such as 16 random bytes, and test with a macOS client.

### Medium

* **UDP serving and the TCP reader's inline fallback can lose a cancelation:** handlers turn `Canceled` into SYSTEM_ERR, and `std.Io` reports a cancelation once, so `serveUdp` ([server.zig:174](src/libnfsd/server.zig:174)) and the inline `answer` ([server.zig:789](src/libnfsd/server.zig:789)) go on waiting, and `stop` hangs. Dispatch with cancelation blocked there.
* **Concurrent owner overrides leave modes changed:** each override reads the mode, adds 0600, and restores what it read, so two at once can restore the other's temporary mode; 102 of 200 rounds left a 0444 file 0644 ([sys.zig:402](src/libnfsd/sys.zig:402)). Count overrides per inode and restore at the last; SETATTR updates the mode to restore.
* **Parents opened for reading:** `openParent` ([nfs.zig:1040](src/libnfsd/nfs.zig:1040)) and `openOwned` ([sys.zig:396](src/libnfsd/sys.zig:396)) need read permission on the directory, where search suffices, so SETATTR answers STALE and owners can't write their read-only files in 0711-style directories. Open with `openDirSafe`.
* **A remounted volume loses its filesystem ID:** IDs are kept by device and mount for good ([volumes.zig:99](src/libnfsd/volumes.zig:99)), so a disk unmounted and remounted under another device number while the daemon runs is taken for a clone and gets its device number; on macOS (inferred) another volume reusing a device number gets the old one's ID. On a clash, hand the ID over if the earlier mount is gone.
* **On macOS, a forged handle reads a nested export under its parent's rules:** `resolve` matches the kernel's path (`fsgetpath`, spelled as on disk) without `respell` ([files.zig:253](src/libnfsd/files.zig:253)), so where a rule spells a nested export differently from the disk, enumerating inodes reaches it under the parent's rule. Respell before `exportOf`.
* **A stranger's UMNT stats every prefix of its path, as root:** `respell` runs for strangers ([mount.zig:202](src/libnfsd/mount.zig:202)), so `/./././…` costs 512 walks per datagram, and a path into a hung mount could block a thread (inferred). Match strangers' and unresolved paths by trimmed text alone.
* **Refusing a resent grant drops a lock the client holds** (inferred): a client whose first GRANTED_RES was lost or late refuses the resend, and the server releases ([nlm.zig:604](src/libnfsd/nlm.zig:604), [nlm.zig:702](src/libnfsd/nlm.zig:702)). Release on refusal only of the first send, or resend later.
* **SM_NOTIFY can unmonitor a host that just locked again** (inferred race): the handler unmonitors again after `rebooted`, outside `monitoring` ([nsm.zig:268](src/libnfsd/nsm.zig:268)). Unmonitor there only without `rebooted`.
* **One admitted host can starve every client's callbacks:** `max_callbacks` (64) is global, and a callback to a host whose portmapper stays silent holds a slot about 4 s, so about 16 `TEST_MSG` a second drop every other `_RES` and grant, and log a warning each ([nlm.zig:381](src/libnfsd/nlm.zig:381), [callback.zig:123](src/libnfsd/callback.zig:123)). Cap per peer, remember silent hosts about 30 s, and rate-limit the warning.
* **State-file rewrites are larger and more frequent than the Limit says:** UNLOCK drops a host at once, so each LOCK from it rewrites every host (50.7 MB with 16384 long names; about 450 ms per LOCK in ReleaseSafe), under NSM's mutex and `monitoring`, stalling all lock service; 2944 /64s suffice ([state.zig:197](src/znfsd/state.zig:197)). Clear a dropped mark without writing, write outside the locks, and consider a file per host, as Linux's `statd` does.
* **Any local user can lock the config directory:** edits `flock` the directory, which `/etc/znfsd` (0755) lets anyone open, and the handler waits with cancelation blocked, so commands, `stop`, and SIGTERM hang while it's held ([durable.zig:94](src/znfsd/durable.zig:94), [control.zig:333](src/znfsd/control.zig:333)). Lock a 0600 file of znfsd's own beside the config, or try without blocking.
* **A command can write a config file it then refuses:** `writeEntry` doesn't quote a rule's client key ([config.zig:800](src/znfsd/config.zig:800)), so `export add PATH "@my lab"` writes a line every read refuses, and every later command fails. Write the key with `writeWord`, and parse what's rendered before committing.
* **Removing a stored map an ephemeral rule names passes IDs through:** a reread checks no ephemeral rule ([daemon.zig:312](src/znfsd/daemon.zig:312)), so after a hand edit or `--socket none` `map del`, `map=art` names nothing and client IDs act as host IDs, silently. Refuse such a file, naming the ephemeral rule; likewise groups.

### Low

* **Mount scans hold the mounts beneath exports open** (Linux): after a scan, unmounting one answers `EBUSY` until znfsd stops ([volumes.zig:204](src/libnfsd/volumes.zig:204)). Keep paths and open per lookup, or record a Limit.
* **RENAME and LINK look up their second handle as the caller** ([nfs.zig:1505](src/libnfsd/nfs.zig:1505), [nfs.zig:1563](src/libnfsd/nfs.zig:1563)): STALE where it should be ACCES. Look both up before acting as the caller.
* **A failed write of a newly monitored host isn't retried:** the host stays in memory, unwritten, and later monitors return early ([state.zig:197](src/znfsd/state.zig:197)); NLM grants the lock anyway ([nlm.zig:360](src/libnfsd/nlm.zig:360)). Undo the add, or refuse the lock.
* **Each reread keeps its file's text and parse until exit** (inferred; [daemon.zig:314](src/znfsd/daemon.zig:314)). Parse in a temporary arena.
* **Logs a stranger can grow:** connections refused or failing each log a warning before any export check, 20,000 lines in 4.4 s ([server.zig:782](src/libnfsd/server.zig:782)); NLM's callback warnings likewise. Rate-limit them.
* **Client bytes reach the admin's terminal unescaped:** `lock list`, `mount list`, and NLM warnings print `caller_name` and client-made paths raw ([commands.zig:311](src/znfsd/commands.zig:311), [nlm.zig:680](src/libnfsd/nlm.zig:680)). Escape control bytes.
* **DUMP over UDP amplifies spoofed requests,** 512 times with a full table ([portmap.zig:146](src/libnfsd/portmap.zig:146)). Answer UDP DUMP only from loopback.
* **Per-/64 limits let one subscriber fill every reserve:** about a /55 takes all locks, 76 /64s the blocked queue ([quota.zig:7](src/libnfsd/quota.zig:7)). Also cap per /56 or /48.
* **No `reply_bound` for MOUNT, NLM, NSM, or the portmapper:** each TCP call reserves a whole record, so a peer not reading NULL replies holds 16 MiB per connection ([server.zig](src/libnfsd/server.zig)). Bound each.
* **The callback port cache outlives a client reboot** (inferred): ports are kept 30 s with no forgetting on SM_NOTIFY ([callback.zig:21](src/libnfsd/callback.zig:21)). Forget a host's ports on its notice.
* **A blocked NM_LOCK is monitored once granted** ([nlm.zig:634](src/libnfsd/nlm.zig:634)), against "NM_LOCK's locks never are".
* **`lock del ADDRESS` matches no owner** ([nlm.zig:265](src/libnfsd/nlm.zig:265)); match by name or address, as `Nsm.forget` does.
* **The 0.17.1 allocator workaround** doesn't cover `serveAdmitted`'s slot allocation or UDP handlers (inferred; [server.zig:724](src/libnfsd/server.zig:724)).
* **Ephemeral entries aren't checked against each other:** `serve /srv:rw /srv:ro` keeps the first silently ([daemon.zig:72](src/znfsd/daemon.zig:72)). Run `config.check` over them.
* **Runtime failures exit 2,** a usage error's code ([main.zig:44](src/znfsd/main.zig:44)); `stop now` stops and exits 0; parse errors print the whole usage, not the command's synopsis.
* **Two `serve`s can both claim a stale socket** (inferred; [control.zig:251](src/znfsd/control.zig:251)). `flock` around the check, unlink, and bind.
* **MNT records a mount before making its handle** ([mount.zig:281](src/libnfsd/mount.zig:281)), so a failure keeps the record. SETATTR's sync may answer IO on `ETXTBSY` after applying the change (inferred).
* **Tests and tools:** the interop script leaks `znfsd portmap` (`$!` is a subshell, [run.sh:369](test/interop/run.sh:369)); known.zig's names aren't checked to be cases; no test covers SM_NOTIFY's one-name rule; dead code in [durable.zig](src/znfsd/durable.zig) (`Sync.eventual`, `File.owns`).
* **Docs:** SECURITY.md's mount-scan cap of 4096 holds only for the ID map ([sys.zig:1029](src/libnfsd/sys.zig:1029)); CI pulls `fedora:latest` and `alpine:latest` by tag; zig.sh minisign-checked only Linux's tarballs, though macOS archives are built with macOS's Zig.

## Documentation findings

Found by the documentation audit at `6ade490`; each leaves this list when the docs, the spec, or the code settles it.

* **A settled interoperability finding:** [`export list` with a bad config file](#interoperability-findings) asks which a list shows; [AGENTS.md](AGENTS.md)'s Bad file line now says commands refuse the file, [commands.zig](src/znfsd/commands.zig)'s test "a bad file is refused, by lists and edits, and left alone" and [run.sh](test/interop/run.sh)'s control-socket group check it, and [README.md](README.md) says so, so the finding can leave once confirmed as intended
* **`activity` doesn't mark ephemeral exports:** lists through the daemon mark them `ephemeral`, but `znfsd activity`'s `exports` give only path, client, and options; [AGENTS.md](AGENTS.md) says nothing either way

## To do

* Host-name matching: forward-confirmed reverse DNS, cached and resolved asynchronously, for `host` and `*.domain` clients

## Opening by handle

Built; [AGENTS.md](AGENTS.md) specifies it. What's left:

* **Deferred:** `--run-as` on Linux keeping `CAP_DAC_READ_SEARCH` (an ambient or retained capability), so a server that drops root still finds files by handle
* **Verified on 2026-12-04**, with the commit adding this line, in a Fedora 45 VM (kernel 7.2.11, 3072 MB) as root, exporting `/srv/crash` on its Btrfs root with a Btrfs subvolume and an ext4 loop mount inside: handles from an in-process libnfsd (a scratch harness, MNT and LOOKUP, then GETATTR from a fresh process) resolved after a restart, and after a reboot that changed Btrfs's device numbers (38 to 37, the subvolume's 70 to 66) and the loop device (7:0 to 7:1), all but a file moved to another directory before the reboot (stale, as [AGENTS.md](AGENTS.md)'s `Limit:` says); and the kernel's NFS client (`vers=3,tcp`, over loopback, `--no-portmap`) reread four held files and a held directory after two SIGKILLs and restarts of znfsd with the caches dropped, with a held file renamed on the host, then its parent directory moved, while znfsd was down
* **Unverified:** removable media replugged under another device name (GPT ext4 and HFS+, on Linux and macOS); Linux `hfsplus` (whether its `f_fsid` follows the device number, it supports `name_to_handle_at`, and it reports birth times); XFS's `FS_IOC_GETFSUUID` (ext4 was tried); ZFS and F2FS

## File-system backends

Deferred. File-system calls already pass through one narrow layer, [sys.zig](src/libnfsd/sys.zig) (about 40 operations: stat, safe open, the `*at` calls, directory reading, reads and writes, sync, capacity, and identity switching), which is where a `libnfsd.Fs` interface would go, letting embedders serve synthesized file systems (in memory for tests, SQLite or object stores, generated content, overlays). `std.Io` isn't the place: libnfsd uses it only for networking, waiting, and concurrency, and its file model lacks owners, modes, inodes, links, devices, and file-system IDs.

* The backend supplies file identity (file-system ID, inode, generation) and resolves handles; the path cache and the no-links `*at` rules become the local backend's own.
* Calls take the caller's credentials: the local backend acts as the caller, a virtual one checks access its own way.
* NFS's procedures, MOUNT's root lookup, and NLM's handle lookup move behind the interface; RPC, protocol logic, locking, maps, and squashing stay as they are.
* An in-memory backend comes with it, to prove the interface and speed up tests.

## Web admin

Deferred. znfsd has no web server; [activity.zig](src/znfsd/activity.zig) feeds on libnfsd's observer hook, and `znfsd activity` returns its snapshot over the control socket. A web admin (users and passwords, changes from the web, perhaps TLS) would be a separate process, so HTTP parsing, password checks, and sessions never run in the NFS daemon, possibly as root: it reads `activity` through the control socket, and makes changes as the CLI's commands over it, never reimplementing them.

The template is the web console of zsmbd, a sibling SMB server built on the same rules:

* **Process:** `znfsd web [ADDR:]PORT`, a process of its own in the foreground until SIGINT or SIGTERM; a bare port is `127.0.0.1`; no default port and no TLS; with no daemon answering, it lists the config file and shows no activity
* **Sign-in:** each run makes a random 32-byte token and prints a link, `http://ADDR/#token=TOKEN`, as Jupyter does; the fragment keeps the token out of request logs; the page trades it for a session cookie (HttpOnly, SameSite=Strict, 12 hours, extended on use); the token and sessions end with the process
* **Changes:** every POST, PUT, and DELETE must send a custom header (`X-Znfsd: 1`), so a cross-site form can't make one; no CORS; a loopback console answers only to loopback `Host` names, against DNS rebinding
* **Everything through the control socket:** exports, groups, maps, mounts, locks, and activity, as the CLI's commands; ephemeral entries shown but refused change (409), their controls disabled
* **Limit:** whoever holds the token is the administrator, with no per-person accounts or roles, which a console reachable only by the daemon's user doesn't need; admin users and passwords stay deferred, in [AGENTS.md](AGENTS.md)
* **Page:** the [embedded web app pattern](https://github.com/idiomatic/zmachine/blob/main/WEBAPP.common.md): one embedded page, no build step or framework, working at phone width

## Documentation

With each change, update [AGENTS.md](AGENTS.md), [README.md](README.md), this file, [ARCHITECTURE.md](ARCHITECTURE.md), and [CHANGELOG.md](CHANGELOG.md). Copy each external specification the code relies on into [docs/specifications/](docs/specifications/README.md) and index it there.
