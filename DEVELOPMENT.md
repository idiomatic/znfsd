# Development

How to work on znfsd, for contributors and agents: building and testing, the routine reviews and their findings, and plans not yet built. [docs/reference.md](docs/reference.md) specifies what znfsd does, and [AGENTS.md](AGENTS.md) maps the docs for agents; [README.md](README.md) explains it for users, and [ARCHITECTURE.md](ARCHITECTURE.md) describes the mechanisms.

Everything [docs/reference.md](docs/reference.md) specifies is built. znfsd took its present design (one daemon user, UID lists, exports on the command line, nothing stored) at `60fb088`, on 2026-12-08; results from earlier commits below are marked *before `60fb088`*, and were of a root-run server with locking.

## Building

* **Zig:** 0.17.1 or later, as [build.zig.zon](build.zig.zon)'s `minimum_zig_version` and CI's pin say ([AGENTS.md](AGENTS.md) gives why)
* **Host:** Linux or macOS
* **Dependencies:** none outside the project

Build an optimized binary:

```sh
zig build -Doptimize=ReleaseSafe
```

The binary is `zig-out/bin/znfsd`.

Cross-compile static Linux binaries for test machines:

```sh
zig build -Dtarget=aarch64-linux-musl \
  -Doptimize=ReleaseSafe --prefix var/linux
```

## Layout

