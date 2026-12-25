# znfsd guide

Tasks beyond [README.md](../README.md)'s, as [reference.md](reference.md) specifies.

## Install from a release

Each [release](https://github.com/idiomatic/znfsd/releases) will have `znfsd-VERSION-PLATFORM.tar.gz`, holding `bin/znfsd`, README, [license](../LICENSE), [changelog](../CHANGELOG.md), this guide, and the [reference](reference.md):

| PLATFORM | Runs on |
| --- | --- |
| `x86_64-linux-musl`, `aarch64-linux-musl` | any Linux (static) |
| `x86_64-linux-gnu`, `aarch64-linux-gnu` | glibc 2.34 or later, whose malloc is faster under load |
| `x86_64-macos`, `aarch64-macos` | macOS 13 or later |

Check it against `SHA256SUMS` or its build provenance, then install:

```sh
sha256sum -c --ignore-missing SHA256SUMS
gh attestation verify \
  znfsd-VERSION-aarch64-linux-musl.tar.gz \
  --repo idiomatic/znfsd
tar -xzf znfsd-VERSION-aarch64-linux-musl.tar.gz
sudo install \
  znfsd-VERSION-aarch64-linux-musl/bin/znfsd \
  /usr/local/bin/
```

## Mounting

Mount by the path `serve` logs (on macOS, `/private/tmp/…`, not `/tmp/…`), without network locks, or the first `flock` or `fcntl` lock hangs or fails.

* **macOS ports:** macOS uses reserved ports only with `resvport` (in `mount`'s options, `/etc/auto_master`'s, or `/etc/nfs.conf`'s `nfs.client.mount.options`); or make the rule `insecure`, costing macOS clients nothing ([reference](reference.md#exports)).
* **macOS `/net`:** to automount `/net/hal/Users/art/projects`, uncomment `/etc/auto_master`'s `/net` line, add `,locallocks,resvport` to its options, and run `sudo automount -vc`; without `locallocks`: "RPC prog. not avail".
* **macOS sizes:** default 32 KiB; reads are fastest at `rsize=1048576`; writes stall past 128 KiB against any server, and at 64 KiB, znfsd's preference, run hundreds of MiB/s (`nfsstat -m` shows sizes).
* **Linux sizes:** Linux writes 64 KiB by default; `wsize=1048576` is as fast at about half the server's CPU.
* **Linux locks:** `nolock` keeps locks local (`local_lock=all`); `local_lock=all` alone still has `mount.nfs` require `rpc.statd`.
* **Windows UID:** `-o anon` sends the anonymous UID, 4294967294 unless set, and Windows judges writability by owner and mode, so every file, owned by znfsd's user, looks read-only, even if `writers` lists 4294967294.
* **Windows fix:** set DWORDs `AnonymousUid` and `AnonymousGid` under `HKLM\SOFTWARE\Microsoft\ClientForNFS\CurrentVersion\Default` to znfsd's user's UID and GID, then `nfsadmin client stop` and `start`. Windows writes 1 MiB at a time.

## Run it as a service

Start it as the exports' owner, or as root with `--run-as`; it won't serve as root ([reference](reference.md#serve)). It runs in the foreground, logs to stderr, stops on SIGTERM, and needs no privilege. Examples serve as `art`.

### systemd

`/etc/systemd/system/znfsd.service`:

```ini
[Unit]
Description=znfsd NFS v3 server
Wants=network-online.target rpcbind.service
After=network-online.target rpcbind.service

[Service]
User=art
ExecStart=/usr/local/bin/znfsd serve \
  /home/art/projects:writers=art+hal:10.0.0.0/8
# Optional: finds files by handle after a restart
# or a rename on the host; used for that alone.
AmbientCapabilities=CAP_DAC_READ_SEARCH
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

znfsd raises `CAP_DAC_READ_SEARCH` only to [find files by kernel handle](#file-handles-and-restarts), reading nothing past its mode. Run `sudo systemctl enable --now znfsd`; logs are in `journalctl -u znfsd`.

Or start it as root: drop `User=` and `AmbientCapabilities=`, and give `serve --run-as art`. Root then owns the `rpcbind` registrations, so other local users can't undo them, but every capability is dropped.

### OpenRC (Alpine)

`/etc/init.d/znfsd`, mode 755, logging to syslog:

```sh
#!/sbin/openrc-run
description="znfsd NFS v3 server"
supervisor=supervise-daemon
command=/usr/local/bin/znfsd
command_args="serve --run-as art
  /home/art/projects:writers=art+hal:10.0.0.0/8"
error_logger="logger -t znfsd"

depend() {
	want rpcbind
	after firewall
}
```

Or start it as `art`, with the optional handle capability: drop `--run-as art`, and add `command_user=art` and `capabilities="^cap_dac_read_search"`.

Start it now and at boot; `want rpcbind` starts `rpcbind` first, if installed ([else](#hosts-without-a-portmapper)):

```bash
rc-update add znfsd default
rc-service znfsd start
```

### launchd (macOS)

`/Library/LaunchDaemons/com.example.znfsd.plist`, owned by root, mode 644:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.example.znfsd</string>
  <key>UserName</key>
  <string>art</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/local/bin/znfsd</string>
    <string>serve</string>
    <string>/Users/art/share:writers=art:10.0.0.0/8</string>
  </array>
  <key>KeepAlive</key>
  <true/>
  <key>StandardErrorPath</key>
  <string>/Users/art/Library/Logs/znfsd.log</string>
</dict>
</plist>
```

```bash
sudo launchctl bootstrap system \
  /Library/LaunchDaemons/com.example.znfsd.plist
```

A launch daemon can't answer macOS's prompt for `~/Documents`, `~/Desktop`, `~/Downloads`, or external volumes: export elsewhere, or grant `znfsd` Full Disk Access.

## Several instances

Only one `serve` per host can register with the portmapper; others take `--no-portmap` and ports of their own, which clients name, but Windows can't ([reference](reference.md#portmapper)):

```sh
znfsd serve --no-portmap --nfs-port 12049 \
  --mount-port 12048 ~/scratch
sudo mount -t nfs \
  -o vers=3,port=12049,mountport=12048,nolock \
  perihelion:/home/hal/scratch /mnt/scratch
```

## Hosts without a portmapper

`serve` registers at `127.0.0.1:111`; if nothing answers, it warns and serves [unregistered](#several-instances). macOS's `rpcbind` starts on demand; Linux's is `systemctl start rpcbind` (Alpine: `rc-service rpcbind start`). Where there's none, run znfsd's own as root before `serve`; it drops root once bound and forgets registrations on restart, so restart `serve` after it ([reference](reference.md#portmapper)):

```sh
sudo znfsd portmap &
znfsd serve ~/media
```

## File handles and restarts

Clients pause while znfsd is down and carry on after. Handles name files by file system and inode, surviving renames, restarts, and reboots ([reference](reference.md#file-handles)).

* **Linux:** finding files after a restart, or renamed on the host, needs `CAP_DAC_READ_SEARCH` ([systemd](#systemd)); without it, handles other than roots' go stale and clients look files up again.
* **Writes:** unstable writes reach storage at the client's next COMMIT (on `fsync` or close); clients resend them if znfsd restarted in between ([reference](reference.md#protocol)).

## Measure your own network

`znfsd bench` times a mounted export of any NFS server, measuring as zsmbd's `bench` does ([reference](reference.md#bench)). Here client UID 1000 (`id -u`) at `10.0.0.20` uses an empty `/var/tmp/bench`.

**1. Seed and serve** on the server; `seed` writes the file `run` reads, and the server's facts (on macOS, mount `/private/var/tmp/bench`):

```sh
znfsd bench seed /var/tmp/bench
znfsd serve /var/tmp/bench:writers=1000:10.0.0.20
```

**2. Mount and run** on a client with znfsd installed, `hal` the server. From Linux:

```sh
mkdir -p /var/tmp/bench
sudo mount -t nfs -o vers=3,nolock \
  hal:/var/tmp/bench /var/tmp/bench
```

From macOS, use [README.md](../README.md#usage)'s options (or, with the rule `insecure`, mount without `sudo` and `resvport`).

Then, as the rule's user:

```sh
znfsd bench run /var/tmp/bench
```

Between two Fedora 45 VMs on an M2 (2 vCPUs each; wrapped), the client's cache answering stats; reseed before each repeat:

```
server-build znfsd 0.0.0 aarch64-linux-musl safe
server-os Linux 7.2.11-300.fc45.aarch64 aarch64
server-cpu 2 threads
server-fs btrfs, 2.5 GiB free
server-seeded-at 2026-12-24T21:33:03Z
client-build znfsd 0.0.0 aarch64-linux-musl safe
client-os Linux 7.2.11-300.fc45.aarch64 aarch64
client-cpu 2 threads
client-mount nfs vers=3 proto=tcp rsize=1048576
  wsize=65536 nolock local_lock=all sec=sys
write-seq 581.6 MiB/s
read-seq 1629.8 MiB/s
create-small 32.4 files/s
stat-small 10205.4 files/s
list-small 724864.6 entries/s
read-small 3942.6 files/s
delete-small 88.0 files/s
stat-latency-p50 1.4 us
stat-latency-p99 2.1 us
```

**3. Clean up:** on the client, `sudo umount /var/tmp/bench && rmdir /var/tmp/bench`; on the server, stop `serve` and `rm -r /var/tmp/bench`.
