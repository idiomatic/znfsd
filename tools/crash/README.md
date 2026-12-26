# Crash-consistency tool

[`crash-client`](client.zig) runs the [Crash consistency](../../DEVELOPMENT.md#crash-consistency-at-62858c8) check: it makes each kind of change a reply promises is durable, the server's VM is crashed right after, and once znfsd serves again it checks that each change survived and each handle it held still resolves.

* **Guest tool:** a static binary, as [tools/perf](../perf/README.md)'s, calling NFS itself through [znfst](../../test/torture/README.md)'s harness (no kernel mount), so it sees each reply and holds raw handles.
* **Caller:** UID 501 (`perf`), from an unreserved port, so exports must be `writers=501,insecure`.
* **Exit status:** 0, 1 on a failure (`FAIL` lines, then a count on stderr), 2 on a usage error, printing the synopsis.

```
crash-client make SERVER EXPORT STATE [HELD]
crash-client check SERVER EXPORT STATE [--stale-handles]
```

* **`make`:** in a new directory `crash-HEX` of EXPORT, at znfsd's default ports: CREATE UNCHECKED, GUARDED, and EXCLUSIVE; MKDIR; SYMLINK; RENAME; REMOVE; LINK; SETATTR of mode and size; a 64 KiB FILE_SYNC WRITE (its reply must say FILE_SYNC); 1 MiB of UNSTABLE WRITEs, then COMMIT (one verifier).
* **Held files:** then HELD files (default 700), each 16 bytes FILE_SYNC. Every reply must be OK; STATE records the directory and each handle.
* **`check`:** GETATTRs every recorded handle first, before any lookup teaches znfsd a path; then finds each change by name (type, mode, size, link count, symbolic link target, data, the renamed and removed names gone) and each held file's data.
* **Handles counted:** then it counts handles that resolved to the file their name holds: all must, or with `--stale-handles` none (docs/reference.md's Limit without `CAP_DAC_READ_SEARCH`).

## Running it

On terrarium's `znfsd` network, as [tools/perf](../perf/README.md#vms) starts them: the layer `znfsd-fedora45-client` at 192.168.213.20, then `znfsd-fedora45-server` at 192.168.213.10, each `--memory 2048`.

```sh
zig build install crash -Dtarget=aarch64-linux-musl \
  -Doptimize=ReleaseSafe --prefix var/linux
terrarium put SERVER var/linux/bin/znfsd /usr/local/bin/znfsd
terrarium put CLIENT var/linux/bin/crash-client /root/crash-client
```

* **Exports:** on the server, `/srv/btrfs` on the root (btrfs), and ext4 and XFS on 1 GiB loop files mounted at `/srv/ext4` and `/srv/xfs`, each owned by `perf`.
* **znfsd:** `systemd-run --unit=znfsd --uid=perf --gid=perf [-p AmbientCapabilities=CAP_DAC_READ_SEARCH] /usr/local/bin/znfsd serve --no-portmap` with each export as `PATH:writers=501,insecure:192.168.213.20`.
* **Crash:** `echo 1 > /proc/sys/kernel/sysrq` at each boot; after `make` on every export, in one `exec`, write a control file (`head -c 8M /dev/urandom > /srv/btrfs/control`, never synced), then `echo b > /proc/sysrq-trigger`; `terrarium wait SERVER --reboot`.
* **After:** remount the loop files, start znfsd as before, check that the control file is gone or short (else the crash lost nothing, and proves nothing), then `check` each export.
