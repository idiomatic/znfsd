# Development

How to work on znfsd. [AGENTS.md](AGENTS.md) is the specification; [README.md](README.md) explains it for users, and [ARCHITECTURE.md](ARCHITECTURE.md) describes the design.

Everything [AGENTS.md](AGENTS.md) specifies is built, save what [To do](#to-do) lists: host-name matching. At `0f1ba9f`, Linux 7.2 (Fedora 45) passed Connectathon's basic, general, special, and lock suites, as root and as a user, recovered its locks after a server restart and a client crash, wrote into a write-and-search-only (0300) directory as a user, and passed `interop` with its kernel groups required; macOS 27.2 passed basic, special, and lock (its own `rpc.statd` drops a restart's notice, so it doesn't reclaim, retested at `0f1ba9f`); blocked locks were granted within milliseconds between Linux and macOS both ways and between two Linux clients; Windows 11 mounted through a map, wrote, copied, renamed, locked, shared, and deleted; and `--run-as` served, locked, and took CLI edits as real root, with two [findings](#interoperability-findings). At `e9c4ce7`, Linux also kept its handles across a restart and renames on the server, a removed and remade file's old handle going stale, and Windows listed a 20,000-entry directory whole. The code and security reviews' findings at `6ade490` are all fixed or accepted as limits (noted in [AGENTS.md](AGENTS.md)); the security audit at `f9ff801` left [findings](#security-audit-findings). A [performance baseline](#performance) at `a9f47b2` left [findings](#performance-findings) open, among them unsynced directory changes (since fixed), and a [crash-consistency audit](#crash-consistency) at `84486ca` left [findings](#crash-consistency-findings), fixed since; a documentation audit at `6ade490` left [findings](#documentation-findings); the [fuzzing campaign](#campaign-of-2026-12-08) at `2569968` found nothing; [spec traceability](#traceability) at `6781d59` traced every [AGENTS.md](AGENTS.md) line to code and checks, leaving [findings](#traceability-findings); the libnfsd API review hasn't been done.

## Requirements

* Zig 0.17+
* A Linux or macOS host

There are no external dependencies.

## Routine

Each covers only what changed since the commit it last looked at.

| Task | Scope | Last done | Commit |
| --- | --- | --- | --- |
| Code review | libnfsd and znfsd: correctness, clarity, and conformance to [AGENTS.md](AGENTS.md) and the [specifications](docs/specifications/README.md) | 2026-12-08 | `f9ff801` |
| Security review | Untrusted AUTH_SYS clients, export confinement and symbolic-link races, identity switching and `--run-as`, NLM and NSM, resource limits, and the control socket | 2026-12-08 | `f9ff801` |
| Documentation audit | [README.md](README.md), [ARCHITECTURE.md](ARCHITECTURE.md) and its figure, [SECURITY.md](SECURITY.md), [CHANGELOG.md](CHANGELOG.md), the component guides ([libnfsd](src/libnfsd/README.md), [znfst](test/torture/README.md), [interop](test/interop/README.md), [tools](tools/perf/README.md)), [examples/znfsd.conf](examples/znfsd.conf), and this file against current behavior and [AGENTS.md](AGENTS.md) | 2026-12-04 | `6ade490` |
| Interoperability | Connectathon (`cthon04`), lock recovery (server restart, client crash), and blocked-lock grants across clients from current macOS, Linux, and Windows clients, `--run-as` as root, and [`interop`](test/interop/README.md) in a Linux VM, per [Test tiers](#test-tiers) | 2026-12-08 | `0f1ba9f` |
| Performance baseline | Sequential read and write throughput (UNSTABLE writes included), metadata-heavy work (untar, `git status`, `rsync`), and latency by connection count, from Linux and macOS clients; profile the hot paths; record the numbers in [Performance](#performance) | 2026-12-01 | `a9f47b2` |
| Crash consistency | Kill the daemon at many points (mid-write of the state and config files, during restart notices); check the state file, the config file, the NSM state number, handles, and lock recovery afterward; crash the server's VM after replies and check what's on disk | 2026-12-04 | `84486ca` |
| Fuzzing campaign | Long ReleaseSafe `--fuzz` runs of every target ([Fuzzing](#fuzzing)), on macOS and as root on Linux; triage and fix what's found | 2026-12-08 | `2569968` |
| Spec traceability | Each [AGENTS.md](AGENTS.md) line to the code that implements it and a test that checks it, in [docs/traceability.md](docs/traceability.md); behavior with no line | 2026-12-08 | `6781d59` |
| libnfsd API review | The public surface embedders use (Humboldt first): minimal, consistent, documented, and stable | 2026-12-08 | `a25c3fc` |

## Layout

| Path | Contents |
| --- | --- |
| [src/libnfsd/](src/libnfsd) | Embeddable server: RPC, XDR, NFS v3, MOUNT, NLM, NSM, portmapper, limits, and state-storage hooks; file-system calls in [sys.zig](src/libnfsd/sys.zig), fuzzing in [fuzz.zig](src/libnfsd/fuzz.zig); [guide](src/libnfsd/README.md) |
| [src/znfsd/](src/znfsd) | CLI daemon: arguments ([cli.zig](src/znfsd/cli.zig)), ephemeral exports ([ephemeral.zig](src/znfsd/ephemeral.zig)), the config file ([config.zig](src/znfsd/config.zig)), atomic file replacement ([durable.zig](src/znfsd/durable.zig)), the state file ([state.zig](src/znfsd/state.zig)), commands ([commands.zig](src/znfsd/commands.zig)), the control socket ([control.zig](src/znfsd/control.zig)), the daemon ([daemon.zig](src/znfsd/daemon.zig)), `znfsd portmap` ([portmapper.zig](src/znfsd/portmapper.zig)), and activity for `znfsd activity` ([activity.zig](src/znfsd/activity.zig)) |
| [test/torture/](test/torture/README.md) | `znfst`, the protocol test client, and its suites; see its [README.md](test/torture/README.md) |
| [test/process/](test/process/README.md) | The process tests ([process.zig](test/process/process.zig), `zig build process`, and in `zig build test`): the built `znfsd` as processes of its own, unprivileged, for signals, restarts, the state file, and the descriptor limit, and root cases run only opted in, as root in a container; see its [README.md](test/process/README.md) |
| [test/interop/](test/interop/README.md) | `interop` ([interop.zig](test/interop/interop.zig), `zig build interop`), the interoperability tests: Linux's NFS client, the CLI, and `znfst` against a running znfsd; see its [README.md](test/interop/README.md) |
| [.github/](.github/workflows/ci.yml) | CI ([ci.yml](.github/workflows/ci.yml)), Zig pinned by SHA-256 ([zig.sh](.github/zig.sh)), and release archives ([dist.sh](.github/dist.sh)); see [Releases](#releases) |
| [src/layering.zig](src/layering.zig) | The test holding modules to [ARCHITECTURE.md](ARCHITECTURE.md#module-dependencies)'s dependency list, and `help`'s text to [AGENTS.md](AGENTS.md)'s Usage block, run by `zig build test` |
| [examples/znfsd.conf](examples/znfsd.conf) | An annotated config file, which a test in [config.zig](src/znfsd/config.zig) parses so it can't rot |
| [tools/perf/](tools/perf/README.md) | `perf-server` and `perf-client`, the performance baseline's guest tools (`zig build perf`); see its [README.md](tools/perf/README.md) |
| [tools/crash/](tools/crash/README.md) | `crash-server` and `crash-client`, the crash-consistency audit's guest tools (`zig build crash`); see its [README.md](tools/crash/README.md) |
| [tools/locktest/](tools/locktest/README.md) | `locker`, an `fcntl` lock holder that times a blocked lock's grant, built for client VMs (`zig build locktest`); see its [README.md](tools/locktest/README.md) |
| [src/znfsd/usage.txt](src/znfsd/usage.txt) | `help` output; a copy of the Usage block in [AGENTS.md](AGENTS.md), kept identical, as a test in [layering.zig](src/layering.zig) checks |
| [docs/specifications/](docs/specifications/README.md) | Copies of the external specifications, indexed in its [README.md](docs/specifications/README.md) |
| [docs/traceability.md](docs/traceability.md) | Each [AGENTS.md](AGENTS.md) claim with its code and what checks it ([Traceability](#traceability)) |

## Building and testing

```sh
zig build                 # build zig-out/bin/znfsd
zig build test            # run unit tests and the process tests
zig build process         # only the process tests (test/process)
zig build test -Dtest-filter=NAME   # only tests whose names contain NAME
zig build check           # type-check every host target
zig build torture         # build zig-out/bin/znfst, the protocol tests
zig-out/bin/znfst --server zig-out/bin/znfsd   # run them against znfsd
zig build interop         # build zig-out/bin/interop, the interop tests
sudo zig-out/bin/interop  # Linux: kernel client, CLI, and znfst
zig build run -- help     # run znfsd with arguments
zig fmt build.zig src     # format
```

`zig build check` compiles libnfsd, znfsd, `znfst`, `interop`, and their test binaries for `aarch64-macos`, `x86_64-macos`, and Linux with musl and glibc on `aarch64` and `x86_64`, emitting nothing, so code for another OS than the one at hand breaks here first; it takes under two minutes from cold caches on an M2, seconds after a change. Windows and Android aren't hosts of znfsd's, so it skips them.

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
| `fuzz dispatch` | [fuzz.zig](src/libnfsd/fuzz.zig) | `server.dispatch` over TCP and UDP, with all five programs over a scratch export whose options (read-only, squash, map) vary per input; each input makes up to eight calls, raw or built from parts: file handles taken from earlier replies (at times with bytes changed) or forged to name files outside the export, likely names, numbers, and bytes. No reply may hold the outside file's name or contents, nor answer a forged handle with `NFS3_OK`. NLM's `_MSG` procedures are skipped, since their callbacks wait on the caller's portmapper |
| `fuzz replies` | [fuzz.zig](src/libnfsd/fuzz.zig) | `rpc.decodeReply`, as the portmapper client and NSM's notices read replies to the server's calls, at times with the awaited XID and a SUCCESS header, then GETPORT's and SET's results |
| `fuzz mount points` | [fuzz.zig](src/libnfsd/fuzz.zig) | `sys.unescapeMountPoint`: any text, and any path escaped as Linux's `/proc/self/mountinfo` escapes it, which must read back as itself |
| `fuzz state file` | [state.zig](src/znfsd/state.zig) | The state file: hosts with any names (up to 1024 bytes) and addresses must read back as written, and any text is read or refused |

An input fails on a panic, a leak, or an error log. `fuzz connection` and `fuzz dispatch` serve on an `Io` of their own, allocating from `c_allocator`, as `Io.Threaded` frees a task just after waking its awaiter, which `testing.io`'s tasks would show as a leak. `zig build test` replays 300 fixed pseudorandom inputs per target; to search, name one:

```sh
zig build test --fuzz=1M -Doptimize=ReleaseSafe -Dtest-filter="fuzz dispatch"
```

CI fuzzes every target in turn as root on Fedora, ReleaseSafe: `--fuzz=100K` on each push, `20M` weekly (stopped at 5 hours), keeping `.zig-cache/f` (the corpus and the input in progress) and the log as an artifact when one fails. Run `fuzz dispatch` and `fuzz connection` on Linux as root too (a throwaway VM), where acting as callers, `openat2`, and `fchmodat2` come into play. Smith replays inputs eight bytes per value and maps out-of-range values to the minimum, so the harness draws whole `u64`s and reduces them itself, with zero (exhausted input) meaning the common choice.

A long campaign runs each target in rounds (`--fuzz=300K` for `fuzz dispatch` and `fuzz connection`, `5M` or `2M` for the rest) until its time is spent, each target with a `--cache-dir` of its own under `var/`, so rounds grow one corpus and a failing round's `f/crash` (the failing input, as Smith's values) can be kept. `zig build --fuzz` can't compile in a 1 GB Linux container (killed out of memory, even with `-j1`), so on Linux it runs as root in a Fedora VM of 4096 MB (`--provision cloud-init`, `setenforce 0`, Zig from [.github/zig.sh](.github/zig.sh)'s pinned tarball, and `HOME` set under `systemd-run`). A saved input replays through a scratch test feeding it to the target's function as `Smith{ .in = bytes }`, but a failure that depends on timing between tasks may not replay; `testing.allocator`'s leak report then names the size, and an allocation of `std.Io`'s own (a task's closure) points at the harness rather than libnfsd.

### Campaign of 2026-12-08

At `2569968`'s code (the fuzz targets as that commit has them; libnfsd and znfsd as at `63c84d0`), ReleaseSafe; macOS 27.2 on the host (an M2, unprivileged, APFS, under other agents' load), and Linux 7.2.11 as root in a Fedora 45 VM (4 vCPUs, 4096 MB, btrfs). Times are wall-clock: the guest's clock, which stood still while the Mac slept, and the host's, which didn't. The Mac slept until 18:23 UTC, waking for seconds every few minutes, so the macOS `fuzz dispatch` (its first 2.5 h), `fuzz connection`, and `fuzz record marking` runs fuzzed far less than their times show (`fuzz connection` made 26 of its 35 rounds in its first 13 minutes); the later macOS runs, and every Linux one, ran throughout. Coverage is of the test binary's instrumented code, which includes much a target can't reach.

| Target | macOS inputs | macOS time | macOS coverage | Linux inputs | Linux time | Linux coverage |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `fuzz dispatch` | 2.4M | 3.5 h | 20.9% | 7.0M | 2.1 h | 21.9% |
| `fuzz connection` | 10.6M | 1.7 h | 9.8% | 15.7M | 1.5 h | 9.6% |
| `fuzz record marking` | 30M | 1.1 h | 0.5% | 330M | 0.8 h | 2.4% |
| `fuzz replies` | 655M | 0.8 h | 0.7% | 535M | 0.8 h | 0.6% |
| `fuzz mount points` | 180M | 0.8 h | 3.6% | 115M | 0.8 h | 3.6% |
| `fuzz state file` | 42M | 0.8 h | 6.0% | 48M | 0.8 h | 5.8% |

No target failed in these runs. Before them, trial runs of `fuzz connection` on macOS failed twice in about 20,000 inputs with a 64-byte leak that no replay reproduced: `std.Io.Threaded` frees a group's task just after waking its awaiter, so a call's task could outlive the input; the targets now serve on an `Io` of their own. `fuzz dispatch` gained changed and forged handles first; with `Files.resolve`'s and `find`'s export checks removed, it reported the escape within 30,000 inputs. Unchecked: `serveUdp`'s receive loop (`fuzz dispatch` covers what it passes on); `fuzz dispatch` on Linux without `CAP_DAC_READ_SEARCH` (`--run-as`); and coverage plateaued within minutes for every target but `fuzz dispatch`, whose coverage still grew in its last rounds on both systems.

## Test tiers

1. **`zig build test`**, no root: unit tests, loopback tests that run libnfsd in-process on ephemeral ports against an in-project RPC client, the fuzz targets' fixed inputs, [znfst](test/torture/README.md)'s self-tests: every case against libnfsd in-process, but those failing for [findings](#protocol-test-findings) still open, and the [process tests](test/process/README.md): the built `znfsd` run unprivileged as processes of its own, on loopback ports the OS reports free, with `--no-portmap`, for signals, restarts, the state file, and the descriptor limit. Run the process tests on Linux too, as a user and as root: `zig build -Dtarget=aarch64-linux-musl --prefix DIR install process-build`, then `container run --rm --memory 1g --cap-add ALL -v DIR/bin:/t -e ZNFSD=/t/znfsd -e ZNFSD_PROCESS_ROOT=1 alpine:latest /t/process-test` as root, which runs the root cases too (`portmap` on port 111, NLM and NSM, commands as `nobody`), and with `-u 65534:65534` as a user, where they skip; set `ZNFSD_PROCESS_ROOT=1` only in such a throwaway container, never on the Mac. On a Mac, also run libnfsd's tests on Linux as root, where acting as callers, capabilities, `openat2`, and `fchmodat2` come into play: `zig test src/libnfsd/root.zig -target aarch64-linux-musl -mcpu apple_m1 -lc --test-no-exec -femit-bin=DIR/libnfsd-test`, then `container run --rm --memory 1g -v DIR:/t alpine:latest /t/libnfsd-test` (after `container system start`). Alpine has no `rpcbind`, so a root `serve` there needs `znfsd portmap &` started first; a small `portmap.Client` program (GETPORT for 100003, 100005, 100021, and 100024) shows registration while `serve` runs and unregistration after it stops.
2. **Protocol tests:** [znfst](test/torture/README.md) against a znfsd of its own, unprivileged on loopback (`zig build torture && zig-out/bin/znfst --server zig-out/bin/znfsd`), adding `--locking` for NLM and NSM where a portmapper answers at `127.0.0.1:111` (on the Mac, under the `nfs-ports` lock; it unregisters at `stop`) and `--slow` for the record timeout. Each case sends what a kernel client wouldn't (forged and stale handles, names past 255 bytes, tiny READDIR counts, odd record marking) and checks the status RFC 1813 or [AGENTS.md](AGENTS.md) gives, so it finds what tier 1's handler-level tests and tier 3's clients both miss: a removed file's locks held on a new file given its inode, found first as root in a container, where inode numbers are reused. Run it as root on Linux too, where owners, squashing, and inode reuse show: build `zig build -Dtarget=aarch64-linux-musl --prefix DIR torture install`, then `container run --rm --memory 1g -v DIR/bin:/t alpine:latest sh -c 'cd /tmp && (/t/znfsd portmap &) && sleep 1 && /t/znfst --server /t/znfsd --locking'`; its self-tests there as root build with `zig test -target aarch64-linux-musl -mcpu apple_m1 --test-no-exec -femit-bin=DIR/bin/torture-test --dep wire=libnfsd --dep libnfsd -Mroot=test/torture/selftest.zig -lc -Mlibnfsd=src/libnfsd/root.zig`. `--target` with `--profile linux` judges Linux's kernel nfsd for comparison.
3. **Unprivileged daemon with kernel clients:** `znfsd serve` on the host as yourself. Every `rpcbind` tested (macOS 27.2; Alpine, Ubuntu, and Fedora) accepts registrations from non-root over loopback, and macOS's on-demand `rpcbind` starts when any user connects to `/var/run/portmap.socket`. Where no portmapper is available, use `--no-portmap` and mount with explicit ports and `nolock` (see [README.md](README.md)).
4. **Full stack as root, isolated:** znfsd as root in an Apple `container`, with `znfsd portmap &` started before `serve`, as Alpine has no `rpcbind` (static `aarch64-linux-musl` build), which has its own kernel, binds every port, and is reachable from the host and every VM on `192.168.64.0/24`. Kernel clients run in terrarium VMs. Container kernels have no NFS client, and terrarium VMs can't reach each other, so neither can stand in for the other's role. terrarium's named networks (`terrarium network znfsd --subnet CIDR --reserve client1=IP`, then `start --network znfsd:client1`) let VMs reach each other and the Mac (at the subnet's `.1`), so znfsd can also run on the Mac or as root in a VM serving client VMs. Alpine guests may get a default route via their own named-network address; delete it for internet access. As of 2026-11-25, VMs' NAT addresses (`192.168.65.0/24`) can't reach the container, so the server runs as root in an Alpine VM (`alpine-3.24.4-aarch64-cloudinit-r0`, 2 GB; `znfsd portmap &` first, or `apk add rpcbind`) on the `znfsd` named network (`192.168.213.0/24`), whose reserved roles are `server` (.10), `fedora` (.20), `mac` (.30), and `win` (.40). `znfsd activity`'s `errors` and `outcome` show NFS statuses as well as RPC failures; `tcpdump -vv` on the server shows the rest. Suites: Connectathon (`cthon04`) from Linux and macOS clients, server-restart and client-reboot lock recovery, and a Windows smoke test. On 2026-12-04 the server ran as root in a Fedora 45 VM instead ([tools/perf](tools/perf/README.md)'s `server.sh prep`, now `perf-server prep`), under `systemd-run`, with Fedora's `rpcbind` and its exports in `/etc/znfsd/znfsd.conf` (the server layer's `/root/srv.sh start` passes `-p StandardError=append:/var/log/znfsd.log`, which the server's SELinux refuses, the unit failing with status 222/STDERR; drop it and read `journalctl -u znfsd`); once with `znfsd portmap` in `rpcbind`'s place (`systemctl stop rpcbind.socket rpcbind` first), queried with `rpcinfo -p 127.0.0.1`, as a bare `rpcinfo -p` tries `rpcbind`'s Unix socket and is refused. Prepared layers from that run: `znfsd-fedora45-server` (prepared, with that day's build at `/usr/local/bin/znfsd`; reinstall), `znfsd-fedora45-client` (`client.sh prep` and `user`, as `perf-client prep` and `user` now do, rebooted `selinux=0`, named `fedora`, cthon04 built in `/root/cthon04`), and `znfsd-windows11-nfs` (Client for NFS enabled). A second Linux client from `znfsd-fedora45-client` boots named `fedora` too, which NLM and NSM would take for the first: rename it (`hostnamectl set-hostname fedora2`) before mounting; with an unreserved role (`znfsd:fedora2`) it gets a dynamic address (.7 on 2026-12-08). VMs' clocks can differ by minutes (about 2,277 s between two Fedora clients on 2026-12-08), so time a grant across them in both directions and add the two delays, which cancels the offset.

**CI** ([ci.yml](.github/workflows/ci.yml)) runs tiers 1 and 2 on Fedora and Alpine, x86_64 and aarch64, as root in privileged containers, and on macOS unprivileged, then [`interop`](test/interop/README.md) on Linux: the kernel's NFS client, `nolock` and `lock`, against a root znfsd in a network namespace of its own with `znfsd portmap`, the CLI through the control socket, and znfst against both a znfsd of its own and the running server. That's the share of tier 4 one Linux machine can do; macOS and Windows clients, Connectathon, and lock recovery across restarts and reboots stay manual. On a Mac, `interop` runs in Apple's `container` (its README says how), but that kernel has no NFS client (6.18, `CONFIG_NFS_FS` unset, no modules; checked on 2026-12-04), so its kernel groups skip there and run only in CI's VMs or a Linux VM (terrarium). In a client VM that has used NFS with locking, unmount its NFS mounts and `systemctl stop rpc-statd` first: its own-server group starts `znfst --server --locking`, whose znfsd registers at this side's portmapper and exits finding the kernel's `nlockmgr` there ("program 100021 version 4 is already registered"), so znfst reports `ServerDidNotStart` (seen on 2026-12-08).

macOS clients ask before an app reads a network volume, and a background process like terrarium's helper can't be asked, so its reads block, then fail with "Operation not permitted". Run macOS client tests from Terminal in the VM's GUI (`exec` of `open -a Terminal SCRIPT` runs one there), allowing its prompt once, and write results to a local file for `exec` to read; a script can wait on a local flag file for the next step. The VM has no Python without developer tools, so build lock holders (`fcntl` `F_SETLKW`, then sleep) on the host. macOS doesn't reclaim after a server restart, with Linux's kernel server too: its `rpc.statd` gets the notice but logs "Failed to call rpc.statd client at host localhost", so its `rpc.lockd` never hears. macOS handles `flock()` on NFS within the client; use `fcntl()` locks to test NLM. It settles `fcntl()` conflicts between its own processes within the client too, sending a waiter's `LOCK_MSG` only after the holder's `UNLOCK_MSG`, so time grants with the holder on another client ([tools/locktest](tools/locktest/README.md)). On 2026-12-05 at `2014906`, macOS 27.2 accepted znfsd's `GRANTED_MSG`, with its 8-byte cookie, in each of three runs: blocked by a Linux holder, its `GRANTED_RES` returned `NLM_GRANTED` 0.4 to 1.2 ms after the grant, and its waiter held the lock within milliseconds of the holder's release, not the 30 s a refused grant would cost; this settled a review finding, from Apple's source, that macOS refuses grants whose cookie is 8 bytes long. Linux 7.2 took two grants the same way, and also answers `GRANTED_MSG` with an RPC reply, which reaches the callback's closed socket and draws an ICMP port unreachable, harmlessly. On 2026-12-08 at `0f1ba9f`, with [`locker`](tools/locktest/README.md): a macOS waiter behind a Linux holder acquired within 6 ms of each of three releases, a Linux waiter behind a Mac holder within 5 ms of each of two, and between two Linux clients, two runs each way, each pair of opposite delays summed to 1–2 ms; `znfsd activity` counted every `GRANTED_RES` without error. Debug builds log every RPC call (`debug(libnfsd)`), which shows what a client sent.

Connectathon: clone `git://git.linux-nfs.org/projects/steved/cthon04.git` on a Linux client with `gcc`, `make`, `libtirpc-devel`, `nfs-utils`, and `time` (general needs `/usr/bin/time`), build with `make`, then run `./server -a -o vers=3,proto=tcp -p EXPORT -m MOUNTPOINT SERVER` as root; it unmounts when it passes, so remount before the user's runs. On 2026-12-08 the script's own `bash` (Fedora 45's 5.3.15) crashed with SIGSEGV after "All tests completed" (`procsub_clear` in `termsig_handler`), exiting 139 and leaving the mount; every suite had passed, so read the log's summaries, not the exit status. To cover acting as an unprivileged caller, run each suite as a user: `cd SUITE && NFSTESTDIR=MOUNTPOINT/DIR ./runtests -t`, with DIR made by that user in a world-writable export (`runuser -u perf -- mkdir`), as root is squashed and can't give it away. General's summary reads 0.0 s throughout, as its compiles take 0.1–0.4 s; its `.time` files on the mount show them. Fedora's Cloud Base Generic image (`terrarium start --provision cloud-init`) serves as both client and root server; Ubuntu's desktop ISO as a client with `--provision cloud-init --tweak ubuntu-no-welcome` (its live session needs `pkg-config` too). Copy the tree for the user with `cp -a`: newer timestamps make a suite rebuild, which fails under `dash`. For macOS clients, which lack developer tools, build on the host: in `tests.init.sh`'s MacOSX case, add `-DSTDARG` (without it, `tlock` crashes on arm64, whose variadic calling convention differs) and `-std=gnu89` with clang's newer errors downgraded (`-Wno-error=` for `implicit-function-declaration`, `implicit-int`, `int-conversion`, `incompatible-function-pointer-types`, `incompatible-pointer-types`, and `return-type`), then `make FSTYPE=nfs OS=MacOSX` (`tools/` fails to build and isn't needed, but stops the build before `lock/`, so run `make` there too) and send the built tree to the VM as a tarball. In the VM, mount as the user with `mount_nfs -o vers=3,tcp`, then run basic and lock with `runtests -t` (lock with `PATH=.:$PATH`, as `tests.init` sets no PATH for macOS), and special by copying its built directory into its test directory and running `sh runtests` there. macOS's lock tests 1.9, 2.9, and 6.5 warn that the client returned EOVERFLOW, not EINVAL; the suite accepts it. General compiles code on the mount, so it needs the developer tools in the VM. On Linux clients, lock test 13.1 warns that `mmap` of a locked file succeeded; the client decides that, and the suite accepts it. Linux and macOS clients refuse names past 255 bytes themselves, from PATHCONF, so they never send znfsd one; the loopback tests cover NAMETOOLONG.

Lock recovery: hold a lock from a client with [`locker`](tools/locktest/README.md) as a user who may write the file (`runuser -u perf -- locker FILE 900 LOG`, started with `setsid` in the background) and check `znfsd lock list`. Server restart: restart znfsd; the client reclaims at once, a new lock from it waits out the grace period, and one after the grace period succeeds. Client crash: `echo b > /proc/sysrq-trigger` in the client; at boot its `sm-notify` tells znfsd, which drops the lock (the client's `/var/lib/nfs/statd/sm.bak` empties once acknowledged), and the client can lock again after remounting. Verify an uploaded binary's checksum in the VM before restarting the server: an upload can send a stale file. On 2026-12-08 at `0f1ba9f`: the reclaim reached `znfsd lock list` within 3 s of the restart, a new lock waited 87.5 s for the grace period to end, and after a client crash the lock was gone 13 s later, the client locking again in 45 ms once remounted.

`--run-as`: as root, `systemd-run --unit=znfsd-ra --collect znfsd --run-as USER --config /etc/znfsd-ra/znfsd.conf --state /var/lib/znfsd-ra/state serve`, each file in a directory of its own, so both are handed over; check `/proc/PID/status` (UID, GID, and no capabilities), the files' owners, `rpcinfo -p 127.0.0.1`, and edits and `stop` through the socket as root. Callers act on files as USER, so give USER the UID of the clients' test user (`perf`, 501), or see the [finding](#interoperability-findings); on Linux a restart loses its clients' locks (also a finding).

Windows needs the Client for NFS feature (`Enable-WindowsOptionalFeature -Online -FeatureName ServicesForNFS-ClientOnly,ClientForNFS-Infrastructure -All`; Pro or better), which the `windows11` layer lacks; it needs no restart. Its `umount` returns before it sends UMNT, a few seconds later. `mount -o anon` sends UID and GID 4294967294, which a map can make a host user: map them both ways (`map win perf:perf 4294967294:4294967294`), as an anon-only entry, with no REMOTE, leaves replies showing the local owner, so Windows takes the files as read-only and refuses deleting them or opening them for writing itself, sending nothing. The `windows11-quiet` guest's clock ran 8 hours ahead (inferred: Pacific time read from a UTC clock), so copies carried future modification times; `znfsd-windows11-nfs`'s ran 8 h 38 min ahead on 2026-12-08. Its connections end with resets, each logged as `tcp read: ...: ConnectionResetByPeer`, harmlessly. It writes back lazily, so changes reach the server a while after a command returns, and it locks with NLM's NM_LOCK, unmonitored, plus SHARE and UNSHARE.

If a VM gets only a `169.254.x` address, the host's DHCP isn't answering; give it a static address on `192.168.64.0/24` with gateway `192.168.64.1` and DNS `1.1.1.1`.

Test against each supported client: macOS 15.8+, Linux 6.12+, and Windows 10+. Boot install media from `~/Developer/Images` read-only, run VMs without audio, and save prepared clients as new layers rather than changing shared ones.

## Releases

Bump the version in [build.zig.zon](build.zig.zon) and rename [CHANGELOG.md](CHANGELOG.md)'s Unreleased section to `## X.Y.Z - YYYY-MM-DD` in the release's commit, then push a `vX.Y.Z` tag (only when the user asks for that tag). CI's `release-check` refuses a tag that isn't the version or has no section; once every other job passes, [.github/dist.sh](.github/dist.sh) builds and smoke-tests the archives on each platform's runner, and the `release` job attests their provenance and publishes them, with `SHA256SUMS` and the section as notes. Try `dist.sh` locally for the host's platform, as `sh .github/dist.sh aarch64-macos -Dtarget=aarch64-macos.13.0`; its output goes to the ignored `dist/`.

A new Zig release needs [.github/zig.sh](.github/zig.sh)'s sums: take them from `https://ziglang.org/download/index.json`, check each tarball's `.minisig` against the key on `https://ziglang.org/download/`, and set `ZIG_VERSION` in [ci.yml](.github/workflows/ci.yml).

## Performance

Baseline at `a9f47b2`, from two runs: A on 2026-11-30, and B on 2026-12-01, which filled A's gaps (profiles, ReleaseFast, more kernel comparisons, macOS). [tools/perf](tools/perf/README.md) holds the tools and how to rerun them.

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

Spot check on 2026-12-08 at `4c9e0fc`, by the Zig tools that replaced the scripts, not a baseline: the prepared layers at 4096 MB, 4 vCPUs, the client `selinux=0`; znfsd ReleaseSafe, storage 4 GiB, default mounts (`wsize` 64 KiB by `wtpref`); each workload once and short, so only its order of magnitude counts:

| Test | znfsd ReleaseSafe | Against runs A and B |
| --- | --- | --- |
| Seq write 1 GiB | 542 MiB/s (CPU 3.0 s); 512 MiB: 545 | In range (B: 358, 687) |
| Seq read 1 GiB, cold | 715 MiB/s (CPU 1.1 s) | Faster than B (278, 344), as A (794, 694), at less CPU (A: 2.4 s) |
| fio randread 4 KiB, qd16, 10 s | 34,838 IOPS, p99 1.0 ms (CPU 19 s); the old script: 35,631 | Faster than A (21,749) and B (12,263); B's profile was a third in the allocator's spin |
| fio randread qd1 × 16 jobs | 34,141 IOPS; `nconnect=4`: 28,255 | Faster than B (16,144); `nconnect=4` still slower, as [found](#performance-findings) |
| fio randwrite 4 KiB, qd1, 5 s | 39 IOPS, mean 26 ms | Slower than A (85) |
| Untar of `lib/std` (763 entries, 18 MiB) | 76.7 s, 10 entries a second (CPU 8.4 s) | Slower than B's 44 a second, as directory changes now sync first |
| `git init`, `add`, `commit` of it | 79.5 s | Not comparable (A: 23,420 entries in 396 s, before directory syncs) |
| `git status`, then again | 0.14 s, 0.07 s | |
| `find`, cold; `rm -rf`, cold | 0.27 s; 34.6 s | `rm` slower per entry than B, as above |
| `stat`, `actimeo=0` | 1,094 then 457 µs; the old script: 1,029 | Between A (477) and B (972) |
| Missing names, `lookupcache=none` | 316 then 278 µs; the old script: 325 | Faster than A (345) and B (728) |
| `dirops 20` with `syncs 25` | 1.96 s; 122 syncs, 22 directories and 20 files synced, 20 creates, 21 mkdirs, 20 renames | The old script's analysis of the same trace agreed line for line |
| Kernel nfsd, seq write 512 MiB | 639 MiB/s (`wsize` 1 MiB) | In range (B: 613, 853) |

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

## Performance findings

Found by the [Performance](#performance) baseline; fixed ones leave this list.

* **Reply buffers allocated per call:** each TCP call allocates its reply buffer and frees it when it ends, and large blocks are mapped afresh (musl's malloc maps blocks past about 128 KiB from the OS, as `smp_allocator` did past 32 KiB), so each 1 MiB READ faults in its pages anew. READ no longer copies through a buffer of its own; in-process 1 MiB READs on macOS (ReleaseFast) took 0.36 CPU seconds per GiB before that and 0.22 after, and 0.12 with one reply buffer reused throughout, so reuse would halve what's left (measured in-process only, not over the network). Not done, as it doesn't fit the pool simply: a buffer kept by an idle slot either escapes the budget (16 slots × 1024 connections × 1 MiB) or holds budget no call will free, which a call waiting for room would wait on; it needs a cache the pool can reclaim from when a call waits.
* **`nconnect=4` slower, inconsistently:** run A's `nconnect=4` ran 15,000–16,000 IOPS with p99 near 32 ms, where one connection ran 18,000–26,000; in run B, 10,341 against 16,144, with the allocator's self time 21.0% against 4.8%, but a later paired run had it faster (13,244 against 7,323). Inferred: more connections mean more threads allocating at once, which the allocator's spin above punishes; per-address caps (128 connections, 64 MiB of buffers) are far above 4 connections × 16 jobs of 4 KiB reads, so they're unlikely. Recheck once the allocator is fixed.
* **Reads on `sync` mounts:** run A read at 370–391 MiB/s with 3.9–4.7 CPU seconds, against the kernel's 829 MiB/s with 0.8; cause unknown, not profiled.
* **1 MiB WRITEs slower than the kernel's:** from the Mac, 6.4 ms each at the server (median, about 13 in flight), against the kernel's nfsd's 1.2 ms, and 1 GiB at 64 KiB in 2.3–5.0 s against 1.3 s; not profiled. Candidates: the record buffer growing by doubling as bytes arrive (copying, and fresh pages from the allocator), and opening the file and acting as the caller per call. It made macOS's [client limit](AGENTS.md) bite harder (207 s against 56 s for 1 GiB at 1 MiB). Linux clients wrote at 674–826 MiB/s in run A, so it shows mostly as latency.

## Crash consistency

Audited on 2026-12-04 at `84486ca`; [tools/crash](tools/crash/README.md) holds the tools and how to rerun them. znfsd kept its state in SQLite then; it has since moved to a config file and a state file, each replaced whole through a synced temporary file and rename, and mount records to memory, none of which this audit covered: the next should kill between the temporary file's sync, the rename, and the directory's sync, for both files.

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

Tools check on 2026-12-08 at `4c9e0fc`, by the Zig tools that replaced the scripts, not an audit: the prepared Fedora 45 layers at 4096 MB, znfsd ReleaseSafe; the client holding 700 files (500 on `/srv/crash`, 200 on `/srv/ext`) and an fcntl lock, which made the state file's first monitor write (`pwrite64` of `state.tmp-HEX`, `fsync` of it, `renameat` in its directory, `fsync` of the directory, as `trace` showed):

| Point | How | Outcome |
| --- | --- | --- |
| The startup write of the NSM state number | `start renameat 1 /var/lib/znfsd-crash`, after a `kill` | Held: killed before the rename, `state 1` and the monitor intact; the next start took state 3, the client reclaimed its lock, and all 700 handles read back ok; the temporary file was left behind (below) |
| VM crash after CREATE (EXCLUSIVE), MKDIR, RENAME, REMOVE, a FILE_SYNC WRITE, and UNSTABLE WRITEs then COMMIT | Once, the unsynced control file lost | Held: each change on disk, the data whole; state 3 then 5, monitor kept, the lock reclaimed, all 700 handles ok |

Unverified: a host power loss (the host's cache under the VM's disk); macOS and Windows clients; ext4 or XFS under a VM crash.

## Traceability

[docs/traceability.md](docs/traceability.md) splits each [AGENTS.md](AGENTS.md) bullet into its claims, each with the code that implements it (file and symbol), what checks it (a unit test's name, a znfst case, an interop group, or a routine), and a status. Traced on 2026-12-08 at `6781d59`: 190 claims, 133 tested, 6 only by routines, 25 partly, 11 untested, 2 missing (host-name matching, deferred), and 13 not code (agents' rules and `Limit:` lines); no code contradicted the spec. The routine added 14 tests for claims nothing checked (each shown to fail under a mutation of what it checks), and AGENTS.md lines for 15 behaviors it didn't state.

To keep it current:

* **With each change:** a change adding, changing, or removing an [AGENTS.md](AGENTS.md) claim changes its row in the same commit, as tests and code move; rows cite symbols and test names, not line numbers, so only renames move them.
* **The routine:** from the commit in the [Routine](#routine) table, `git diff COMMIT -- AGENTS.md` gives the claims to retrace and `git diff --stat COMMIT -- src test` the code to read for behavior no line states; check each changed row's code and test still exist (`grep -n`), then recount the summary: `awk -F'|' '/^\| / && NF>=6 {s=$5; gsub(/^ +| +$/,"",s); split(s,a,":"); st=a[1]; sub(/ .*/,"",st); c[st]++} END{for(k in c) print k, c[k]}' docs/traceability.md` (less its header rows).
* **A row's status:** `tested` needs an automated test that fails if the claim breaks; prove a new one with a temporary mutation of what it checks.

## Traceability findings

Found by the [Traceability](#traceability) routine at `6781d59`; each leaves this list when the spec, a test, or the code settles it.

* **Untested, worth a test:** a failed sync answering IO for directory changes and SETATTR (needs a failing sync in [sys.zig](src/libnfsd/sys.zig)); SM_UNMON changing nothing; NLM and NSM names past 1024 bytes (fuzzed, not asserted); blocked requests and monitored hosts per IPv6 /48; znfst's `--target` without `--profile` and an XPASS failing the run. The process tests (2026-12-08) covered SIGHUP, the write verifier across a restart, accepting's back-off and the descriptor cap, `export add` and `set` needing PATH, `--run-as` refusals' exit 2, and the no-portmapper message (Linux only); their root cases (2026-12-08, Linux as root with `ZNFSD_PROCESS_ROOT=1`, as in CI's containers) covered the grace period opening only when hosts were monitored before the start, restart notices carrying the new state number, `portmap --run-as` and `serve --run-as` dropping root, the control socket refusing another user, and root's edits keeping the config file's owner and giving its lock file to the directory's owner
* **Checked only by hand:** the oldest supported clients (macOS 15.8, Linux 6.12, Windows 10), as the Interoperability routine ran the newest; release tags and archives, which run only on a tag; and nothing rejects an action or image pinned by tag rather than digest in [ci.yml](.github/workflows/ci.yml)
* **Stated since:** behavior the code had and AGENTS.md didn't state now has lines: MOUNT's versions, `..` at an export root, the write verifier, SM_MON and SM_UNMON, CALLIT, the dual-stack bind, wire bounds, the path cache's, activity's, and the control socket's bounds, the callback port cache, the next odd NSM state number, bad values' exit 2 without the synopsis, and `export add` and `set` needing PATH; the default paths now say macOS has no XDG directories. These leave this list once confirmed as intended

## Crash consistency findings

Found by the [Crash consistency](#crash-consistency) audit; fixed ones leave this list. None changed the SQLite database's integrity, which held throughout. None open.

## Protocol test findings

Found by [znfst](test/torture/README.md); each leaves this list when fixed or accepted as a limit, and its case then leaves [known.zig](test/torture/known.zig), whose cases the self-tests skip meanwhile and `znfst`, judging znfsd, reports as expected failures (`XFAIL`), failing the run if one passes (`XPASS`). Found on 2026-12-04 at `65d39e4` plus znfst: on the Mac, unprivileged on APFS (107 passed, 1 failed, 5 skipped with `--locking`: the cases of owners, inode reuse, and the 30 s record timeout, which passed alone with `--slow`), and as root in an Alpine container on ext4 (Apple `container`; 110 passed, 2 failed, 1 skipped with `--locking`).

None open.

## Interoperability findings

Found by the [Interoperability](#routine) routine; fixed ones leave this list. On 2026-12-04, at `e9c4ce7`, no client test failed. On 2026-12-08, at `0f1ba9f`, no Connectathon, recovery, grant, Windows, or `interop` test failed against a root znfsd; `--run-as`, verified end to end for the first time (Fedora 45 server as root, Linux client), left two, accepted as `Limit:` lines in [AGENTS.md](AGENTS.md): callers with another UID than `--run-as`'s USER can't use their new files (`ACCES` on CREATE in a directory they made), and on Linux a restart under `--run-as` loses clients' locks (reclaims answered `NLM4_STALE_FH`) until the deferred [capability](#opening-by-handle) is built.


## Review findings

From the code review and security audit of `6ade490` (proven by a scratch test unless marked inferred); fixed ones leave this list. Security findings stay unpublished until fixed or accepted. None open.

From the code review of `6ade490..f9ff801` (75 commits), on 2026-12-08, proven by a scratch test unless marked inferred; fixed ones leave this list. At `f9ff801`, `zig build test` and `zig build check` passed on the Mac (unprivileged).

* **Medium: waiters granted together can pass the monitor limit, leaving a lock's host unmonitored:** `Nlm.wake` ([nlm.zig](src/libnfsd/nlm.zig)) checks `nsm.fits` for each waiter in its loop but monitors them only after it, so two blocked LOCKs from new names at one address (or past the total) both pass, both take their locks, and the second's `nsm.monitor` fails into `catch {}`; its `nsm.sync` then finds no entry and returns success, so its GRANTED_MSG goes out. The host holds a lock that no SM_NOTIFY will release and the state file doesn't hold, against [AGENTS.md](AGENTS.md)'s Durable at once and NLM access lines. A scratch test (NSM `per_address = 1`, holder `hal`, waiters `skynet1` and `skynet2` from 127.0.0.66 on disjoint ranges, then UNLOCK) left both holding locks with one host monitored. Fix: monitor each waiter inside the loop, before `locks.acquire`, leaving it waiting (and unmonitored if idle) when `monitor` fails, so the count `fits` reads includes those granted in the same pass
* **Low: a LOCK's last state-file write may fail unheard:** `Nlm.lockMonitored` ([nlm.zig](src/libnfsd/nlm.zig)) writes the host first, but if another call unmonitors it meanwhile (it held nothing yet) and a write purges it, the host is monitored again and written only after the lock is taken, by a `sync` whose failure is ignored (`catch {}`), so the lock is granted to a host the file may not hold, against the Durable at once line (inferred; a race). Fix: on that write's failure, revoke the lock and answer `denied_nolocks`, as the first write's failure does
* **Low: contended LOCKs from new hosts each write the state file:** `lockMonitored` monitors and durably writes a host before trying the lock, then unmonitors it when the lock isn't taken; `State.writeHeld` ([state.zig](src/znfsd/state.zig)) purges dropped hosts at each write, so two new hosts polling a held lock with non-blocking LOCKs (SQLite's busy loop, `lockf` retries) each rewrite and sync the file (two `fsync`s) on every attempt (inferred from the code). Linux's lockd monitors first too, but keeps the host monitored until its host entry is collected. Fix: keep a host monitored for a while after its last lock (or after a refused attempt), dropping it at the next write past a few seconds
* **Low: Linux's mount list doesn't hold Btrfs's devices:** `sys.mountedDevices` ([sys.zig](src/libnfsd/sys.zig)) reads `/proc/self/mountinfo`'s major:minor, the superblock's device, while `statx` gives each Btrfs subvolume's own anonymous device, the root subvolume's included (inferred from the kernel's `btrfs_getattr`; not run on a Btrfs host). So on a Btrfs-root Linux host the test "mounted devices include the root's" ([volumes.zig](src/libnfsd/volumes.zig)) fails, and `Volumes.forgetIfUnmounted`, which `add` calls on Linux too though `pruneUnmounted`'s comment rules Linux out for this reason, takes a mounted Btrfs holder of an ID for unmounted and forgets it, so a file system sharing its UUID-derived ID takes it and the holder's fileids fall back to its device number (`Request.fileid`). Fix: on Linux, find a holder mounted by statting the scanned mount points (`Volumes.mounts`) rather than by mountinfo's numbers, or skip the hand-back where the holder's device is in no entry; gate the test likewise
* **Low: guest tools picked by string:** [build.zig](build.zig)'s `guest_tools` names each tool's step by a `set` string compared with `std.mem.eql`, the last falling to `interop` by default, which RULES.md's Boolean blindness and stringly typed anti-patterns advise against. Fix: an enum (`perf`, `crash`, `interop`) and an exhaustive `switch` to the step
* **Low: `INTEROP_REQUIRE_KERNEL=0` requires the kernel too:** [interop.zig](test/interop/interop.zig) `main` takes any non-empty value as set, where [AGENTS.md](AGENTS.md) and its [README](test/interop/README.md) say `=1`. Fix: compare with `1`
* **Low: `locker`'s comments and clock:** [locker.zig](tools/locktest/locker.zig) says closing releases the lock just before unlocking it explicitly, and times `waited` by the real clock, which can step; time the wait by the awake clock, keeping the real one for the logged times
* **Low: the overview says the libnfsd API review hasn't been done:** this file's first paragraph says so, while the [Routine](#routine) table and [API review findings](#api-review-findings) record it at `a25c3fc`

## Security audit findings

From the security audit of `6ade490..f9ff801` (2026-12-08), proven by a scratch test unless marked inferred; each leaves this list when fixed or accepted as a `Limit:` line where it applies. Unpublished until fixed or accepted: keep them out of issues, commit messages, and anything pushed until then.

* **Medium: on macOS, `znfsd portmap` takes any local user for the superuser:** [portmap.zig:69](src/libnfsd/portmap.zig:69) (`Owner.of`) treats a loopback call from a port below 1024 as root's, but macOS (10.14+) lets any user bind such a port on a wildcard address, though not on a loopback one; a datagram from that wildcard-bound socket to loopback still leaves from the loopback address. Shown on macOS 27.2 as UID 502: binding UDP `0.0.0.0:700` and `[::]:700` succeeded, `127.0.0.1:700` and `[::1]:700` failed with `EACCES`, and a socket bound to `[::]:701` and connected to `::1` had the source address `[::1]:701`; a `znfsd portmap --port 41111` took a SET from `0.0.0.0:700` as the superuser's, refusing an UNSET of it from an ephemeral port and taking one from `0.0.0.0:701`. The code review found the same bind independently. Attacker: any local user, while `znfsd portmap` serves a root `serve` on macOS (rare, as macOS has its own `rpcbind`). Impact: [AGENTS.md](AGENTS.md)'s `portmap` owners line fails there: they can UNSET a root `serve`'s mappings and SET ports of their own for MOUNT, NLM, NSM, and NFS, so clients that ask the portmapper reach a server of theirs, and they can fill the superuser's reserve. Linux is affected likewise where `net.ipv4.ip_unprivileged_port_start` is below 1024, which container runtimes commonly set to 0 (inferred), though containers seldom hold other users. Fix options:
  * **A Unix socket with peer credentials (recommended):** `znfsd portmap` also listens on a Unix stream socket (record-marked RPC; mode 0666 under a root-owned directory, at `/var/run/rpcbind.sock` on Linux, where libtirpc and the kernel's own registrations look, and at a path of znfsd's on macOS), taking each caller's UID from `getpeereid` (macOS) or `SO_PEERCRED` (Linux): UID 0 is the superuser, others are `unknown` or, better, their own UID, as `rpcbind`'s owner strings are, so local users can't undo each other's either. Over loopback IP, SET and UNSET become `unknown`'s on macOS whatever the port; on Linux the reserved-port rule stays only while `ip_unprivileged_port_start` is at least 1024, read at start. `serve` then registers through `portmap.Client` over that socket when it exists, connecting before dropping root under `--run-as` and keeping the connection open until it unregisters (as the registrar's reserved port is kept now), so its UNSETs are still root's; else over loopback IP, as now. Against Linux's `rpcbind` this also makes a root `serve`'s registrations root's through `rpcbind.sock`, as `rpcbind` checks `SO_PEERCRED` there; macOS's `rpcbind` didn't answer a DUMP over `/var/run/portmap.socket` within 5 s (that socket is launchd's on-demand trigger), so whether it takes registrations over a Unix socket at all is unknown, and `serve` would go on registering with it over loopback IP
  * **Refuse SET and UNSET over loopback IP on macOS,** taking them only over the Unix socket, as FreeBSD's `rpcbind` does without `-L`: stricter, but then every `serve` against `znfsd portmap` on macOS must use the socket, and older clients of the portmapper (nothing else of znfsd's) can't register
  * **Interim, smallest:** on macOS `Owner.of` never answers `superuser`, with a `Limit:` line in [AGENTS.md](AGENTS.md) that a root `serve`'s registrations with `znfsd portmap` on macOS are only as safe as the host's local users, as an unprivileged `serve`'s are everywhere; or refuse `znfsd portmap` on macOS, pointing at the system's `rpcbind`
* **Low: `activity` passes clients' C1 controls to the terminal:** [daemon.zig:380](src/znfsd/daemon.zig:380) writes locks' hosts (NLM's `caller_name`) and paths, and mounts' paths (a directory a client made, then mounted), through `std.json.Stringify`, which escapes only C0, `"`, and `\`: a UTF-8 C1 control such as U+009B (CSI, `\xc2\x9b`) passes through raw (shown by a scratch test of the encoder; byte strings that aren't UTF-8 come out as number arrays, harmlessly). Attacker: an admitted client. Impact: terminals that act on UTF-8-encoded C1 controls (xterm) can be driven when an administrator runs `znfsd activity` (inferred), as [AGENTS.md](AGENTS.md) guards `lock list` and `mount list` against. Fix: escape U+0080 to U+009F as `\u0080`..`\u009f` in strings `activity` writes (`Stringify`'s `escape_unicode`, or a writer of its own), with a test
* **Low: on macOS, a failed revert would now fail open:** [nfs.zig:299](src/libnfsd/nfs.zig:299) decides per request whether to act as the caller by `geteuid`, which on macOS is the thread's identity; [sys.zig:728](src/libnfsd/sys.zig:728) (`revert`) ignores `pthread_setugid_np`'s result and clears `acting` regardless, so had a revert failed, the thread's next request would find itself not root, act as no one, and run with the earlier caller's identity, where before `Nfs.root` made `become` fail and answer SERVERFAULT. XNU's revert can't fail for a thread acting as another (inferred, from its `settid`), so this is hardening. Fix: check the revert's result and panic (or end the process) on failure, as a thread left as a caller can't safely serve
* **Low: list escaping leaves bidirectional and invisible format characters:** [commands.zig:376](src/znfsd/commands.zig:376) (`plainAt`) writes every UTF-8 character but C0, DEL, C1, and `\` as it is, so a client's NLM name or a path it made can hold U+202E (right-to-left override), U+2066 to U+2069, or zero-width characters that make `lock list` and `mount list` show another name or path than the bytes (inferred; nothing drives the terminal). Attacker: an admitted client. Fix: escape Unicode's `Cf` format characters (at least U+200B to U+200F, U+202A to U+202E, U+2066 to U+2069, U+FEFF) as `\u{...}`, in lists and `activity` alike
* **Low: owner overrides and mode changes share one process-wide lock held across an open:** [sys.zig:449](src/libnfsd/sys.zig:449) (`override_mutex`) is held through `openOwned`'s open, so an open that blocks (a regular file on a hung network or FUSE file system inside an export) holds every other client's owner overrides and SETATTR mode changes, on every export, until it returns (inferred). Attacker: an admitted client, where such a file system is exported. Fix: key the lock by file (device and inode, a small striped table), so only overrides of one file wait on each other
* **Low: syncs fall back to the whole file system:** [nfs.zig:1198](src/libnfsd/nfs.zig:1198) (`Where.sync`) and [nfs.zig:1050](src/libnfsd/nfs.zig:1050) (`syncFileSystemOf`), on Linux under an unprivileged or `--run-as` server, `syncfs` the export's file system when a directory can't be opened for reading (a 0300 directory now serves), so each CREATE or REMOVE there flushes every process's dirty data on that file system, the host's root file system if the export is on it (inferred). Attacker: an admitted client with write access to such a directory. Fix: accept it as a `Limit:` beside the existing sync limits, or answer such changes without the fallback (with `IO` unsynced, as before), or rate-limit `syncfs` per file system
* **Note: a comment overstates `removeTemporaries`:** [durable.zig:283](src/znfsd/durable.zig:283) says another user's file in a sticky directory stays, but root, which runs `advance` and most edits, unlinks it there; only exact `NAME.tmp-` plus 16 hex digits names go, so nothing of consequence (inferred). Fix: say it removes such names whoever's they are, as root

## Documentation findings

Found by the documentation audit at `6ade490`; each leaves this list when the docs, the spec, or the code settles it.

* **A settled interoperability finding:** [`export list` with a bad config file](#interoperability-findings) asks which a list shows; [AGENTS.md](AGENTS.md)'s Bad file line now says commands refuse the file, [commands.zig](src/znfsd/commands.zig)'s test "a bad file is refused, by lists and edits, and left alone" and [interop](test/interop/interop.zig)'s control-socket group check it, and [README.md](README.md) says so, so the finding can leave once confirmed as intended

## API review findings

Found by the libnfsd API review at `a25c3fc`, against Humboldt's agent (`agent/nfs.zig` and `agent/agent.zig` in Humboldt's repository, at its `1287404`), znfsd, and the tests; each leaves this list when settled. The review enumerated every `pub` declaration reachable from [root.zig](src/libnfsd/root.zig) (about 450) and who uses it. Humboldt uses `exports` (`Table`, `Rule`, `Client.parse`, `Options`, `MapEntry`, `Ids`, and `Table.maps.put`), `mount.Mount` (`init`, `setTable`, `program`), `files.Files.init`, `nfs.Nfs` (`init`, `setTable`, `program`), `server.Program` and `server.serveConnection`, and `sys.max_path` and `sys.canonical`; znfsd uses most of the rest; some 140 declarations only libnfsd's own files and tests use, most of them protocol constants. Fixed in the review: the guide's minimal server and its locking parts compile and run as a test in [root.zig](src/libnfsd/root.zig); doc comments on the types the guide names that lacked them; `mount.default_limits`, as the other limits have; explicit error sets on the guide's `Mount`, `Nsm`, `Nlm`, and `Locks` methods; a dead `quota.peerOfText` and a stale `libnfsd.version` (0.0.0, beside [build.zig.zon](build.zig.zon)'s) removed; five constants only their own file uses made private; and the [guide](src/libnfsd/README.md) now says what a table built by hand must keep to. Settled since: a test guards every name the guide gives (the curated root it proposed is now a plan, [Curated root](#curated-root)); `exports.Table.check` validates a table, znfsd's parser included; `Nfs.root` is gone, requests reading the effective UID; and `nfs.startVerifier` makes the write verifier.

* **High: Humboldt doesn't build against libnfsd:** `Mount.init` has taken the `Files` since `41f6a5d` (2026-12-04, in [CHANGELOG.md](CHANGELOG.md)), and Humboldt's `agent/nfs.zig` still calls `.init(gpa, n.table)` (checked with `zig build agent` there, which also fails on two zsmbd changes). Proposed: Humboldt's to fix, with nothing in libnfsd; to catch the next break before Humboldt does, libnfsd's own test of the guide (above) stands in for an embedder
* **Low: `service.Config` and `server.ConnectionOptions` differ:** `Config` copies `max_record`, `max_calls`, and `observer` but can't set the timeouts or `pool` that adopted connections can, and `serveUdp` takes an observer alone. Proposed: `Config.connections: server.ConnectionOptions` in their place (breaks znfsd's [daemon.zig](src/znfsd/daemon.zig) and [portmapper.zig](src/znfsd/portmapper.zig), not Humboldt)
* **Low: hosts as text keys:** `Nlm.releaseHost`, `Nlm.releaseHostFile`, `Locks.releaseHost`, `Nsm.forget`, `Nsm.hostsMatching`, and the `nsm.Store.forget` hook take one string that's a host name or an address's text, and `nsm.Host.address` is an address as text (`nsm.addressText`) within the process, which RULES.md's stringly-typed anti-pattern advises against. Proposed: a `HostKey` union (`name`, `address: net.IpAddress`), parsed once where znfsd's CLI reads HOST, and `Host.address` as an address, written as text only by the state file; it changes the `nsm.Store` hook, which only znfsd implements
* **Considered, unchanged:** `Locks.acquire`'s and `Lock`'s `exclusive: bool` (a two-valued fact; NLM's own `exclusive` flag); `Options.read_only: bool` (likewise); `Nlm.deinit` taking an `Io`, which the others don't (it cancels callbacks in flight); `Table.maps` and `Table.groups` as `std` hash maps, which Humboldt fills directly

## To do

* Host-name matching: forward-confirmed reverse DNS, cached and resolved asynchronously, for `host` and `*.domain` clients

## Opening by handle

Built; [AGENTS.md](AGENTS.md) specifies it. What's left:

* **Deferred:** `--run-as` on Linux keeping `CAP_DAC_READ_SEARCH` (an ambient or retained capability), so a server that drops root still finds files by handle
* **Verified on 2026-12-04**, with the commit adding this line, in a Fedora 45 VM (kernel 7.2.11, 3072 MB) as root, exporting `/srv/crash` on its Btrfs root with a Btrfs subvolume and an ext4 loop mount inside: handles from an in-process libnfsd (a scratch harness, MNT and LOOKUP, then GETATTR from a fresh process) resolved after a restart, and after a reboot that changed Btrfs's device numbers (38 to 37, the subvolume's 70 to 66) and the loop device (7:0 to 7:1), all but a file moved to another directory before the reboot (stale, as [AGENTS.md](AGENTS.md)'s `Limit:` says); and the kernel's NFS client (`vers=3,tcp`, over loopback, `--no-portmap`) reread four held files and a held directory after two SIGKILLs and restarts of znfsd with the caches dropped, with a held file renamed on the host, then its parent directory moved, while znfsd was down
* **Unverified:** removable media replugged under another device name (GPT ext4 and HFS+, on Linux and macOS); Linux `hfsplus` (whether its `f_fsid` follows the device number, it supports `name_to_handle_at`, and it reports birth times); XFS's `FS_IOC_GETFSUUID` (ext4 was tried); ZFS and F2FS

## Curated root

Deferred until before libnfsd's first tagged release. [root.zig](src/libnfsd/root.zig) exports all 18 modules whole, so `sys`'s file-system calls, `fh`'s handle layout, `files.Files`'s resolution methods, `quota.Tally`, and every struct's working fields (`Pool.held`, `Mount.records`, `Nsm.hosts`, `Locks.files`) are as reachable as `service.run`. Meanwhile the [guide](src/libnfsd/README.md) draws the line, and its test in [root.zig](src/libnfsd/root.zig) ("everything the guide names exists, and the guide names nothing else") holds those names in place.

* The root re-exports only what the guide names, under the paths embedders use now (Humboldt's included), so no embedder's imports change.
* Everything else moves under `libnfsd.internal`, for znfsd, the fuzz targets, and tests; znfsd's uses of it then show what else embedders may want.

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
