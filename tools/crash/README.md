# Crash-consistency tools

[`crash-server`](server.zig) and [`crash-client`](client.zig) run the [Crash consistency](../../DEVELOPMENT.md#crash-consistency) routine: znfsd as root in a Fedora VM, killed with SIGKILL at chosen points or crashed with the whole VM, and a Linux client in another VM holding files, handles, and locks across it, on terrarium's `znfsd` named network ([Test tiers](../../DEVELOPMENT.md#test-tiers)). They're guest tools, static Zig binaries built on the host, sharing [guest.zig](../guest.zig) with [tools/perf](../perf/README.md): each command runs system commands (`strace`, `mount`, `nft`, `rpcinfo`) with a timeout of its own. Give each `exec` a timeout too. Exit status 0, 1 on a failure, and 2 on a usage error, which prints the synopsis.

```
crash-server prep | storage | start [SYSCALL WHEN FILE] | attach SYSCALL WHEN FILE | kill
             | wait-dead SECONDS | unregister | check [LABEL] | save | restore STATE
             | monitor NAME ADDRESS | trace SECONDS | crash
crash-client prep | mount SERVER | umount | populate DIR COUNT | list DIR | hold DIR...
             | held | lock FILE | trylock FILE | locked | block SERVER | unblock | ops DIR | verify DIR
```

`crash-server` takes `BIN` (default `/usr/local/bin/znfsd`) and `CLIENTS` (default `192.168.213.0/24`) from the environment. `crash-client` makes and locks files as the user `perf` (UID and GID 501), dropping to it in the tool itself, or through `runuser` for `ls` and `touch`.

## VMs

As in [tools/perf](../perf/README.md): Fedora Cloud Base Generic 45 with `--provision cloud-init --ephemeral --memory 3072`, the server on `--network znfsd:server` (192.168.213.10), then the client on `znfsd:fedora` (.20), one at a time; or the prepared layers `znfsd-fedora45-server` and `znfsd-fedora45-client`. On the client, run [tools/perf](../perf/README.md)'s `perf-client prep` and `user`, reboot (it turns SELinux off; don't skip it), then `crash-client prep`, which names it `fedora` (both VMs boot as `terrarium`, which NLM and NSM would confuse). On the server, `crash-server prep` and `storage`.

Build and install, checking the checksum in the VM:

```sh
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe --prefix /tmp/znfsd-linux
zig build crash -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe --prefix /tmp/znfsd-linux
terrarium put SERVER /tmp/znfsd-linux/bin/znfsd /root/znfsd
terrarium put SERVER /tmp/znfsd-linux/bin/crash-server /root/crash-server
terrarium put CLIENT /tmp/znfsd-linux/bin/crash-client /root/crash-client
# in the server: install -m 755 /root/znfsd /usr/local/bin/znfsd; sha256sum it
```

An older build goes in a directory of its own under the same name (`/usr/local/v6/znfsd`), as the tools find the daemon with `pidof znfsd`; pass it as `BIN=/usr/local/v6/znfsd`.

## Storage

`/srv/crash` is a directory on the server's root file system: btrfs on the VM's virtio disk, with no loop device, so a VM crash loses what the guest hadn't written to its disk. The host's own cache sits below that; a host power loss isn't tested. `/srv/ext` is ext4 on a loop device over a file on that root, set up again by `storage` after each boot: ext4 reuses inode numbers at once, which checks that old handles never reach new files. Both are exported read-write to 192.168.213.0/24.

## Kills

