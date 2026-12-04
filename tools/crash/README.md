# Crash-consistency scripts

[server.sh](server.sh) and [client.sh](client.sh) run the [Crash consistency](../../DEVELOPMENT.md#crash-consistency) routine: znfsd as root in a Fedora VM, killed with SIGKILL at chosen points or crashed with the whole VM, and a Linux client in another VM holding files, handles, and locks across it, on terrarium's `znfsd` named network ([Test tiers](../../DEVELOPMENT.md#test-tiers)). Give every command a timeout, in terrarium's `exec` too.

## VMs

As in [tools/perf](../perf/README.md): Fedora Cloud Base Generic 45 with `--provision cloud-init --ephemeral --memory 3072`, the server on `--network znfsd:server` (192.168.213.10), then the client on `znfsd:fedora` (.20), one at a time. On the client, run [tools/perf/client.sh](../perf/client.sh)'s `prep` and `user`, reboot (it turns SELinux off; don't skip it), then `client.sh prep`, which names it `fedora` (both VMs boot as `terrarium`, which NLM and NSM would confuse). On the server, `server.sh prep` and `server.sh storage`.

Build and install, checking the checksum in the VM:

```sh
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe --prefix /tmp/znfsd-linux
terrarium put SERVER /tmp/znfsd-linux/bin/znfsd /root/znfsd
# in the server: install -m 755 /root/znfsd /usr/local/bin/znfsd; sha256sum it
```

An older build for migrations goes in a directory of its own under the same name (`/usr/local/v6/znfsd`), as the scripts find the daemon with `pidof znfsd`; pass it as `BIN=/usr/local/v6/znfsd`.

## Storage

`/srv/crash` is a directory on the server's root file system: btrfs on the VM's virtio disk, with no loop device, so a VM crash loses what the guest hadn't written to its disk. The host's own cache sits below that; a host power loss isn't tested. `/srv/ext` is ext4 on a loop device over a file on that root, set up again by `storage` after each boot: ext4 reuses inode numbers at once, which checks that old handles never reach new files. Both are exported read-write to 192.168.213.0/24.

## Kills

`server.sh start SYSCALL WHEN FILE` runs znfsd under `strace`, which SIGKILLs it on entering the WHENth `SYSCALL` on `FILE` (`-P`), so the kill lands at an exact write: inside a transaction's WAL frames (`pwrite64` on `znfsd.db-wal`), after its commit and before the checkpoint (`fsync` on the WAL), or mid-checkpoint (`pwrite64` on `znfsd.db`). strace counts each thread on its own, so WHEN is exact only for writes on one thread, as at startup; `server.sh trace SECONDS` shows the order to choose from. `server.sh attach` does the same to a running daemon, counting from then, to kill right after a change and before its stored paths (a RENAME is `renameat`, then the WAL writes, then the directory's `fsync`). `server.sh kill` SIGKILLs at once and clears the rpcbind registrations a killed znfsd leaves; after an injected kill, run `wait-dead 60`, then `unregister`.

After each kill, `server.sh check LABEL` copies the database files as they are to `evidence/LABEL` and checks the copy (opening it recovers its WAL): `PRAGMA integrity_check`, `user_version`, the NSM state number, monitors, mount records, and the number of stored handles. The live files are left for znfsd's next start.

Schema migration: start an old build on a fresh database, mount, populate, and lock from the client, kill it, `pad 400000` (made-up handle rows, so the migration runs a few seconds), and `save`; then for each kill point, `restore STATE` (an odd state above the last), `start pwrite64 N .../znfsd.db-wal` (or the others above), `check`, `start`, `check`.

## Client

`populate DIR COUNT` writes files holding their own paths; `list DIR` reads a directory with READDIRPLUS from a cold cache; `hold DIR...` opens every file and keeps it open; `held` drops the client's caches and rereads each through its descriptor, reporting ok, stale, or WRONG (another file's bytes). `lock FILE` holds an fcntl lock in a sleeping process, and `trylock FILE` tries another (it waits out a server's grace period, so its time shows whether one was on). `block SERVER` drops what the client sends to the server's NLM port, so it hears a restart's notice but can't reclaim, for killing the server in between; `unblock` undoes it. `ops DIR` makes one of each change, returning after each reply: CREATE (EXCLUSIVE, as `O_EXCL`), MKDIR, RENAME, REMOVE, a FILE_SYNC WRITE (`O_SYNC`), and UNSTABLE WRITEs then COMMIT (`fsync`); `verify DIR` checks them, on the client or on the server.

## Crashes

`server.sh crash` reboots the server at once (`echo b > /proc/sysrq-trigger`), syncing nothing; run it right after the client's `ops` returns, with a short `exec` timeout, as the call never returns, then `terrarium wait SERVER --reboot`. Before it, write an unsynced file on the server (`printf x > /srv/crash/control`): it should be gone after, showing the crash came before writeback. After the reboot, `storage`, `check`, `start`, and on the client `verify`, `held`, and `locked`. `terrarium stop` can't stand in, as it discards an ephemeral VM's disk.

Pitfalls:

* A lock taken within 90 s of a start waits out the grace period; let it end before a lock test.
* btrfs gives each mount an anonymous device number, which can change at boot; when it does, every handle on `/srv/crash` is stale, the client's mount root included, and the client must remount. See the [findings](../../DEVELOPMENT.md#crash-consistency-findings).
* `pkill -f PATTERN` in a shell whose own command line holds PATTERN kills that shell; the scripts write `[z]nfsd-crash-holder`.
* `hold` waits for its holder to open everything before returning, as `held`'s SIGUSR1 kills a holder that hasn't set its handler yet.

The 2026-12-04 run typed what `attach`, `pad`, `save`, `restore`, `monitor`, `trace`, `block`, and `unblock` now do inline; those commands were written from it afterward and are syntax-checked only.