| Path | Contents |
| --- | --- |
| [src/libnfsd/](src/libnfsd) | Embeddable server: RPC, XDR, NFS v3, MOUNT, portmapper, export rules with UID lists, and limits; file-system calls in [sys.zig](src/libnfsd/sys.zig), fuzz targets in [fuzz.zig](src/libnfsd/fuzz.zig); [guide](src/libnfsd/README.md) |
| [src/bench/](src/bench/root.zig) | `znfsd bench`: times a client against a mounted export, from any server ([reference](docs/reference.md#bench)); std alone |
| [src/znfsd/](src/znfsd) | CLI daemon: arguments ([cli.zig](src/znfsd/cli.zig)), `serve`'s exports ([arguments.zig](src/znfsd/arguments.zig)), the daemon ([daemon.zig](src/znfsd/daemon.zig)), and `znfsd portmap` ([portmapper.zig](src/znfsd/portmapper.zig)) |
| [src/znfsd/usage.txt](src/znfsd/usage.txt) | `help`'s text, identical to [docs/reference.md](docs/reference.md)'s Usage block, as [layering.zig](src/layering.zig) checks |
| [src/layering.zig](src/layering.zig) | The test holding modules to [ARCHITECTURE.md](ARCHITECTURE.md#module-dependencies)'s dependency list, and [usage.txt](src/znfsd/usage.txt) to [docs/reference.md](docs/reference.md)'s Usage block |
| [test/torture/](test/torture/README.md) | `znfst`, the protocol test client, and its suites |
| [test/process/](test/process/README.md) | The process tests: the built `znfsd` run unprivileged as processes of its own |
| [test/interop/](test/interop/README.md) | `interop`, the interoperability tests: Linux's NFS client and `znfst` against a running, unprivileged znfsd |
| [tools/perf/](tools/perf/README.md) | `perf-server` and `perf-client`, the [performance baseline](#performance)'s guest tools |
| [tools/guest.zig](tools/guest.zig) | What the guest tools share: commands with timeouts, timing, the Fedora guests' network fix, and the test user, with dropping to it |
| [.github/](.github/workflows/ci.yml) | CI ([ci.yml](.github/workflows/ci.yml)), Zig pinned by SHA-256 ([zig.sh](.github/zig.sh)), and release archives ([dist.sh](.github/dist.sh)) |
| [docs/specifications/](docs/specifications/README.md) | Copies of the external specifications, indexed in its [README.md](docs/specifications/README.md) |

## Testing

```sh
zig build                 # zig-out/bin/znfsd
zig build test            # unit, loopback, process tests
zig build process         # the process tests alone
zig build process-build   # zig-out/bin/process-test
zig build test -Dtest-filter=NAME   # tests naming NAME
zig build check           # type-check every host target
zig build torture         # zig-out/bin/znfst
zig-out/bin/znfst --server zig-out/bin/znfsd
zig build interop         # zig-out/bin/interop
sudo zig-out/bin/interop  # Linux only
zig build perf            # perf-server and perf-client
zig build run -- help     # znfsd with arguments
zig fmt build.zig src test tools
```

`zig build check` compiles libnfsd, bench, znfsd, `znfst`, their tests, the process tests, and the guest tools for `aarch64-macos`, `x86_64-macos`, and Linux with musl and glibc on `aarch64` and `x86_64`, emitting nothing, so code for another OS breaks here first; it takes under two minutes from cold caches on an M2, seconds after a change. Windows and Android aren't hosts, so it skips them.

## Fuzzing

Every parser of untrusted input has a target in [fuzz.zig](src/libnfsd/fuzz.zig), but bench's, in [root.zig](src/bench/root.zig), listed with its bounds in [SECURITY.md](SECURITY.md#parsers-of-untrusted-input):

| Target | Feeds |
| --- | --- |
| `fuzz record marking` | `rpc.record.read`: fragments of any length against a random record limit |
| `fuzz connection` | `server.serveConnection`: records over a socket pair, split into fragments at random, some lying about their lengths or cut short, from peers whose addresses vary, with a small pool so calls wait on each other; once a connection closes, its pool must hold nothing |
| `fuzz dispatch` | `server.dispatch` over TCP and UDP, every program and version over a scratch export, its rule's client (mostly the caller's address; else a range, `*`, or IPv6) and options (`writers`, `readers`, `setid`, `insecure`) varying per input, at times with a second rule, for `dir` nested (or a missing root, `art` or `art/dir`, in or past its place) or for the export with another client; up to eight calls an input, from the caller's reserved port mostly, else an unreserved one, IPv4-mapped, another host, IPv6, or an adopted connection's unspecified address, raw or built from parts: NFS arguments mostly shaped as each procedure takes them (attributes to set with set-ID modes among them), MNT and UMNT paths in, through links in, and outside the export, some past ASCII, handles from earlier replies (at times with bytes changed) or forged to name a file outside the export, likely names, numbers, and bytes. No reply may hold the outside file's name or contents, nor answer a forged handle `NFS3_OK`; an `OK` reply must be one the rules give, as the harness works them out apart from `exports.Table`, `nfs.classOf`, and `Options`, with its own table of each procedure's class (MNT's handle only in an export admitting the caller's address and source port, an NFS procedure only on a handle in one admitting the caller's UID for its class, each handle a reply holds only in one admitting the caller as a reader); and with no rule giving `setid`, no file in the export may end with set-UID or set-GID; no call may leave a descriptor open, as CREATE, MKDIR, SYMLINK, MKNOD, and RENAME did when cut off after their directory and name (found by audit on 2026-12-18, fixed in the same commit as this check); a missing nested root must stay missing; and MNT and UMNT may look nothing up (`sys.parents_opened`) of a path in no export whose rule takes the caller's address (and, for MNT, its source port), by components compared as the harness works them out apart from `exports.Table.mayHold` |
| `fuzz replies` | `rpc.decodeReply`, as the portmapper client reads replies, at times with the awaited XID and a SUCCESS header, then GETPORT's and SET's results |
| `fuzz: bench's server lines` | `bench.relay`: any bytes as `znfsd-bench.txt`; every line out must be a `server-` line of printable ASCII, at most 32 of them |

* **Failure:** an input fails on a panic, a leak, or an error log.
* **Own `Io`:** `fuzz connection` and `fuzz dispatch` serve on an `Io` of their own, allocating from `c_allocator`, as `Io.Threaded` frees a task just after waking its awaiter, which `testing.io`'s tasks would show as a leak.
* **Fixed inputs:** `zig build test` replays 300 pseudorandom inputs per target; to search, name one target: `zig build test --fuzz=1M -Doptimize=ReleaseSafe -Dtest-filter="fuzz dispatch"`.
* **CI:** every target in turn, as root on Fedora, ReleaseSafe: `--fuzz=100K` on each push, `20M` weekly (stopped at 5 hours), keeping `.zig-cache/f` (the corpus and the input in progress) and the log as an artifact when one fails.
* **Linux:** run `fuzz dispatch` and `fuzz connection` there too (a throwaway VM), where `openat2`, `fchmodat2`, and, given `CAP_DAC_READ_SEARCH`, `open_by_handle_at` come into play.
* **Smith's values:** Smith replays inputs eight bytes per value and maps out-of-range values to the minimum, so the harness draws whole `u64`s and reduces them itself, zero (exhausted input) meaning the common choice.

### Campaigns

* **Rounds:** run each target in rounds (`--fuzz=300K` for `fuzz dispatch` and `fuzz connection`, `5M` or `2M` for the rest) until its time is spent, each with a `--cache-dir` of its own under `var/`, so rounds grow one corpus and a failing round's `f/crash` (the failing input, as Smith's values) can be kept.
* **Failures:** a failing input ends a `--fuzz` run early with exit status 0, printing `terminated with signal` or `exited with code` and `input saved`; so a round failed if its output says so or it ran fewer inputs than its chunk (the 2026-12-08 campaign's driver read only the status, but its rounds all ran in full).
* **Linux VM:** `zig build --fuzz` can't compile in a 1 GB Linux container (killed out of memory, even with `-j1`), so on Linux run it as root in a Fedora VM of 4096 MB (`--provision cloud-init`, `setenforce 0`, Zig from [.github/zig.sh](.github/zig.sh)'s pinned tarball, and `HOME` set under `systemd-run`).
* **Replaying:** a saved input replays through a scratch test feeding it to the target's function as `Smith{ .in = bytes }`; a failure that depends on timing between tasks may not replay. `testing.allocator`'s leak report then names the size, and an allocation of `std.Io`'s own (a task's closure) points at the harness rather than libnfsd.

### Campaign of 2026-12-21

libnfsd and znfsd as at `dcba740`, with `fuzz dispatch` strengthened first ([Fuzzing](#fuzzing): missing nested roots, MNT and UMNT looking nothing up outside admitting exports, and paths past ASCII), ReleaseSafe, each corpus seeded from the 2026-12-14 campaign's. Old inputs still decode, as any bytes are Smith values, but `fuzz dispatch`'s choices shift after the draws added (the nested root's, and MNT's paths); its first round reached 22.9% coverage on macOS, past the last campaign's plateau. macOS 27.3 on the host (an M2, unprivileged, APFS, kept awake by `caffeinate -i`, beside another agent's interop VMs), and Linux 7.2.11 as root in a Fedora 45 VM (4 vCPUs, 4096 MB, btrfs, SELinux permissive), two targets at once on each. Times are wall-clock, the guest's running slow under load.

| Target | macOS inputs | macOS time | macOS coverage | Linux inputs | Linux time | Linux coverage |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `fuzz dispatch` | 1.82M | 1.2 h | 23.1% | 2.13M | 1.2 h | 22.9% |
| `fuzz connection` | 26.6M | 1.0 h | 10.4% | 12.7M | 1.0 h | 10.1% |
| `fuzz record marking` | 565M | 1.0 h | 2.4% | 515M | 1.0 h | 2.4% |
| `fuzz replies` | 885M | 1.0 h | 0.7% | 815M | 1.0 h | 0.6% |

* **Result:** nothing in libnfsd failed. Three failures were the harness's own, fixed before the macOS `fuzz dispatch` run above (which started again from the same corpus): its missing-root check looked through a directory a client had set to mode 0 (SETATTR of the export root, one call), so `lstat` answered EACCES rather than ENOENT; it now makes the tree searchable first. All three saved inputs replay to that panic without the fix and pass with it. As root, Linux's run read past the mode, so its run, at the harness before the fix, stands.
* **Before the fix:** macOS `fuzz dispatch` ran 0.45M inputs, failing only as above.
* **Harness proven:** with bugs planted one at a time, `fuzz dispatch` failed: RENAME checking only a missing root's own place (`takesRootsPlace` for `takesRootsPath`), within 300K inputs (at 231K); UMNT respelling every path, and export components past ASCII compared loosely (`mayNameSame` in `mayBegin`), within its 300 fixed inputs.
* **Coverage:** `fuzz dispatch`'s grew slowly to the end on macOS (23.02% to 23.11% over six rounds, flat in the last); the others plateaued in their first round.
* **Unchecked:** `serveUdp`'s receive loop and `portmap.Client.call`'s filter, neither fuzzed; `fuzz dispatch` on Linux without `CAP_DAC_READ_SEARCH`; the owner override's and SETATTR's changes through the file itself, without an oracle for which file changed; the forged-handle proof not repeated; `local.isLocal` against real addresses (`fuzz connection` reaches it over a socket pair, with no oracle; `fuzz dispatch` marks peers local itself); and whether a lookup outside admitting exports is refused by the most specific rule (the check, like `mayHold`, takes any rule covering the caller).

### Campaign of 2026-12-14

At `5200786`'s fuzz targets (`fuzz dispatch` strengthened, [Fuzzing](#fuzzing)), libnfsd and znfsd as at `53b412e`, ReleaseSafe, each corpus seeded from the 2026-12-08 campaign's; `fuzz connection` and `fuzz replies` ran at the same targets before the rebase onto `53b412e`, which changed no code they reach. macOS 27.2 on the host (an M2, unprivileged, APFS, kept awake by `caffeinate -i`, beside other agents' work), and Linux 7.2.11 as root in a Fedora 45 VM (4 vCPUs, 4096 MB, btrfs), two targets at once on each. Times are wall-clock: the host's, and the guest's, which ran slow under load (64 minutes in 95 of the host's), so Linux's understate the time spent.

| Target | macOS inputs | macOS time | macOS coverage | Linux inputs | Linux time | Linux coverage |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `fuzz dispatch` | 0.91M | 1.2 h | 22.5% | 0.91M | 1.0 h | 21.5% |
| `fuzz connection` | 17.8M | 1.0 h | 9.9% | 8.5M | 1.0 h | 9.7% |
| `fuzz record marking` | 640M | 1.0 h | 2.4% | 535M | 1.0 h | 2.4% |
| `fuzz replies` | 758M | 1.0 h | 0.7% | 722M | 1.0 h | 0.9% |

* **Result:** nothing in libnfsd failed. One failure was the harness's own, fixed before the runs above: on macOS, `fuzz dispatch`'s set-ID check couldn't open an export root a client had set to mode 0 (as root, Linux's run read past the mode). Its last failing input replayed to that error, and passes since the fix; the four before it (the driver then kept only the last) are inferred to be the same, as the fixed target then ran 0.91M inputs from the same corpus without failing.
* **Harness proven:** with bugs planted one at a time, `fuzz dispatch` failed: a rule's source-port check skipped, and writers' class admitting any UID, within its 300 fixed inputs; a nested export's rule skipped in LOOKUP and READDIRPLUS, and set-ID bits kept without `setid`, within 300K inputs each.
* **Before the runs above:** `fuzz dispatch` ran 0.35M inputs on macOS and 0.91M on Linux at earlier versions of the strengthened target, failing only on the harness's own bug.
* **Coverage:** every target's plateaued in its first round or two, but `fuzz replies`' on Linux, which grew from 57 to 80 blocks after 330 rounds.
* **Unchecked:** `serveUdp`'s receive loop, and `portmap.Client.call`'s (its address and XID filter; `fuzz replies` covers `rpc.decodeReply` and the results), neither fuzzed; `fuzz dispatch` on Linux without `CAP_DAC_READ_SEARCH`; the owner override's and SETATTR's changes through the file itself, reached but without an oracle for which file changed; and the forged-handle proof (2026-12-08's) not repeated, its check unchanged.

### Campaign of 2026-12-08

*Before `60fb088`:* at `2569968`'s fuzz targets, libnfsd and znfsd as at `63c84d0`, ReleaseSafe; macOS 27.2 on the host (an M2, unprivileged, APFS, under other agents' load), and Linux 7.2.11 as root in a Fedora 45 VM (4 vCPUs, 4096 MB, btrfs). Times are wall-clock: the guest's clock, which stood still while the Mac slept, and the host's, which didn't. The Mac slept until 18:23 UTC, waking for seconds every few minutes, so the macOS `fuzz dispatch` (its first 2.5 h), `fuzz connection`, and `fuzz record marking` runs fuzzed far less than their times show (`fuzz connection` made 26 of its 35 rounds in its first 13 minutes). Coverage is of the test binary's instrumented code, much of which a target can't reach.

| Target | macOS inputs | macOS time | macOS coverage | Linux inputs | Linux time | Linux coverage |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `fuzz dispatch` | 2.4M | 3.5 h | 20.9% | 7.0M | 2.1 h | 21.9% |
| `fuzz connection` | 10.6M | 1.7 h | 9.8% | 15.7M | 1.5 h | 9.6% |
| `fuzz record marking` | 30M | 1.1 h | 0.5% | 330M | 0.8 h | 2.4% |
| `fuzz replies` | 655M | 0.8 h | 0.7% | 535M | 0.8 h | 0.6% |

* **Result:** no target failed. `fuzz dispatch`'s forged handles were proven first: with `Files.resolve`'s and `find`'s export checks removed, it reported the escape within 30,000 inputs.
* **Unchecked:** `serveUdp`'s receive loop (`fuzz dispatch` covers what it passes on); `fuzz dispatch` on Linux without `CAP_DAC_READ_SEARCH`; and coverage plateaued within minutes for every target but `fuzz dispatch`, whose coverage still grew in its last rounds on both systems.

## Test tiers

1. **`zig build test`**, no root: unit tests; loopback tests running libnfsd in-process on ephemeral ports against an in-project RPC client; the fuzz targets' fixed inputs; [znfst](test/torture/README.md)'s self-tests (every case against libnfsd in-process); and the [process tests](test/process/README.md).
2. **Protocol tests:** [znfst](test/torture/README.md) against a znfsd of its own, unprivileged on loopback (`zig-out/bin/znfst --server zig-out/bin/znfsd`, adding `--slow` for the record timeout), sending what a kernel client wouldn't; `--target` with `--profile linux` judges Linux's kernel nfsd for comparison.
3. **Unprivileged daemon with kernel clients:** `znfsd serve` on the host as yourself, by the user (agents use VMs, as [AGENTS.md](AGENTS.md) says). Every `rpcbind` tried (macOS 27.2; Alpine, Ubuntu, and Fedora) accepts registrations from non-root over loopback, and macOS's on-demand `rpcbind` starts when any user connects to `/var/run/portmap.socket`. Without a portmapper, use `--no-portmap` and mount with explicit ports ([docs/guide.md](docs/guide.md#several-instances)). Clients mount with local locks (`nolock`, `locallocks`, `-o nolock`); macOS clients also with `resvport`, or their rules `insecure`.
4. **Full stack, isolated:** znfsd in a VM or container, kernel clients in terrarium VMs ([below](#vms-and-containers)): Connectathon from Linux and macOS clients, handles across a restart, and a Windows smoke test.

**CI** ([ci.yml](.github/workflows/ci.yml)) runs tiers 1 and 2 on Fedora and Alpine, x86_64 and aarch64, as root in privileged containers (the process tests' root cases included), and on macOS unprivileged; then [`interop`](test/interop/README.md) on Linux: the kernel's NFS client, with `nolock`, against an unprivileged znfsd with UID lists in a network namespace of its own with `znfsd portmap`, and znfst against both a znfsd of its own and the running server. That's the share of tier 4 one Linux machine can do; macOS and Windows clients and Connectathon stay manual.

### Linux containers on a Mac

Apple's `container` (after `container system start`) runs static `aarch64-linux-musl` builds in 1 GB, with no NFS client in its kernel (6.18, `CONFIG_NFS_FS` unset, no modules; checked 2026-12-04), so `interop`'s kernel groups skip there and run only in CI's VMs or a terrarium Linux VM.

* **Process tests:** `zig build -Dtarget=aarch64-linux-musl --prefix DIR install process-build`, then `container run --rm --memory 1g --cap-add ALL -v DIR/bin:/t -e ZNFSD=/t/znfsd -e ZNFSD_PROCESS_ROOT=1 alpine:latest /t/process-test` as root, root cases included, and with `-u 65534:65534` as a user, where they skip. Set `ZNFSD_PROCESS_ROOT=1` only in such a throwaway container, never on the Mac. For glibc's NSS name lookups, build `-Dtarget=aarch64-linux-gnu` and run the same in `fedora:latest`.
* **libnfsd's tests:** `zig test src/libnfsd/root.zig -target aarch64-linux-musl -mcpu apple_m1 -lc --test-no-exec -femit-bin=DIR/libnfsd-test`, then `container run --rm --memory 1g -v DIR:/t alpine:latest /t/libnfsd-test`, as root (which has `CAP_DAC_READ_SEARCH`) and with `-u 65534:65534 -w /tmp` (as 65534 they make temporary directories in the working directory, so can't in `/`); `openat2`, `fchmodat2`, and `open_by_handle_at` come into play. As 65534 holding `CAP_DAC_READ_SEARCH` alone, as systemd's unit grants it: `container run --rm --memory 1g --cap-add ALL -v DIR:/t alpine:latest sh -c 'apk add -q setpriv && cd /tmp && exec setpriv --reuid=65534 --regid=65534 --clear-groups --inh-caps=-all,+dac_read_search --ambient-caps=+dac_read_search /t/libnfsd-test'`.
* **znfst:** `zig build -Dtarget=aarch64-linux-musl --prefix DIR torture install`, then `container run --rm --memory 1g -u 65534:65534 -v DIR/bin:/t alpine:latest sh -c 'cd /tmp && /t/znfst --server /t/znfsd'`, where inode reuse shows. Its self-tests build with `zig test -target aarch64-linux-musl -mcpu apple_m1 --test-no-exec -femit-bin=DIR/bin/torture-test --dep wire=libnfsd --dep libnfsd -Mroot=test/torture/selftest.zig -lc -Mlibnfsd=src/libnfsd/root.zig`.
* **`interop`:** as its [README.md](test/interop/README.md) says.
* **A portmapper:** Alpine has no `rpcbind`, so a `serve` there needs `znfsd portmap &` started first, as root (it runs as `nobody` once bound).

### VMs and containers

* **Reachability:** a container binds every port and is reachable from the host and every VM on `192.168.64.0/24`, but VMs' NAT addresses (`192.168.65.0/24`) couldn't reach it (as of 2026-11-25), and terrarium VMs can't reach each other on NAT. So the server runs in a VM on the named network `znfsd` (`terrarium network znfsd --subnet 192.168.213.0/24 --reserve ROLE=IP`, then `start --network znfsd:ROLE`), whose roles are `server` (.10), `fedora` (.20), `mac` (.30), and `win` (.40); the Mac is its `.1`.
* **Addresses:** Alpine guests may get a default route via their own named-network address; delete it for internet access. A VM with only a `169.254.x` address isn't getting DHCP; give it a static address on `192.168.64.0/24` with gateway `192.168.64.1` and DNS `1.1.1.1`.
* **Linux server:** in a Fedora 45 VM, run znfsd as a user under [docs/guide.md](docs/guide.md#systemd)'s unit (`User=perf`; a drop-in with an empty `AmbientCapabilities=` takes the capability away) or `systemd-run` (`-p User=perf`, adding `-p AmbientCapabilities=CAP_DAC_READ_SEARCH` to find files by handle), with Fedora's `rpcbind`; the server layer lacks `tcpdump` (`dnf install tcpdump`, with `nameserver 1.1.1.1` in `/etc/resolv.conf`); and read its log with `journalctl -u UNIT` (its SELinux refuses `-p StandardError=append:FILE`, the unit failing with status 222/STDERR). With `znfsd portmap` in `rpcbind`'s place (`systemctl stop rpcbind.socket rpcbind` first), query it with `rpcinfo -p 127.0.0.1`, as a bare `rpcinfo -p` tries `rpcbind`'s Unix socket and is refused.
* **Prepared layers:** `znfsd-fedora45-server` (an old build at `/usr/local/bin/znfsd`; install the one under test), `znfsd-fedora45-client` (`perf-client prep` and `user`, booted `selinux=0`, named `fedora`, cthon04 built in `/root/cthon04`), and `znfsd-windows11-nfs` (Client for NFS enabled). Save newly prepared clients as new layers rather than changing shared ones.
* **Clocks:** VMs' clocks can differ by minutes (about 2,277 s between two Fedora clients on 2026-12-08).
* **Debugging:** `tcpdump -vv` on the server shows NFS statuses and RPC failures; Debug builds log every RPC call (`debug(libnfsd)`), which shows what a client sent.
* **Clients:** test against each supported one, macOS 15.8+, Linux 6.12+, and Windows 10+. Boot install media from `~/Developer/Images` read-only, and run VMs without audio, at 4096 MB or less.

### Connectathon

* **Linux client:** clone `git://git.linux-nfs.org/projects/steved/cthon04.git` on a client with `gcc`, `make`, `libtirpc-devel`, `nfs-utils`, and `time` (general needs `/usr/bin/time`), build with `make`, then run `./server SUITE -o vers=3,proto=tcp,nolock -p EXPORT -m MOUNTPOINT SERVER` as root once per SUITE (`-b`, `-g`, `-s`, `-l`), with root's UID (0) and the test user's among the export's `writers`: the script keeps only the last selector it's given, so `-b -g -s` runs special alone. With local locks, the lock suite's tests, all on one client, pass locally (13.1, mmap of a locked file, warns), checking no network locking. It unmounts when it passes, so remount before the user's runs.
* **As a user:** run each suite as one, to cover a caller who isn't root: `cd SUITE && NFSTESTDIR=MOUNTPOINT/DIR ./runtests -t`. Copy the tree for the user with `cp -a`, as newer timestamps make a suite rebuild, which fails under `dash`.
* **Reading results:** on 2026-12-08 the script's own `bash` (Fedora 45's 5.3.15) crashed with SIGSEGV after "All tests completed" (`procsub_clear` in `termsig_handler`), exiting 139 and leaving the mount, though every suite passed (not seen on 2026-12-14); read the log's summaries, not the exit status. General's summary reads 0.0 s throughout, as its compiles take 0.1–0.4 s; its `.time` files on the mount show them.
* **Images:** Fedora's Cloud Base Generic image (`terrarium start --provision cloud-init`) serves as client and server; Ubuntu's desktop ISO as a client with `--provision cloud-init --tweak ubuntu-no-welcome` (its live session needs `pkg-config` too).
* **macOS client:** it lacks developer tools, so build on the host: in `tests.init.sh`'s MacOSX case, add `-DSTDARG` and `-std=gnu89` with clang's newer errors downgraded (`-Wno-error=` for `implicit-function-declaration`, `implicit-int`, `int-conversion`, `incompatible-function-pointer-types`, `incompatible-pointer-types`, and `return-type`), then `make FSTYPE=nfs OS=MacOSX` (`tools/` fails to build and isn't needed, and stops the build before `lock/`, so then `make` in `lock/`), and send the built tree to the VM as a tarball. In the VM, mount as the user with `mount_nfs -o vers=3,tcp,locallocks`, the export `insecure`, as `resvport` needs root, run basic and lock with `NFSTESTDIR=DIR ./runtests -t`, and special by copying its built directory into its test directory and running `sh runtests` there, with no `tests.init` in the directory above, or it rebuilds, which raises the developer-tools install dialog. General compiles code on the mount, so it needs the developer tools in the VM.
* **Long names:** Linux and macOS clients refuse names past 255 bytes themselves, from PATHCONF, so they never send znfsd one; the loopback tests and znfst cover NAMETOOLONG.

### macOS clients

* **Network-volume prompt:** macOS asks before an app reads a network volume; the first `exec` reading one blocks on a "terrarium-helper would like to access files on a network volume" prompt, and clicking Allow in a screenshot lets every later `exec` through (2026-12-14, macOS 27.2). Where a process can't be asked, its reads block, then fail with "Operation not permitted"; then run tests from Terminal in the VM's GUI (`exec` of `open -a Terminal SCRIPT` runs one there), allowing its prompt once, and write results to a local file for `exec` to read.
* **Admin prompt:** `sudo` editing a protected file (`/etc/auto_master`, `/etc/nfs.conf`) from `exec` raises "terrarium-helper would like to administer your computer", once per `exec`, which blocks until it's answered; click Allow (at 698,346 on a 1280×800 screen) while the `exec` runs, from the same Code Mode script, as a later script finds the `exec` timed out and killed.
* **`/net`:** commented out in macOS 27.2's `/etc/auto_master`; uncomment it, add `locallocks` (and `resvport`, unless the rule is `insecure`) to its options, and run `sudo automount -vc`. Its first read raises the network-volume prompt above.
* **Capturing:** the Fedora server's SELinux keeps `tcpdump -w` from writing a file anywhere (`netutils_t`), so run `tcpdump -l -n -tt -x` under `systemd-run`, read it from `journalctl -o cat`, and decode the RPC headers (program, version, procedure, GETPORT's arguments, MNT's path, accept status) on the host.
* **Tools:** the VM has no Python without developer tools, so build test programs on the host.

### Handles across a restart

From a Linux client, hold files open (`perf-client` or `exec 3<FILE`), restart `serve`, and read them again; with `CAP_DAC_READ_SEARCH` granted, also rename a held file on the server while znfsd is down, which only the kernel's lookup by handle finds. See [Opening by handle](#opening-by-handle) for what's verified.

### Windows clients

* **Client for NFS:** `Enable-WindowsOptionalFeature -Online -FeatureName ServicesForNFS-ClientOnly,ClientForNFS-Infrastructure -All` (Pro or better; no restart), which the `windows11` layer lacks.
* **Mounting:** `mount -o anon,nolock`; anon sends UID and GID 4294967294 unless `AnonymousUid` and `AnonymousGid` are set ([docs/guide.md](docs/guide.md#mounting)), so list the UID it sends. Its `umount` returns before it sends UMNT, a few seconds later. `-o anon` with the default IDs leaves every file read-only to Windows (a `Limit:` in [docs/reference.md](docs/reference.md)).
* **Registry:** `reg add HKLM\SOFTWARE\Microsoft\ClientForNFS\CurrentVersion\Default /v AnonymousUid /t REG_DWORD /d UID /f`, the same for `AnonymousGid`, then `nfsadmin client stop` and `nfsadmin client start`; `mount` with no arguments shows the `UID=` and `GID=` a mount sends.
* **Ports:** it calls the portmapper, MOUNT, and NFS from reserved ports (`UseReservedPorts` is 1 in that key), over TCP; check with `tcpdump` on the server.
* **Quirks:** it also tries SMB (port 445) on the server when mounting, harmlessly. `windows11-quiet`'s clock ran 8 hours ahead (inferred: Pacific time read from a UTC clock), and `znfsd-windows11-nfs`'s 8 h 38 min on 2026-12-08, so copies carry future modification times. Its connections end with resets, each logged as `tcp read: ...: ConnectionResetByPeer`, harmlessly. It writes back lazily, so changes reach the server a while after a command returns.

### Interoperability at `dcba740`

On 2026-12-21, covering what changed since `4e0a2f7`: the host's own addresses left out of `*`, nested export roots kept from being made by clients, UMNT by address, the open-writers warning for zero-length prefixes, and MOUNT version 1's UMNT. Nothing failed; no findings.

* **Server:** `znfsd-fedora45-server` (Fedora 45, kernel 7.2.11, 2048 MB, SELinux enforcing, .10), znfsd `-Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe` at `dcba740` under [docs/guide.md](docs/guide.md#systemd)'s unit as `perf` (UID 501, the exports' owner) with `AmbientCapabilities=CAP_DAC_READ_SEARCH` (`CapEff` 0, `CapPrm` and `CapAmb` 0x4), Fedora's `rpcbind`; `hal` UID 502 on both Linux VMs; exports on its Btrfs root: `/srv/share:writers=0+perf,readers=hal:192.168.213.0/24`, nested `/srv/share/a/b:writers=0+perf:192.168.213.20`, `/srv/private` (defaults, `*`), `/srv/open:writers=perf:0.0.0.0/0`, `/srv/macins:writers=perf,insecure:192.168.213.30`, `/srv/macres:writers=perf+0:192.168.213.30`, and `/srv/win:writers=perf:192.168.213.40`
* **Start:** each rule logged with names beside UIDs; after `/srv/private`'s, `warning: /srv/private: every host but this one may write as a writer's UID; give its clients as CIDRs or addresses`, and after `/srv/open`'s, the same with `every IPv4 host, this one included,`, as [docs/reference.md](docs/reference.md)'s Open writers line gives; NFS and MOUNT versions 1–3 registered for TCP alone
* **The host's own addresses:** on the server, `mount` of `/srv/private` (`*`) through 192.168.213.10 and through 127.0.0.1 answered "access denied by server", and of `/srv/open` (`0.0.0.0/0`) through 192.168.213.10 mounted and wrote; its `showmount -e` through 192.168.213.10 listed `/srv/share` (a CIDR holding that address) and `/srv/open`, not `/srv/private`
* **Linux** (`znfsd-fedora45-client`, 2048 MB, .20, `selinux=0`): `vers=3,nolock` (`local_lock=all`, `rsize` 1 MiB, `wsize` 64 KiB); root and `perf` created, renamed, and linked; `hal` (a reader by name) read but couldn't write or remove; UID 4322 got "Permission denied" for `ls`, `cat`, and `touch`
* **Missing nested root:** with `/srv/share/a/b` removed on the host, `mkdir`, `touch`, `ln -s`, `mkfifo`, and `mv -T` of a directory and of a file onto `a/b` answered "Permission denied", and MNT of it "No such file or directory"; with `a` removed too, `mv -T` of a directory holding `b`, and of an empty one, onto `a` were refused, `mkdir a` made it, and `mkdir a/b` was refused; once the host made `a/b`, it mounted, read, and wrote; `mv` of `a` and onto `a`, and `rm -rf a`, were refused at the root, `rm -rf` emptying `a/b` under its own rule, where root is a writer
* **Connectathon, Linux:** as root, basic (9/9), general, special, and lock with local locks (parent 49/49 with one warning, 13.1; child 64/64), each run separately; as `perf` with `runtests -t`, the same
* **Handles, Linux:** a file held open and its holder's working directory (`exec 3<` under `systemd-run`) read after `serve` stopped, the file and then its directory renamed on the host, caches dropped on both sides, and `serve` started; not rerun without the capability
* **Mount records:** Linux's `umount` dropped its record from `showmount -a`; records start empty after a restart, as they're in memory
* **`interop`:** `INTEROP_REQUIRE_KERNEL=1` in the Linux client: 15 passed, 0 failed (znfst against its own server 102 passed, 1 skipped; against the running one 98 passed, 5 skipped)
* **macOS 27.2** (`macos-27.2-quiet`, 4096 MB, .30, user UID 501): `sudo mount_nfs -o vers=3,tcp,locallocks,resvport` mounted `/srv/macres`; without `resvport` it was refused ("Permission denied") as the user and as root; as the user, the `insecure` rule mounted (`nfsstat -m`: `noresvport`); create, `mkdir`, `cp`, `mv`, symbolic and hard links, `chmod`, `touch -t`, 64 MiB `dd` (199 MB/s), and `rm` worked on both; Connectathon as the user on the `insecure` mount: basic 9/9, special, and lock with `locallocks` (parent 44/44 with one warning, 1.9; child 62/62 with two, 2.9 and 6.5, as at `4e0a2f7`)
* **`showmount`, macOS:** `-e` listed the five exports admitting the Mac, by version 1; `-a` listed both mounts, and each `umount` dropped its own, the user's unprivileged one included (its source port unobserved; inferred unreserved)
* **`/net`, macOS:** with `locallocks,resvport` added to `/etc/auto_master`'s `/net` line and `automount -vc`, `ls /net/192.168.213.10/srv/` listed the exports, and both `/srv/macres` and `/srv/macins` mounted (`resvport,locallocks`) and were written and read; `umount` of each emptied `showmount -a`
* **Windows 11** (`znfsd-windows11-nfs`, 4096 MB, .40): with `AnonymousUid` and `AnonymousGid` 501, `mount -o anon,nolock` showed `UID=501, GID=501` and `rsize=1048576, wsize=1048576`; created, appended to an existing file, renamed, `mkdir`, `copy`, then `del` and `rmdir`, each seen on the server; its clock matched the server's this time
* **Server log:** nothing past the start lines but one `Idle` close (a lazily unmounted Linux mount) and Windows' `ConnectionResetByPeer` warnings
* **Not run:** STALE for handles of exports refusing the host, decoding before opens, and non-ASCII export components (no kernel client sends them on demand; unit tests and `fuzz dispatch` cover them); MOUNT's UMNTALL; Windows' UMNT record (DUMP shows only the caller's own); `znfsd portmap` and its refusal of a kept UID 0; handles without `CAP_DAC_READ_SEARCH`; general on macOS (no developer tools in the VM); OpenRC; the oldest supported clients (macOS 15.8, Linux 6.12, Windows 10); an x86_64 server

### Interoperability at `4e0a2f7`

On 2026-12-14, the first run of the whole routine since `60fb088`. Its findings are settled: Windows' read-only files accepted as a `Limit:` in [docs/reference.md](docs/reference.md), and MOUNT version 1's EXPORT served for `/net` ([MOUNT versions 1 and 2](#mount-versions-1-and-2)).

* **Server:** `znfsd-fedora45-server` (Fedora 45, kernel 7.2.11, 4096 MB, SELinux enforcing, .10), znfsd `-Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe` at `4e0a2f7` under [docs/guide.md](docs/guide.md#systemd)'s unit as `perf` (UID 501, the exports' owner) with `AmbientCapabilities=CAP_DAC_READ_SEARCH` (`CapEff` 0, `CapPrm` and `CapAmb` 0x4), Fedora's `rpcbind`; exports on its Btrfs root: `/srv/share:writers=0+perf,readers=hal:192.168.213.0/24`, `/srv/share:writers=perf+4294967294,readers=4294967294:192.168.213.40`, `/srv/private` (defaults, `*`), `/srv/setid:writers=0+perf,setid:192.168.213.0/24`, and `/srv/macins:writers=perf,insecure:192.168.213.30`, with a tmpfs mounted at `/srv/share/mnt`
* **Start:** each rule logged with names beside UIDs, and the open-writers warning after `/srv/private`'s; NFS and MOUNT registered for TCP alone
* **Linux** (`znfsd-fedora45-client`, .20, `selinux=0`): `vers=3,local_lock=all` mounted from source port 788, `rsize` 1 MiB and `wsize` 64 KiB; root and `perf` wrote, `hal` (a reader by name) read but couldn't write, an unlisted UID (4322) got ACCES for everything; `/srv/private`'s defaults let only `perf` in; set-ID bits cleared (6755 to 755, a directory's 2775 to 775) and kept with `setid` (6755, 4755, 3777); MNT of `/srv/share/mnt` (the tmpfs) refused, and `ls -l` of the export shows it as `??????????` with "Permission denied"; `noresvport` refused at MNT; the server's own loopback mount of the `*` export refused
* **Connectathon, Linux:** as root, basic (9/9), general, special, and lock with local locks (parent 49/49 with one warning, 13.1; child 64/64) passed; as `perf` with `runtests -t`, the same
* **Handles, Linux:** a file held open and the held process's working directory read after `serve` stopped, the file and then its directory renamed on the host, caches dropped on both sides, and `serve` started; without the capability (a drop-in emptying `AmbientCapabilities=`), the same answered `Stale file handle`, as [docs/reference.md](docs/reference.md)'s `Limit:` says. With the capability back, the directory resolved but the file stayed stale on the client (inferred: Linux's client marks an inode stale for good once a call answers STALE)
* **`interop`:** `INTEROP_REQUIRE_KERNEL=1` in the Linux client: 15 passed, 0 failed (znfst against its own server 102 passed, 1 skipped; against the running one 98 passed, 5 skipped)
* **macOS 27.2** (`macos-27.2-quiet`, 4096 MB, .30, user UID 501): `sudo mount_nfs -o vers=3,tcp,locallocks` refused ("Permission denied"), as root too; with `resvport` it mounted, the server seeing source port 1022; as the user, the `insecure` rule mounted from 49156 (`nfsstat -m`: `noresvport`, `nomntudp`); create, `mkdir`, `cp`, `mv`, symbolic and hard links, 64 MiB `dd` (213 MB/s), `chmod`, `touch -t`, and `rm` worked; Connectathon as the user: basic 9/9, special, and lock with `locallocks` (parent 44/44 with one warning, 1.9; child 62/62 with two, 2.9 and 6.5, all at offsets near 2^63); `showmount -e` answered PROG_MISMATCH, and `showmount -3 -e` listed only the exports admitting the Mac; `/net` failed, asking MOUNT version 1's EXPORT, served since ([MOUNT versions 1 and 2](#mount-versions-1-and-2))
* **Windows 11** (`znfsd-windows11-nfs`, 4096 MB, .40): `mount -o anon,nolock` sent UID and GID 4294967294 from reserved ports (NFS 902 and 906, MOUNT 903–988, the portmapper 906–982), over TCP; create, `mkdir`, `copy`, `ren`, `type`, `del`, and `rmdir` worked, but no existing file could be changed (a `Limit:` in [docs/reference.md](docs/reference.md)); with `AnonymousUid` and `AnonymousGid` 501, it sent 501, and appending to an existing file worked
* **OpenRC:** Alpine 3.24.4 (`alpine-3.24.4-aarch64-cloudinit-r0`, kernel 6.18.60, 1024 MB), [docs/guide.md](docs/guide.md#openrc-alpine)'s script with `192.168.213.0/24` for the CIDR and `apk add rpcbind`: `supervise-daemon` started it, `--run-as art` left it as `art` with no capability, its registrations the superuser's, its rule logged through `logger` to syslog; the `command_user=art` variant ran as `art` with `CapAmb` and `CapPrm` 0x4 and `CapEff` 0, registrations `unknown`'s; a Linux client wrote and read as `art`'s UID under each
* **Server log:** nothing past the start lines but Windows' `ConnectionResetByPeer` warnings
* **Not run:** general on macOS (no developer tools in the VM); macOS and Windows handles across a restart; the oldest supported clients (macOS 15.8, Linux 6.12, Windows 10); an x86_64 server

### macOS `/net` at `9c2d5b2`

On 2026-12-18, checking that MOUNT versions 1 and 2 serving NULL, EXPORT, and DUMP alone lets `/net` mount; calls seen by `tcpdump` on the server, decoded as [macOS clients](#macos-clients)' Capturing says.

* **Server:** `znfsd-fedora45-server` (4096 MB, SELinux enforcing, .10), znfsd `-Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe` at `9c2d5b2` under `systemd-run` as `perf` (UID 501) with `AmbientCapabilities=CAP_DAC_READ_SEARCH`, Fedora's `rpcbind`; exports `/srv/macins:writers=perf,insecure:192.168.213.30` and `/srv/macres:writers=perf+0:192.168.213.30`
* **Client:** `macos-27.2-quiet` (4096 MB, .30, user UID 501)
* **`showmount`:** `-e` listed both exports, by version 1's EXPORT; `-a` listed this run's mounts, by version 1's DUMP
* **Stock `/net`:** `ls /net/SERVER/srv/` listed the exports (version 1's EXPORT, AUTH_NONE, from reserved ports, over a hundred calls in a few seconds), but entering one failed with "RPC prog. not avail": `mount_nfs` asked the portmapper for NFS v3 and MOUNT v3, called NFS NULL, then asked for NSM (100024 version 1, TCP and UDP), got port 0, and gave up, sending no MNT
* **With `locallocks`** (in `/etc/nfs.conf`'s `nfs.client.mount.options`, or in `/net`'s options in `/etc/auto_master`): `/net` mounted by MNT version 3 (AUTH_SYS, from a reserved port; `nfsstat -m`: `vers=3,tcp,noresvport,locallocks`), and the user listed, read, and wrote the `insecure` export; the other's MNT succeeded but its NFS calls, from unreserved ports, answered ACCES ("Permission denied")
* **With `locallocks,resvport`:** both exports mounted, read, and written, by either file
* **MOUNT calls:** version 1's EXPORT, DUMP, and UMNT, and version 3's MNT; no MNT in versions 1 or 2
* **Unmounting:** `umount` (of `/net`'s mounts and of a plain `mount_nfs` one) asked the portmapper for MOUNT version 3, then sent UMNT in version 1, which answered PROC_UNAVAIL, so `showmount -a` kept the unmounted paths (served since)
* **Not run:** Finder's Go ▸ Network or Connect to Server; the oldest supported macOS (15.8)

## Releasing

* **Tagging:** bump the version in [build.zig.zon](build.zig.zon) and rename [CHANGELOG.md](CHANGELOG.md)'s Unreleased section to `## X.Y.Z - YYYY-MM-DD` in the release's commit, then push a `vX.Y.Z` tag, only when the user asks for that tag.
* **CI:** `release-check` refuses a tag that isn't the version or has no section; once every other job passes, [.github/dist.sh](.github/dist.sh) builds and smoke-tests the archives on each platform's runner, and `release` attests their provenance and publishes them, with `SHA256SUMS` and the section as notes.
* **Locally:** `sh .github/dist.sh aarch64-macos -Dtarget=aarch64-macos.13.0` builds the host's archive into the ignored `dist/`.
* **New Zig:** take [.github/zig.sh](.github/zig.sh)'s sums from `https://ziglang.org/download/index.json`, check each tarball's `.minisig` against the key on `https://ziglang.org/download/`, and set `ZIG_VERSION` in [ci.yml](.github/workflows/ci.yml).

## Reviewing changes

How a change is checked before it merges into `main`:

* **Tests:** `zig build test` and `zig build check` pass; a change to what goes over the wire also passes [znfst](test/torture/README.md) against a znfsd of its own ([Test tiers](#test-tiers)), and one to mounting or the daemon, [`interop`](test/interop/README.md) in CI.
* **Fixes:** each comes with a test that fails without it; a protocol-test finding's case leaves [known.zig](test/torture/known.zig) with its fix.
* **Docs current:** the docs [AGENTS.md](AGENTS.md)'s Docs line lists change in the same commit, [CHANGELOG.md](CHANGELOG.md)'s Unreleased section included, and a new test cites the [docs/reference.md](docs/reference.md) line or RFC section it checks.
* **Untrusted input:** a new parser of it gets a fuzz target in [fuzz.zig](src/libnfsd/fuzz.zig) and a row in [SECURITY.md](SECURITY.md); whatever a client can grow is bounded.
* **Routines:** a change isn't held for them; each routine in [Routine](#routine) covers what changed since the commit it last looked at, its findings going under [Open](#open).

## Routine

Each routine covers only what changed since the commit it last looked at; update its row each time.

| Task | Scope | Last done | Commit |
| --- | --- | --- | --- |
| Code review | libnfsd and znfsd: correctness, clarity, and conformance to [docs/reference.md](docs/reference.md) and the [specifications](docs/specifications/README.md) | 2026-12-20 | `96c6371` |
| Security review | Untrusted AUTH_SYS clients, UID lists and the procedure classes, export confinement and symbolic-link races, owner override, resource limits, and `znfsd portmap` | 2026-12-18 | `264fca7` |
| Documentation audit | [README.md](README.md), [docs/guide.md](docs/guide.md), [ARCHITECTURE.md](ARCHITECTURE.md) and its figure, [SECURITY.md](SECURITY.md), [CHANGELOG.md](CHANGELOG.md), the component guides ([libnfsd](src/libnfsd/README.md), [znfst](test/torture/README.md), [process tests](test/process/README.md), [interop](test/interop/README.md), [perf tools](tools/perf/README.md)), the [specifications' index](docs/specifications/README.md), and this file, against the code and [docs/reference.md](docs/reference.md), and that file's own style | 2026-12-10 | `a911884` |
| Interoperability | Connectathon (`cthon04`: basic, general, and special, mounted with local locks) from current macOS, Linux, and Windows clients against an unprivileged `serve` with UID lists, handles across a restart with and without `CAP_DAC_READ_SEARCH`, and [`interop`](test/interop/README.md) in a Linux VM, per [Test tiers](#test-tiers); results in [Interoperability at `dcba740`](#interoperability-at-dcba740) | 2026-12-21 | `dcba740` |
| Performance baseline | Sequential read and write throughput (UNSTABLE writes included), metadata-heavy work (untar, `git status`, `rsync`), and latency by connection count, from Linux and macOS clients; profile the hot paths; record the numbers in [Performance](#performance) | 2026-12-18 | `7783886` |
| Crash consistency | Crash the server's VM after each kind of reply, then check what's on disk and that held handles resolve after the restart; needs its tool first ([Crash consistency](#crash-consistency)) | 2026-12-04 | `84486ca` |
| Fuzzing campaign | Long ReleaseSafe `--fuzz` runs of every target ([Fuzzing](#fuzzing)), on macOS and as root on Linux; triage and fix what's found | 2026-12-21 | `dcba740` |
| Spec traceability | Each [docs/reference.md](docs/reference.md) line to the code that implements it and a test that checks it, and behavior with no line; findings in [Traceability findings](#traceability-findings) | 2026-12-08 | `9ce5d1f` |
| libnfsd API review | The public surface embedders use (Humboldt first): minimal, consistent, documented, and stable | 2026-12-08 | `a25c3fc` |

Crash consistency and libnfsd API review last looked at a commit before `60fb088`, so each one's next run covers the whole of the present design.

## Open

Findings not yet fixed or accepted, results that bear on them, and plans not yet built; each moves into the docs that specify znfsd when it's settled or built.

### Findings

A routine's open findings go in a section of their own here, named for the routine, and leave it when fixed or accepted as a `Limit:` line in [docs/reference.md](docs/reference.md) ([AGENTS.md](AGENTS.md)'s Docs line lists what else each change keeps current); a protocol-test finding's case also goes in [known.zig](test/torture/known.zig) until it's fixed. Security findings stay out of issues, commit messages, and anything pushed until fixed or accepted.

### Review findings

From the code review of `8072f78..96c6371` (2026-12-20), its net diff in three parts (NFS and file access; exports, MOUNT, and the server layer; znfsd, fuzzing, and the tests), then the docs it touches; proven by a scratch test (in-process on macOS 27.3, or in Apple's `container` as Alpine on Linux 6.18) unless marked inferred or read. Earlier reviews' findings are all settled. Every finding and simplification is settled but one simplification, evaluated and not made:

* **Owner override through the held file:** `openOwned` could reopen the file it holds (`/proc/self/fd/N` from the `O_PATH` descriptor, `/.vol/DEV/INODE`) rather than `openat` by name. Not made: macOS volumes without lookup by ID still open by name, so the `opened` check, which answers a swap in the window STALE without touching another file, stays, and Linux would add a dependence on `/proc` being mounted, with a fallback where it isn't; it would remove no branch, only move one

Not covered: anything in a VM or with a kernel client (macOS `showmount` and `umount` by versions 1 and 2, autofs triggering, FAT or network volumes on macOS, real link-local or remote IPv6 peers, interfaces gained while serving); Linux's `getifaddrs`; the fuzz targets beyond their fixed inputs and one mutation; znfst `--target` against Linux; interop and the perf tools, read only. Run: `zig build test` and `zig build check` on macOS (process tests' 8 root cases skipped); in `container`, libnfsd's tests as root, as 65534, and as 65534 with `CAP_DAC_READ_SEARCH` ambient, and the process tests as root with `ZNFSD_PROCESS_ROOT=1` (28 passed).

### Security audit findings

From the security audits: of the whole codebase at `ebc4ce1` (2026-12-10), the first since `60fb088`, whose findings are all settled; and of `ebc4ce1..264fca7` (2026-12-18), code and docs, with one check over the whole of libnfsd: whether every resource acquired before a step that can fail (decoding, a later lookup, an encoder out of room, an allocation) is released on every failure path, as CREATE's directory descriptor wasn't before `b2e83b2`. Both read serially. Proven by a scratch test (in-process on macOS 27.3, and in Apple's `container` as Alpine on Linux 6.18), not committed, unless marked as read; each leaves this list when fixed or accepted as a `Limit:` line where it applies. Not for issues, commit messages, or anything pushed until settled.

None open.

#### Held

Checked at `264fca7` and found sound: every descriptor libnfsd opens while serving (NFS's `Where`s, `Parent`s, and opens; MNT's; the owner override's `Held`; volume, sync, and kernel lookups; listings; connections, slots, and their pool reservations) closed or released on every failure path, the listeners above aside; locks held by `defer`, and handlers run with cancelation blocked; arguments decoded before any change's directory is opened; reserved ports checked by the most specific rule, NULL exempt, EXPORT by address as documented; MNT by name, refused outside the caller's exports before any lookup, following no link (a link swapped in after its stat gets a handle MNT then refuses as NOTDIR); nested exports' rules in `find`, LOOKUP, and READDIRPLUS; set-ID bits cleared in CREATE, MKDIR, MKNOD, and SETATTR; the owner override's and SETATTR's modes through the file itself; MOUNT versions 1 and 2 serving all but MNT, with no effect beyond version 3's; TCP alone for NFS and MOUNT; `serve`'s refusal of retained root and capabilities, and `portmap` as `nobody`; CI's checkouts without credentials. Proven in Apple's `container` (Alpine, Linux 6.18): `serve` as 65534 with `CAP_DAC_READ_SEARCH` ambient, under connections, ran 16 threads, each with it permitted but not effective.

Checked at `ebc4ce1` and found sound: link-free opens in every component (`openat2` with `RESOLVE_NO_SYMLINKS`, `O_NOFOLLOW_ANY`) and descriptor-relative changes; `..` stopping at export roots; handles resolved only in their export and on its root's file system, forged kernel handles answered only for paths in the export; export roots kept from RENAME, RMDIR, and LINK; the procedure classes in `find` for every procedure, RENAME's and LINK's second handle included; AUTH_NONE as 65534 and other flavors AUTH_TOOWEAK; every XDR read bounds-checked; `--run-as`'s order (bind, register as root, then `initgroups`, `setgid`, `setuid` in every thread, checked, no capability kept, before any call is read); limits per address, per /48, and in all, timeouts, the buffer budget, and throttled logs; the portmapper's owners, its UDP DUMP refusal, and its client's random XIDs and replies only from the address called; CI's pins (actions by commit, images by digest, Zig by SHA-256) and read-only token outside `release`; the guest tools' temporary directories (made fresh, never followed).

#### Not covered

At `264fca7`:

* **Not run:** the local-address finding on Linux under `insecure`, and through a macOS host's LAN address (both inferred); a kernel client, or anything in a VM; the fuzz targets beyond `zig build test`'s fixed inputs
* **Read lightly:** the test harnesses' changes ([fuzz.zig](src/libnfsd/fuzz.zig)'s oracle, the process tests, znfst, interop, and the perf tools), checked only for the ports and privileges they use; [rpc.zig](src/libnfsd/rpc.zig), [portmap.zig](src/libnfsd/portmap.zig), and [quota.zig](src/libnfsd/quota.zig), unchanged since `ebc4ce1`, read only for the resource check

At `ebc4ce1`:

* **Spoofed loopback sources:** whether macOS drops a datagram from another host claiming `127.0.0.1` to `znfsd portmap`, which would let it SET and UNSET (`isLocal`); Linux drops such martians
* **Clients' reserved ports:** whether Windows' client calls from one, as rules without `insecure` need; since observed: it does ([Interoperability at `4e0a2f7`](#interoperability-at-4e0a2f7))
* **Not run:** an MNT path triggering an automount (MNT now refuses a path outside the caller's exports before any lookup); the kernel's handling of forged kernel handles, which `open_by_handle_at` decodes with `CAP_DAC_READ_SEARCH`
* **Read lightly:** [cli.zig](src/znfsd/cli.zig) and [arguments.zig](src/znfsd/arguments.zig) (trusted input), [uncancelable.zig](src/libnfsd/uncancelable.zig), znfst, and the perf tools beyond [guest.zig](tools/guest.zig)

### Documentation audit findings

From the documentation audit at `a911884` (2026-12-10); no doc disagrees with the code over intended behavior. Each leaves this list when settled.

* **Low: unchecked copies:** [ARCHITECTURE.md](ARCHITECTURE.md) §14 lists the build's entry points and CI's steps, but no test checks it against `zig build -l` or [ci.yml](.github/workflows/ci.yml), as [layering.zig](src/layering.zig) checks the reference's Usage block against [usage.txt](src/znfsd/usage.txt); [README.md](README.md) no longer repeats that block, linking to it instead. Fix: extend [layering.zig](src/layering.zig) to §14's entry points
* **Low: `znfsd` with no arguments prints help** ([cli.zig:62](src/znfsd/cli.zig:62)), which [docs/reference.md](docs/reference.md)'s Usage doesn't say

### Traceability findings

Found by the Spec traceability routine ([Routine](#routine)) at `9ce5d1f`; each leaves this list when the spec, a test, or the code settles it.

* **Untested, worth a test:** znfst's `--target` without `--profile` and an XPASS failing the run; GIDs ignored by the UID lists; `serve` writing no file; two `serve`s at one portmapper, the second refused registration; `portmap`'s TCP limits
* **Checked only by hand:** the oldest supported clients (macOS 15.8, Linux 6.12, Windows 10), as the Interoperability routine ran the newest; Linux's kernel resolution under an ambient `CAP_DAC_READ_SEARCH` (at `9ce5d1f`, in a Fedora 45 VM); release tags and archives, which run only on a tag; and nothing rejects an action or image pinned by tag rather than digest in [ci.yml](.github/workflows/ci.yml)

### API review findings

From the libnfsd API review at `a25c3fc`, *before `60fb088`*, against Humboldt's agent (`agent/nfs.zig` and `agent/agent.zig` in Humboldt's repository, at its `1287404`), znfsd, and the tests; each leaves this list when settled. The [guide](src/libnfsd/README.md)'s names are held in place by a test in [root.zig](src/libnfsd/root.zig:372) ("everything the guide names exists, and the guide names nothing else"), whose minimal server compiles and runs as a test too.

* **High: Humboldt doesn't build against libnfsd:** [`Mount.init`](src/libnfsd/mount.zig:94) takes the `Files`, and Humboldt's `agent/nfs.zig` still calls `.init(gpa, n.table)` (checked with `zig build agent` there, which also fails on two zsmbd changes); it also uses `MapEntry`, `Ids`, `Table.maps`, and `Options.read_only`, which libnfsd doesn't have (its rules want `writers` and `readers`). Proposed: Humboldt's to fix, with nothing in libnfsd; libnfsd's own test of the guide stands in for an embedder to catch the next break.
* **Low: `service.Config` and `server.ConnectionOptions` differ:** [`Config`](src/libnfsd/service.zig:28) copies `max_record`, `max_calls`, and `observer` but can't set the timeouts or `pool` that adopted connections can, and `serveUdp` takes an observer alone. Proposed: `Config.connections: server.ConnectionOptions` in their place (breaks znfsd's [daemon.zig](src/znfsd/daemon.zig) and [portmapper.zig](src/znfsd/portmapper.zig), not Humboldt).

### Performance findings

Found by the [Performance](#performance) baseline, the first three *before `60fb088`*, all rechecked at `7783886` ([Baseline at `7783886`](#baseline-at-7783886)); each leaves this list when fixed or disproved. No regression since the spot check at `4c9e0fc` is attributable to znfsd: what moved, moved with the kernel's nfsd under the host's load.

* **CPU per small call about twice the kernel's:** at `7783886`, 4 KiB random READs cost the server VM 41–54 µs of CPU each, against the kernel's nfsd's 21–23 µs (busy CPU over READs, qd16), and GETATTR and LOOKUP round trips took 15–20% longer (stat 396–412 µs against 333–360; lookup 264–278 against 229–233). `strace -c` over 26,067 READs counted, per READ, 3 `openat2`, 3 `statx`, and 3 `close` besides the `pread`, and 7.5 `futex` calls (36,330 of 194,899 EAGAIN); the profile (`perf record`, qd16) put `futex` at 23.4% of samples including callees (`futex_wake` 19.3%), and `openat2`, `statx`, and `close` at 10.4%, 4.1%, and 3.1%. Of the nine opens, stats, and closes, three are [`onFileSystemOf`](src/libnfsd/files.zig:295) statting the export root through its parent on every resolution, added at `8b19371` (after the spot check); three are [`isHandles`](src/libnfsd/files.zig:198) checking the cached path; three open the file itself. The futex calls are inferred to be each call's hand-off to a task of its own ([server.zig:829](src/libnfsd/server.zig:829)), its slot's semaphore, and the connection's write lock: znfsd's frames don't unwind in `perf` (static musl), so callers are unconfirmed. Candidates, gains inferred from the profile's shares, not measured: keep each export root's device and mount ID rather than statting it per call, minding a mount laid over the root after start (about 5% of server CPU on small calls); a small cache of open descriptors by handle, sparing `isHandles`' and the file's opens (about 10%); and answering a call on the reading task when no other is in flight, sparing the hand-off (up to 15–20%).
* **Reply buffers allocated per call:** each TCP call allocates its reply buffer and frees it when it ends, and large blocks are mapped afresh (musl's malloc maps blocks past about 128 KiB from the OS), so each 1 MiB READ faults in its pages anew. In-process 1 MiB READs on macOS (ReleaseFast) took 0.22 CPU seconds per GiB, and 0.12 with one reply buffer reused throughout, so reuse would halve that (measured in-process only, not over the network). It doesn't fit the pool simply: a buffer kept by an idle slot either escapes the budget (16 slots × 1024 connections × 1 MiB) or holds budget no call will free, which a call waiting for room would wait on; it needs a cache the pool can reclaim from when a call waits. At `7783886`, cold 1 GiB reads cost the server 0.8–1.3 CPU seconds, against the kernel's 0.6–1.4, so the gain over the network is likely small (inferred; not profiled).
* **`nconnect=4` doesn't scale:** run A's `nconnect=4` ran 15,000–16,000 IOPS with p99 near 32 ms, where one connection ran 18,000–26,000; in run B, 10,341 against 16,144, with the allocator's self time 21.0% against 4.8%, but a later paired run had it faster (13,244 against 7,323), and the spot check at `4c9e0fc`, on libc's malloc, 28,255 against 34,141. At `7783886`, qd1 × 16 jobs ran 27,304 and 28,480 IOPS (and 8,855, 8,500, and 13,869 under the host's load) against one connection's 29,835–32,794, where the kernel's nfsd rose from 16,189–44,725 to 38,655 and 45,032; the allocator no longer shows in the profile. Inferred: znfsd is bound by its cost per call (above), not by connections; per-address caps (128 connections, 64 MiB of buffers) are far above 4 connections × 16 jobs of 4 KiB reads.
* **Reads on `sync` mounts:** run A read at 370–391 MiB/s with 3.9–4.7 CPU seconds, against the kernel's 829 MiB/s with 0.8; cause unknown, not profiled, not rerun at `7783886`.
* **1 MiB WRITEs from the Mac slower than the kernel's:** 6.4 ms each at the server (median, about 13 in flight), against the kernel's nfsd's 1.2 ms, and 1 GiB at 64 KiB in 2.3–5.0 s against 1.3 s; not profiled. It made macOS's client [limit](docs/reference.md) bite harder (207 s against 56 s for 1 GiB at 1 MiB). From Linux it's disproved at `7783886`: `wsize=1048576` wrote 713 and 932 MiB/s at 1.1 CPU seconds, against the kernel's 535–717 at 1.2–1.8. One candidate holds in kind: each 64 KiB WRITE from macOS mapped, remapped, and unmapped a buffer (5,992 `mmap`, `mremap`, and `munmap` each for 5,992 `pwrite`s), the record buffer growing as bytes arrive. From the Mac at 64 KiB, 1 GiB took 2.04–3.49 s; the kernel's nfsd from the Mac, and macOS at 1 MiB (which `wtpref` steers it from), weren't rerun.

### Performance

To measure a network of one's own, from any client and against any server, use `znfsd bench` ([docs/guide.md](docs/guide.md#measure-your-own-network)); the baseline here compares znfsd with the kernel's nfsd. The baseline at `7783886` is the first of the present design; every measurement after it is *before `60fb088`*, when znfsd ran as root, acting as each caller (run B's randread profile spent 4.5% in `prepare_creds`), with locking. [tools/perf](tools/perf/README.md) holds the tools and how to run them, its server as the export's owner.

#### Homelab at `a1db658`

On 2026-12-24, `znfsd bench run --mib 2048` between two homelab hosts, both directions, over physical 2.5 GbE (`iperf3` 2.35 Gbit/s each way; ping 0.55–0.95 ms, average 0.85):

* **nostromo:** Intel N150 (4 threads, 32 GB), Alpine, kernel 7.3.11-lts; export on ext4 (local `dd`, 2 GiB, `fsync`: 265 MB/s write, 842 MB/s read)
* **monolith:** i9-13900K (32 threads, 64 GB), Fedora 45, kernel 7.3.10; export on btrfs with `compress=zstd:1` (random data: 433 MB/s write, bound by `/dev/urandom`; 1.4 GB/s direct read); bench writes pseudorandom data, which doesn't compress
* **znfsd:** ReleaseSafe, x86_64-linux-musl, `--no-portmap` on 12049 and 12048, unprivileged (as `brian`; on nostromo `--run-as nobody`), the export admitting only the other host
* **Mounts:** `vers=3,proto=tcp,nolock` with `port` and `mountport` (no rpcbind); then again with `wsize=1048576,actimeo=0`, reseeded between

| Measurement | to monolith | same, 1 MiB `wsize`, `actimeo=0` | to nostromo | same, 1 MiB `wsize`, `actimeo=0` |
| --- | ---: | ---: | ---: | ---: |
| `write-seq` (MiB/s) | 240.9 | 236.2 | 137.3 | 145.7 |
| `read-seq` (MiB/s) | 280.3 | 228.6 | 280.0 | 213.3 |
| `create-small` (files/s) | 299.8 | 236.3 | 99.1 | 87.1 |
| `stat-small` (files/s) | 29,788.9 | 753.8 | 3,514.8 | 665.1 |
| `list-small` (entries/s) | 239,614.7 | 117,095.2 | 147,452.1 | 78,770.0 |
| `read-small` (files/s) | 1,931.1 | 544.5 | 1,080.9 | 435.5 |
| `delete-small` (files/s) | 817.9 | 429.7 | 227.1 | 176.5 |
| `stat-latency-p50` (µs) | 2.8 | 775.4 | 1.8 | 1,071.7 |
| `stat-latency-p99` (µs) | 3.2 | 1,136.1 | 2.0 | 2,009.6 |

* **Reads:** at line rate (280 MiB/s) with default mounts; `actimeo=0` costs a GETATTR per access and drops them to 213–229.
* **Stats:** with the attribute cache off, a stat takes about one network round trip (775 µs against ping's 850), so znfsd adds little; with it on, the client answers ([docs/reference.md](docs/reference.md), bench's Limit).
* **Writes to monolith:** 236–241 MiB/s, near line rate, whatever the `wsize`.
* **Writes to nostromo:** 137–146 MiB/s at either `wsize` (a 3 GiB `dd` with `fsync`: 149 MB/s), about half its disk's 265 MB/s, with znfsd at 8% CPU and the host 84% idle: the kernel held the data dirty, below its `dirty_background_ratio`, until COMMIT, so network and disk took turns, as zsmbd found (its P7). Fixed by starting writeback at each UNSTABLE WRITE ([docs/reference.md](docs/reference.md), Writeback): 270.3 MiB/s, line rate, with the sysctl at its default.
* **Small files:** creates and removes track the server's directory syncs (each change is flushed before its reply), ext4 on the N150 at about a third of btrfs on the i9. Into nostromo, from monolith's shell: a bare CREATE (`touch`) 182/s, the same as REMOVE (184/s), which syncs only its directory, so CREATE's syncs of the new file and its directory cost one journal commit together, the floor for a CREATE on stable storage (inferred from the timings; not compared with the kernel's nfsd); a create with 4 KiB of data, 78/s, adds COMMIT's commit; MKDIR 133/s.
* **After writeback** (`f4ae07d`, default mounts): into nostromo `write-seq` 270.3 MiB/s (from 137.3), `create-small` 93.9, `delete-small` 225.6; into monolith 265.0 (from 240.9), `create-small` 322.1, `delete-small` 757.8; reads unchanged at 280.
* **Not run:** the kernel's nfsd on either host for comparison, macOS clients, repeats beyond the two mounts.

#### monolith to itself at `0b0ab5d`

On 2026-12-25, `znfsd bench run --mib 4096` on monolith against its own znfsd over loopback (`127.0.0.1`, the export naming it, since `*` leaves the host out), as in [Homelab at `a1db658`](#homelab-at-a1db658): ReleaseSafe, unprivileged, `--no-portmap`, the export on btrfs (`compress=zstd:1`), mounted `vers=3,proto=tcp,nolock` with `port` and `mountport`, reseeded between runs. `read-seq` reads a file `seed` had just written, so from the server's page cache.

| Measurement | Default mount | 1 MiB `wsize`, `actimeo=0` |
| --- | ---: | ---: |
| `write-seq` (MiB/s) | 1,258.7 | 1,559.1 |
| `read-seq` (MiB/s) | 2,661.6 | 113.0 |
| `create-small` (files/s) | 434.6 | 381.4 |
| `stat-small` (files/s) | 410,776.5 | 3,785.8 |
| `list-small` (entries/s) | 331,341.2 | 299,441.8 |
| `read-small` (files/s) | 8,892.6 | 3,681.2 |
| `delete-small` (files/s) | 1,037.3 | 886.0 |
| `stat-latency-p50` (µs) | 1.3 | 151.4 |
| `stat-latency-p99` (µs) | 1.4 | 312.6 |

* **Writes:** 1.2–1.6 GiB/s, past the 2.5 GbE link's 280 MiB/s, so over the LAN the network bounds them.
* **Creates and removes:** 381–435 and 886–1,037 a second, each change a btrfs commit, near the LAN run's 322 and 758, so the disk bounds them, not the network.
* **Reads with `actimeo=0`:** 113.0 MiB/s, repeated at 117.6 (with `--mib 1024`), against 2,661.6 cached. In `mountstats`, 4,097 READs of 1 MiB took 1.6 ms each, 6.5 s in all, while 27,164 GETATTRs averaged 1.2 ms (32 s), eight times the 151 µs a lone stat takes; inferred: GETATTRs, which the client sends before each read with its attribute cache off, wait behind READ replies on the one connection. Not seen over the LAN (213–229 against 280), not traced, and `actimeo=0` isn't a mount clients use for throughput.

#### Baseline at `7783886`

On 2026-12-18, after TCP alone, directory syncs before replies, `CAP_DAC_READ_SEARCH` raised only around `open_by_handle_at`, arguments decoded before CREATE's, MKDIR's, SYMLINK's, MKNOD's, and RENAME's directory opens, and MOUNT versions 1 and 2 for all but MNT. Compared with the [spot check at `4c9e0fc`](#spot-check-at-4c9e0fc), the nearest run by the same tools and workloads.

* **Host:** the Apple M2 (8 cores, 24 GB), macOS 27.3, under other agents' builds: load average 5–27, which swung repeats up to 2× (randread qd16 31,664 then 20,550); so znfsd and the kernel's nfsd ran in alternating rounds, and only paired or repeated numbers count
* **VMs:** `znfsd-fedora45-server` and `znfsd-fedora45-client`, 4096 MB and 4 vCPUs each, kernel 7.2.11-300.fc45, the server SELinux enforcing and the client `selinux=0`; nfs-utils 2.9.2, fio 3.42, perf 7.3.6, strace 7.3; started one at a time, client first, both got their reserved addresses (.20, .10) and the internet
* **Storage:** `storage 4` (ext4 on a loop device on the server's btrfs root)
* **znfsd:** `-Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe` at `7783886`, `perf-server znfsd`: as `perf` (UID 501) with `CapAmb` and `CapPrm` 0x4, `CapEff` 0, `/srv/perf:writers=501,readers=*,insecure:192.168.213.0/24`
* **Kernel nfsd:** `perf-server kernel`: 16 threads, `max_block_size` 1 MiB, `sync`
* **Mounts:** `perf-client mount` defaults: znfsd's `rsize` 1 MiB and `wsize` 64 KiB (by `wtpref`), the kernel's both 1 MiB
* **Tree:** the 0.17.1 tarball's `lib/std` (763 entries, 18 MiB), as the spot check's
* **CPU:** the server VM's busy CPU seconds (`perf-server cpu`), all of its processes and its kernel; per-op times from the client's `/proc/self/mountstats`, journal commits from `/proc/fs/jbd2/loop0-8/info`

| Test | znfsd | Kernel nfsd | Spot check at `4c9e0fc` | znfsd's delta |
| --- | --- | --- | --- | --- |
| Seq write 1 GiB | 414, 419, 452, 615 MiB/s (CPU 2.7, 2.1, 3.4 s) | 537, 535, 717 MiB/s (CPU 1.7, 1.2, 1.8 s) | 542 MiB/s (CPU 3.0 s) | −24% to +13% |
| Same, `wsize=1048576` | 932, 713 MiB/s (CPU 1.1, 1.1 s) | as above | not measured | |
| Seq read 1 GiB, cold | 670, 952, 550 MiB/s (CPU 1.1, 0.8, 1.3 s) | 380, 185, 595 MiB/s (CPU 1.0, 1.4, 0.6 s) | 715 MiB/s (CPU 1.1 s) | −23% to +33% |
| fio randread 4 KiB, qd16, 10 s | 31,664, 29,993, 22,658 IOPS (CPU 13.3, 12.4, 12.2 s); 20,550 under load | 32,760, 28,725, 35,412 IOPS (CPU 7.0, 6.7, 8.0 s) | 34,838 IOPS (CPU 19 s) | −9% to −35% IOPS; CPU per READ 41–54 µs against 55 µs, −1% to −24% |
| fio randread qd1 × 16 jobs | 32,387, 29,835, 32,794 IOPS; 14,269 under load | 16,189, 20,602, 44,725 IOPS | 34,141 IOPS | −4% to −13% |
| Same, `nconnect=4` | 27,304, 28,480 IOPS; 8,855, 8,500, 13,869 under load | 38,655, 45,032 IOPS | 28,255 IOPS | −3% to +1% |
| fio randread qd16, `nconnect=4` | 29,097, 23,138, 27,022 IOPS | 26,270, 45,021 IOPS | not measured | |
| fio randwrite 4 KiB, qd1, 5 s | 28, 56, 40 IOPS (mean 18–36 ms) | 55, 64 IOPS | 39 IOPS | −28% to +44% |
| fio randwrite 4 KiB, qd16, 5 s | 212, 447 IOPS | 448 IOPS | not measured | |
| Untar of `lib/std`, cold | 59.9, 60.7, 62.4 s (CPU 7.3–9.4 s); 94.0 under load | 53.8, 48.2, 58.8 s (CPU 6.6–8.9 s) | 76.7 s (CPU 8.4 s) | −19% to −22% |
| `git init`, `add`, `commit` of it | 90.0, 93.4, 90.2 s | 75.8, 79.2, 90.1 s | 79.5 s | +13% to +17% |
| `git status`, cold then warm | 0.27 s, 0.07 s | 0.23 s, 0.08 s | 0.14 s, 0.07 s | |
| `find`, cold | 0.25 s | 0.24 s | 0.27 s | −7% |
| `rm -rf`, cold | 46.6, 36.8, 37.6 s | 35.1, 44.6, 37.4 s | 34.6 s | +6% to +35% |
| `stat`, `actimeo=0` | 396, 412 µs | 360, 333 µs | 1,094 then 457 µs | −10% to −13% (against 457) |
| Missing names, `lookupcache=none` | 278, 264 µs | 233, 229 µs | 316 then 278 µs | 0% to −5% (against 278) |
| `dirops 20` with `syncs 25` | 1.44 s; 122 syncs, 22 directories and 20 files synced, 20 creates, 21 mkdirs, 20 renames | 1.27 s | 1.96 s, the same counts | −27% |

* **Metadata is the journal's:** per change, znfsd and the kernel's nfsd took the same time at the client (`mountstats`, untar: SETATTR 19.6 against 19.7 ms, CREATE 20.0 against 20.2, MKDIR 19.3 against 19.8; `git`: REMOVE 19.3 against 19.9, LINK 19.2 against 19.7; `rm`: REMOVE 19.8 against 19.8, RMDIR 20.2 against 20.2), each an ext4 journal commit on the loop device, and made as many commits in `git` (4,194 against 4,195) and `rm` (1,812 each); in untar, fewer (2,887 against 3,653). Untar's gap is `wsize`: at 64 KiB the client sent 824 WRITEs and 77 COMMITs, at the kernel's 1 MiB 679 WRITEs (one FILE_SYNC a file) and none
* **No regression attributable:** against the spot check, znfsd's ranges overlap or beat it but for random reads, `git`, and `rm`, where the kernel's nfsd moved as far in the same rounds; CPU per random READ fell; and the directory syncs counted the same. The checks added since (export roots' file system, by `8b19371`) cost CPU per call ([Performance findings](#performance-findings)), not throughput measurable here
* **Sequential writes:** the gap to the kernel is `wsize` (64 KiB by `wtpref`, for macOS's sake); at 1 MiB znfsd matched or beat it
* **Profiles:** randread qd16: no znfsd frame above 3.3% self (`compiler_rt.fastMemset`); in the kernel on its behalf, wakeups (`try_to_wake_up` 9.0%, `_raw_spin_unlock_irqrestore` 8.5%), `sendmsg` 14.6%, `openat2` 10.4%, `pread` 6.3%, and `statx` 4.1% including callees; untar: 59 samples in 20 s, as the server waits on the journal
* **Root filled:** the server's 5 GB root filled (224 KB free) after macOS's writes without `perf-server trim` and 135 MB of profiles; macOS's 1 GiB writes slowed from 2.78 to 12.67 s, and recovered once trimmed (rows below are from after). Whether the 94.0 s untar also met a nearly full root is unknown

macOS 27.2 (`macos-27.2-quiet`, 4096 MB, .30, the user UID 501) against znfsd, `mount_nfs -o vers=3,tcp,locallocks,rsize=1048576,wsize=65536` (`nfsstat -m`: `noresvport`, `nomntudp`, `rsize=1048576,wsize=65536`):

| Test | znfsd at `7783886` | Before (2026-12-02, run B) | Delta |
| --- | --- | --- | --- |
| Write 1 GiB `dd bs=1m`, through `umount` | 3.49, 2.83, 2.41, 2.04 s (server CPU 4.4, 3.5, 3.4, 3.0 s) | 3.50, 3.20, 3.13 s | +9% to −36% against 3.20 |
| Read 1 GiB `dd bs=1m`, server cache dropped | 2.06, 1.49, 1.52 s (497, 687, 674 MiB/s; CPU 1.9, 1.9, 1.8 s) | 1.55 s (660 MiB/s) | −4% to +33% in time |

* **Mount records:** `showmount -a` from the Mac listed `192.168.213.30:/srv/perf` while mounted and nothing after each of seven `umount`s, which send MOUNT version 1's UMNT: served since `7783886`, as [MOUNT versions 1 and 2](#mount-versions-1-and-2) says
* **Per WRITE** (`strace -c` over 5,992 64 KiB WRITEs): 3 `openat2`, 4 `statx`, 3 `close`, an `mmap`, `mremap`, and `munmap` each, 6.4 `futex`, and 19 `clock_gettime`; 6 `fsync`s in all
* **Not measured:** the kernel's nfsd from the Mac; `wsize` past 64 KiB

Unmeasured at `7783886`: `sync` mounts, ReleaseFast, the full tree's untar (23,420 entries), `rsync`, latency past `nconnect=4`, and x86_64.

#### Baseline at `a9f47b2`

Two runs: A on 2026-11-30, and B on 2026-12-01, which filled A's gaps (profiles, ReleaseFast, more kernel comparisons, macOS).

* **Host:** Apple M2, 8 cores, 24 GB, macOS 27.2; terrarium named network `znfsd` (192.168.213.0/24)
* **VMs:** Fedora Cloud Base Generic 45-1.4 aarch64 (kernel 7.2.11-300.fc45), 4 vCPUs each, server .10 and client .20; A at 2048 MB each, B at 4096 MB with the client booted `selinux=0`; nfs-utils 2.9.2, fio 3.42, perf 7.3.6
* **Storage:** ext4 on a 3 GiB (A) or 4 GiB (B) loop device (`losetup --direct-io=on`) over a no-copy-on-write file on the server's btrfs root (virtio disk)
* **znfsd:** `zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe` (B also ReleaseFast), as root, acting as each caller, exporting `/srv/perf` read-write to 192.168.213.0/24, registered with the VM's `rpcbind`; workloads ran as UID and GID 501
* **Kernel nfsd:** `/srv/perf 192.168.213.0/24(rw,sync,no_subtree_check,insecure)`, 16 threads, `max_block_size` 1 MiB (its default at 2 GB is 256 KiB)
* **Mounts:** `vers=3,proto=tcp`; both servers negotiated `rsize=1048576,wsize=1048576` by default (`/proc/mounts`), so explicit 1 MiB is the same mount on Linux (A: 745 and 706 MiB/s writes, 747 and 617 reads)
* **Method:** sequential runs used `dd bs=1M conv=fsync` (UNSTABLE writes, then COMMIT), with caches dropped on both sides and a remount between write and read; "CPU" is the server's busy CPU seconds across its 4 vCPUs (`/proc/stat`); the tree is [zig-0.17.1.tar.xz](https://ziglang.org/download/0.17.1/zig-0.17.1.tar.xz) (SHA-256 `1e89bf06610b769a8c77676c6c8d54b093a0db60f4891f2f91014829012f0e24`): 23,420 entries, 246 MiB, untarred from an uncompressed local copy
* **Directory syncs:** both runs predate syncing directory changes before replying, so znfsd's untar, `git`, and `rm -rf` numbers are faster than its present code runs; the kernel's nfsd already synced them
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

Profiles (`perf record --call-graph dwarf` on znfsd ReleaseSafe, run B; znfsd's own frames don't unwind through `compiler_rt`):

* **Seq read:** self time `__arch_copy_to_user` 18.7% (`pread` from the page cache), `__pi_clear_page` 14.8% (8.3% page-cache readahead, 5.0% anonymous faults), `compiler_rt.fastMemset` 12.3%, `el0_da` (user page faults) 5.6%, `__arch_copy_from_user` 5.4% (`sendmsg`), `memcpy` 2.7%; including callees, `pread` 36.8%, anonymous page faults 17.1%, `sendmsg` 10.6%
* **Randread 4 KiB, qd16:** `heap.SafeAllocator.alloc` 34.7% self, 70% of it in `acquireThread`'s `tryLock` loop; futex 7.5%, page faults 6.9%, `sendmsg` 6.6%, `openat2` 4.8% (each READ opens the file), `prepare_creds` 4.5% (acting as the caller), `fastMemset` 2.3%
* **Untar:** latency-bound: the server was busy 3 CPU seconds in 20 s, at about 44 entries a second, each a CREATE, then WRITE and COMMIT, whose `fsync` (7.7%) goes through ext4's journal on the loop device; `openat2` 11.4%, `sendmsg` 8.8%, `pwrite` 6.1%, `recvmsg` 6.1%
* **`nconnect=4`:** `SafeAllocator.alloc` self time 21.0%, against 4.8% on one connection, at 10,341 against 16,144 IOPS

Unmeasured, and why:

* **macOS read, and macOS against the kernel's nfsd, in run B:** after the server switched to the kernel's nfsd under the Mac's `hard` mount, the mount hung, and with it every later `exec` through terrarium's helper (measured on 2026-12-02, below, unmounting first)
* **Kernel nfsd:** fio randwrite, `nconnect`, `git`, and its own profile (time); its `rm -rf` stopped at 300 s
* **ReleaseFast:** metadata work (untar, `find`, `rm`) and round trips
* **The routine's other scope:** `rsync`, and latency by connection count past `nconnect=4`

#### Spot check at `4c9e0fc`

On 2026-12-08, by the Zig tools, not a baseline: the prepared layers at 4096 MB, 4 vCPUs, the client `selinux=0`; znfsd ReleaseSafe, storage 4 GiB, default mounts (`wsize` 64 KiB by `wtpref`); each workload once and short, so only its order of magnitude counts:

| Test | znfsd ReleaseSafe | Against runs A and B |
| --- | --- | --- |
| Seq write 1 GiB | 542 MiB/s (CPU 3.0 s); 512 MiB: 545 | In range (B: 358, 687) |
| Seq read 1 GiB, cold | 715 MiB/s (CPU 1.1 s) | Faster than B (278, 344), as A (794, 694), at less CPU (A: 2.4 s) |
| fio randread 4 KiB, qd16, 10 s | 34,838 IOPS, p99 1.0 ms (CPU 19 s) | Faster than A (21,749) and B (12,263), since znfsd allocates with libc's malloc |
| fio randread qd1 × 16 jobs | 34,141 IOPS; `nconnect=4`: 28,255 | Faster than B (16,144); `nconnect=4` still slower, as [found](#performance-findings) |
| fio randwrite 4 KiB, qd1, 5 s | 39 IOPS, mean 26 ms | Slower than A (85) |
| Untar of `lib/std` (763 entries, 18 MiB) | 76.7 s, 10 entries a second (CPU 8.4 s) | Slower than B's 44 a second, as directory changes sync first |
| `git init`, `add`, `commit` of it | 79.5 s | Not comparable (A: 23,420 entries in 396 s, before directory syncs) |
| `git status`, then again | 0.14 s, 0.07 s | |
| `find`, cold; `rm -rf`, cold | 0.27 s; 34.6 s | `rm` slower per entry than B, as above |
| `stat`, `actimeo=0` | 1,094 then 457 µs | Between A (477) and B (972) |
| Missing names, `lookupcache=none` | 316 then 278 µs | Faster than A (345) and B (728) |
| `dirops 20` with `syncs 25` | 1.96 s; 122 syncs, 22 directories and 20 files synced, 20 creates, 21 mkdirs, 20 renames | |
| Kernel nfsd, seq write 512 MiB | 639 MiB/s (`wsize` 1 MiB) | In range (B: 613, 853) |

#### macOS writes

Run B's macOS 27.2 client (`macos-27.2-quiet`, 4096 MB, .30) wrote slowly: `mount_nfs -o vers=3,tcp,rsize=1048576,wsize=1048576` is accepted (`nfsstat -m` shows `rsize=1048576,wsize=1048576,readahead=16,dsize=32768,rdirplus`; with only `vers=3,tcp`, it negotiates 32 KiB), and 64 MiB took 15.4 s (4.2 MiB/s), 875 MiB 150 s before a timeout stopped `dd`.

Diagnosed on 2026-12-02 at `a182a4b`: the same VMs and client, znfsd ReleaseSafe and the kernel's nfsd taking turns on one server VM (the Mac unmounted between them), 1 GiB `dd bs=1m` of zeros then `umount`, timed together (`sync` returns at once on macOS NFS):

| `wsize` | znfsd | Kernel nfsd |
| --- | --- | --- |
| 32 KiB | 3.3 s (310 MiB/s) | not measured |
| 64 KiB | 5.0 s, 2.3 s (205, 445 MiB/s) | 1.3 s (790 MiB/s) |
| 128 KiB | 2.0 s (510 MiB/s) | not measured |
| 256 KiB | 91.5 s (11 MiB/s) | not measured |
| 512 KiB | 182 s (5.6 MiB/s) | not measured |
| 1 MiB | 207 s (4.9 MiB/s); 512 MiB in 126, 152 s | 56 s (18 MiB/s); 512 MiB in 1 s, then 56 s |

* **Wire** (`tcpdump` on the server, 512 MiB at 1 MiB, `tshark`): 512 UNSTABLE WRITEs of 1 MiB, one write verifier throughout, 3 COMMITs (86–146 ms), one TCP connection, no retransmissions, zero windows, or duplicate ACKs; no reply waited on Nagle. WRITEs came in bursts exactly 5.00 s apart, 12–15 a burst once settled, each answered within 20 ms, then nothing outstanding until the next: no call was outstanding for 125.1 s of 125.9 s. The kernel's nfsd showed the same 5 s gaps, with bursts of 85–274 WRITEs, in a 512 MiB run at 48 MiB/s.
* **Where the client waits:** `spindump` of `dd` in a gap, against both servers: every sample in `nfs_vnop_write` → `nfs3_write_rpc_async` → `nfsm_chain_new_mbuf` → `mbuf_getcluster`. Apple's client ([`nfsm_subs.h`](https://github.com/apple-oss-distributions/NFS/blob/main/kext/nfsm_subs.h) `nfsm_mbuf_getcluster`) builds any WRITE payload past 4 KiB from 16 KiB clusters, allocated `MBUF_WAITOK`, and keeps a request's mbufs until its reply, so each 1 MiB WRITE in flight holds 64. `netstat -m` showed 1248 of at most 2048 16 KiB clusters in use before, between, and after runs, unmounted too (inferred: the VM's two NICs' receive rings), and the pool shrank to 1305–1377 after slow runs, leaving 50–800 for NFS, or about 12 WRITEs of 1 MiB: the burst size. When the pool runs dry, the allocation sleeps seconds (inferred: until a periodic retry, as frees didn't wake it); its exact timer is unknown.
* **Why 64 KiB escapes:** the client keeps at most 128 async WRITEs in flight (`vfs.generic.nfs.client.max_async_writes`), which at 64 KiB hold at most 512 clusters.
* **Ruled out in znfsd:** the server was idle between bursts (2.7 CPU seconds in a 48 s write of 1 GiB); WRITE replies' pre-op attributes (a build omitting them was as slow, 146 s for 512 MiB); verifier changes, connection stalls, and TCP options.
* **znfsd's share:** 1 MiB WRITEs took the server 6.4 ms (median; 10.6 ms p90) against the kernel's 1.2 ms, so the Mac holds more in flight and stalls sooner ([Performance findings](#performance-findings)).
* **Read:** `rsize` 1 MiB, the server's cache dropped: 1 GiB in 1.55 s (660 MiB/s); 64 KiB, 2.67 s (385 MiB/s).
* **Unmeasured:** a Mac with more memory, or a physical one, whose pool may be larger; macOS 15.

FSINFO's `wtpref` of 64 KiB (`wtmax` 1 MiB), measured on 2026-12-02 against `20be8c7` plus that change, znfsd ReleaseSafe as root in a Fedora 45 VM (2048 MB, .10), each client in turn; 1 GiB writes, znfsd's RSS 4–5 MB throughout:

* **macOS 27.2** (`macos-27.2-quiet`, 4096 MB): `wsize=1048576` became 65536 (`nfsstat -m`), and 1 GiB `dd` through `umount` took 3.50, 3.20, and 3.13 s (207 s at 1 MiB before); with no `wsize`, 32768, taking 4.45, 5.14, and 5.80 s
* **Linux** (Fedora 45, kernel 7.2.11, `selinux=0`), `dd conv=fsync`, alternating with a build without the change: unset `wsize` became 65536 (`/proc/mounts`), 692, 542, 579, 636, 661, and 656 MiB/s at 2.4–2.5 server CPU seconds each; without the change, 1 MiB, 582, 636, 632, 731, 759, and 636 MiB/s at 1.1–1.2; `wsize=1048576` with the change kept 1 MiB: 890, 716, and 806 MiB/s
* **Windows 11** (`windows11-quiet`, 4096 MB, Client for NFS): `mount` showed `rsize=1048576, wsize=1048576` with and without the change; 1 GiB `Copy-Item`, warm, 11.1, 11.8, 10.1, and 9.1 s, against 11.6, 11.9, 11.5, and 7.3 s without

### Crash consistency

A server crash must lose nothing a reply promised: directory changes, new files, SETATTR, FILE_SYNC writes, and COMMITted data on disk, and held handles resolving after the restart. znfsd stores nothing of its own, so only the file system's outcomes matter.

**To do before the next audit:** build its tool, Zig guest tools in `tools/` as [tools/perf](tools/perf/README.md)'s are: a client that makes each kind of change (CREATE in each mode, MKDIR, SYMLINK, RENAME, REMOVE, LINK, SETATTR, FILE_SYNC WRITEs, UNSTABLE WRITEs then COMMIT), holds descriptors, and records each reply, a file written on the server and never synced as a control, then `echo b > /proc/sysrq-trigger` in the server right after the last reply; after the reboot, check each change on disk and reread the held descriptors through their handles, as an unprivileged `serve` with and without `CAP_DAC_READ_SEARCH`.

#### Audit at `84486ca`

*Before `60fb088`*, on 2026-12-04, with tools since removed; the file-system outcomes still bear on the present design.

* **VMs:** Fedora Cloud Base Generic 45-1.4 aarch64 (kernel 7.2.11-300.fc45), 3072 MB and 4 vCPUs each, server .10 and client .20 on the `znfsd` network, the client booted `selinux=0`
* **znfsd:** `zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe`, as root, registered with the VM's `rpcbind`, serving `/srv/crash` on the server's Btrfs root (`/dev/vda2`, the virtio disk) and `/srv/ext`, ext4 on a loop device over a file there
* **Crashes:** `echo b > /proc/sysrq-trigger` in the server right after the client's last reply, with a file written on the server just before and never synced as a control (lost every time, so the crash beat writeback)

| Point | How | Outcome |
| --- | --- | --- |
| After CREATE, MKDIR, RENAME, REMOVE, a FILE_SYNC WRITE, and COMMIT | SIGKILL after the replies | Held: all on disk, held handles resolved |
| VM crash after CREATE (EXCLUSIVE), MKDIR, RENAME, REMOVE, a FILE_SYNC WRITE, and UNSTABLE WRITEs then COMMIT | Twice | Held: each change on disk, the data whole |
| VM crash after SETATTR (mode and mtime), and after the EXCLUSIVE CREATE's SETATTR | Once each | Failed: the mode and times reverted; fixed since: SETATTR syncs |
| VM crash: handles from those replies | Twice | Failed: Btrfs gave the mount a new device number at each boot, then the handles' filesystem ID; fixed since: filesystem IDs come from UUIDs, and the kernel finds files by handle ([Opening by handle](#opening-by-handle)) |

The same VM crash, rerun on 2026-12-08 at `4c9e0fc` with the client holding 700 files (500 on `/srv/crash`, 200 on `/srv/ext`), held: each change on disk, the data whole, all 700 handles read back.

Unverified: a host power loss (the host's cache under the VM's disk); macOS and Windows clients; ext4 or XFS under a VM crash; an unprivileged `serve`.

### Opening by handle

Built, as [docs/reference.md](docs/reference.md) specifies: on Linux it needs `CAP_DAC_READ_SEARCH`, which `serve` uses when it has it (`--run-as` gives it up with root); a service manager grants it alone (systemd's `AmbientCapabilities=CAP_DAC_READ_SEARCH` with `User=`; [docs/guide.md](docs/guide.md#systemd) has the unit), and a `serve` started from a shell has none, finding files by last-known path only.

* **Verified on 2026-12-21 at `dcba740`**, the same with the capability ([Interoperability at `dcba740`](#interoperability-at-dcba740)).
* **Verified on 2026-12-14 at `4e0a2f7`**, from a Linux client in another VM, under [docs/guide.md](docs/guide.md#systemd)'s unit: a held file and a held directory resolved after a restart with the file renamed and then its directory renamed on the host, and went stale without the capability ([Interoperability at `4e0a2f7`](#interoperability-at-4e0a2f7)).
* **Verified on 2026-12-08 at `9ce5d1f`**, in a Fedora 45 VM (kernel 7.2.11, 4096 MB): `serve` under `systemd-run -p User=perf -p AmbientCapabilities=CAP_DAC_READ_SEARCH` (`CapEff` 0x4, that capability alone), exporting a directory on the VM's Btrfs root, mounted over loopback with `local_lock=all`; a file held open by the client was read after `serve` stopped, the file was renamed on the host in its directory, caches were dropped, and `serve` started again; without the capability, the same read answered `Stale file handle`, as [docs/reference.md](docs/reference.md)'s `Limit:` says.
* **Verified on 2026-12-04**, *before `60fb088`*, in a Fedora 45 VM (kernel 7.2.11, 3072 MB) as root, exporting `/srv/crash` on its Btrfs root with a Btrfs subvolume and an ext4 loop mount inside: handles from an in-process libnfsd (MNT and LOOKUP, then GETATTR from a fresh process) resolved after a restart, and after a reboot that changed Btrfs's device numbers (38 to 37, the subvolume's 70 to 66) and the loop device (7:0 to 7:1), all but a file moved to another directory before the reboot (stale, as [docs/reference.md](docs/reference.md)'s `Limit:` says); and the kernel's NFS client (`vers=3,tcp`, over loopback, `--no-portmap`) reread four held files and a held directory after two SIGKILLs and restarts of znfsd with the caches dropped, with a held file renamed on the host, then its parent directory moved, while znfsd was down.
* **Unverified:** removable media replugged under another device name (GPT ext4 and HFS+, on Linux and macOS); Linux `hfsplus` (whether its `f_fsid` follows the device number, it supports `name_to_handle_at`, and it reports birth times); XFS's `FS_IOC_GETFSUUID` (ext4 was tried); ZFS and F2FS.

### Portmapper peer credentials

Deferred. A `serve` started as its user registers, with `rpcbind` or `znfsd portmap`, as `unknown`, so any local user can undo its registrations or take them first, a `Limit:` in [docs/reference.md](docs/reference.md); one started as root with `--run-as` registers from a reserved port before dropping root, so on Linux its are the superuser's, but that needs root at start. `znfsd portmap` on macOS also takes no caller for the superuser, as any user there can bind a reserved port on a wildcard address and call loopback from it (shown on macOS 27.2 as UID 502); Linux hosts with `net.ipv4.ip_unprivileged_port_start` below 1024 (container runtimes often set 0) are open the same way, undetected. Peer credentials would give each registration its user's UID, as `rpcbind`'s owner strings do, so only that user (or root) could undo it.

* **Design:** `znfsd portmap` also listens on a Unix stream socket (record-marked RPC; mode 0666 under a root-owned directory, at `/var/run/rpcbind.sock` on Linux, where libtirpc and the kernel's own registrations look, and at a path of znfsd's on macOS), taking each caller's UID from `getpeereid` (macOS) or `SO_PEERCRED` (Linux): UID 0 is the superuser, others their own UID, as `rpcbind`'s owner strings are, so local users can't undo each other's either. Over loopback IP, SET and UNSET stay `unknown`'s on macOS whatever the port; on Linux the reserved-port rule stays only while `ip_unprivileged_port_start` is at least 1024, read at start. `serve` registers through `portmap.Client` over that socket when it exists, so its registrations are its user's; else over loopback IP.
* **Linux's `rpcbind`:** registering through `rpcbind.sock` makes `serve`'s registrations its user's there too, as `rpcbind` checks `SO_PEERCRED` on it.
* **macOS's `rpcbind`:** it didn't answer a DUMP over `/var/run/portmap.socket` within 5 s (that socket is launchd's on-demand trigger), so whether it takes registrations over a Unix socket at all is unknown; `serve` would go on registering with it over loopback IP.
* **Considered, stricter:** refusing SET and UNSET over loopback IP on macOS, taking them only over the Unix socket, as FreeBSD's `rpcbind` does without `-L`: stricter, but then every `serve` against `znfsd portmap` on macOS must use the socket, and older clients of the portmapper can't register.

### Curated root

Deferred until before libnfsd's first tagged release. [root.zig](src/libnfsd/root.zig) exports every module whole, so `sys`'s file-system calls, `fh`'s handle layout, `files.Files`'s resolution methods, `quota.Held`, and every struct's working fields (`Pool.held`, `Mount.records`) are as reachable as `service.run`. Meanwhile the [guide](src/libnfsd/README.md) draws the line, and its test in [root.zig](src/libnfsd/root.zig:372) holds those names in place.

* **Root:** re-exports only what the guide names, under the paths embedders use (Humboldt's included), so no embedder's imports change.
* **Internal:** everything else moves under `libnfsd.internal`, for znfsd, the fuzz targets, and tests; znfsd's uses of it then show what else embedders may want.

### File-system backends

Deferred. File-system calls pass through one narrow layer, [sys.zig](src/libnfsd/sys.zig) (stat, safe open, the `*at` calls, directory reading, reads and writes, sync, and capacity), which is where a `libnfsd.Fs` interface would go, letting embedders serve synthesized file systems (in memory for tests, SQLite or object stores, generated content, overlays). `std.Io` isn't the place: libnfsd uses it only for networking, waiting, and concurrency, and its file model lacks owners, modes, inodes, links, devices, and file-system IDs.

* **Identity:** the backend supplies file identity (file-system ID, inode, generation) and resolves handles; the path cache and the no-links `*at` rules become the local backend's own.
* **Access:** stays with the export rule's UID lists, above the interface; a virtual backend may refuse more its own way.
* **Procedures:** NFS's procedures and MOUNT's root lookup move behind the interface; RPC and protocol logic stay as they are.
* **In memory:** an in-memory backend comes with it, to prove the interface and speed up tests.

## Not planned

Considered and declined, each with why; [CHANGELOG.md](CHANGELOG.md) says what replaces those earlier builds had.

### NLM and NSM

Network locks need a lock manager and a status monitor, and the monitor's state number and monitored hosts must outlive restarts, which earlier builds kept in a state file; znfsd stores nothing. Clients lock locally instead, and NFS v4, deferred ([docs/reference.md](docs/reference.md#status)), carries locking in its own protocol.

### A config file and commands

Exports are `serve`'s arguments and nothing is stored, so there's no config file, state file, control socket, or commands to edit them live. A restart costs clients only a pause, as handles survive it ([docs/guide.md](docs/guide.md#file-handles-and-restarts)).

### Host-name matching

Clients are CIDRs, addresses, or `*`. A caller has only an address, so matching a name would mean a reverse lookup, whose answer whoever controls that address's DNS zone sets (inferred); earlier builds refused host and `*.domain` clients for want of it, too.

### crossmnt

An export stays on the file system its root is on, as Linux's server does without `crossmnt`, so its fileids are plain inode numbers. A server reaching files by path can't show the directory beneath a mount point as Linux's does ([ARCHITECTURE.md](ARCHITECTURE.md) §5); exporting the inner file system gives clients the same reach, under its own rule.

### Serving as root

As root, writers could make set-ID root programs and device nodes and read past file modes, so a client could take over the server; `serve` runs as the exports' owner, or drops root with `--run-as`. Prior art: Linux's server squashes root by default (`root_squash`).

### MOUNT versions 1 and 2

NFS v3 clients mount with version 3 ([RFC 1813](docs/specifications/rfc1813.txt) Appendix I), so versions 1 and 2 serve all but MNT: macOS's `showmount` asks version 1 by default, and at `4e0a2f7` its `/net` automounter asked version 1's EXPORT (seen at the server; `ls /net/HOST/` answered "Input/output error" to PROG_MISMATCH). At `9c2d5b2`, `/net` mounted by MNT version 3, never asking MNT in versions 1 or 2, given `locallocks` ([macOS `/net` at `9c2d5b2`](#macos-net-at-9c2d5b2)); macOS's `umount` sends UMNT in version 1, so versions 1 and 2 serve all but MNT.

### Groups

`--group` and `@GROUP` named a set of clients for several exports. With every export on one command line, repeating the CIDRs in each does the same, without names to check for being unknown or nested (inferred).
