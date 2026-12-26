# Development

Building and testing znfsd, the routines and their findings, and plans. [docs/reference.md](docs/reference.md) specifies what znfsd does, all of it built; [ARCHITECTURE.md](ARCHITECTURE.md) gives the mechanisms, its §3 the source layout and §14 the build's rules. znfsd took its present design (one daemon user, UID lists, exports on the command line, nothing stored) at `60fb088`, on 2026-12-08; results marked *before `60fb088`* were of a root-run server with locking.

## Building

* **Zig:** 0.17.1 or later, as [build.zig.zon](build.zig.zon)'s `minimum_zig_version` and CI's pin say ([AGENTS.md](AGENTS.md) gives why)
* **Host:** Linux or macOS; no dependencies outside the project
* **Optimized:** `zig build -Doptimize=ReleaseSafe` makes `zig-out/bin/znfsd`
* **Cross:** `zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe --prefix var/linux` makes a static Linux binary for test machines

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

* **`check`:** what it compiles, and for which targets, is in [ARCHITECTURE.md](ARCHITECTURE.md) §14; under two minutes from cold caches on an M2, seconds after a change.

### Test tiers

1. **`zig build test`**, no root: unit tests, loopback tests of libnfsd in-process, the fuzz targets' fixed inputs, [znfst](test/torture/README.md)'s self-tests, and the [process tests](test/process/README.md).
2. **Protocol tests:** [znfst](test/torture/README.md) against a znfsd of its own, unprivileged on loopback (`zig-out/bin/znfst --server zig-out/bin/znfsd`, `--slow` adds the record timeout); `--target` with `--profile linux` judges Linux's kernel nfsd.
3. **Unprivileged daemon with kernel clients:** `znfsd serve` on the host as yourself, by the user only; agents use VMs ([AGENTS.md](AGENTS.md)). Without a portmapper, `--no-portmap` and mount with explicit ports ([docs/guide.md](docs/guide.md#several-instances)).
4. **Full stack, isolated:** znfsd in a VM or container, kernel clients in terrarium VMs ([below](#vms-and-containers)): Connectathon from Linux and macOS, handles across a restart, and a Windows smoke test.

* **Portmappers:** every `rpcbind` tried (macOS 27.2, Alpine, Ubuntu, Fedora) takes non-root registrations over loopback; macOS's starts when any user connects to `/var/run/portmap.socket`.
* **Mounting:** clients mount with local locks (`nolock`, `locallocks`, `-o nolock`); macOS clients also with `resvport`, or their rules `insecure`.
* **CI:** [ci.yml](.github/workflows/ci.yml) runs tiers 1 and 2 on Fedora and Alpine (x86_64 and aarch64, as root in privileged containers, root process tests included) and on macOS unprivileged, then [`interop`](test/interop/README.md) on Linux.
* **Manual:** macOS and Windows clients, Connectathon, and handles across a restart.

### Fuzzing

Every parser of untrusted input has a target in [fuzz.zig](src/libnfsd/fuzz.zig), but bench's, in [root.zig](src/bench/root.zig); [SECURITY.md](SECURITY.md#parsers-of-untrusted-input) lists them with their bounds.

| Target | Feeds |
| --- | --- |
| `fuzz record marking` | `rpc.record.read`: fragments of any length against a random record limit |
| `fuzz connection` | `server.serveConnection`: records over a socket pair, split at random, some lying about their lengths or cut short, from varying peers, with a small pool so calls wait; a closed connection's pool must hold nothing |
| `fuzz dispatch` | `server.dispatch` over TCP and UDP, every program and version, against a scratch export whose rules vary per input (below) |
| `fuzz replies` | `rpc.decodeReply`, as the portmapper client reads replies, then GETPORT's and SET's results |
| `fuzz: bench's server lines` | `bench.relay`: any bytes as `znfsd-bench.txt`; every line out must be a `server-` line of printable ASCII, at most 32 |

* **Dispatch's inputs:** a rule's client (mostly the caller's address; else a range, `*`, or IPv6) and options (`writers`, `readers`, `setid`, `insecure`) vary, at times with a second rule for a nested `dir` (perhaps missing) or another client.
* **Dispatch's calls:** up to eight, mostly from a reserved port, else unreserved, IPv4-mapped, another host, IPv6, or unspecified; arguments shaped per procedure, paths in, through links in, and outside the export, some past ASCII, and handles replayed, altered, or forged.
* **Dispatch's oracle:** no reply holds the outside file's name or contents, nor answers a forged handle `NFS3_OK`; an `OK` reply is one the rules give, by the harness's own table of classes, apart from `exports.Table`, `nfs.classOf`, and `Options`.
* **Dispatch's other checks:** no set-UID or set-GID file without `setid`; no descriptor left open; a missing nested root stays missing; MNT and UMNT look nothing up (`sys.parents_opened`) for a path in no export admitting the caller.
* **Failure:** an input fails on a panic, a leak, or an error log.
* **Own `Io`:** `fuzz connection` and `fuzz dispatch` serve on an `Io` of their own, allocating from `c_allocator`, as `Io.Threaded` frees a task just after waking its awaiter, which `testing.io` would show as a leak.
* **Fixed inputs:** `zig build test` replays 300 pseudorandom inputs per target; to search, name one: `zig build test --fuzz=1M -Doptimize=ReleaseSafe -Dtest-filter="fuzz dispatch"`.
* **CI:** every target in turn, as root on Fedora, ReleaseSafe: `--fuzz=100K` each push, `20M` weekly (stopped at 5 hours), keeping `.zig-cache/f` and the log as an artifact when one fails.
* **Linux:** run `fuzz dispatch` and `fuzz connection` there too (a throwaway VM), where `openat2`, `fchmodat2`, and, given `CAP_DAC_READ_SEARCH`, `open_by_handle_at` come into play.
* **Smith's values:** Smith replays inputs eight bytes per value and maps out-of-range values to the minimum, so the harness draws whole `u64`s and reduces them itself, zero (exhausted input) meaning the common choice.
* **Rounds:** campaigns run each target in rounds (`--fuzz=300K` for dispatch and connection, `5M` or `2M` for the rest), each with a `--cache-dir` under `var/`, so rounds grow one corpus and a failing round's `f/crash` can be kept.
* **Failed rounds:** a failing input ends a `--fuzz` run early with exit status 0, printing `terminated with signal` or `exited with code` and `input saved`; so a round failed if its output says so or it ran fewer inputs than its chunk.
* **Linux VM:** `zig build --fuzz` can't compile in a 1 GB container (killed out of memory, even `-j1`), so run it as root in a 4096 MB Fedora VM (`--provision cloud-init`, `setenforce 0`, Zig from [.github/zig.sh](.github/zig.sh)'s tarball, `HOME` set under `systemd-run`).
* **Replaying:** feed a saved input to the target's function as `Smith{ .in = bytes }` in a scratch test; timing-dependent failures may not replay, and a leak of `std.Io`'s own (a task's closure) points at the harness.

### Linux containers on a Mac

Apple's `container` (after `container system start`) runs static `aarch64-linux-musl` builds in 1 GB; its kernel (6.18) has no NFS client, so `interop`'s kernel groups skip there. `DIR` below is a scratch directory under `var/`.

* **Process tests:** `zig build -Dtarget=aarch64-linux-musl --prefix DIR install process-build`, then `container run --rm --memory 1g --cap-add ALL -v DIR/bin:/t -e ZNFSD=/t/znfsd -e ZNFSD_PROCESS_ROOT=1 alpine:latest /t/process-test`.
* **As a user:** the same with `-u 65534:65534`, where the root cases skip. Set `ZNFSD_PROCESS_ROOT=1` only in such a throwaway container, never on the Mac. For glibc's NSS, build `-Dtarget=aarch64-linux-gnu` and run in `fedora:latest`.
* **libnfsd's tests:** `zig test src/libnfsd/root.zig -target aarch64-linux-musl -mcpu apple_m1 -lc --test-no-exec -femit-bin=DIR/libnfsd-test`, then `container run --rm --memory 1g -v DIR:/t alpine:latest /t/libnfsd-test` as root (holding `CAP_DAC_READ_SEARCH`).
* **libnfsd as 65534:** add `-u 65534:65534 -w /tmp`, as the tests make temporary directories in the working directory.
* **libnfsd with the capability alone**, as 65534 holding `CAP_DAC_READ_SEARCH` as systemd's unit grants it:

  ```sh
  container run --rm --memory 1g --cap-add ALL -v DIR:/t alpine:latest sh -c \
    'apk add -q setpriv && cd /tmp && exec setpriv --reuid=65534 --regid=65534 --clear-groups --inh-caps=-all,+dac_read_search --ambient-caps=+dac_read_search /t/libnfsd-test'
  ```

* **znfst:** `zig build -Dtarget=aarch64-linux-musl --prefix DIR torture install`, then `container run --rm --memory 1g -u 65534:65534 -v DIR/bin:/t alpine:latest sh -c 'cd /tmp && /t/znfst --server /t/znfsd'`, where inode reuse shows.
* **znfst's self-tests:** `zig test -target aarch64-linux-musl -mcpu apple_m1 --test-no-exec -femit-bin=DIR/bin/torture-test --dep wire=libnfsd --dep libnfsd -Mroot=test/torture/selftest.zig -lc -Mlibnfsd=src/libnfsd/root.zig`
* **`interop`:** as its [README.md](test/interop/README.md) says.
* **A portmapper:** Alpine has no `rpcbind`, so start `znfsd portmap &` as root first (it runs as `nobody` once bound).

### VMs and containers

* **Network:** VMs on NAT can't reach each other or a container, so the server runs in a VM on terrarium's named network `znfsd` (`terrarium network znfsd --subnet 192.168.213.0/24 --reserve ROLE=IP`, then `start --network znfsd:ROLE`).
* **Roles:** `server` (.10), `fedora` (.20), `mac` (.30), and `win` (.40); the Mac is `.1`.
* **Addresses:** Alpine guests may get a default route via their named-network address; delete it for internet access. A VM with only `169.254.x` isn't getting DHCP; give it a static address on `192.168.64.0/24`, gateway `192.168.64.1`, DNS `1.1.1.1`.
* **Linux server:** a Fedora 45 VM, znfsd under [docs/guide.md](docs/guide.md#systemd)'s unit (`User=perf`; a drop-in emptying `AmbientCapabilities=` drops the capability) or `systemd-run -p User=perf` (adding `-p AmbientCapabilities=CAP_DAC_READ_SEARCH`), with Fedora's `rpcbind`.
* **Server's log:** `journalctl -u UNIT`; its SELinux refuses `-p StandardError=append:FILE` (status 222/STDERR). The layer lacks `tcpdump` (`dnf install tcpdump`, with `nameserver 1.1.1.1` in `/etc/resolv.conf`).
* **`znfsd portmap` there:** `systemctl stop rpcbind.socket rpcbind` first; query with `rpcinfo -p 127.0.0.1`, as a bare `rpcinfo -p` tries `rpcbind`'s Unix socket.
* **Prepared layers:** `znfsd-fedora45-server` (install the build under test over `/usr/local/bin/znfsd`), `znfsd-fedora45-client` (`perf-client prep` and `user`, `selinux=0`, cthon04 in `/root/cthon04`), and `znfsd-windows11-nfs`. Save newly prepared clients as new layers.
* **Clocks:** VMs' clocks can differ by minutes.
* **Debugging:** `tcpdump -vv` on the server shows NFS statuses and RPC failures; Debug builds log every RPC call (`debug(libnfsd)`).
* **Clients:** test each supported one, macOS 15.8+, Linux 6.12+, and Windows 10+. Boot install media from `~/Developer/Images` read-only, without audio, at 4096 MB or less.
* **Handles across a restart:** from a Linux client hold files open (`perf-client` or `exec 3<FILE`), restart `serve`, and read them again; with `CAP_DAC_READ_SEARCH`, also rename a held file on the server while znfsd is down.

### Connectathon

* **Linux client:** clone `git://git.linux-nfs.org/projects/steved/cthon04.git` on a client with `gcc`, `make`, `libtirpc-devel`, `nfs-utils`, and `time`, and build with `make`.
* **Running:** as root, `./server SUITE -o vers=3,proto=tcp,nolock -p EXPORT -m MOUNTPOINT SERVER` once per SUITE (`-b`, `-g`, `-s`, `-l`), as it keeps only the last selector; UID 0 and the test user among `writers`. It unmounts on success.
* **Locks:** with local locks, the lock suite passes locally (13.1, mmap of a locked file, warns), checking no network locking.
* **As a user:** `cd SUITE && NFSTESTDIR=MOUNTPOINT/DIR ./runtests -t`, the tree copied with `cp -a`, as newer timestamps make a suite rebuild, which fails under `dash`.
* **Reading results:** read the log's summaries, not the exit status (Fedora 45's `bash` once crashed after "All tests completed"). General's summary reads 0.0 s; its `.time` files on the mount hold the times.
* **Images:** Fedora's Cloud Base Generic (`terrarium start --provision cloud-init`) as client and server; Ubuntu's desktop ISO as a client with `--provision cloud-init --tweak ubuntu-no-welcome` (its live session needs `pkg-config`).
* **macOS build:** on the host, in `tests.init.sh`'s MacOSX case add `-DSTDARG -std=gnu89` and `-Wno-error=` for `implicit-function-declaration`, `implicit-int`, `int-conversion`, `incompatible-function-pointer-types`, `incompatible-pointer-types`, and `return-type`.
* **macOS make:** `make FSTYPE=nfs OS=MacOSX` (`tools/` fails and stops the build before `lock/`, so then `make` in `lock/`); send the tree to the VM as a tarball.
* **macOS run:** mount as the user with `mount_nfs -o vers=3,tcp,locallocks` on an `insecure` export; basic and lock by `NFSTESTDIR=DIR ./runtests -t`; special by `sh runtests` in a copy, with no `tests.init` above, or it rebuilds and asks for developer tools.
* **Long names:** clients refuse names past 255 bytes themselves (from PATHCONF); the loopback tests and znfst cover NAMETOOLONG.

### macOS clients

* **Network-volume prompt:** the first `exec` reading a network volume blocks on "terrarium-helper would like to access files on a network volume"; click Allow in a screenshot once.
* **Without a prompt:** reads block, then fail "Operation not permitted"; run tests from Terminal in the VM's GUI (`exec` of `open -a Terminal SCRIPT`), allow once, and write results to a file for `exec` to read.
* **Admin prompt:** `sudo` editing `/etc/auto_master` or `/etc/nfs.conf` from `exec` asks "would like to administer your computer" once per `exec`; click Allow (698,346 on 1280×800) from the same Code Mode script while it runs.
* **`/net`:** commented out in macOS 27.2's `/etc/auto_master`; uncomment it, add `locallocks` (and `resvport`, unless the rule is `insecure`), and run `sudo automount -vc`.
* **Capturing:** the Fedora server's SELinux keeps `tcpdump -w` from writing, so run `tcpdump -l -n -tt -x` under `systemd-run`, read `journalctl -o cat`, and decode the RPC headers on the host.
* **Tools:** the VM has no Python without developer tools, so build test programs on the host.

### Windows clients

* **Client for NFS:** `Enable-WindowsOptionalFeature -Online -FeatureName ServicesForNFS-ClientOnly,ClientForNFS-Infrastructure -All` (Pro or better; no restart).
* **Mounting:** `mount -o anon,nolock`; anon sends UID and GID 4294967294 unless set ([docs/guide.md](docs/guide.md#mounting)), so list that UID. Its `umount` sends UMNT seconds later.
* **Registry:** `reg add HKLM\SOFTWARE\Microsoft\ClientForNFS\CurrentVersion\Default /v AnonymousUid /t REG_DWORD /d UID /f`, the same for `AnonymousGid`, then `nfsadmin client stop` and `start`; `mount` alone shows each mount's `UID=` and `GID=`.
* **Ports:** it calls the portmapper, MOUNT, and NFS from reserved ports over TCP.
* **Quirks:** it also tries SMB (445), harmlessly; clocks may run hours off, giving copies future times; each connection ends with a reset, logged as `ConnectionResetByPeer`; it writes back lazily.

### Reviewing changes

* **Tests:** `zig build test` and `zig build check` pass; a wire change also passes [znfst](test/torture/README.md) against its own znfsd, and one to mounting or the daemon, [`interop`](test/interop/README.md) in CI.
* **Fixes:** each with a test that fails without it; a protocol-test finding's case leaves [known.zig](test/torture/known.zig) with its fix.
* **Docs current:** as [AGENTS.md](AGENTS.md)'s Docs line says, in the same commit; a new test cites the [docs/reference.md](docs/reference.md) line or RFC section it checks.
* **Untrusted input:** a new parser gets a fuzz target in [fuzz.zig](src/libnfsd/fuzz.zig) and a row in [SECURITY.md](SECURITY.md); whatever a client can grow is bounded.
* **Routines:** a change isn't held for them.

## Releasing

* **Tagging:** bump [build.zig.zon](build.zig.zon)'s version and rename [CHANGELOG.md](CHANGELOG.md)'s Unreleased to `## X.Y.Z - YYYY-MM-DD` in the release's commit, then push a `vX.Y.Z` tag, only when the user asks for that tag.
* **CI:** `release-check` refuses a tag that isn't the version or has no section; then [.github/dist.sh](.github/dist.sh) builds and smoke-tests each archive, and `release` attests and publishes them with `SHA256SUMS`.
* **Locally:** `sh .github/dist.sh aarch64-macos -Dtarget=aarch64-macos.13.0` builds the host's archive into the ignored `dist/`.
* **New Zig:** take [.github/zig.sh](.github/zig.sh)'s sums from `https://ziglang.org/download/index.json`, check each `.minisig` against the key on `https://ziglang.org/download/`, and set `ZIG_VERSION` in [ci.yml](.github/workflows/ci.yml).

## Routine

Each routine covers only what changed since its commit; update its row each time.

| Task | Scope | Last done | Commit |
| --- | --- | --- | --- |
| Code review | libnfsd, znfsd, and bench: correctness, clarity, and conformance to [docs/reference.md](docs/reference.md) and the [specifications](docs/specifications/README.md) | 2026-12-26 | `8f6336d` |
| Security review | Untrusted AUTH_SYS clients, UID lists and the procedure classes, export confinement and symbolic-link races, owner override, resource limits, `znfsd portmap`, and `bench` | 2026-12-26 | `30f8827` |
| Documentation audit | Every Markdown file outside [docs/specifications/](docs/specifications/README.md) but its index, against the code and [docs/reference.md](docs/reference.md), and their style | 2026-12-26 | `9ff5816` |
| Interoperability | Connectathon (basic, general, special, and lock, with local locks) from current macOS, Linux, and Windows clients against an unprivileged `serve` with UID lists, handles across a restart, and [`interop`](test/interop/README.md) in a Linux VM ([Interoperability at `02ebd97`](#interoperability-at-02ebd97)) | 2026-12-26 | `02ebd97` |
| Performance baseline | Sequential throughput (UNSTABLE writes included), metadata-heavy work, and latency by connection count, from Linux and macOS clients, against the kernel's nfsd; profile the hot paths ([Performance](#performance)) | 2026-12-18 | `7783886` |
| Crash consistency | Crash the server's VM after each kind of reply, then check the disk and held handles, with [tools/crash](tools/crash/README.md) ([at `62858c8`](#crash-consistency-at-62858c8)) | 2026-12-26 | `62858c8` |
| Fuzzing campaign | Long ReleaseSafe `--fuzz` runs of every target ([Fuzzing](#fuzzing)), on macOS and as root on Linux; triage and fix ([Campaign at `dcba740`](#campaign-at-dcba740)) | 2026-12-21 | `dcba740` |
| Spec traceability | Each [docs/reference.md](docs/reference.md) line to its code and a test, and behavior with no line ([Traceability findings](#traceability-findings)) | 2026-12-08 | `9ce5d1f` |
| libnfsd API review | The public surface embedders use (Humboldt first): minimal, consistent, documented, and stable | 2026-12-08 | `a25c3fc` |

Crash consistency and the API review last looked before `60fb088`, so each one's next run covers the whole present design.

### Interoperability at `02ebd97`

On 2026-12-26, covering what changed since `dcba740`: writeback started at each UNSTABLE WRITE, the export-root ID cache, handles matched to their export by path, listeners binding TCP first, and `bench`. Nothing failed; no findings. Setup as at `dcba740` (below), on the same layers, exports, and clients.

* **Start:** each rule logged with names beside UIDs, the open-writers warnings after `/srv/private` and `/srv/open`, NFS and MOUNT 1–3 registered for TCP alone.
* **Linux:** Connectathon as root and as `perf`: basic 9/9, general, special, lock (parent 49/49, one warning, 13.1; child 64/64).
* **Linux, access:** root and `perf` created, renamed, and linked; `hal` read but couldn't write; UID 4322 refused `ls`, `cat`, and `touch`; the nested `a/b` mounted and wrote; `/srv/private` refused through the server's 192.168.213.10 and 127.0.0.1, `/srv/open` served there.
* **Mount records:** `umount` dropped its record from `showmount -a`; empty at the end.
* **Handles, Linux:** a held file and directory read after a restart, both renamed on the host meanwhile, caches dropped.
* **`bench`, Linux:** `seed` on the server, `run --mib 512 --files 500` on the client, default mount: `write-seq` 506.4 MiB/s, `read-seq` 1,480.5, `create-small` 22.2 files/s (Btrfs commits, as before), `delete-small` 100.2; the work directory removed.
* **`interop`:** `INTEROP_REQUIRE_KERNEL=1`: 15 passed (znfst against its own server 102 passed, 1 skipped; against the running one 98 passed, 5 skipped).
* **macOS 27.2:** the `insecure` rule mounted as the user, `/srv/macres` only with `resvport`; file operations and 64 MiB `dd` (242 MB/s) worked; Connectathon basic 9/9, special, lock (parent 44/44, child 62/62, warnings as before).
* **macOS `showmount`:** `-e` listed the five exports admitting the Mac, `-a` both mounts, each `umount` dropping its own.
* **Windows 11:** with `AnonymousUid` and `AnonymousGid` 501, `mount -o anon,nolock` (1 MiB sizes) created, appended, renamed, copied 32 MiB (hashes equal), moved, and removed.
* **Server log:** only Windows' two `ConnectionResetByPeer` warnings.
* **Not run:** general on macOS, `/net`, UMNTALL, `znfsd portmap`, handles without the capability, OpenRC, an x86_64 server.
* **Earlier:** at `dcba740` (2026-12-21) all passed: the same suites, plus the host's own addresses left out of `*`, a missing nested root kept from clients, and macOS's `/net` with `locallocks,resvport`.
* **Setup at `dcba740`:** `znfsd-fedora45-server` (kernel 7.2.11, 2048 MB, SELinux enforcing), znfsd ReleaseSafe `aarch64-linux-musl` under [docs/guide.md](docs/guide.md#systemd)'s unit as `perf` (UID 501) with `CAP_DAC_READ_SEARCH` ambient, Fedora's `rpcbind`; `hal` UID 502 on both Linux VMs.
* **Exports**, on Btrfs: `/srv/share:writers=0+perf,readers=hal:192.168.213.0/24`, nested `/srv/share/a/b:writers=0+perf:192.168.213.20`, `/srv/private` (defaults, `*`), `/srv/open:writers=perf:0.0.0.0/0`.
* **Client exports:** `/srv/macins:writers=perf,insecure:192.168.213.30`, `/srv/macres:writers=perf+0:192.168.213.30`, and `/srv/win:writers=perf:192.168.213.40`.
* **Earlier:** at `4e0a2f7` (2026-12-14) all passed, handles stale without the capability as the `Limit:` says, OpenRC worked on Alpine 3.24.4; its two findings settled (Windows' read-only files a `Limit:`, `/net` by MOUNT version 1).
* **Earlier, `/net`:** at `9c2d5b2` (2026-12-18), stock `/net` stops at NSM lookup; with `locallocks` it mounts by MNT version 3, asking versions 1 and 2 only EXPORT, DUMP, and UMNT ([MOUNT versions 1 and 2](#mount-versions-1-and-2)).
* **Earlier, handles:** checked by hand at `9ce5d1f` (loopback, Fedora 45) and before `60fb088`, where they also survived a reboot changing Btrfs's device numbers, but a file moved to another directory (stale, as the `Limit:` says).
* **Unverified, handles:** removable media under another device name; Linux `hfsplus`; XFS's `FS_IOC_GETFSUUID`; ZFS and F2FS.

### Campaign at `dcba740`

On 2026-12-21, libnfsd and znfsd at `dcba740`, `fuzz dispatch` strengthened first (missing nested roots, MNT and UMNT lookups, paths past ASCII), ReleaseSafe, corpora seeded from the last campaign. macOS 27.3 on an M2 (unprivileged, APFS) and Linux 7.2.11 as root in a Fedora 45 VM (4 vCPUs, 4096 MB, btrfs), two targets at once on each.

| Target | macOS inputs | macOS time | macOS coverage | Linux inputs | Linux time | Linux coverage |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `fuzz dispatch` | 1.82M | 1.2 h | 23.1% | 2.13M | 1.2 h | 22.9% |
| `fuzz connection` | 26.6M | 1.0 h | 10.4% | 12.7M | 1.0 h | 10.1% |
| `fuzz record marking` | 565M | 1.0 h | 2.4% | 515M | 1.0 h | 2.4% |
| `fuzz replies` | 885M | 1.0 h | 0.7% | 815M | 1.0 h | 0.6% |

* **Result:** nothing in libnfsd failed. Three failures were the harness's (its missing-root check couldn't search a directory a client set to mode 0), fixed before the macOS `fuzz dispatch` run above.
* **Harness proven:** with bugs planted one at a time, `fuzz dispatch` failed: RENAME checking only a missing root's own place (at 231K inputs); UMNT respelling paths and loose comparison past ASCII (within the 300 fixed inputs).
* **Coverage:** `fuzz dispatch`'s grew slowly to the end on macOS (23.02% to 23.11%); the others plateaued in their first round.
* **Unchecked:** `serveUdp`'s receive loop and `portmap.Client.call`'s filter; `fuzz dispatch` on Linux without `CAP_DAC_READ_SEARCH`; which file the owner override and SETATTR change; `local.isLocal` against real addresses.
* **Unchecked, rules:** whether a lookup outside admitting exports is refused by the most specific rule (the check, like `mayHold`, takes any rule covering the caller).
* **Earlier:** at `53b412e` (2026-12-14), nothing in libnfsd failed (`fuzz dispatch` 0.91M inputs a system, 22.5% and 21.5%); planted bugs in source ports, writers' class, nested rules, and set-ID bits were caught.
* **Earlier, before `60fb088`:** at `63c84d0` (2026-12-08) nothing failed; forged handles, with the export checks removed, were caught within 30,000 inputs.

### Crash consistency at `62858c8`

On 2026-12-26, [tools/crash](tools/crash/README.md) as its README says: znfsd ReleaseSafe `aarch64-linux-musl` as `perf`, Fedora 45 (kernel 7.2.11, SELinux enforcing) in a 2048 MB VM, exports on btrfs (the root) and on ext4 and XFS loop files; each run `make` on all three, then the VM crashed by `sysrq-trigger`.

| Run | btrfs | ext4 | XFS |
| --- | --- | --- | --- |
| with `CAP_DAC_READ_SEARCH` | all 12 kinds of change, 700 of 700 held files' data, 711 of 711 handles | same | same |
| without it (`--stale-handles`) | all 12 kinds of change, 700 of 700 held files' data, 0 of 711 handles, then 711 once looked up | same | same |

* **Control:** the 8 MiB file written unsynced just before each crash was gone after it, so the crash dropped dirty data.
* **Result:** nothing a reply promised was lost; without the capability, handles staled as the reference's Limit says, until looked up again.
* **Earlier:** at `84486ca` (2026-12-04), *before `60fb088`*, with tools since removed: all changes survived but SETATTR (since synced), and Btrfs's new device number staled handles (since IDs from UUIDs); at `4c9e0fc`, 700 held files all held.
* **Unverified:** a host power loss; macOS and Windows clients; x86_64.

### Performance

To measure one's own network against any server, use `znfsd bench` ([docs/guide.md](docs/guide.md#measure-your-own-network)); the baseline compares znfsd with the kernel's nfsd using [tools/perf](tools/perf/README.md), its server as the export's owner.

#### Homelab at `a1db658`

On 2026-12-24, `znfsd bench run --mib 2048` between two hosts, both directions, over 2.5 GbE (`iperf3` 2.35 Gbit/s each way; ping 0.55–0.95 ms, average 0.85):

* **nostromo:** Intel N150 (4 threads, 32 GB), Alpine, kernel 7.3.11-lts; export on ext4 (local `dd`, 2 GiB, `fsync`: 265 MB/s write, 842 MB/s read)
* **monolith:** i9-13900K (32 threads, 64 GB), Fedora 45, kernel 7.3.10; export on btrfs `compress=zstd:1` (433 MB/s write of random data, 1.4 GB/s direct read); bench's pseudorandom data doesn't compress
* **znfsd:** ReleaseSafe `x86_64-linux-musl`, `--no-portmap` on 12049 and 12048, unprivileged (on nostromo `--run-as nobody`), the export admitting only the other host
* **Mounts:** `vers=3,proto=tcp,nolock` with `port` and `mountport`; then with `wsize=1048576,actimeo=0`, reseeded between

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

* **Reads:** at line rate (280 MiB/s) by default; `actimeo=0` costs a GETATTR per access, 213–229.
* **Stats:** with the attribute cache off, a stat takes about a round trip (775 µs against ping's 850); with it on, the client answers (bench's `Limit:` in [docs/reference.md](docs/reference.md#bench)).
* **Writes to nostromo:** 137–146 MiB/s, half its disk's speed, the kernel holding data dirty until COMMIT; fixed by writeback at each UNSTABLE WRITE ([docs/reference.md](docs/reference.md#protocol), Writeback).
* **After writeback** (`f4ae07d`, default mounts): into nostromo `write-seq` 270.3 MiB/s, `create-small` 93.9, `delete-small` 225.6; into monolith 265.0, 322.1, and 757.8; reads unchanged at 280.
* **Small files:** creates and removes track the server's directory syncs, ext4 on the N150 at a third of btrfs on the i9; a bare CREATE into nostromo 182/s, as REMOVE (184/s), so CREATE's two syncs share one journal commit (inferred).
* **Not run:** macOS clients, repeats; the kernel's nfsd on nostromo, [later](#kernel-nfsd-on-nostromo-at-3f9d97d).

#### monolith to itself at `0b0ab5d`

On 2026-12-25, `znfsd bench run --mib 4096` on monolith against its own znfsd over `127.0.0.1` (the export naming it, as `*` leaves the host out), set up as above; `read-seq` reads from the server's page cache.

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

* **Bounds:** writes at 1.2–1.6 GiB/s, so over the LAN the network bounds them; creates and removes near the LAN's, so btrfs commits bound them.
* **Reads with `actimeo=0`:** 113.0 MiB/s (117.6 repeated); `mountstats` gave READs 1.6 ms each but 27,164 GETATTRs 1.2 ms, eight times a lone stat's, inferred queued behind READ replies on the one connection; not traced.

#### Kernel nfsd on nostromo at `3f9d97d`

On 2026-12-25, `znfsd bench run --mib 2048` from monolith into nostromo's ext4, as [above](#homelab-at-a1db658), against Linux's nfsd (8 threads, `rw,sync,no_subtree_check,all_squash,anonuid=65534,anongid=65534`, so files are `nobody`'s as under znfsd's `--run-as nobody`) and znfsd, alternating, reseeded before each run; the `actimeo=0` pair twice each. The kernel offers 1 MiB writes by default, znfsd 64 KiB.

| Measurement | kernel, default | znfsd, default | kernel, 1 MiB `wsize`, `actimeo=0` | znfsd, same |
| --- | ---: | ---: | ---: | ---: |
| `write-seq` (MiB/s) | 137.7 | 251.7 | 144.9, 139.0 | 273.1, 266.9 |
| `read-seq` (MiB/s) | 280.4 | 280.2 | 238.3, 245.6 | 212.6, 212.2 |
| `create-small` (files/s) | 113.3 | 92.9 | 107.2, 101.8 | 89.7, 84.0 |
| `stat-small` (files/s) | 6,631.0 | 3,256.1 | 838.2, 907.3 | 519.6, 545.5 |
| `list-small` (entries/s) | 189,515.8 | 156,646.3 | 115,345.3, 115,155.9 | 75,157.3, 77,587.3 |
| `read-small` (files/s) | 2,222.1 | 1,290.8 | 594.4, 571.7 | 331.6, 363.8 |
| `delete-small` (files/s) | 225.4 | 222.7 | 198.0, 148.2 | 153.9, 167.4 |
| `stat-latency-p50` (µs) | 1.3 | 1.3 | 706.3, 663.8 | 1,005.0, 1,127.7 |
| `stat-latency-p99` (µs) | 1.4 | 1.4 | 954.4, 1,119.2 | 1,674.5, 1,792.9 |

* **Writes:** znfsd at nearly twice the kernel's, which holds UNSTABLE data dirty until COMMIT, as znfsd did before writeback.
* **Small calls:** a stat round trip takes 300–460 µs longer than the kernel's, so stats, small reads, and listings run at 55–70% of its rate; the N150's CPU per call, as the [findings](#performance-findings) give (inferred, server CPU not measured).
* **Creates:** 82–84% of the kernel's, deletes even; both near ext4's journal commits, so the creates' gap is likely the same cost per call (inferred).

#### Baseline at `7783886`

On 2026-12-18, the first of the present design, after TCP alone, directory syncs before replies, and `CAP_DAC_READ_SEARCH` raised only around `open_by_handle_at`; compared with the spot check at `4c9e0fc`, the nearest run by the same tools.

* **Host:** the M2 (8 cores, 24 GB), macOS 27.3, under other agents' builds (load 5–27, swinging repeats up to 2×), so znfsd and the kernel's nfsd ran in alternating rounds, and only paired or repeated numbers count.
* **VMs:** the prepared layers, 4096 MB and 4 vCPUs each, kernel 7.2.11-300.fc45; nfs-utils 2.9.2, fio 3.42, perf 7.3.6, strace 7.3; storage `storage 4` (ext4 on a loop device on the server's btrfs).
* **znfsd:** ReleaseSafe `aarch64-linux-musl`, `perf-server znfsd`: as `perf` (UID 501), the capability permitted and ambient, `/srv/perf:writers=501,readers=*,insecure:192.168.213.0/24`.
* **Kernel nfsd:** `perf-server kernel`: 16 threads, `max_block_size` 1 MiB, `sync`.
* **Mounts:** `perf-client mount` defaults: znfsd's `rsize` 1 MiB and `wsize` 64 KiB (`wtpref`), the kernel's both 1 MiB.
* **Method:** tree the 0.17.1 tarball's `lib/std` (763 entries, 18 MiB); CPU the server VM's busy seconds (`perf-server cpu`); per-op times from `/proc/self/mountstats`.

| Test | znfsd | Kernel nfsd | Spot check at `4c9e0fc` | znfsd's delta |
| --- | --- | --- | --- | --- |
| Seq write 1 GiB | 414, 419, 452, 615 MiB/s (CPU 2.7, 2.1, 3.4 s) | 537, 535, 717 MiB/s (CPU 1.7, 1.2, 1.8 s) | 542 MiB/s (CPU 3.0 s) | −24% to +13% |
| Same, `wsize=1048576` | 932, 713 MiB/s (CPU 1.1, 1.1 s) | as above | not measured | |
| Seq read 1 GiB, cold | 670, 952, 550 MiB/s (CPU 1.1, 0.8, 1.3 s) | 380, 185, 595 MiB/s (CPU 1.0, 1.4, 0.6 s) | 715 MiB/s (CPU 1.1 s) | −23% to +33% |
| fio randread 4 KiB, qd16, 10 s | 31,664, 29,993, 22,658 IOPS (CPU 13.3, 12.4, 12.2 s); 20,550 under load | 32,760, 28,725, 35,412 IOPS (CPU 7.0, 6.7, 8.0 s) | 34,838 IOPS (CPU 19 s) | −9% to −35% IOPS; CPU per READ 41–54 µs against 55 µs |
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

* **Metadata is the journal's:** per change both servers took the same time at the client (about 20 ms, one ext4 journal commit) and made as many commits in `git` and `rm`; untar's gap is `wsize` (64 KiB sent 824 WRITEs and 77 COMMITs, 1 MiB 679 FILE_SYNC WRITEs).
* **No regression attributable:** against the spot check, what moved moved with the kernel's nfsd in the same rounds; CPU per random READ fell; the checks added since cost CPU per call ([Performance findings](#performance-findings)), not throughput.
* **Sequential writes:** the gap to the kernel is `wsize` (64 KiB by `wtpref`, for macOS); at 1 MiB znfsd matched or beat it.
* **Profiles:** randread qd16: no znfsd frame above 3.3% self; in the kernel, wakeups (17.5%), `sendmsg` 14.6%, `openat2` 10.4%, `pread` 6.3%, `statx` 4.1%; untar: idle, waiting on the journal.
* **Root filled:** the server's 5 GB root filled without `perf-server trim`, slowing macOS's writes 2.78 to 12.67 s until trimmed; trim between runs.
* **macOS 27.2** (`mount_nfs -o vers=3,tcp,locallocks,rsize=1048576,wsize=65536`): 1 GiB `dd bs=1m` write through `umount` 3.49, 2.83, 2.41, 2.04 s (CPU 3.0–4.4 s), against 3.13–3.50 before.
* **macOS read:** 1 GiB, server cache dropped, 497, 687, 674 MiB/s (CPU 1.8–1.9 s), against 660 before; per 64 KiB WRITE, an `mmap`, `mremap`, and `munmap` ([Performance findings](#performance-findings)).
* **Unmeasured:** the kernel's nfsd from the Mac; `wsize` past 64 KiB from macOS; `sync` mounts; ReleaseFast; the full tree's untar; `rsync`; latency past `nconnect=4`; x86_64.
* **Earlier:** runs A and B at `a9f47b2` (2026-11-30 and 12-01) and the spot check at `4c9e0fc` (2026-12-08), all *before `60fb088`*, where znfsd ran as root acting as each caller, and A and B before directory syncs.
* **Earlier, macOS writes:** at `a182a4b` (2026-12-02) macOS wrote 1 GiB at 1 MiB `wsize` in 207 s (the kernel's nfsd 56 s), but at 64 KiB in 2.3–5.0 s, its mbuf pool running dry ([ARCHITECTURE.md](ARCHITECTURE.md) §6); hence `wtpref` 64 KiB.
* **Why 64 KiB escapes:** the client keeps at most 128 async WRITEs in flight (`vfs.generic.nfs.client.max_async_writes`), which at 64 KiB hold at most 512 of its 16 KiB clusters; past 128 KiB it stalls against any server.
* **`wtpref` measured:** at `20be8c7`, macOS lowered `wsize=1048576` to 65536 (1 GiB in 3.13–3.50 s); Linux took 65536 when unset, 1 MiB when asked; Windows kept 1 MiB.

## Findings

Each routine's open findings, until fixed or accepted as a `Limit:` line in [docs/reference.md](docs/reference.md); a protocol-test finding's case also goes in [known.zig](test/torture/known.zig) until fixed. Security findings stay out of issues, commit messages, and anything pushed until settled.

### Review findings

From the code review of `96c6371..8f6336d` (2026-12-26), by reading; none changed behavior, and all are settled:

* **Fixed, low, clarity: doubled comment:** `cached` in [files.zig](src/libnfsd/files.zig) kept its old first line above its new comment.
* **Low, clarity: duplicated helper:** the test at [nfs.zig:3999](src/libnfsd/nfs.zig:3999) copies `routeSource` ([local.zig:226](src/libnfsd/local.zig:226)), made private at `dcba740`.
* **Kept:** sharing it would bring back the nfs-to-local import that `dcba740` dropped from the layering list, for a test alone.
* **Low, tests: the listener's retry:** [service.zig:273](src/libnfsd/service.zig:273)'s retry, when UDP's port is taken, has no test that fails without it, as a test can't arrange which port TCP gets; CI's failure at `9f2cea0` was its only exercise, and a push confirms the fix; kept untested.
* **Note: writeback's test:** [sys.zig:1390](src/libnfsd/sys.zig:1390) passes with a no-op, showing only that writeback harms nothing; COMMIT's sync still covers the data, so leave it.
* **Held at `8f6336d`:** `find` comparing export paths, not IDs; the root ID cache under the path cache's lock; `takesRootsPath` over each component; UMNT respelling as MNT would.
* **Held at `8f6336d`, the rest:** bench's parsing, bounds, cleanup on failure, and mountinfo parsing; `cli`'s multi-line synopses; usage text matching the reference.

From the code review of `8072f78..96c6371` (2026-12-20), proven by scratch tests unless marked; all settled but one simplification, evaluated and not made:

From the code review of `8072f78..96c6371` (2026-12-20), proven by scratch tests unless marked; all settled but one simplification, evaluated and not made:

* **Owner override through the held file:** `openOwned` could reopen its held file (`/proc/self/fd/N`, `/.vol/DEV/INODE`) rather than `openat` by name.
* **Why not:** macOS volumes without lookup by ID still open by name, so the `opened` check stays; Linux would depend on `/proc`, with a fallback; it would remove no branch, only move one.
* **Not covered:** anything in a VM or with a kernel client; Linux's `getifaddrs`; the fuzz targets beyond their fixed inputs; znfst `--target` against Linux; interop and the perf tools, read only.

### Security audit findings

From the audits of the whole codebase at `ebc4ce1` (2026-12-10), of `ebc4ce1..264fca7` (2026-12-18), the latter also checking that libnfsd releases every resource on every failure path, and of `264fca7..30f8827` (2026-12-26). None open.

* **Fixed at `30f8827`, low: `bench run` followed links:** a server of the export, or anyone writing its root, could aim `znfsd-bench` or its files at the client's own (NFS links resolve on the client), so `run` truncated a file named `big` there and printed `NAME VALUE` lines from another.
* **The fix:** [root.zig](src/bench/root.zig) now opens nothing in ROOT through a link, and creates its files exclusively.
* **Held at `30f8827`:** the host's own addresses left out of `*`, read at most once a second and at most 1,024; the export-root ID cache read under the path cache's lock; UMNT respelling only paths a caller's exports may hold.
* **Held at `30f8827`, the rest:** STALE for an export refusing the caller's host; writeback after a write that succeeded, so its offset fits; listeners released when a bind fails; `--run-as root` refused before anything binds.

* **Held at `264fca7`:** descriptors, slots, and reservations released on every failure path; locks by `defer`, handlers with cancelation blocked; arguments decoded before directories open; reserved ports by the most specific rule, NULL exempt, EXPORT by address.
* **Held at `264fca7`, mounting:** MNT by name, refused outside the caller's exports before lookup, following no link; nested exports' rules in `find`, LOOKUP, and READDIRPLUS; MOUNT 1 and 2 without MNT; TCP alone.
* **Held at `264fca7`, privilege:** set-ID bits cleared in CREATE, MKDIR, MKNOD, and SETATTR; modes set through the file itself; `serve` refusing retained root and capabilities; `portmap` as `nobody`; CI's checkouts without credentials.
* **Held at `ebc4ce1`, confinement:** link-free opens (`openat2` with `RESOLVE_NO_SYMLINKS`, `O_NOFOLLOW_ANY`); `..` stopping at roots; handles confined to their export and file system; roots kept from RENAME, RMDIR, and LINK; classes for every procedure.
* **Held at `ebc4ce1`, the rest:** AUTH_NONE as 65534, other flavors AUTH_TOOWEAK; bounds-checked XDR; `--run-as`'s order; limits per address, per /48, and in all; the portmapper's owners and UDP DUMP refusal; CI's pins; guest tools' fresh temporary directories.
* **Not run:** the local-address check on Linux under `insecure` and through a macOS LAN address; any kernel client or VM; fuzzing beyond fixed inputs; whether macOS drops a spoofed `127.0.0.1` datagram to `znfsd portmap`; MNT triggering an automount.
* **Read lightly at `264fca7`:** the test harnesses ([fuzz.zig](src/libnfsd/fuzz.zig)'s oracle, process tests, znfst, interop, perf tools), checked only for ports and privileges.
* **Unchanged since `ebc4ce1`:** [rpc.zig](src/libnfsd/rpc.zig), [portmap.zig](src/libnfsd/portmap.zig), and [quota.zig](src/libnfsd/quota.zig), read at `264fca7` only for the resource check.
* **Read lightly at `ebc4ce1`:** [cli.zig](src/znfsd/cli.zig) and [arguments.zig](src/znfsd/arguments.zig) (trusted input), [uncancelable.zig](src/libnfsd/uncancelable.zig), znfst, and the perf tools beyond [guest.zig](tools/guest.zig).

### Documentation audit findings

From the audit of `e972cdf..9ff5816` (2026-12-26); no doc disagrees with the code over intended behavior; links and style pass, every process test has its row, and Unreleased has each user-facing change.

* **Fixed: links out of the archive:** release archives hold README, the guide, and the reference, which link files they don't hold.
* **Those links:** [README.md](README.md) links [DEVELOPMENT.md](DEVELOPMENT.md) and libnfsd's guide; [docs/reference.md](docs/reference.md) ARCHITECTURE.md, DEVELOPMENT.md, SECURITY.md, libnfsd's guide, `usage.txt`, and two RFCs.
* **Settled:** README.md's links now go to GitHub; the reference's are a `Limit:` under its Scope.
* **Open, at the release:** [README.md:13](README.md:13) ("There's no release yet") and [docs/guide.md:7](docs/guide.md:7) ("will have") turn false at the tag; reword them in the release's commit.
* **Left alone:** [AGENTS.md](AGENTS.md)'s three bullets over the style check's length, long by their links; the **Shared host** one is the user's confirmed wording.

From the audit at `e972cdf` (2026-12-25); no doc disagrees with the code over intended behavior.

* **Fixed: unchecked copies:** [ARCHITECTURE.md](ARCHITECTURE.md) §14 now links [build.zig](build.zig) and [ci.yml](.github/workflows/ci.yml) instead of copying their steps.
* **Fixed: `znfsd` with no arguments prints help** ([cli.zig:62](src/znfsd/cli.zig:62)), now in [docs/reference.md](docs/reference.md)'s Usage.

### Traceability findings

From the Spec traceability routine at `9ce5d1f`; each leaves when the spec, a test, or the code settles it.

* **Checked only by hand:** the oldest supported clients (macOS 15.8, Linux 6.12, Windows 10); Linux's lookup by handle under an ambient `CAP_DAC_READ_SEARCH`; release tags and archives; nothing rejects an action or image in [ci.yml](.github/workflows/ci.yml) pinned by tag.

### API review findings

From the libnfsd API review at `a25c3fc`, *before `60fb088`*, against Humboldt's agent (`agent/nfs.zig` at Humboldt's `1287404`). The [guide](src/libnfsd/README.md)'s names are held by a test in [root.zig](src/libnfsd/root.zig:389).

* **High: Humboldt doesn't build against libnfsd:** [`Mount.init`](src/libnfsd/mount.zig:101) takes the `Files`, and Humboldt uses `MapEntry`, `Ids`, `Table.maps`, and `Options.read_only`, gone for `writers` and `readers`. Proposed: Humboldt's to fix; libnfsd's guide test catches the next break.
* **Low: `service.Config` and `server.ConnectionOptions` differ:** [`Config`](src/libnfsd/service.zig:28) copies `max_record`, `max_calls`, and `observer` but can't set the timeouts or `pool` adopted connections can, and `serveUdp` takes an observer alone.
* **Proposed:** `Config.connections: server.ConnectionOptions` in their place, breaking [daemon.zig](src/znfsd/daemon.zig) and [portmapper.zig](src/znfsd/portmapper.zig), not Humboldt.

### Performance findings

From the [Performance](#performance) baseline, rechecked at `7783886` unless marked; each leaves when fixed or disproved.

* **Small calls slower than the kernel's over the LAN:** on the N150, a stat round trip 300–460 µs longer, small reads and stats at 55–61% of its rate ([at `3f9d97d`](#kernel-nfsd-on-nostromo-at-3f9d97d)).
* **CPU per small call about twice the kernel's:** 4 KiB random READs (qd16) cost 41–54 µs of server CPU against the kernel's 21–23; stat 396–412 µs against 333–360, lookup 264–278 against 229–233.
* **Per READ** (`strace -c` over 26,067): 3 `openat2`, 3 `statx`, 3 `close`, and 7.5 `futex` (36,330 of 194,899 EAGAIN); in `perf record`, `futex` 23.4% with callees (`futex_wake` 19.3%), `openat2` 10.4%, `statx` 4.1%, `close` 3.1%.
* **The nine calls:** three [`isHandles`](src/libnfsd/files.zig:214) checking the cached path, three the file's own open, and three were [`onFileSystemOf`](src/libnfsd/files.zig:334) statting the export root (added at `8b19371`).
* **Root stat:** now only when a file isn't on the root's file system as last statted (**Root IDs kept**, below).
* **Futex, inferred:** each call's hand-off to a task ([server.zig:847](src/libnfsd/server.zig:847)), its slot's semaphore, and the write lock; static musl frames don't unwind in `perf`.
* **Root IDs kept** (2026-12-26): over nostromo's `actimeo=0` bench, three alternating pairs, server CPU fell from 13.1–14.3 s to 11.8–13.0 (about 9%).
* **Root IDs kept, by measurement:** `stat-small` 502–508 to 542–577 files/s; `stat-latency-p50` 1,111–1,337 to 1,049–1,144 µs; reads and writes unchanged within noise.
* **Candidates** (gains inferred): cache open descriptors by handle (about 10%); answer on the reading task when nothing else is in flight (up to 15–20%).
* **Reply buffers allocated per call:** musl maps blocks past about 128 KiB afresh, so each 1 MiB READ faults its pages in; in-process, reuse halved CPU per GiB (0.22 to 0.12 s).
* **Why not yet:** a buffer kept by an idle slot either escapes the budget (16 slots × 1024 connections × 1 MiB) or holds budget no call frees; it needs a cache the pool reclaims from. Over the network the gain is likely small (inferred).
* **`nconnect=4` doesn't scale:** qd1 × 16 jobs ran 27,304 and 28,480 IOPS against one connection's 29,835–32,794, where the kernel's nfsd rose to 38,655 and 45,032; the allocator no longer shows in the profile.
* **Inferred:** znfsd is bound by its cost per call, not connections; per-address caps (128 connections, 64 MiB of buffers) are far above 4 connections × 16 jobs of 4 KiB reads. Runs before `60fb088` varied both ways.
* **Reads on `sync` mounts:** *before `60fb088`*, 370–391 MiB/s at 3.9–4.7 CPU seconds, against the kernel's 829 at 0.8; not profiled or rerun.
* **1 MiB WRITEs from the Mac slower than the kernel's:** 6.4 ms each at the server against 1.2 ms, before `60fb088`; from Linux disproved at `7783886` (713 and 932 MiB/s, against 535–717).
* **macOS at 64 KiB:** each WRITE mapped, remapped, and unmapped a buffer, the record buffer growing as bytes arrive; 1 GiB took 2.04–3.49 s. The kernel's nfsd from the Mac wasn't rerun.

## Next

### Portmapper peer credentials

Deferred. A `serve` started as its user registers as `unknown`, so any local user can undo or preempt its registrations (a `Limit:` in [docs/reference.md](docs/reference.md#portmapper)); on macOS, and Linux with `ip_unprivileged_port_start` below 1024, reserved ports prove nothing either.

* **Design:** `znfsd portmap` also listens on a Unix stream socket (record-marked RPC, mode 0666 under a root-owned directory; `/var/run/rpcbind.sock` on Linux, a path of znfsd's on macOS), each caller's owner from `getpeereid` or `SO_PEERCRED`.
* **Owners:** UID 0 is the superuser, others their own UID, as `rpcbind`'s owner strings, so local users can't undo each other's.
* **Loopback IP:** SET and UNSET stay `unknown`'s on macOS; on Linux the reserved-port rule stays while `ip_unprivileged_port_start` is at least 1024, read at start.
* **`serve`:** registers through `portmap.Client` over that socket when it exists, else over loopback IP; Linux's `rpcbind` checks `SO_PEERCRED` on `rpcbind.sock` too.
* **macOS's `rpcbind`:** didn't answer DUMP over `/var/run/portmap.socket` (launchd's trigger) within 5 s, so whether it takes Unix-socket registrations is unknown.
* **Considered, stricter:** refusing SET and UNSET over loopback IP on macOS, as FreeBSD's `rpcbind` does without `-L`; then every `serve` there must use the socket, and older clients can't register.

### Curated root

Deferred until before libnfsd's first tagged release. [root.zig](src/libnfsd/root.zig) exports every module whole, so internals (`sys`, `fh`'s layout, `Files`' methods, working fields) are as reachable as `service.run`; meanwhile the [guide](src/libnfsd/README.md) and its test draw the line.

* **Root:** re-exports only what the guide names, under the paths embedders use, so no embedder's imports change.
* **Internal:** everything else under `libnfsd.internal`, for znfsd, the fuzz targets, and tests.

### File-system backends

Deferred. File-system calls pass through [sys.zig](src/libnfsd/sys.zig), where a `libnfsd.Fs` interface would let embedders serve synthesized file systems (in memory, SQLite, object stores, overlays). `std.Io`'s file model lacks owners, modes, inodes, links, devices, and file-system IDs.

* **Identity:** the backend supplies file identity (file-system ID, inode, generation) and resolves handles; the path cache and no-links `*at` rules become the local backend's.
* **Access:** stays with the UID lists, above the interface; a backend may refuse more.
* **Procedures:** NFS's procedures and MOUNT's root lookup move behind it; RPC and protocol logic stay.
* **In memory:** an in-memory backend comes with it, to prove the interface and speed tests.

## Not planned

Considered and declined; [CHANGELOG.md](CHANGELOG.md) says what replaced earlier builds' features.

* **NLM and NSM:** the status monitor's state must outlive restarts, and znfsd stores nothing; clients lock locally, and NFS v4, deferred ([docs/reference.md](docs/reference.md#status)), carries locking itself.
* **A config file and commands:** exports are `serve`'s arguments, so there's no config, state file, control socket, or live editing; a restart costs clients a pause, as handles survive it ([docs/guide.md](docs/guide.md#file-handles-and-restarts)).
* **Host-name matching:** a caller has only an address, so a name would need a reverse lookup, whose answer that address's DNS zone controls (inferred).
* **crossmnt:** an export stays on its root's file system, as Linux's without `crossmnt`, so fileids are plain inodes; exporting the inner file system gives the same reach under its own rule ([ARCHITECTURE.md](ARCHITECTURE.md) §5).
* **Serving as root:** writers could make set-ID root programs and devices and read past modes; `serve` runs as the exports' owner, or drops root with `--run-as`. Prior art: Linux's `root_squash`.
* **Groups:** `--group` and `@GROUP` named client sets; with every export on one command line, repeating the CIDRs does the same, without names to check (inferred).

### MOUNT versions 1 and 2

NFS v3 clients mount with version 3 ([RFC 1813](docs/specifications/rfc1813.txt) Appendix I), so versions 1 and 2 serve all but MNT: macOS's `showmount` asks version 1, its `/net` asks version 1's EXPORT, and its `umount` sends version 1's UMNT; none sends MNT in 1 or 2 (seen at `9c2d5b2`).