`crash-server start SYSCALL WHEN FILE` runs znfsd under `strace`, which SIGKILLs it on entering the WHENth `SYSCALL` on `FILE` (`-P`), so the kill lands at an exact step of a state file write, which goes to a temporary file with a random name (`state.tmp-HEX`), then `fsync`, `renameat` over `state`, and `fsync` of its directory: `renameat` or `fsync` with `-P` on the state file's directory kills before the rename or before the directory's sync, as strace matches `renameat`'s directory descriptor by its path. strace counts each thread on its own, so WHEN is exact only for writes on one thread, as at startup; `crash-server trace SECONDS` shows the order to choose from, as `uniq -c` counts of each call and the path it acted on. `attach` does the same to a running daemon, counting from then, to kill right after a change and before what it stores (a LOCK's new monitor is a whole state file write). `kill` SIGKILLs at once and clears the rpcbind registrations a killed znfsd leaves; after an injected kill, run `wait-dead 60`, then `unregister`. `start` logs to `/var/lib/znfsd-crash/znfsd.log`, each start headed by its UTC time of day; an injected kill at startup ends it with `znfsd: exited`, the log's last lines, and exit 1.

After each kill, `crash-server check LABEL` copies the state file as it is to `evidence/LABEL` and shows the state files beside it with their sizes, its NSM state number, and its monitors. The live file is left for znfsd's next start. `save` keeps the state file, and `restore STATE` puts it back with an odd state number above the last; `monitor NAME ADDRESS`, with znfsd stopped, adds a host that never answers, keeping the next start's notices retrying and its grace period on.

## Client

`populate DIR COUNT` writes files holding their own paths; `list DIR` reads a directory with READDIRPLUS from a cold cache; `hold DIR...` opens every file and keeps it open; `held` drops the client's caches and rereads each through its descriptor, reporting ok, stale, or WRONG (another file's bytes), and up to 20 of the others, their bytes escaped as Zig strings or their errno. `lock FILE` holds an fcntl lock in a sleeping process, and `trylock FILE` tries another, printing how long it took and, refused, the errno (`EAGAIN`); it waits out a server's grace period, so its time shows whether one was on, and gives up after 150 s. `block SERVER` drops what the client sends to the server's NLM port, so it hears a restart's notice but can't reclaim, for killing the server in between; `unblock` undoes it. `ops DIR` makes one of each change, returning after each reply: CREATE (EXCLUSIVE, as `O_EXCL`), MKDIR, RENAME, REMOVE, a FILE_SYNC WRITE (`O_SYNC`), and UNSTABLE WRITEs then COMMIT (`fsync`); `verify DIR` checks them, on the client or on the server.

The holder and the locker are `crash-client` itself, started detached as `crash-client znfsd-crash-holder DIR...` and `crash-client znfsd-crash-locker FILE`, the names `pkill -f` finds them by; their output goes to `hold.log` and `lock.log` in `/var/tmp/znfsd-crash`.

## Crashes

`crash-server crash` reboots the server at once (`echo b > /proc/sysrq-trigger`), syncing nothing; run it right after the client's `ops` returns, with a short `exec` timeout, as the call never returns, then `terrarium wait SERVER --reboot`. Before it, write an unsynced file on the server (`printf x > /srv/crash/control`): it should be gone after, showing the crash came before writeback. After the reboot, `storage`, `check`, `start`, and on the client `verify`, `held`, and `locked`. `terrarium stop` can't stand in, as it discards an ephemeral VM's disk.

Pitfalls:

* A lock taken within 90 s of a start waits out the grace period; let it end before a lock test.
* btrfs gives each mount an anonymous device number, which can change at boot; builds before handles named file systems by UUID (format 2) then made every handle on `/srv/crash` stale, the client's mount root included, and the client had to remount.
* `pkill -f PATTERN` in a shell whose own command line holds PATTERN kills that shell; the tools write `[z]nfsd-crash-holder`.
* `hold` waits for its holder to open everything before returning, as `held`'s SIGUSR1 would otherwise come before the holder blocks it.
* The server's named-network address can take a few seconds after a crash's reboot to return; check `ip -br addr` before `start`.

On 2026-12-08 every command ran in the VMs ([DEVELOPMENT.md](../../DEVELOPMENT.md#crash-consistency) has the results), `-P` on the state file's directory included, which caught `renameat` there.
