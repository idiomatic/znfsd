# Interoperability tests

`interop` ([interop.zig](interop.zig)) starts a real `znfsd serve`, run as an unprivileged user with UID lists, and drives it with Linux's own NFS client and [znfst](../torture/README.md). It's a guest tool ([DEVELOPMENT.md](../../DEVELOPMENT.md#test-tiers)), run as root on Linux (Fedora or Alpine); CI runs it on both, x86_64 and aarch64, after the unit tests:

```sh
zig build && zig build torture && zig build interop
zig-out/bin/interop               # or: ... PATH/TO/znfsd [PATH/TO/znfst]
```

```
interop [PATH/TO/znfsd [PATH/TO/znfst]]
```

PATH/TO/znfsd defaults to `./zig-out/bin/znfsd`, and znfst to the one beside it; both must be executable by UID 4321. Exit status 0 when every test passed or skipped, 1 on any failure (or a setup that couldn't start, or SIGINT or SIGTERM, after which it still cleans up), and 2 on a usage error. Two subcommands are its own, not for use by hand: `interop fcntl-probe PATH`, a second process for the lock test, and `interop as-user UID GID HOME ARGV...`, which drops root (groups, GID, then UID), sets HOME, and execs ARGV, after `ip netns exec`, which needs root, has entered the namespace.

`serve` and `znfst --server` run as UID and GID 4321, numeric, needing no account, as the exports' owner would; that user owns the exports, and the kernel client's workloads (`cp -a`, `rsync -a`, `git`, `dd`, `truncate`, `touch`) run as it too, so the owners `cp -a` and `rsync -a` set are the ones the files have, which znfsd allows. The kernel client's export is `writers=0+4321,readers=*` (root, for this tool's own file operations, and the server's user; everyone reads), taking reserved ports alone, as the kernel calls from them; znfst's are `insecure`, to the client's address. The workloads run as commands, each with a timeout (`mount` 60 s, znfst an hour, others 10 minutes), killed past it: `ip` (iproute2), `nfs-utils` (`mount.nfs`), `rpcinfo` (from `rpcbind`), `rsync`, `git`, coreutils' or BusyBox's `cp`, `dd`, `truncate`, `touch`, `ls`, `df`, `mv`, `rm`, `chown`, `stat`, and `umount`, `modprobe`, and, only without namespaces, `rpcbind`. What they did, `interop` checks itself: trees and files compared (as `diff -r` and `cmp`), sizes, times, and owners, `flock` and `fcntl` locks taken, and its waits. The exports, logs, and users' homes are in a temporary directory (under `TMPDIR`, else `/tmp`), removed at the end.

The server runs in a network namespace of its own (`znfsd-interop`, at `10.99.0.1`, joined to this side's `10.99.0.2` by a veth pair), with `znfsd portmap --run-as nobody` as its portmapper, so its registrations are its own. Without namespaces, the server runs on loopback with this side's portmapper (the one running, else the host's `rpcbind`, else another `znfsd portmap`), and the registration test checks only that NFS and MOUNT are there, as the host's lockd and statd may be too. A run that was killed may leave the namespace and veth pair behind; the next removes them first.

| Group | Tests | Client | Covers |
|---|---|---|---|
| znfst, own server | `znfst-own-server` | `znfst --server`, as UID 4321 | every case against a znfsd it starts as that user |
| exports on the command line | `registers-nfs-and-mount-only` | the CLI, `rpcinfo` | the portmapper holds NFS and MOUNT, over TCP alone, and neither NLM nor NSM |
| znfst, running server | `znfst-target` | `znfst --target --profile znfsd` | every case against the server under test, over the veth pair, with exports on its command line: `writers=*`, nested, read-only (`writers=,readers=*`), `writers=4242,readers=4243`, one admitting only this side, and one admitting no one |
| kernel client | `kernel-cp-a`, `kernel-rsync`, `kernel-git-clone`, `kernel-dd`, `kernel-truncate-touch`, `kernel-ls-l-and-df`, `kernel-rename`, `kernel-rm-rf`, `kernel-uid-lists`, `kernel-local-locks`, `kernel-unexported-refused`, `kernel-restart` | `mount -t nfs -o vers=3,tcp,local_lock=all` | `cp -a`, `rsync -a`, `git clone` and `fsck`, `dd` of 200 MiB with `conv=fsync`, `truncate`, `touch -d`, `ls -l`, `df`, renames of a directory and a file (root's new file the server's user's), `rm -rf` of clones, each checked on the server's side too; UID 4322, in no `writers`, reading but neither writing nor creating; `flock` and `fcntl` locks kept on the client, a second owner refused; an unexported path refused; a restart of `serve` under the mount, files read and written by path after it |

Kernel tests need root, the host's `nfs` module, and a privileged container (`--privileged`, or `--cap-add ALL` for Apple's `container`). Without them the group is skipped, or fails if `INTEROP_REQUIRE_KERNEL=1` (as in CI, whose runners load `nfs` and `nfsv3` on the host first); `0`, or leaving it unset, skips, and any other value is a usage error (exit 2).

Apple's `container` kernel has no NFS client (6.18, `CONFIG_NFS_FS` unset, no modules), so there the kernel group skips and the others run; the kernel group runs only in CI's VMs, or in a Linux VM (terrarium). On a Mac, build static Linux binaries on the host:

```sh
zig build -Dtarget=aarch64-linux-musl --prefix var/linux install torture interop
container run --rm --memory 1g --cap-add ALL \
  -v "$PWD/var/linux/bin:/b" alpine:latest sh -c \
  'apk add iproute2 util-linux git rsync coreutils rpcbind &&
   /b/interop /b/znfsd /b/znfst'
```

Nothing compiles inside it, so 1 GB of memory is enough. In a terrarium Fedora VM (`znfsd-fedora45-client`, which has `nfs-utils`), `put` the three binaries and run `INTEROP_REQUIRE_KERNEL=1 /tmp/interop /tmp/znfsd /tmp/znfst` as root with an `exec` timeout.

Output is a `PASS` or `FAIL` line per test, a failure followed by the last 8 lines of its log (each command it ran, `$ ...`, with its output and exit status, then the check that failed, `not so: ...`); znfst's runs show their failures, expected ones included, and summaries; then a summary, and the server log's last 30 lines after a failure.

macOS and Windows clients are tested by hand, not here ([DEVELOPMENT.md](../../DEVELOPMENT.md#test-tiers)).
