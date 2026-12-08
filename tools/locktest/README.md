# Blocked-lock grant timing

[locker.zig](locker.zig) takes an `fcntl` write lock on a file over the whole file, waiting for it (`F_SETLKW`), holds it for some seconds, then unlocks and exits. It logs `start`, `acquired` (with how long it waited), and `released`, each with the wall-clock time in seconds since the epoch (millisecond precision), to a local file, flushing each line. Two of them on two NFS clients time how long a blocked lock waits for its grant: under a second when the server's `GRANTED_MSG` is accepted, about 30 seconds when the client refuses it and its lock manager retries.

```
locker PATH SECONDS LOG
```

PATH is opened read-write, or created if missing (an existing file opens without `O_CREAT`, which Linux refuses for another user's file in a sticky directory, as `fs.protected_regular` sets). Exit status 0, 1 on an error (also logged as `error ...`), and 2 on a usage error. It's a guest tool, per [DEVELOPMENT.md](../../DEVELOPMENT.md#test-tiers): build it on the host for the client, and `zig build check` type-checks it for every host target.

```sh
zig build locktest -Dtarget=aarch64-macos -Doptimize=ReleaseSafe --prefix /tmp/lt-mac
zig build locktest -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe --prefix /tmp/lt-linux
```

## Running it

The holder and the waiter must be on different clients: macOS's NFS client settles conflicts between its own processes itself, sending the waiter's `LOCK_MSG` only after the holder's `UNLOCK_MSG`, so two lockers on one Mac never make the server grant anything.

With the server as root in the Fedora VM and clients on terrarium's `znfsd` network ([Test tiers](../../DEVELOPMENT.md#test-tiers)), mount the export on a Linux client (`znfsd-fedora45-client`, .20) and a Mac (`macos-27.2-quiet`, .30), then:

1. **Holder (Linux):** `runuser -u perf -- /tmp/locker /mnt/n/lockfile 10 /tmp/a.log` in the background, as a user who may write the file (root is squashed), and wait for `acquired` in its log.
2. **Waiter (macOS):** from Terminal in the VM's GUI, as macOS asks before an app reads a network volume and `exec`'s background helper can't be asked: put `~/locker ~/m/lockfile 1 ~/b.log` in an executable `c.command` and run `open -a Terminal ~/c.command` through `exec`, allowing the first prompt.
3. **Compare** the waiter's `acquired` with the holder's `released`, and on the server, `tcpdump -i enp0s2 -w FILE 'host 192.168.213.30 or host 192.168.213.20'`, read with `tshark -Y nlm` (Fedora's `wireshark-cli`), shows the holder's UNLOCK, the `GRANTED_MSG` with its cookie, and the client's `GRANTED_RES` status.

Swap the roles to time a Linux waiter. Fedora's SELinux refuses `systemd-run -p StandardOutput=file:/root/...`; read the daemon's log with `journalctl -u UNIT`.

## Results

On 2026-12-05 at `2014906`, znfsd ReleaseSafe as root on Fedora 45 (with `rpcbind`), mounts `vers=3,tcp`: a macOS 27.2 waiter, blocked by a Linux 7.2 holder, got each of three grants within about 2 ms of the holder's UNLOCK (`GRANTED_MSG` with znfsd's 8-byte cookie, then `GRANTED_RES` `NLM_GRANTED` 0.4 to 1.2 ms later; its `acquired` within a few milliseconds of the holder's `released`, the VMs' clocks agreeing to about 0.1 s); a Linux waiter blocked by a Mac holder, twice, likewise. On 2026-12-08 at `0f1ba9f`, the same held: a Mac waiter acquired within 6 ms of each of three releases, a Linux waiter within 5 ms of each of two, and between two Linux clients (the second renamed `fedora2`) each pair of opposite delays summed to 1–2 ms, which cancels the VMs' 2,277 s clock offset. [DEVELOPMENT.md](../../DEVELOPMENT.md#test-tiers) has the details.
