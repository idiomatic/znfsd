# Performance baseline tools

[`perf-server`](server.zig) and [`perf-client`](client.zig) run the [Performance](../../DEVELOPMENT.md#performance) baseline: znfsd and Linux's nfsd in one Fedora VM, a client in another, on terrarium's `znfsd` [network](../../DEVELOPMENT.md#test-tiers). znfsd runs as `perf`, the owner, with only `CAP_DAC_READ_SEARCH`, exporting `writers=501,readers=*,insecure` (for a Mac's unreserved ports).

* **Guest tools:** static binaries sharing [guest.zig](../guest.zig); each system command's process group is killed past its timeout. Give each `exec` a timeout too.
* **Exit status:** 0, 1 on a failure (said on stderr), 2 on a usage error, printing the synopsis.
* **Environment:** `perf-server` takes `CLIENTS` (default `192.168.213.0/24`) and `KERNEL_BLOCK` (`kernel`'s `max_block_size`, default 1 MiB).
* **Workloads:** run as `perf` (UID and GID 501), via `runuser` or, for `dirops`, `stat`, and `lookup`, in the tool; each prints `NAME VALUE UNIT` lines.

```
perf-server prep | user | storage [GIB]
          | znfsd BIN | kernel | stop | drop | trim
          | cpu | syncs SECONDS
          | profile SECONDS OUT [znfsd|all]
          | report OUT
perf-client prep | user | mount SERVER [OPTIONS]
          | umount | drop | seqwrite MIB | seqread
          | untar TAR | gitcommit | gitstatus | find
          | rm | dirops COUNT
          | fio RW DEPTH JOBS [SECONDS]
          | stat COUNT | lookup COUNT
```

## VMs

Start them one at a time, client first (together, both fail terrarium's `linux/network-dhcp` tweak), and check `ip -br addr`: they've come up with dynamic addresses or no internet. The layers `znfsd-fedora45-server` and `znfsd-fedora45-client` skip `prep`'s install and the client's reboot.

```sh
fedora=Fedora-Cloud-Base-Generic-45-1.4.aarch64
# server: 192.168.213.10
terrarium start $fedora --provision cloud-init \
  --ephemeral --memory 4096 --network znfsd:server
# client: 192.168.213.20
terrarium start $fedora --provision cloud-init \
  --ephemeral --memory 4096 --network znfsd:fedora
```

Build on the Mac and copy in:

```sh
zig build install perf -Dtarget=aarch64-linux-musl \
  -Doptimize=ReleaseSafe --prefix var/linux
b=var/linux/bin
terrarium put SERVER $b/znfsd /root/znfsd
terrarium put SERVER $b/perf-server /root/perf-server
terrarium put CLIENT $b/perf-client /root/perf-client
```

## Setup

* **Server:** `perf-server prep`, `user`, `storage 4`, then `znfsd /root/znfsd` (or `kernel`).
* **Client:** `perf-client prep`, reboot (`systemctl reboot`, then `terrarium wait CLIENT --reboot`), `user`, and `mount SERVER [OPTIONS]`, which mounts with `vers=3,proto=tcp,nolock` plus OPTIONS and prints `nfsstat -m`'s flags.
* **SELinux:** don't run `setenforce`: Fedora 45's kernel oopsed in SELinux on it, and on `drop_caches` with it on, so `perf-client prep` turns it off at boot.
* **The tree:** Zig's `lib/std` (763 entries, 18 MiB): in `var/`, `curl -LO https://ziglang.org/download/0.17.1/zig-0.17.1.tar.xz` (SHA-256 `1e89bf06610b769a8c77676c6c8d54b093a0db60f4891f2f91014829012f0e24`).
* **Packing it:** `xz -d`, `tar -cf std.tar --include 'zig-0.17.1/lib/std*' @zig-0.17.1.tar` (macOS's `tar`), and `terrarium put` it in `/var/tmp/znfsd-perf/`, mode 644, for `perf`.
* **Network:** `prep` deletes `enp0s2`'s bogus default route and resolves through 1.1.1.1.
* **Disk:** the loop file and profiles (15–90 MB each) live on the server's 5 GB root; run `perf-server trim` after deleting large files and delete each profile after its `report`, or writes slow, then fail with ENOSPC.
* **Client kernel:** if mounts fail with "Protocol not supported" after `BUG: Bad rss-counter state`, reboot.

## Runs

| Measure | Client | Server, meanwhile |
| --- | --- | --- |
| Sequential | `seqwrite 1024`, `umount`, `drop`; server `drop`; `mount`, `seqread` | `cpu` before and after |
| Random 4 KiB | `fio randread 16 1 10`, `fio randread 1 16 10`, with `mount ... nconnect=4` too | `cpu`; `profile 10 OUT` |
| Metadata | `untar TAR`, `gitcommit`, `gitstatus`, `find`, `rm` (cold: remount and `drop` both sides first) | `profile 20 OUT` |
| Round trips | `mount SERVER actimeo=0,lookupcache=none`, then `stat 10000`, `lookup 3000` | |
| Directory syncs | `dirops 20` | `syncs 25`, started first |

* **`fio`:** RW is `randread` or `randwrite`; JSON stays in `/var/tmp/znfsd-perf/fio.json`.
* **`dirops`:** makes files, directories, and renames in the tool, timing no process starts, and leaves them for `syncs`, which counts traced calls by name.
* **As `perf`:** remove `/mnt/perf/dirops`, and `untar` and `rm` remove the old tree, as `perf`: root is no writer of znfsd's export, and nfsd squashes it.
* **`report OUT`:** top costs, self and with callees; frames don't unwind through `compiler_rt`, so use `perf annotate -s SYMBOL`.
* **Per-op times:** the client's `/proc/self/mountstats` for `/mnt/perf`, before and after, gives counts and RTT; the server's `/proc/fs/jbd2/loop0-8/info` counts journal commits.
* **Syscalls:** `strace -f -c -p $(pidof znfsd)` under `timeout -s INT SECONDS`, divided by `mountstats`' count, gives syscalls per call; time nothing under strace.
* **Noise:** the host's other work swings repeats up to 2×; alternate servers in rounds and compare pairs.

## macOS

* **VM:** the `macos-27.2-quiet` layer, `--memory 4096 --network znfsd:mac`, after taking the `vm-memory` lock.
* **Mount:** as the user, `mount_nfs -o vers=3,tcp,locallocks,rsize=1048576,wsize=65536 192.168.213.10:/srv/perf ~/m` (without `locallocks`, "can't mount with remote locks when server ... is not running rpc.statd"), then `nfsstat -m`.
* **Sizes:** `wsize` past 128 KiB measures macOS's client [limit](../../docs/guide.md#mounting), not the server.
* **Prompt:** the first access from `exec` asks "terrarium-helper would like to access files on a network volume"; click Allow in a screenshot.
* **Switching servers:** `umount` first; the `hard` mount hangs the helper, and every later `exec`.
* **Timing:** time writes through `umount`, as `sync` returns at once; `sudo spindump PID 3 -stdout` shows waits, `netstat -m` the 16 KiB mbuf clusters.
