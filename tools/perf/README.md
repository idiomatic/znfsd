# Performance baseline scripts

[server.sh](server.sh) and [client.sh](client.sh) run the [Performance](../../DEVELOPMENT.md#performance) baseline: znfsd and Linux's kernel nfsd as root in one Fedora VM, a Linux client in another, on terrarium's `znfsd` named network ([Test tiers](../../DEVELOPMENT.md#test-tiers)). Each command is short; give every one a timeout, in the guest (`timeout N`) and in terrarium's `exec`.

## VMs

Start them one at a time: two started at once both failed the `linux/network-dhcp` tweak terrarium runs on named networks.

```sh
terrarium start Fedora-Cloud-Base-Generic-45-1.4.aarch64 --provision cloud-init \
  --ephemeral --memory 4096 --network znfsd:server     # 192.168.213.10
terrarium start Fedora-Cloud-Base-Generic-45-1.4.aarch64 --provision cloud-init \
  --ephemeral --memory 4096 --network znfsd:fedora     # 192.168.213.20
```

Build znfsd on the Mac and copy it and the scripts in:

```sh
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe --prefix /tmp/znfsd-linux
terrarium put SERVER /tmp/znfsd-linux/bin/znfsd /root/znfsd
terrarium put SERVER tools/perf/server.sh /root/server.sh
terrarium put CLIENT tools/perf/client.sh /root/client.sh
```

## Setup

Server: `server.sh prep`, `server.sh user`, `server.sh storage 4`, then `server.sh znfsd /root/znfsd` (or `server.sh kernel`). Client: `client.sh prep`, reboot (`systemctl reboot`, then `terrarium wait CLIENT --reboot`), `client.sh user`, and `client.sh mount 192.168.213.10 [OPTIONS]`. Don't run `setenforce`: Fedora 45's kernel oopsed in SELinux on it, and on `drop_caches` with SELinux on, which is why `client.sh prep` turns it off at boot. Fetch the tree on the client: `curl -LO https://ziglang.org/download/0.17.1/zig-0.17.1.tar.xz` (SHA-256 `1e89bf06610b769a8c77676c6c8d54b093a0db60f4891f2f91014829012f0e24`), then `xz -d`.

The loop file lives on the server's 5 GB root, so run `server.sh trim` after deleting large files, or writes fail with ENOSPC.

## Runs

| Measure | Client | Server, meanwhile |
| --- | --- | --- |
| Sequential | `seqwrite 1024`, `umount`, `drop`; server `drop`; `mount`, `seqread` | `cpu` before and after |
| Random 4 KiB | `fio randread 16 1 10`, `fio randread 1 16 10`, with `mount ... nconnect=4` too | `cpu`; `profile 10 OUT` |
| Metadata | `untar TAR`, `find`, `rm` (cold: remount and `drop` both sides first) | `profile 20 OUT` |
| Round trips | `mount SERVER actimeo=0,lookupcache=none`, then `stat 10000`, `lookup 3000` | |
| Directory syncs | `dirops 20` | `syncs 25`, started first |

Then `server.sh report OUT` prints the profile's top costs by self time and including callees. znfsd's own frames don't unwind through `compiler_rt`; `perf annotate -s SYMBOL` shows where time goes within one.

## macOS

On the `macos-27.2-quiet` layer with `--memory 4096 --network znfsd:mac` (take the `vm-memory` lock first): `mount_nfs -o vers=3,tcp,rsize=1048576,wsize=65536 192.168.213.10:/srv/perf ~/m` as the user, then `nfsstat -m`; `wsize` past 128 KiB measures macOS's client [limit](../../AGENTS.md) instead of the server. The first access from `exec` raises a "terrarium-helper would like to access files on a network volume" prompt; click Allow in a screenshot. Don't switch servers under a mounted Mac: its `hard` mount hangs the helper, and every later `exec` with it; `umount` first. Time writes through `umount`, as `sync` returns at once on macOS NFS. `sudo -n` works in the VM, so `sudo spindump PID 3 -stdout` shows where a process waits, and `netstat -m` the 16 KiB mbuf clusters the client's WRITEs use.
