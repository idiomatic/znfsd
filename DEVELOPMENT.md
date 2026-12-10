# Development

How to work on znfsd, for contributors and agents: building and testing, the routine reviews and their findings, and plans not yet built. [docs/reference.md](docs/reference.md) specifies what znfsd does, and [AGENTS.md](AGENTS.md) maps the docs for agents; [README.md](README.md) explains it for users, and [ARCHITECTURE.md](ARCHITECTURE.md) describes the mechanisms.

Everything [docs/reference.md](docs/reference.md) specifies is built. znfsd took its present design (one daemon user, UID lists, exports on the command line, nothing stored) at `60fb088`, on 2026-12-08; results from earlier commits below are marked *before `60fb088`*, and were of a root-run server with locking.

## Requirements

* **Zig:** 0.17.1 or later, as [build.zig.zon](build.zig.zon)'s `minimum_zig_version` and CI's pin say ([AGENTS.md](AGENTS.md) gives why)
* **Host:** Linux or macOS
* **Dependencies:** none outside the project

## Routine

Each routine covers only what changed since the commit it last looked at; update its row each time.

| Task | Scope | Last done | Commit |
| --- | --- | --- | --- |
| Code review | libnfsd and znfsd: correctness, clarity, and conformance to [docs/reference.md](docs/reference.md) and the [specifications](docs/specifications/README.md) | 2026-12-08 | `8072f78` |
| Security review | Untrusted AUTH_SYS clients, UID lists and the procedure classes, export confinement and symbolic-link races, owner override, resource limits, and `znfsd portmap` | 2026-12-10 | `ebc4ce1` |
| Documentation audit | [README.md](README.md), [ARCHITECTURE.md](ARCHITECTURE.md) and its figure, [SECURITY.md](SECURITY.md), [CHANGELOG.md](CHANGELOG.md), the component guides ([libnfsd](src/libnfsd/README.md), [znfst](test/torture/README.md), [process tests](test/process/README.md), [interop](test/interop/README.md), [perf tools](tools/perf/README.md)), the [specifications' index](docs/specifications/README.md), and this file, against the code and [docs/reference.md](docs/reference.md), and that file's own style | 2026-12-10 | `a911884` |
| Interoperability | Connectathon (`cthon04`: basic, general, and special, mounted with local locks) from current macOS, Linux, and Windows clients against an unprivileged `serve` with UID lists, handles across a restart with and without `CAP_DAC_READ_SEARCH`, and [`interop`](test/interop/README.md) in a Linux VM, per [Test tiers](#test-tiers) | 2026-12-08 | `0f1ba9f` |
| Performance baseline | Sequential read and write throughput (UNSTABLE writes included), metadata-heavy work (untar, `git status`, `rsync`), and latency by connection count, from Linux and macOS clients; profile the hot paths; record the numbers in [Performance](#performance) | 2026-12-01 | `a9f47b2` |
| Crash consistency | Crash the server's VM after each kind of reply, then check what's on disk and that held handles resolve after the restart; needs its tool first ([Crash consistency](#crash-consistency)) | 2026-12-04 | `84486ca` |
| Fuzzing campaign | Long ReleaseSafe `--fuzz` runs of every target ([Fuzzing](#fuzzing)), on macOS and as root on Linux; triage and fix what's found | 2026-12-08 | `2569968` |
| Spec traceability | Each [docs/reference.md](docs/reference.md) line to the code that implements it and a test that checks it, and behavior with no line; findings in [Traceability findings](#traceability-findings) | 2026-12-08 | `9ce5d1f` |
| libnfsd API review | The public surface embedders use (Humboldt first): minimal, consistent, documented, and stable | 2026-12-08 | `a25c3fc` |

Interoperability, Performance baseline, Crash consistency, Fuzzing campaign, and libnfsd API review last looked at a commit before `60fb088`, so each one's next run covers the whole of the present design. The Interoperability routine's `interop` part ran at `9ce5d1f` ([Test tiers](#test-tiers)); its Connectathon, macOS, and Windows parts haven't run since `60fb088`.

## Layout

| Path | Contents |
| --- | --- |
| [src/libnfsd/](src/libnfsd) | Embeddable server: RPC, XDR, NFS v3, MOUNT, portmapper, export rules with UID lists, and limits; file-system calls in [sys.zig](src/libnfsd/sys.zig), fuzz targets in [fuzz.zig](src/libnfsd/fuzz.zig); [guide](src/libnfsd/README.md) |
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

## Building and testing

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

`zig build check` compiles libnfsd, znfsd, `znfst`, their tests, the process tests, and the guest tools for `aarch64-macos`, `x86_64-macos`, and Linux with musl and glibc on `aarch64` and `x86_64`, emitting nothing, so code for another OS breaks here first; it takes under two minutes from cold caches on an M2, seconds after a change. Windows and Android aren't hosts, so it skips them.

Cross-compile static Linux binaries for test machines:

```sh
zig build -Dtarget=aarch64-linux-musl \
  -Doptimize=ReleaseSafe --prefix var/linux
```

## Fuzzing

Every parser of untrusted input has a target in [fuzz.zig](src/libnfsd/fuzz.zig), listed with its bounds in [SECURITY.md](SECURITY.md#parsers-of-untrusted-input):

| Target | Feeds |
| --- | --- |
| `fuzz record marking` | `rpc.record.read`: fragments of any length against a random record limit |
| `fuzz connection` | `server.serveConnection`: records over a socket pair, split into fragments at random, some lying about their lengths or cut short, from peers whose addresses vary, with a small pool so calls wait on each other; once a connection closes, its pool must hold nothing |
| `fuzz dispatch` | `server.dispatch` over TCP and UDP, every program over a scratch export whose `writers` and `readers` vary per input; up to eight calls an input, raw or built from parts: handles from earlier replies (at times with bytes changed) or forged to name a file outside the export, likely names, numbers, and bytes. No reply may hold the outside file's name or contents, nor answer a forged handle `NFS3_OK` |
| `fuzz replies` | `rpc.decodeReply`, as the portmapper client reads replies, at times with the awaited XID and a SUCCESS header, then GETPORT's and SET's results |

* **Failure:** an input fails on a panic, a leak, or an error log.
* **Own `Io`:** `fuzz connection` and `fuzz dispatch` serve on an `Io` of their own, allocating from `c_allocator`, as `Io.Threaded` frees a task just after waking its awaiter, which `testing.io`'s tasks would show as a leak.
* **Fixed inputs:** `zig build test` replays 300 pseudorandom inputs per target; to search, name one target: `zig build test --fuzz=1M -Doptimize=ReleaseSafe -Dtest-filter="fuzz dispatch"`.
* **CI:** every target in turn, as root on Fedora, ReleaseSafe: `--fuzz=100K` on each push, `20M` weekly (stopped at 5 hours), keeping `.zig-cache/f` (the corpus and the input in progress) and the log as an artifact when one fails.
* **Linux:** run `fuzz dispatch` and `fuzz connection` there too (a throwaway VM), where `openat2`, `fchmodat2`, and, given `CAP_DAC_READ_SEARCH`, `open_by_handle_at` come into play.
* **Smith's values:** Smith replays inputs eight bytes per value and maps out-of-range values to the minimum, so the harness draws whole `u64`s and reduces them itself, zero (exhausted input) meaning the common choice.

### Campaigns

* **Rounds:** run each target in rounds (`--fuzz=300K` for `fuzz dispatch` and `fuzz connection`, `5M` or `2M` for the rest) until its time is spent, each with a `--cache-dir` of its own under `var/`, so rounds grow one corpus and a failing round's `f/crash` (the failing input, as Smith's values) can be kept.
* **Linux VM:** `zig build --fuzz` can't compile in a 1 GB Linux container (killed out of memory, even with `-j1`), so on Linux run it as root in a Fedora VM of 4096 MB (`--provision cloud-init`, `setenforce 0`, Zig from [.github/zig.sh](.github/zig.sh)'s pinned tarball, and `HOME` set under `systemd-run`).
* **Replaying:** a saved input replays through a scratch test feeding it to the target's function as `Smith{ .in = bytes }`; a failure that depends on timing between tasks may not replay. `testing.allocator`'s leak report then names the size, and an allocation of `std.Io`'s own (a task's closure) points at the harness rather than libnfsd.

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
3. **Unprivileged daemon with kernel clients:** `znfsd serve` on the host as yourself, under the `nfs-ports` lock (`.coordination/README.md`). Every `rpcbind` tried (macOS 27.2; Alpine, Ubuntu, and Fedora) accepts registrations from non-root over loopback, and macOS's on-demand `rpcbind` starts when any user connects to `/var/run/portmap.socket`. Without a portmapper, use `--no-portmap` and mount with explicit ports ([README.md](README.md)). Clients mount with local locks (`local_lock=all`, `locallocks`, `-o nolock`).
4. **Full stack, isolated:** znfsd in a VM or container, kernel clients in terrarium VMs ([below](#vms-and-containers)): Connectathon from Linux and macOS clients, handles across a restart, and a Windows smoke test.

**CI** ([ci.yml](.github/workflows/ci.yml)) runs tiers 1 and 2 on Fedora and Alpine, x86_64 and aarch64, as root in privileged containers (the process tests' root cases included), and on macOS unprivileged; then [`interop`](test/interop/README.md) on Linux: the kernel's NFS client, with `local_lock=all`, against an unprivileged znfsd with UID lists in a network namespace of its own with `znfsd portmap`, and znfst against both a znfsd of its own and the running server. That's the share of tier 4 one Linux machine can do; macOS and Windows clients and Connectathon stay manual.

### Linux containers on a Mac

Apple's `container` (after `container system start`) runs static `aarch64-linux-musl` builds in 1 GB, with no NFS client in its kernel (6.18, `CONFIG_NFS_FS` unset, no modules; checked 2026-12-04), so `interop`'s kernel groups skip there and run only in CI's VMs or a terrarium Linux VM.

* **Process tests:** `zig build -Dtarget=aarch64-linux-musl --prefix DIR install process-build`, then `container run --rm --memory 1g --cap-add ALL -v DIR/bin:/t -e ZNFSD=/t/znfsd -e ZNFSD_PROCESS_ROOT=1 alpine:latest /t/process-test` as root, root cases included, and with `-u 65534:65534` as a user, where they skip. Set `ZNFSD_PROCESS_ROOT=1` only in such a throwaway container, never on the Mac. For glibc's NSS name lookups, build `-Dtarget=aarch64-linux-gnu` and run the same in `fedora:latest`.
* **libnfsd's tests:** `zig test src/libnfsd/root.zig -target aarch64-linux-musl -mcpu apple_m1 -lc --test-no-exec -femit-bin=DIR/libnfsd-test`, then `container run --rm --memory 1g -v DIR:/t alpine:latest /t/libnfsd-test`, as root (which has `CAP_DAC_READ_SEARCH`) and with `-u 65534:65534 -w /tmp` (as 65534 they make temporary directories in the working directory, so can't in `/`); `openat2`, `fchmodat2`, and `open_by_handle_at` come into play.
* **znfst:** `zig build -Dtarget=aarch64-linux-musl --prefix DIR torture install`, then `container run --rm --memory 1g -u 65534:65534 -v DIR/bin:/t alpine:latest sh -c 'cd /tmp && /t/znfst --server /t/znfsd'`, where inode reuse shows. Its self-tests build with `zig test -target aarch64-linux-musl -mcpu apple_m1 --test-no-exec -femit-bin=DIR/bin/torture-test --dep wire=libnfsd --dep libnfsd -Mroot=test/torture/selftest.zig -lc -Mlibnfsd=src/libnfsd/root.zig`.
* **`interop`:** as its [README.md](test/interop/README.md) says.
* **A portmapper:** Alpine has no `rpcbind`, so a `serve` there needs `znfsd portmap --run-as nobody &` started first, as root.

### VMs and containers

* **Reachability:** a container binds every port and is reachable from the host and every VM on `192.168.64.0/24`, but VMs' NAT addresses (`192.168.65.0/24`) couldn't reach it (as of 2026-11-25), and terrarium VMs can't reach each other on NAT. So the server runs in a VM on the named network `znfsd` (`terrarium network znfsd --subnet 192.168.213.0/24 --reserve ROLE=IP`, then `start --network znfsd:ROLE`), whose roles are `server` (.10), `fedora` (.20), `mac` (.30), and `win` (.40); the Mac is its `.1`.
* **Addresses:** Alpine guests may get a default route via their own named-network address; delete it for internet access. A VM with only a `169.254.x` address isn't getting DHCP; give it a static address on `192.168.64.0/24` with gateway `192.168.64.1` and DNS `1.1.1.1`.
* **Linux server:** in a Fedora 45 VM, run znfsd as a user under `systemd-run` (`-p User=perf`, adding `-p AmbientCapabilities=CAP_DAC_READ_SEARCH` to find files by handle), with Fedora's `rpcbind`, and read its log with `journalctl -u UNIT` (its SELinux refuses `-p StandardError=append:FILE`, the unit failing with status 222/STDERR). With `znfsd portmap` in `rpcbind`'s place (`systemctl stop rpcbind.socket rpcbind` first), query it with `rpcinfo -p 127.0.0.1`, as a bare `rpcinfo -p` tries `rpcbind`'s Unix socket and is refused.
* **Prepared layers:** `znfsd-fedora45-server` (an old build at `/usr/local/bin/znfsd`; install the one under test), `znfsd-fedora45-client` (`perf-client prep` and `user`, booted `selinux=0`, named `fedora`, cthon04 built in `/root/cthon04`), and `znfsd-windows11-nfs` (Client for NFS enabled). Save newly prepared clients as new layers rather than changing shared ones.
* **Clocks:** VMs' clocks can differ by minutes (about 2,277 s between two Fedora clients on 2026-12-08).
* **Debugging:** `tcpdump -vv` on the server shows NFS statuses and RPC failures; Debug builds log every RPC call (`debug(libnfsd)`), which shows what a client sent.
* **Clients:** test against each supported one, macOS 15.8+, Linux 6.12+, and Windows 10+. Boot install media from `~/Developer/Images` read-only, and run VMs without audio, at 4096 MB or less.

### Connectathon

* **Linux client:** clone `git://git.linux-nfs.org/projects/steved/cthon04.git` on a client with `gcc`, `make`, `libtirpc-devel`, `nfs-utils`, and `time` (general needs `/usr/bin/time`), build with `make`, then run `./server -b -g -s -o vers=3,proto=tcp,local_lock=all -p EXPORT -m MOUNTPOINT SERVER` as root, with root's UID (0) and the test user's among the export's `writers`; the lock suite needs network locks, which znfsd doesn't serve. It unmounts when it passes, so remount before the user's runs.
* **As a user:** run each suite as one, to cover a caller who isn't root: `cd SUITE && NFSTESTDIR=MOUNTPOINT/DIR ./runtests -t`. Copy the tree for the user with `cp -a`, as newer timestamps make a suite rebuild, which fails under `dash`.
* **Reading results:** on 2026-12-08 the script's own `bash` (Fedora 45's 5.3.15) crashed with SIGSEGV after "All tests completed" (`procsub_clear` in `termsig_handler`), exiting 139 and leaving the mount, though every suite passed; read the log's summaries, not the exit status. General's summary reads 0.0 s throughout, as its compiles take 0.1–0.4 s; its `.time` files on the mount show them.
* **Images:** Fedora's Cloud Base Generic image (`terrarium start --provision cloud-init`) serves as client and server; Ubuntu's desktop ISO as a client with `--provision cloud-init --tweak ubuntu-no-welcome` (its live session needs `pkg-config` too).
* **macOS client:** it lacks developer tools, so build on the host: in `tests.init.sh`'s MacOSX case, add `-DSTDARG` and `-std=gnu89` with clang's newer errors downgraded (`-Wno-error=` for `implicit-function-declaration`, `implicit-int`, `int-conversion`, `incompatible-function-pointer-types`, `incompatible-pointer-types`, and `return-type`), then `make FSTYPE=nfs OS=MacOSX` (`tools/` fails to build and isn't needed), and send the built tree to the VM as a tarball. In the VM, mount as the user with `mount_nfs -o vers=3,tcp,locallocks`, run basic with `runtests -t`, and special by copying its built directory into its test directory and running `sh runtests` there. General compiles code on the mount, so it needs the developer tools in the VM.
* **Long names:** Linux and macOS clients refuse names past 255 bytes themselves, from PATHCONF, so they never send znfsd one; the loopback tests and znfst cover NAMETOOLONG.

### macOS clients

* **Network-volume prompt:** macOS asks before an app reads a network volume, and a background process like terrarium's helper can't be asked, so its reads block, then fail with "Operation not permitted". Run tests from Terminal in the VM's GUI (`exec` of `open -a Terminal SCRIPT` runs one there), allowing its prompt once, and write results to a local file for `exec` to read; a script can wait on a local flag file for the next step.
* **Tools:** the VM has no Python without developer tools, so build test programs on the host.

### Handles across a restart

From a Linux client, hold files open (`perf-client` or `exec 3<FILE`), restart `serve`, and read them again; with `CAP_DAC_READ_SEARCH` granted, also rename a held file on the server while znfsd is down, which only the kernel's lookup by handle finds. See [Opening by handle](#opening-by-handle) for what's verified.

### Windows clients

* **Client for NFS:** `Enable-WindowsOptionalFeature -Online -FeatureName ServicesForNFS-ClientOnly,ClientForNFS-Infrastructure -All` (Pro or better; no restart), which the `windows11` layer lacks.
* **Mounting:** `mount -o anon,nolock`; anon sends UID and GID 4294967294, so list that UID in the export's `writers` or `readers`. Its `umount` returns before it sends UMNT, a few seconds later.
* **Unverified:** Windows decides from a file's owner and mode bits whether it may write, and files show the daemon's user as owner, not 4294967294, so it may take writable files for read-only (inferred); check, and record a finding if so.
* **Quirks:** `windows11-quiet`'s clock ran 8 hours ahead (inferred: Pacific time read from a UTC clock), and `znfsd-windows11-nfs`'s 8 h 38 min on 2026-12-08, so copies carry future modification times. Its connections end with resets, each logged as `tcp read: ...: ConnectionResetByPeer`, harmlessly. It writes back lazily, so changes reach the server a while after a command returns.

## Releases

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

## Open

Findings not yet fixed or accepted, results that bear on them, and plans not yet built; each moves into the docs that specify znfsd when it's settled or built.

### Findings

A routine's open findings go in a section of their own here, named for the routine, and leave it when fixed or accepted as a `Limit:` line in [docs/reference.md](docs/reference.md) ([AGENTS.md](AGENTS.md)'s Docs line lists what else each change keeps current); a protocol-test finding's case also goes in [known.zig](test/torture/known.zig) until it's fixed. Security findings stay out of issues, commit messages, and anything pushed until fixed or accepted.

### Review findings

From the code review of `f9ff801..8072f78` (2026-12-08), in three parts read whole; proven by a scratch test unless marked inferred; each leaves this list when fixed or accepted as a `Limit:` line. None open; the two it raised for the security audit are assessed under [Security audit findings](#security-audit-findings) (M4, L1).

### Security audit findings

From the security audit of the whole codebase at `ebc4ce1` (2026-12-10), the first since `60fb088`, read whole and serially: libnfsd, znfsd, CI and release scripts, and the guest tools. Proven by a scratch test (in-process on macOS 27.2, and in Apple's `container` as Alpine on Linux 6.18) unless marked inferred; each leaves this list when fixed or accepted as a `Limit:` line where it applies. Not for issues, commit messages, or anything pushed until settled.

#### High

* **H1: any process on an admitted host claims any UID, the server's own local users included:** NFS and MOUNT take AUTH_SYS from any source port ([nfs.zig:309](src/libnfsd/nfs.zig:309), [server.zig:140](src/libnfsd/server.zig:140)), so the UID lists trust each unprivileged process on a host, not its kernel, as [SECURITY.md](SECURITY.md)'s Trust row says ("trust the hosts it admits to tell their users' UIDs truly"); and a CLIENT of `*`, the default ([arguments.zig:91](src/znfsd/arguments.zig:91)), admits loopback.
  * **Attacker:** any unprivileged user on an admitted client, or on the server itself over loopback; [SECURITY.md](SECURITY.md)'s row for local users names no such path, a missing boundary.
  * **Impact:** claiming a writer's UID (the default writer is the daemon's own UID, which GETATTR of the MNT root shows any caller) reads and writes every export as the daemon's user; proven: CREATE as a listed writer's UID from port 50000.
  * **Fix options** (decision): (a) refuse calls from source ports of 1024 and up, as Linux's `secure` default, which every supported client meets with its default `resvport` (Windows' inferred), with a `Limit:` that macOS hosts let any user bind a reserved port on a wildcard address, so the check means nothing for calls from a macOS client, or from loopback on a macOS server; (b) also leave loopback out of `*`, admitting the server's own users only by an explicit `127.0.0.1` or `::1` CLIENT; (c) accept, rewording the Trust row and adding a `Limit:`. Recommended: (a) and (b).

#### Medium

* **M1: the default CLIENT `*` opens an export to every host that reaches the port:** with writers defaulting to the daemon's UID, which GETATTR (class any) of the MNT root reveals, any host on the network writes the export as its owner. It's the documented AUTH_SYS `Limit:`, but by default rather than by choice; Linux's `exportfs` also exports a path given no client to every host, but warns, suggesting `*` be written out. Fix options (decision): require CLIENTS in each export, or default to loopback only; else keep `*` and log a warning at start for each `*` rule with writers.
* **M2: NFS over UDP is a reflection amplifier:** an attacker who MNTs over TCP from its own address holds handles that answer from any address, so a READ or READDIRPLUS datagram with a forged source (a victim's address that some rule admits, every address under `*`) and a claimed reader UID returns up to 64 KiB, fragmented, to the victim ([server.zig:211](src/libnfsd/server.zig:211)). Proven: a 120-byte AUTH_NONE READ drew a 65,128-byte reply (542×), a 132-byte READDIRPLUS 43,192 bytes (327×); the portmapper refuses UDP DUMP to others for exactly this ([portmap.zig:276](src/libnfsd/portmap.zig:276)). Fix options (decision): (a) serve NFS and MOUNT over TCP only, as current Linux distributions' nfsd does by default (`nfs.conf`'s `udp=n`; inferred), as every supported client mounts over TCP by default (Windows' inferred), keeping the portmapper's UDP; (b) answer UDP calls only for rules with a CIDR client, never `*`; (c) cap UDP replies at a few times their call, answering larger ones over TCP only (clients see `rsize` fail over UDP). Recommended: (a).
* **M3: writers make set-UID programs of the daemon's user, and set-GID ones of its groups:** SETATTR, CREATE, MKDIR, and MKNOD keep the mode's `0o7000` bits ([nfs.zig:895](src/libnfsd/nfs.zig:895), [nfs.zig:1097](src/libnfsd/nfs.zig:1097), [nfs.zig:1300](src/libnfsd/nfs.zig:1300)), and the OS lets the daemon set them on its own files, a group being one of its supplementary groups (`chown` before `chmod`, so nothing clears it). Proven: SETATTR `04755` and CREATE `06755` kept; SETATTR of group 100 (a supplementary group) with `02755` kept. Attacker: a writer, and anyone with a shell on the server who can reach the export path (local users; the writer themselves, if they have an account). Impact: code running as the daemon's user (its other files, `~/.ssh`), or in its groups (`admin`, `docker`, `wheel`: as an exports' owner, macOS's first user is `admin`); [docs/reference.md](docs/reference.md)'s Not root weighed only set-ID root programs. Fix: clear `S_ISUID` always and `S_ISGID` on non-directories (`S_ISGID` on directories only inherits a group), as Samba's default `create mask` (0744) does, with a `Limit:` line; or an export option to keep them.
* **M4: `CAP_DAC_READ_SEARCH` reads past modes** (the code review's first note): granted as [README.md](README.md)'s systemd unit grants it for kernel handles, it holds in the effective set throughout, so READ ([nfs.zig:558](src/libnfsd/nfs.zig:558)), READDIR and READDIRPLUS ([nfs.zig:748](src/libnfsd/nfs.zig:748)), and LOOKUP read files and directories whose modes deny the daemon's user, for readers too, while ACCESS answers by mode ([nfs.zig:206](src/libnfsd/nfs.zig:206)), against [ARCHITECTURE.md](ARCHITECTURE.md) §8's "readers get only what modes allow". Proven on Linux: as UID 65534 with only that capability, a reader READ root's `0600` file whole while ACCESS denied READ; without the capability, ACCES. Attacker: any reader, for files in an export others own (another user's private file, a root-owned key). Fix options (decision): (a) keep the capability permitted but not effective, from start (`capset`, before any thread is made, so threads inherit it), raising it in the calling thread only around `open_by_handle_at` ([sys.zig:779](src/libnfsd/sys.zig:779)), which waits on nothing between; this also limits a compromised daemon; (b) refuse in userspace what the mode bits deny before opening (racy, and LOOKUP's search permission still bypassed); (c) accept, with a `Limit:` beside [docs/reference.md](docs/reference.md)'s Kernel resolution and README's unit. Recommended: (a).

#### Low

* **L1: a nested export's root, and which of its files exist, are told to callers its rule refuses** (the code review's second note): LOOKUP of a nested export root answers OK with its handle and attributes, and READDIRPLUS lists them, by the parent's rule alone ([nfs.zig:477](src/libnfsd/nfs.zig:477), [nfs.zig:621](src/libnfsd/nfs.zig:621)); and `find` resolves a handle before checking its export admits the host ([nfs.zig:412](src/libnfsd/nfs.zig:412)), so a host admitted by any rule gets ACCES for a handle that resolves in an export refusing it and STALE for one that doesn't. Proven: from a host the nested rule refuses, and as a UID that isn't its reader, LOOKUP answered OK with mode, owner, and fileid, and GETATTR of the handle ACCES; a made-up inode in it STALE. On macOS, whose generations are 0, inodes can be counted that way (inferred), and every lookup costs the stats and kernel lookups strangers are spared. Fix options (decision): (a) for a nested export root, check its rule for the host and the procedure's class: LOOKUP ACCES, and READDIRPLUS lists it without attributes or handle, as a mount point it can't reach; and in `find`, match the handle's export root (`exportWithId`) for the host before resolving, answering ACCES whatever the handle; (b) accept, as READDIR shows names and fileids anyway. Recommended: (a).
* **L2: an owner override's restore lands on whatever file then has the name:** `openOwned` grants and restores the mode by name, through `chmodIn` ([sys.zig:483](src/libnfsd/sys.zig:483), [sys.zig:490](src/libnfsd/sys.zig:490)), so an atomic swap or rename-over between them gives another of the daemon's files the first one's mode, and leaves the first with read and write granted; `chmodInOrdered` ([sys.zig:503](src/libnfsd/sys.zig:503)) has the same gap. Proven on Linux with `renameat2(RENAME_EXCHANGE)` racing overrides: the swapped-in `0600` file was left `0044`, at the first or second try. Attacker: a local user who can write a directory in an export (and, with H1, trigger the override as a writer); a writer alone gains nothing, as SETATTR sets any mode. Impact (inferred): with a hard link to a daemon-owned file outside the export, which macOS lets any user make to a file they can reach by path (checked: linking a root-owned file in `/Library/Preferences` succeeded) and Linux's `protected_hardlinks` refuses, that file's mode widens, so it's readable. Fix: change and restore the mode through a descriptor held on the file, checked to be the handle's (on Linux, `fchmodat2` with `AT_EMPTY_PATH` on an `O_PATH` descriptor; on macOS, `fchmod` on one opened without read or write; both unverified), else skip the restore unless the name still names the file.
* **L3: MNT resolves any path it's given, following links, before checking it's in an export** ([mount.zig:271](src/libnfsd/mount.zig:271)): `realpath` of a client's path walks wherever it leads, so an admitted host can make the daemon trigger automounts (macOS's `/net/HOST`, Linux autofs maps), connecting to hosts of its choosing, or stall MOUNT's UDP socket on a hung mount (inferred; not run). Fix: refuse, before resolving, a path that doesn't begin, by whole components, with an export path whose rule admits the host, and resolve it without following links (a link inside an export then mounts only by its target's own path).
* **L4: `serve` refuses only an effective UID of 0** ([daemon.zig:171](src/znfsd/daemon.zig:171)): started as another user but holding capabilities (ambient `CAP_DAC_OVERRIDE`, `CAP_FOWNER`, `CAP_CHOWN`, `CAP_FSETID`, `CAP_MKNOD` from a service manager) or a real or saved UID of 0, it serves with them, so writers could chown to root and make set-ID root programs and devices, as Not root forbids (inferred). Fix: on Linux, at start, refuse any permitted capability but `CAP_DAC_READ_SEARCH`, and a real or saved UID of 0 (`getresuid`), exiting 2 as for root.
* **L5: `znfsd portmap` without `--run-as` parses network input as root:** started as root to bind port 111, it keeps root throughout unless `--run-as` is given ([portmapper.zig:53](src/znfsd/portmapper.zig:53)), where `rpcbind` runs as its own user (`-u rpc`) (inferred). Fix: default `--run-as` to `nobody` when started as root, or require it.
* **L6: CI leaves its token in `.git/config` for jobs running the project's code:** `actions/checkout` persists credentials by default ([ci.yml:58](.github/workflows/ci.yml:58), [ci.yml:122](.github/workflows/ci.yml:122)), so the tests and fuzz targets run beside a read-only token they don't need. Fix: `persist-credentials: false` on every checkout but the release job's, which needs none either (`gh` takes `GH_TOKEN`).

#### Held

Checked and found sound: link-free opens in every component (`openat2` with `RESOLVE_NO_SYMLINKS`, `O_NOFOLLOW_ANY`) and descriptor-relative changes; `..` stopping at export roots; handles resolved only in their export and on its root's file system, forged kernel handles answered only for paths in the export; export roots kept from RENAME, RMDIR, and LINK; the procedure classes in `find` for every procedure, RENAME's and LINK's second handle included; AUTH_NONE as 65534 and other flavors AUTH_TOOWEAK; every XDR read bounds-checked; `--run-as`'s order (bind, register as root, then `initgroups`, `setgid`, `setuid` in every thread, checked, no capability kept, before any call is read); limits per address, per /48, and in all, timeouts, the buffer budget, and throttled logs; the portmapper's owners, its UDP DUMP refusal, and its client's random XIDs and replies only from the address called; CI's pins (actions by commit, images by digest, Zig by SHA-256) and read-only token outside `release`; the guest tools' temporary directories (made fresh, never followed).

#### Not covered

* **Spoofed loopback sources:** whether macOS drops a datagram from another host claiming `127.0.0.1` to `znfsd portmap`, which would let it SET and UNSET (`isLocal`); Linux drops such martians
* **Clients' reserved ports:** whether Windows' client calls from one, which H1's fix (a) needs (inferred yes, by its `UseReservedPorts`)
* **Not run:** L3's automount trigger, L4 and L5, any fuzzing (the Fuzzing campaign routine is due); the kernel's handling of forged kernel handles, which `open_by_handle_at` decodes with `CAP_DAC_READ_SEARCH`
* **Read lightly:** [cli.zig](src/znfsd/cli.zig) and [arguments.zig](src/znfsd/arguments.zig) (trusted input), [uncancelable.zig](src/libnfsd/uncancelable.zig), znfst, and the perf tools beyond [guest.zig](tools/guest.zig)

### Documentation audit findings

From the documentation audit at `a911884` (2026-12-10); no doc disagrees with the code over intended behavior. Each leaves this list when settled.

* **Low: unchecked copies:** [ARCHITECTURE.md](ARCHITECTURE.md) §14 lists the build's entry points and CI's steps, but no test checks it against `zig build -l` or [ci.yml](.github/workflows/ci.yml), as [layering.zig](src/layering.zig) checks the reference's Usage block against [usage.txt](src/znfsd/usage.txt); [README.md](README.md) no longer repeats that block, linking to it instead. Fix: extend [layering.zig](src/layering.zig) to §14's entry points
* **Low: `znfsd` with no arguments prints help** ([cli.zig:62](src/znfsd/cli.zig:62)), which [docs/reference.md](docs/reference.md)'s Usage doesn't say
* **Low: a docs reorganization in the first release's notes:** [CHANGELOG.md](CHANGELOG.md)'s Changed line about moving the spec into [docs/reference.md](docs/reference.md) isn't a change users notice; drop it

### Traceability findings

Found by the Spec traceability routine ([Routine](#routine)) at `9ce5d1f`; each leaves this list when the spec, a test, or the code settles it.

* **Untested, worth a test:** znfst's `--target` without `--profile` and an XPASS failing the run; GIDs ignored by the UID lists; `serve` writing no file; two `serve`s at one portmapper, the second refused registration; `portmap`'s TCP limits
* **Checked only by hand:** the oldest supported clients (macOS 15.8, Linux 6.12, Windows 10), as the Interoperability routine ran the newest, and macOS and Windows not since `60fb088`; Linux's kernel resolution under an ambient `CAP_DAC_READ_SEARCH` (at `9ce5d1f`, in a Fedora 45 VM); release tags and archives, which run only on a tag; and nothing rejects an action or image pinned by tag rather than digest in [ci.yml](.github/workflows/ci.yml)

### API review findings

From the libnfsd API review at `a25c3fc`, *before `60fb088`*, against Humboldt's agent (`agent/nfs.zig` and `agent/agent.zig` in Humboldt's repository, at its `1287404`), znfsd, and the tests; each leaves this list when settled. The [guide](src/libnfsd/README.md)'s names are held in place by a test in [root.zig](src/libnfsd/root.zig:372) ("everything the guide names exists, and the guide names nothing else"), whose minimal server compiles and runs as a test too.

* **High: Humboldt doesn't build against libnfsd:** [`Mount.init`](src/libnfsd/mount.zig:94) takes the `Files`, and Humboldt's `agent/nfs.zig` still calls `.init(gpa, n.table)` (checked with `zig build agent` there, which also fails on two zsmbd changes); it also uses `MapEntry`, `Ids`, `Table.maps`, and `Options.read_only`, which libnfsd doesn't have (its rules want `writers` and `readers`). Proposed: Humboldt's to fix, with nothing in libnfsd; libnfsd's own test of the guide stands in for an embedder to catch the next break.
* **Low: `service.Config` and `server.ConnectionOptions` differ:** [`Config`](src/libnfsd/service.zig:28) copies `max_record`, `max_calls`, and `observer` but can't set the timeouts or `pool` that adopted connections can, and `serveUdp` takes an observer alone. Proposed: `Config.connections: server.ConnectionOptions` in their place (breaks znfsd's [daemon.zig](src/znfsd/daemon.zig) and [portmapper.zig](src/znfsd/portmapper.zig), not Humboldt).

### Performance findings

Found by the [Performance](#performance) baseline, *before `60fb088`*; each leaves this list when fixed or disproved.

* **Reply buffers allocated per call:** each TCP call allocates its reply buffer and frees it when it ends, and large blocks are mapped afresh (musl's malloc maps blocks past about 128 KiB from the OS), so each 1 MiB READ faults in its pages anew. In-process 1 MiB READs on macOS (ReleaseFast) took 0.22 CPU seconds per GiB, and 0.12 with one reply buffer reused throughout, so reuse would halve that (measured in-process only, not over the network). It doesn't fit the pool simply: a buffer kept by an idle slot either escapes the budget (16 slots × 1024 connections × 1 MiB) or holds budget no call will free, which a call waiting for room would wait on; it needs a cache the pool can reclaim from when a call waits.
* **`nconnect=4` slower, inconsistently:** run A's `nconnect=4` ran 15,000–16,000 IOPS with p99 near 32 ms, where one connection ran 18,000–26,000; in run B, 10,341 against 16,144, with the allocator's self time 21.0% against 4.8%, but a later paired run had it faster (13,244 against 7,323), and the spot check at `4c9e0fc`, on libc's malloc, 28,255 against 34,141. Inferred: more threads allocating at once; per-address caps (128 connections, 64 MiB of buffers) are far above 4 connections × 16 jobs of 4 KiB reads, so they're unlikely.
* **Reads on `sync` mounts:** run A read at 370–391 MiB/s with 3.9–4.7 CPU seconds, against the kernel's 829 MiB/s with 0.8; cause unknown, not profiled.
* **1 MiB WRITEs slower than the kernel's:** from the Mac, 6.4 ms each at the server (median, about 13 in flight), against the kernel's nfsd's 1.2 ms, and 1 GiB at 64 KiB in 2.3–5.0 s against 1.3 s; not profiled. Candidates: the record buffer growing by doubling as bytes arrive (copying, and fresh pages from the allocator), and opening the file per call. It made macOS's client [limit](docs/reference.md) bite harder (207 s against 56 s for 1 GiB at 1 MiB). Linux clients wrote at 674–826 MiB/s in run A, so it shows mostly as latency.

### Performance

Every measurement here is *before `60fb088`*: znfsd ran as root, acting as each caller, with locking. znfsd runs as one user and switches no credentials per call (run B's randread profile spent 4.5% in `prepare_creds`) and serves with UID lists, so rerun the baseline before comparing. [tools/perf](tools/perf/README.md) holds the tools and how to run them, its server as the export's owner.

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

Built, as [docs/reference.md](docs/reference.md) specifies: on Linux it needs `CAP_DAC_READ_SEARCH`, which `serve` uses when it has it (`--run-as` gives it up with root); a service manager grants it alone (systemd's `AmbientCapabilities=CAP_DAC_READ_SEARCH` with `User=`; [README.md](README.md) has the unit), and a `serve` started from a shell has none, finding files by last-known path only.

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

Exports are `serve`'s arguments and nothing is stored, so there's no config file, state file, control socket, or commands to edit them live. A restart costs clients only a pause, as handles survive it ([README.md](README.md#file-handles-and-restarts)).

### Host-name matching

Clients are CIDRs, addresses, or `*`. A caller has only an address, so matching a name would mean a reverse lookup, whose answer whoever controls that address's DNS zone sets (inferred); earlier builds refused host and `*.domain` clients for want of it, too.

### crossmnt

An export stays on the file system its root is on, as Linux's server does without `crossmnt`, so its fileids are plain inode numbers. A server reaching files by path can't show the directory beneath a mount point as Linux's does ([ARCHITECTURE.md](ARCHITECTURE.md) §5); exporting the inner file system gives clients the same reach, under its own rule.

### Serving as root

As root, writers could make set-ID root programs and device nodes and read past file modes, so a client could take over the server; `serve` runs as the exports' owner, or drops root with `--run-as`. Prior art: Linux's server squashes root by default (`root_squash`).

### MOUNT versions 1 and 2

NFS v3 clients mount with version 3 ([RFC 1813](docs/specifications/rfc1813.txt) Appendix I); only macOS's `showmount` asks version 1 by default, and `-3` covers it.

### Groups

`--group` and `@GROUP` named a set of clients for several exports. With every export on one command line, repeating the CIDRs in each does the same, without names to check for being unknown or nested (inferred).
