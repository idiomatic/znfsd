# Performance baseline tools

[`perf-server`](server.zig) and [`perf-client`](client.zig) run the [Performance](../../DEVELOPMENT.md#performance) baseline: znfsd (as the user `perf`, the export's owner, with only `CAP_DAC_READ_SEARCH`, `writers=501,readers=*`) and Linux's kernel nfsd in one Fedora VM, a Linux client in another, on terrarium's `znfsd` named network ([Test tiers](../../DEVELOPMENT.md#test-tiers)). They're guest tools, static Zig binaries built on the host, sharing [guest.zig](../guest.zig); each command runs system commands (`dnf`, `mount`, `dd`, `fio`, `strace`, `perf`) with a timeout of its own and kills a command's whole process group past it, as coreutils' `timeout` does. Give each `exec` a timeout too. Exit status 0, 1 on a failure (said on stderr), and 2 on a usage error, which prints the synopsis.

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

`perf-server` takes `CLIENTS` (default `192.168.213.0/24`) and `KERNEL_BLOCK` (`kernel`'s `max_block_size`, default 1 MiB) from the environment. `perf-client`'s workloads run as the user `perf` (UID and GID 501): commands through `runuser -u perf`, and `dirops`, `stat`, and `lookup` in the tool itself, which drops to that user and group alone first. Each prints `NAME VALUE UNIT` lines.

## VMs

Start them one at a time: two started at once both failed the `linux/network-dhcp` tweak terrarium runs on named networks. On 2026-12-08 even one at a time, the second (the client) failed it three times while the server ran; started first, the client came up, then the server, but the named network gave both dynamic addresses (.6 and .5), not their reserved ones, and the client's NAT interface had no carrier, so it couldn't reach the internet (copy the tree in with `terrarium put`). Check `ip -br addr` before using the addresses below.

```sh
fedora=Fedora-Cloud-Base-Generic-45-1.4.aarch64
# server: 192.168.213.10
terrarium start $fedora --provision cloud-init \
  --ephemeral --memory 4096 --network znfsd:server
# client: 192.168.213.20
terrarium start $fedora --provision cloud-init \
  --ephemeral --memory 4096 --network znfsd:fedora
```

The prepared layers `znfsd-fedora45-server` and `znfsd-fedora45-client` ([Test tiers](../../DEVELOPMENT.md#test-tiers)) skip `prep`'s install and the client's reboot. Build znfsd and the tools on the Mac and copy them in:

```sh
zig build install perf -Dtarget=aarch64-linux-musl \
  -Doptimize=ReleaseSafe --prefix var/linux
b=var/linux/bin
terrarium put SERVER $b/znfsd /root/znfsd
terrarium put SERVER $b/perf-server /root/perf-server
terrarium put CLIENT $b/perf-client /root/perf-client
```

## Setup

Server: `perf-server prep`, `user`, `storage 4`, then `perf-server znfsd /root/znfsd` (or `kernel`). Client: `perf-client prep`, reboot (`systemctl reboot`, then `terrarium wait CLIENT --reboot`), `user`, and `mount SERVER [OPTIONS]`, which mounts with `vers=3,proto=tcp,local_lock=all` and the OPTIONS, and prints the mount's flags from `nfsstat -m`. Don't run `setenforce`: Fedora 45's kernel oopsed in SELinux on it, and on `drop_caches` with SELinux on, which is why `perf-client prep` turns it off at boot. Fetch the tree on the client: `curl -LO https://ziglang.org/download/0.17.1/zig-0.17.1.tar.xz` (SHA-256 `1e89bf06610b769a8c77676c6c8d54b093a0db60f4891f2f91014829012f0e24`), then `xz -d`.

`prep` deletes the default route through the named network's interface (`enp0s2`), which points at the VM's own address, makes `/etc/nsswitch.conf` resolve hosts by files and DNS, and resolves through 1.1.1.1. The loop file lives on the server's 5 GB root, so run `perf-server trim` after deleting large files, or writes fail with ENOSPC.

Fedora 45's kernel (7.2.11) on the client also logged `BUG: Bad rss-counter state` once on 2026-12-08, after which every NFS mount failed with "Protocol not supported" (the server still mounted from itself); a reboot cleared it.

## Runs

| Measure | Client | Server, meanwhile |
| --- | --- | --- |
| Sequential | `seqwrite 1024`, `umount`, `drop`; server `drop`; `mount`, `seqread` | `cpu` before and after |
| Random 4 KiB | `fio randread 16 1 10`, `fio randread 1 16 10`, with `mount ... nconnect=4` too | `cpu`; `profile 10 OUT` |
| Metadata | `untar TAR`, `gitcommit`, `gitstatus`, `find`, `rm` (cold: remount and `drop` both sides first) | `profile 20 OUT` |
| Round trips | `mount SERVER actimeo=0,lookupcache=none`, then `stat 10000`, `lookup 3000` | |
| Directory syncs | `dirops 20` | `syncs 25`, started first |

`fio`'s RW is `randread` or `randwrite`; its JSON stays in `/var/tmp/znfsd-perf/fio.json`. `dirops` makes its files, directories, and renames in the tool itself, so it times no process starts; it leaves them for `syncs` to classify (remove `/mnt/perf/dirops` as `perf` after, as root is no writer). `syncs` counts each traced call once by name, its `<... resumed>` line aside. `untar` and `rm` remove the old tree as `perf`, as root can't: it's no writer of znfsd's export, and the kernel's nfsd squashes it.

Then `perf-server report OUT` prints the profile's top costs by self time and including callees. znfsd's own frames don't unwind through `compiler_rt`; `perf annotate -s SYMBOL` shows where time goes within one.

## macOS

On the `macos-27.2-quiet` layer with `--memory 4096 --network znfsd:mac` (take the `vm-memory` lock first): `mount_nfs -o vers=3,tcp,rsize=1048576,wsize=65536 192.168.213.10:/srv/perf ~/m` as the user, then `nfsstat -m` (unrun since reserved ports: `perf-server znfsd`'s export isn't `insecure`, and a user's mount can't take `resvport`, so it's refused until one changes); `wsize` past 128 KiB measures macOS's client [limit](../../docs/reference.md) instead of the server. The first access from `exec` raises a "terrarium-helper would like to access files on a network volume" prompt; click Allow in a screenshot. Don't switch servers under a mounted Mac: its `hard` mount hangs the helper, and every later `exec` with it; `umount` first. Time writes through `umount`, as `sync` returns at once on macOS NFS. `sudo -n` works in the VM, so `sudo spindump PID 3 -stdout` shows where a process waits, and `netstat -m` the 16 KiB mbuf clusters the client's WRITEs use.
