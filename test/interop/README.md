# Interoperability tests

[interop.zig](interop.zig) drives an unprivileged `znfsd serve` with Linux's NFS client and [znfst](../torture/README.md). A [guest tool](../../DEVELOPMENT.md#test-tiers), it runs as root on Linux; CI runs it on Fedora and Alpine, x86_64 and aarch64.

```sh
zig build && zig build torture && zig build interop
zig-out/bin/interop  # [PATH/TO/znfsd [PATH/TO/znfst]]
```

* **Paths:** znfsd defaults to `./zig-out/bin/znfsd`, znfst to the one beside it; UID 4321 must be able to run both.
* **Exit status:** 0 when every test passed or skipped, 1 on a failure (a setup that couldn't start, or SIGINT or SIGTERM, after cleaning up), 2 on a usage error.
* **Internal subcommands:** `interop fcntl-probe PATH` (the lock test's second process) and `interop as-user UID GID HOME ARGV...` (drops root inside `ip netns exec`).
* **Server user:** `serve`, `znfst --server`, and the kernel workloads run as UID and GID 4321 (no account needed), the exports' owner, so `cp -a` and `rsync -a` keep owners.
* **Exports:** the kernel client's is `writers=0+4321,readers=*` (root for this tool's file operations, and the server's user), reserved ports only; znfst's are `insecure`, to the client's address.
* **Timeouts:** `mount` 60 s, znfst an hour, others 10 minutes, killed past it.
* **Commands:** `ip` (iproute2), `mount.nfs` (`nfs-utils`), `rpcinfo` and, without namespaces, `rpcbind`, `rsync`, `git`, and coreutils' or BusyBox's `cp`, `dd`, `truncate`, `touch`, `ls`, `df`, `mv`, `rm`, `chown`, `stat`, `umount`, `modprobe`; `interop` checks results itself.
* **Files:** in a temporary directory under `TMPDIR` (else `/tmp`), removed at the end.
* **Namespace:** the server runs in network namespace `znfsd-interop` at `10.99.0.1`, veth-paired with this side's `10.99.0.2`, with `znfsd portmap --run-as nobody`; the next run removes a killed run's leftovers.
* **Without namespaces:** the server runs on loopback with this side's portmapper (running, else `rpcbind`, else `znfsd portmap`), and the registration test only checks NFS and MOUNT are present.

| Group | Tests | Client | Covers |
|---|---|---|---|
| znfst, own server | `znfst-own-server` | `znfst --server`, as UID 4321 | every case against a znfsd it starts |
| exports on the command line | `registers-nfs-and-mount-only` | the CLI, `rpcinfo` | the portmapper holds NFS and MOUNT, TCP only, and neither NLM nor NSM |
| znfst, running server | `znfst-target` | `znfst --target --profile znfsd` | every case over the veth pair, exports on the command line: `writers=*`, nested, read-only (`writers=,readers=*`), `writers=4242,readers=4243`, one admitting only this side, one admitting no one |
| kernel client | `kernel-cp-a`, `kernel-rsync`, `kernel-git-clone`, `kernel-dd`, `kernel-truncate-touch`, `kernel-ls-l-and-df`, `kernel-rename`, `kernel-rm-rf`, `kernel-uid-lists`, `kernel-local-locks`, `kernel-unexported-refused`, `kernel-restart` | `mount -t nfs -o vers=3,tcp,nolock` | `cp -a`, `rsync -a`, `git clone` and `fsck`, `dd` of 200 MiB with `conv=fsync`, `truncate`, `touch -d`, `ls -l`, `df`, renames of a directory and a file (root's new file the server's user's), `rm -rf` of clones, each checked server-side; UID 4322, in no `writers`, reading only; `flock` and `fcntl` locks kept on the client, a second owner refused; an unexported path refused; `serve` restarted under the mount, files used by path after |

* **Kernel tests:** need root, the host's `nfs` module, and a privileged container (`--privileged`, or `--cap-add ALL` for Apple's `container`); else skipped, or failed with `INTEROP_REQUIRE_KERNEL=1` (CI, whose runners load `nfs` and `nfsv3`); other values than `0` and `1` exit 2.
* **On a Mac:** Apple's `container` kernel (6.18) has no NFS client, so the kernel group runs only in CI's VMs or a terrarium Linux VM. Build static binaries on the host; nothing compiles inside, so 1 GB suffices:

```sh
zig build install torture interop \
  -Dtarget=aarch64-linux-musl --prefix var/linux
container run --rm --memory 1g --cap-add ALL \
  -v "$PWD/var/linux/bin:/b" alpine:latest sh -c \
  'apk add iproute2 util-linux git rsync \
     coreutils rpcbind &&
   /b/interop /b/znfsd /b/znfst'
```

* **In a terrarium VM:** in `znfsd-fedora45-client` (which has `nfs-utils`), `put` the three binaries and run `INTEROP_REQUIRE_KERNEL=1 /tmp/interop /tmp/znfsd /tmp/znfst` as root with an `exec` timeout.
* **Output:** `PASS` or `FAIL` per test, a failure followed by its log's last 8 lines (commands as `$ ...`, their output and status, then `not so: ...`), znfst's failures and summaries; then a summary, and after a failure the server log's last 30 lines.
* **Not here:** macOS and Windows clients are tested by hand ([test tiers](../../DEVELOPMENT.md#test-tiers)).
