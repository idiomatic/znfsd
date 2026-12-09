# Interoperability tests

`interop` ([interop.zig](interop.zig)) starts a real `znfsd serve` and drives it with Linux's own NFS client, the CLI through the control socket, and [znfst](../torture/README.md). It's a guest tool ([DEVELOPMENT.md](../../DEVELOPMENT.md#test-tiers)), run as root on Linux (Fedora or Alpine); CI runs it on both, x86_64 and aarch64, after the unit tests:

```sh
zig build && zig build torture && zig build interop
zig-out/bin/interop               # or: ... PATH/TO/znfsd [PATH/TO/znfst]
```

```
interop [PATH/TO/znfsd [PATH/TO/znfst]]
```

PATH/TO/znfsd defaults to `./zig-out/bin/znfsd`, and znfst to the one beside it. Exit status 0 when every test passed or skipped, 1 on any failure (or a setup that couldn't start, or SIGINT or SIGTERM, after which it still cleans up), and 2 on a usage error. `interop fcntl-probe PATH` is its own second process for the `fcntl` test, not for use by hand.

The workloads run as commands, each with a timeout (`mount` 60 s, znfst an hour, others 10 minutes), killed past it: `ip` (iproute2), `nfs-utils` (`mount.nfs`, `rpc.statd`, `rpcinfo`), `rsync`, `git`, coreutils' or BusyBox's `cp`, `dd`, `truncate`, `touch`, `ls`, `df`, `mv`, `rm`, and `umount`, `modprobe`, and optionally `rpcbind`. What they did, `interop` checks itself: trees and files compared (as `diff -r` and `cmp`), sizes and times, `flock` and `fcntl` locks taken, `rpc.statd` found and stopped through `/proc`, and its waits. The server keeps its config file, state file, control socket, and exports in a temporary directory (under `TMPDIR`, else `/tmp`), removed at the end.

The server runs in a network namespace of its own (`znfsd-interop`, at `10.99.0.1`, joined to this side's `10.99.0.2` by a veth pair), with `znfsd portmap` as its portmapper, so its NLM and NSM don't collide with the kernel client's `lockd` and `rpc.statd` at this side's portmapper: the one running, else the host's `rpcbind`, else another `znfsd portmap`. Without namespaces, the server runs on loopback, sharing this side's portmapper, and the lock group is skipped. A run that was killed may leave the namespace and veth pair behind; the next removes them first.

| Group | Client | Covers |
|---|---|---|
| znfst, own server | `znfst --server` (`--locking` with a portmapper) | every case against a znfsd it starts as root, owners, squashing, and inode reuse included |
| znfst, running server | `znfst --target --profile znfsd` | every case against the server under test, over the veth pair, with exports from the config file: read-write, nested, read-only, `squash=all`, one admitting only this side, and one admitting no one |
| kernel client, `nolock` | `mount -t nfs -o vers=3,tcp,nolock` | `cp -a`, `rsync`, `git clone` and `fsck`, `dd` of 200 MiB with `conv=fsync`, `truncate`, `touch -d`, `ls -l`, `df`, renames of a directory and a file, `rm -rf` of clones, each checked on the server's side too; an unexported path refused |
| control socket | CLI | `export add` through the daemon, in the config file and in force at once; a hand edit in force without a restart; a bad edit reported with its line number, by `export list` and in the daemon's log, the rules in force kept; with the kernel client, mounts of the new exports, one put in force by the mount's own requests rereading the file |
| kernel client, `lock` | `mount -t nfs -o vers=3,tcp,lock` with `rpc.statd` | `flock` and `fcntl` locks through NLM, a second owner refused; a held lock in `znfsd lock list`, gone once released |

Kernel tests need root, the host's `nfs` module, and a privileged container (`--privileged`, or `--cap-add ALL` for Apple's `container`). Without them the group is skipped, or fails if `INTEROP_REQUIRE_KERNEL=1` (as in CI, whose runners load `nfs` and `nfsv3` on the host first); `0`, or leaving it unset, skips, and any other value is a usage error (exit 2).

Apple's `container` kernel has no NFS client (6.18, `CONFIG_NFS_FS` unset, no modules), so there the kernel groups skip and only znfst's and the control socket's run; the kernel groups run only in CI's VMs, or in a Linux VM (terrarium). On a Mac, build static Linux binaries on the host:

```sh
zig build -Dtarget=aarch64-linux-musl --prefix var/linux install torture interop
container run --rm --memory 1g --cap-add ALL \
  -v "$PWD/var/linux/bin:/b" alpine:latest sh -c \
  'apk add iproute2 util-linux git rsync coreutils &&
   /b/interop /b/znfsd /b/znfst'
```

Nothing compiles inside it, so 1 GB of memory is enough. In a terrarium Fedora VM (`znfsd-fedora45-client`, which has `nfs-utils`), `put` the three binaries and run `INTEROP_REQUIRE_KERNEL=1 /tmp/interop /tmp/znfsd /tmp/znfst` as root with an `exec` timeout.

Output is a `PASS` or `FAIL` line per test, a failure followed by the last 8 lines of its log (each command it ran, `$ ...`, with its output and exit status, then the check that failed, `not so: ...`); znfst's runs show their failures, expected ones included, and summaries; then a summary, and the server log's last 30 lines after a failure.

macOS and Windows clients are tested by hand, not here ([DEVELOPMENT.md](../../DEVELOPMENT.md#test-tiers)).
