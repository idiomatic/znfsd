# znfsd guide

Tasks beyond [README.md](../README.md)'s: installing from a release, mounting from each client, running as a service, several instances, hosts without a portmapper, restarts, and measuring a network. [reference.md](reference.md) specifies the behavior these rely on.

## Install from a release

Each [release](https://github.com/idiomatic/znfsd/releases) will have an archive per platform, named `znfsd-VERSION-PLATFORM.tar.gz`:

| PLATFORM | Runs on |
| --- | --- |
| `x86_64-linux-musl`, `aarch64-linux-musl` | any Linux (static) |
| `x86_64-linux-gnu`, `aarch64-linux-gnu` | glibc 2.34 or later, whose malloc is faster under load |
| `x86_64-macos`, `aarch64-macos` | macOS 13 or later |

Each archive holds `bin/znfsd`, the README, the [license](../LICENSE), and the [changelog](../CHANGELOG.md). Check it against the release's `SHA256SUMS`, or check its build provenance with the GitHub CLI, then install it:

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

Mount without network locks, as [README.md](../README.md#usage)'s commands do, or the first `flock` or `fcntl` lock will hang or fail. Mount an export by the path `serve` logs for it (on macOS, `/private/tmp/…`, not `/tmp/…`).

* **macOS ports:** macOS calls from reserved ports only when mounted with `resvport`, with it in `/net`'s options in `/etc/auto_master`, or with it in `/etc/nfs.conf`'s `nfs.client.mount.options`; or give the rule `insecure`, which loses nothing for macOS clients ([reference](reference.md#exports)).
* **macOS `/net`:** the automounter mounts `/net/hal/Users/art/projects` when it's first used: in `/etc/auto_master`, uncomment the `/net` line, add `,locallocks,resvport` to its options (`-nobrowse,hidefromfinder,nosuid`), and run `sudo automount -vc`. Without `locallocks`, it fails with "RPC prog. not avail", looking for a lock manager's status monitor, which znfsd doesn't have.
* **macOS sizes:** without `rsize` and `wsize`, macOS reads and writes 32 KiB at a time. Reads go fastest at 1 MiB. Writes past 128 KiB stall in macOS's own client against any server, as it runs out of network buffers. At 64 KiB, which znfsd advertises as its preferred write size, writes run hundreds of MiB/s. `nfsstat -m` shows the sizes in use.
* **Linux sizes:** Linux writes 64 KiB at a time unless told otherwise. `wsize=1048576` is as fast and uses about half the server's CPU.
* **Linux locks:** `nolock` keeps locks local (the kernel's `local_lock=all`); `local_lock=all` without it still has `mount.nfs` require `rpc.statd` running.
* **Windows UID:** `-o anon` sends the client's anonymous UID and GID, 4294967294 unless set. Windows decides from a file's owner and mode bits whether it may write, and files show znfsd's user as owner, so with that UID it takes every file for read-only and refuses to change it, even where the rule lists 4294967294 as a writer. Set the anonymous IDs to znfsd's user's UID and GID instead (DWORDs `AnonymousUid` and `AnonymousGid` under `HKLM\SOFTWARE\Microsoft\ClientForNFS\CurrentVersion\Default`, then `nfsadmin client stop` and `start`), so `-o anon` sends that UID, which the default `writers` holds. Windows writes 1 MiB at a time.

## Run it as a service

znfsd has no daemon mode of its own. Let the service manager start it as the exports' owner, or as root with `--run-as`; it won't serve as root ([reference](reference.md#serve)). Each example serves as `art`.

### systemd

Save this as `/etc/systemd/system/znfsd.service`:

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

`AmbientCapabilities=CAP_DAC_READ_SEARCH` gives znfsd only that capability, which it uses only to find files by their kernel handles (see [File handles and restarts](#file-handles-and-restarts)), holding it in reserve otherwise, so it reads no file or directory past its mode. Enable the unit with `sudo systemctl enable --now znfsd`. znfsd's log, including the rules it logs at start, is in `journalctl -u znfsd`.

Where the service manager can't set the user, start znfsd as root with `--run-as`, with this `[Service]` section instead, with no `User=`. Its registrations with `rpcbind` are then root's, which other local users can't undo, but it gives up every capability with root, `CAP_DAC_READ_SEARCH` included:

```ini
[Service]
ExecStart=/usr/local/bin/znfsd serve --run-as art \
  /home/art/projects:writers=art+hal:10.0.0.0/8
Restart=on-failure
```

### OpenRC (Alpine)

Save this as `/etc/init.d/znfsd`, mode 755. It starts znfsd as root, which then runs as `art`, and logs to syslog:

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

Or start it as `art` from the first, with only the capability that finds files by handle (optional, as in the systemd unit), with these lines in place of `command_args`:

```sh
command_args="serve
  /home/art/projects:writers=art+hal:10.0.0.0/8"
command_user=art
capabilities="^cap_dac_read_search"
```

Then start it, now and at boot:

```bash
rc-update add znfsd default
rc-service znfsd start
```

`want rpcbind` starts Alpine's `rpcbind` first where it's installed (`apk add rpcbind`); without one, see [Hosts without a portmapper](#hosts-without-a-portmapper).

### launchd (macOS)

Save this as `/Library/LaunchDaemons/com.example.znfsd.plist`, owned by root, mode 644:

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

Load it with:

```bash
sudo launchctl bootstrap system \
  /Library/LaunchDaemons/com.example.znfsd.plist
```

**Folders macOS guards:** macOS asks before a process reads `~/Documents`, `~/Desktop`, `~/Downloads`, or external volumes, and a launch daemon can't answer. Export elsewhere, or grant `znfsd` Full Disk Access in System Settings.

### Other systems

Start `znfsd serve` from whatever starts programs at boot, as the exports' owner, or as root with `--run-as USER`. It needs no privilege, as its ports are above 1024; it runs in the foreground, logs to stderr, and stops on SIGTERM.

## Several instances

Each user may run a `serve` of their own, on ports of their own. A portmapper holds one port per program, so only one `serve` per host can register; the others run with `--no-portmap`, and their clients name the ports. Windows clients can't name ports, so they reach only the registered instance ([reference](reference.md#portmapper)).

```sh
znfsd serve --no-portmap --nfs-port 12049 \
  --mount-port 12048 ~/scratch
sudo mount -t nfs \
  -o vers=3,port=12049,mountport=12048,nolock \
  perihelion:/home/hal/scratch /mnt/scratch
```

## Hosts without a portmapper

`serve` registers with the portmapper at `127.0.0.1:111`. If none answers, it warns and serves unregistered, so clients must name the ports, as in [Several instances](#several-instances); `--no-portmap` does the same without the warning. Most hosts have one:

* **macOS:** starts its `rpcbind` on demand, and znfsd wakes it.
* **Linux:** distributions ship `rpcbind` (`systemctl start rpcbind`, or `rc-service rpcbind start` on Alpine).

Where there's none, as in an Alpine container, run znfsd's own, as root, before `serve`; it drops root once its port is bound, stops on SIGTERM, and forgets registrations when it restarts, so restart `serve` after it ([reference](reference.md#portmapper)):

```sh
sudo znfsd portmap &
znfsd serve ~/media
```

## File handles and restarts

Clients pause while znfsd is down and carry on once it's back, so restarting to change exports costs a pause, not remounting. A handle names a file by its file system and inode, not its path, so it survives renames, restarts, and reboots ([reference](reference.md#file-handles)).

* **Linux:** finding a file renamed on the host, or after a restart, needs `CAP_DAC_READ_SEARCH`, which [the systemd unit](#systemd) grants alone; without it, handles to anything but export roots go stale, and clients look the files up again.
* **Writes:** a client's unstable writes reach storage at its next COMMIT (on `fsync` or close); if znfsd restarts in between, clients notice and send them again ([reference](reference.md#protocol)).

## Measure your own network

`znfsd bench` times a client against an export it has mounted, from any NFS server, with the measurements zsmbd's `bench` takes, so the two compare. This serves an empty `/var/tmp/bench` to one client user, here UID 1000 at `10.0.0.20`; use `id -u` on the client for the UID.

**1. Seed and serve,** on the server, as yourself:

```sh
znfsd bench seed /var/tmp/bench
znfsd serve /var/tmp/bench:writers=1000:10.0.0.20
```

`seed` writes the file `run` reads, so the read crosses the network, and the server's facts. On a macOS server, mount `/private/var/tmp/bench`, the path `serve` logs.

**2. Install znfsd on the client, mount, and run,** with `hal` the server. From Linux:

```sh
mkdir -p /var/tmp/bench
sudo mount -t nfs -o vers=3,nolock \
  hal:/var/tmp/bench /var/tmp/bench
```

From macOS, adding `insecure` to the rule's options instead of `resvport` lets a user mount without `sudo`:

```sh
mkdir -p /var/tmp/bench
sudo mount -t nfs \
  -o vers=3,locallocks,resvport,rsize=1048576,wsize=65536 \
  hal:/var/tmp/bench /var/tmp/bench
```

Then, as the user the rule names:

```sh
znfsd bench run /var/tmp/bench
```

From a Fedora 45 VM to another on one Mac (an M2, Linux 7.2.11, 2 vCPUs each), mounted as above for Linux (one line wrapped here):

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

The client's attribute cache answered the stats, and reseeding comes before each repeat ([reference](reference.md#bench)).

**3. Clean up:** unmount on the client:

```sh
sudo umount /var/tmp/bench && rmdir /var/tmp/bench
```

Then stop `serve` (Ctrl-C) and remove the export on the server: `rm -r /var/tmp/bench`.

Options, output, and limits: [reference](reference.md#bench).
