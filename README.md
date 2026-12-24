# znfsd

[![CI](https://github.com/idiomatic/znfsd/actions/workflows/ci.yml/badge.svg)](https://github.com/idiomatic/znfsd/actions/workflows/ci.yml)

znfsd is an NFS v3 server for Linux and macOS hosts, serving macOS, Linux, and Windows clients. It's a single process, run as one user. It serves NFS and mountd for the directories named on its command line and registers them with the host's portmapper, if it has one. On hosts without a portmapper, `znfsd portmap` runs one.

> **USE AT YOUR OWN RISK &mdash; DO NOT USE IN PRODUCTION YET**
>
> This is largely written in a pre-1.0 language: Zig 0.17.

> **USE AT YOUR OWN RISK &mdash; DO NOT USE IN PRODUCTION YET**
>
> Significant portions of this code have been authored by AI.

[docs/reference.md](docs/reference.md) is the complete reference, and this page explains it; [ARCHITECTURE.md](ARCHITECTURE.md) explains how it works inside, [SECURITY.md](SECURITY.md) what it trusts, and [DEVELOPMENT.md](DEVELOPMENT.md) how to build, test, and work on it. The protocol specifications znfsd follows are in [docs/specifications](docs/specifications/README.md). The server is the `libnfsd` library, which other programs can embed; see [its guide](src/libnfsd/README.md).

## What it is

* **One user:** znfsd reads and writes every file as one user, the one who started it or the one `--run-as` names, whatever UID the client sends.
* **UID lists:** each export says which client UIDs may write and which may read. By default, only znfsd's own user's UID may, and it may do both.
* **Local locks:** there's no lock manager (NLM), so clients mount with local locking. A lock then coordinates programs on one client, but not across clients.
* **Nothing stored:** there's no config file, state, or socket. Exports are given on the command line, and changing them means restarting znfsd.
* **Not for:** home directories, or any tree owned by several users. Every file is served as one user's, so client users can't be kept out of each other's files. See [Access](#access).

## Quick start

**1. Get znfsd.** There's no release yet, so [build it from source](#build-from-source). Once there is, download the archive for your system from the [releases page](https://github.com/idiomatic/znfsd/releases) (see [Which archive](#which-archive)), then install the program:

```sh
tar -xzf znfsd-VERSION-PLATFORM.tar.gz
sudo install znfsd-VERSION-PLATFORM/bin/znfsd \
  /usr/local/bin/
```

**2. Share a folder.** Run these as yourself. To share a directory with your own UID on every client, for as long as the command runs:

```sh
znfsd serve ~/media
```

At start, znfsd logs each rule as it understood it, by its canonical path, which is the one clients mount. A rule that lets every host write (`*`, `0.0.0.0/0`, or `::/0`) is followed by a warning:

```
znfsd: /Users/art/media *: writers 501 (art); readers none
znfsd: warning: /Users/art/media: every host but this
  one may write as a writer's UID; give its clients as
  CIDRs or addresses
```

(The warning is one line, wrapped here.) By default, an export is yours alone: your UID writes, and no one else reads. A client's user gets in by sending your UID, so this works across machines where you have the same UID. macOS numbers users from 501 and Linux from 1000, so a Mac user and a Linux user are usually different UIDs, and the other must be listed.

To let the users `art` and `hal` write, let everyone on `10.0.0.0/8` read, and keep everyone else out:

```sh
znfsd serve \
  ~/projects:"writers=art+hal,readers=*:10.0.0.0/8"
```

**3. Connect** from another machine, as [Everyday tasks](#everyday-tasks) shows for each client.

`znfsd help` (or `--help`) prints the full usage; the [reference](docs/reference.md#usage) has the same text.

* **Foreground:** znfsd logs to stderr and runs until it's stopped ([Stopping](#stopping)). To start it at boot, see [Run it as a service](#run-it-as-a-service).
* **Addresses:** it listens on every address (`0.0.0.0` and `::`). Give `--bind` once per address to listen on only some.
* **Ports:** NFS is on 2049 and mount on 20048, over TCP alone: over UDP, forged requests could make znfsd flood others. Every supported client mounts over TCP by default. Change them with `--nfs-port` and `--mount-port`.
* **Exit status:** 0 on success, 1 on a failure such as a port already taken, and 2 on a usage error or a bad argument, such as a user name no user has.

## Everyday tasks

Exports live on `serve`'s command line, so a change is a restart with new arguments: stop `serve` ([Stopping](#stopping)) and start it again. Clients pause meanwhile and carry on, without remounting ([File handles and restarts](#file-handles-and-restarts)). Quote any argument holding `*`, lest the shell expand it.

**Share a folder** with yourself, on every client that sends your UID:

```sh
znfsd serve ~/media
```

**Add a writer:** a `writers=` list replaces the default, so name yourself too (here as `art`, adding `hal`):

```sh
znfsd serve ~/projects:writers=art+hal
```

**Read-only for everyone:** no writers, and every UID a reader:

```sh
znfsd serve ~/media:"writers=,readers=*"
```

**Mount from macOS,** with the host `hal` sharing `/Users/art/projects`:

```sh
sudo mount -t nfs \
  -o vers=3,locallocks,resvport,rsize=1048576,wsize=65536 \
  hal:/Users/art/projects /Volumes/projects
```

`resvport` is needed: without it, macOS calls from ports znfsd refuses, unless the export's rule is `insecure` ([Reserved ports](#reserved-ports)).

**Or through `/net`,** macOS's automounter, which mounts `/net/hal/Users/art/projects` when it's first used: in `/etc/auto_master`, uncomment the `/net` line, add `,locallocks,resvport` to its options (`-nobrowse,hidefromfinder,nosuid`), and run `sudo automount -vc`. Without `locallocks`, it fails with "RPC prog. not avail", looking for a lock manager's status monitor, which znfsd doesn't have.

**Mount from Linux,** with `hal` sharing `/home/art/projects`:

```sh
sudo mount -t nfs -o vers=3,nolock \
  hal:/home/art/projects /mnt/projects
```

**Mount from Windows,** with the Client for NFS feature installed and its anonymous UID set to znfsd's user's ([Mounting](#mounting)):

```bat
mount -o anon,nolock \\hal\home\art\projects P:
```

**Run a second instance,** on ports of its own and unregistered ([Several instances](#several-instances)), and mount it naming them:

```sh
znfsd serve --no-portmap --nfs-port 12049 \
  --mount-port 12048 ~/scratch
sudo mount -t nfs \
  -o vers=3,port=12049,mountport=12048,nolock \
  perihelion:/home/hal/scratch /mnt/scratch
```

## Access

znfsd never acts as its clients' users. The host's permissions apply as they do for the user it runs as, and new files and directories belong to that user, with the mode the client asked for. Run znfsd as the owner of what it exports.

**`--run-as USER`:** started as root, znfsd binds its ports and registers as root, then gives root up for good, taking USER's UID, group, and supplementary groups and keeping no capability, before serving anything; a USER whose UID is 0 (root, or another name for it) exits 2. Without root, `--run-as` naming yourself changes nothing, and naming anyone else exits 2, as switching users needs root.

**Never as root:** started as root without `--run-as`, `serve` exits 2, saying to run it as the exports' owner or give `--run-as`. Started as another user, it exits 2 too if it keeps a way back to root: a real or saved UID of 0, or on Linux any capability but `CAP_DAC_READ_SEARCH`, so grant that one alone. Serving as root, it would let writers make set-ID root programs and device nodes and read files whatever their modes, so a client could take over the server; Linux's server likewise squashes root by default (`root_squash`).

Each export rule says what a client may do, by the UID the client sends (AUTH_SYS):

* **`writers=`:** who may create, write, rename, link, remove, and change attributes, and read. The default is the user znfsd runs as (USER, with `--run-as`).
* **`readers=`:** who may look up names, list directories, and read files and links. The default is no one besides the writers.
* **Values:** IDs joined by `+`, `*` for every UID (alone or among IDs: `*+501` is every UID too), or nothing for no one, so `writers=,readers=*` makes an export read-only to all. Given twice, a list adds the second to the first: `writers=501,writers=502` lets both write.
* **IDs:** an ID of digits only is a UID; anything else is a user name, looked up once, at start, in the server's user database (macOS's Directory Services, Linux's NSS, or `/etc/passwd` alone in the static musl builds) and taken as that user's UID. A name no user has exits 2, naming it. A name means the same user on clients only where they share the server's UIDs.
* **UID 0:** an ordinary UID. List it to let a client's root in.
* **`setid`:** keeps the set-UID and set-GID bits in modes clients set. Without it they're cleared, as a set-UID program a writer made would run as znfsd's user, and a set-GID one in its groups; on Linux, a directory then can't be made to pass its group on.
* **GIDs:** ignored.
* **AUTH_NONE:** a client sending no credentials counts as UID 65534 (`nobody` on Linux), as with Linux's server, so list 65534, or `*`, to admit it. Other kinds of credentials, such as Kerberos, are refused.

Any client the host rule admits may get attributes and file-system information, as clients mount as root. ACCESS tells a client what it may do: readers may read, look up, and execute, and writers may also modify, extend, and delete. Either is limited to what the host's permissions allow znfsd. Other requests answer "Permission denied" (ACCES).

* **Owners:** files show the owners stored on the host. A writer may change a file's group to one znfsd's user is in, and no owner otherwise ("Operation not permitted"). Setting the owner or group a file already has changes nothing, so `cp -p` and `rsync -a` work where owners match.
* **Read-only files:** a writer can keep writing a file it made read-only, as Linux's server allows an owner. znfsd opens a file it owns whatever its mode, by briefly granting itself read and write.

This is the model of Samba's `force user` with `write list` and `read list`, and of macOS File Sharing's "Ignore ownership". It suits a directory shared among a few people or machines. Any writer can change or remove any file in the export, sticky directories included, and quotas and permissions between client users aren't enforced.

UID lists trust what the client says. Any host a rule admits can claim any UID, so the host rule is the real boundary, as for every NFS v3 server using AUTH_SYS. The UID lists keep honest clients' users apart.

### Reserved ports

As Linux's server does by default (`secure`), znfsd takes calls only from reserved source ports, those below 1024, which on Linux only root can use, so a client's ordinary users can't claim other UIDs; only its root can.

* **Linux and Windows clients:** call from reserved ports by default.
* **macOS clients:** only when mounted with `resvport`, as in [Everyday tasks](#everyday-tasks), with it in `/net`'s options in `/etc/auto_master`, or with it in `/etc/nfs.conf`'s `nfs.client.mount.options`.
* **`insecure`:** a rule option taking calls from any port, for clients that can't use reserved ones; it lets any process on them claim any UID. For macOS clients it loses nothing, as any macOS user can use reserved ports anyway.

## Exports

An export is `PATH[:OPTIONS[:CLIENTS]]`. Options and clients are comma-separated, and clients default to `*`. Clients come last so that IPv6 addresses need no escaping; only a `:` in the path needs `\:`. A path that doesn't exist exits 2. Give several exports, or several rules for one path, at once:

```sh
znfsd serve \
  ~/projects:writers=501:10.1.0.0/16,fd00:1::/64 \
  ~/projects:readers=501:10.9.0.0/16 \
  ~/media
```

* **Clients:** a CIDR, an address (a /32 or /128), or `*`; anything else, a host name included, exits 2, naming the argument. A rule of `*`, the default, with writers logs a warning at start, as any host reaching znfsd can claim a writer's UID ([Quick start](#quick-start)); give such an export its clients. To give several exports the same clients, repeat the list in each.
* **The server itself:** `*` admits every host but the server itself, by any of its addresses (loopback, its LAN addresses, and others its interfaces have), so its own users reach an export only through a rule naming the address they call from, such as `127.0.0.1` or `::1`.
* **`insecure`:** takes calls from any source port, not only reserved ones ([Reserved ports](#reserved-ports)).
* **Matching:** when several rules for one export match a client, the most specific wins outright: the longest CIDR, then `*`. Its options aren't merged with other rules'.
* **One rule per client:** clients are compared in a canonical form, so `10.0.0.1`, `10.0.0.1/32`, and `::ffff:10.0.0.1` are one client, as are `10.0.0.1/8` and `10.0.0.0/8`. Giving one path and client twice exits 2, naming both arguments.
* **Fixed options:** every export is synchronous, stays on the file system its root is on, and skips subtree checking; clients authenticate with AUTH_SYS, or AUTH_NONE as UID 65534, from reserved ports unless `insecure`.
* **No exports:** `serve` with none runs anyway, refusing every mount, and says so at start.

Clients learn nothing about what they can't mount:

* **Strangers:** a host no rule covers, or a call from a port its rule refuses, is refused by mountd, and for any file handle, before znfsd looks anything up.
* **Mounting:** mountd refuses any path that isn't inside an export admitting the client, before looking any of it up, so its errors don't reveal what exists elsewhere. It follows no symbolic link, so mount an export by the path `serve` logs for it (on macOS, `/private/tmp/…`, not `/tmp/…`), and a link inside by its target's path. UID lists don't apply to mounting, as clients mount as root.
* **`showmount`:** shows a client only the exports it may mount, and its own mounts, whichever of its users asks. It answers MOUNT versions 1 and 2's export and mount lists, as macOS's `showmount` and `/net` ask, and their unmounts, as macOS's `umount` sends, but mounts only by version 3.
* **Above the root:** `..` at an export's root leads back to the root.
* **Symbolic links:** clients' paths never follow a link out of an export.

Exports can nest. A file belongs to the deepest export holding it, so `~/projects/secret` can admit fewer clients than `~/projects`. znfsd recognizes export roots by device and inode, so on a case-insensitive file system, a client of `~/projects` asking for `SECRET` still gets `~/projects/secret`'s rules. Clients can't rename or remove an export's root, or a directory holding one, or put another file in its place.

## Mounting

Mount without network locks, as the commands in [Everyday tasks](#everyday-tasks) do, or the first `flock` or `fcntl` lock will hang or fail.

* **macOS sizes:** without `rsize` and `wsize`, macOS reads and writes 32 KiB at a time. Reads go fastest at 1 MiB. Writes past 128 KiB stall in macOS's own client against any server, as it runs out of network buffers. At 64 KiB, which znfsd advertises as its preferred write size, writes run hundreds of MiB/s. `nfsstat -m` shows the sizes in use.
* **Linux sizes:** Linux writes 64 KiB at a time unless told otherwise. `wsize=1048576` is as fast and uses about half the server's CPU.
* **Linux locks:** `nolock` keeps locks local (the kernel's `local_lock=all`); `local_lock=all` without it still has `mount.nfs` require `rpc.statd` running.
* **Windows UID:** `-o anon` sends the client's anonymous UID and GID, 4294967294 unless set. Windows decides from a file's owner and mode bits whether it may write, and files show znfsd's user as owner, so with that UID it takes every file for read-only and refuses to change it, even where the rule lists 4294967294 as a writer. Set the anonymous IDs to znfsd's user's UID and GID instead (DWORDs `AnonymousUid` and `AnonymousGid` under `HKLM\SOFTWARE\Microsoft\ClientForNFS\CurrentVersion\Default`, then `nfsadmin client stop` and `start`), so `-o anon` sends that UID, which the default `writers` holds. Windows writes 1 MiB at a time.

## Run it as a service

znfsd has no daemon mode of its own. Let the service manager start it as the exports' owner, or as root with `--run-as`; it won't serve as root ([Access](#access)). Each example serves as `art`.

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

Start `znfsd serve` from whatever starts programs at boot, as the exports' owner, or as root with `--run-as USER`. It needs no privilege, as its ports are above 1024; it runs in the foreground, logs to stderr, and stops on SIGTERM ([Stopping](#stopping)).

## Which archive

Each [release](https://github.com/idiomatic/znfsd/releases) will have an archive per platform, named `znfsd-VERSION-PLATFORM.tar.gz`:

| PLATFORM | Runs on |
| --- | --- |
| `x86_64-linux-musl`, `aarch64-linux-musl` | any Linux (static) |
| `x86_64-linux-gnu`, `aarch64-linux-gnu` | glibc 2.34 or later, whose malloc is faster under load |
| `x86_64-macos`, `aarch64-macos` | macOS 13 or later |

Each archive holds `bin/znfsd`, this README, the [license](LICENSE), and the [changelog](CHANGELOG.md). Check it against the release's `SHA256SUMS`, or check its build provenance with the GitHub CLI, then install it:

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

### Build from source

With [Zig](https://ziglang.org/download/) 0.17.1 or later, and nothing else:

```sh
zig build -Doptimize=ReleaseSafe
```

The binary is `zig-out/bin/znfsd`.

## Several instances

Each user may run a `serve` of their own, on ports of their own. A portmapper holds one port per program, so only one `serve` per host can register. The others run with `--no-portmap`, and their clients name the ports, as in [Everyday tasks](#everyday-tasks).

Windows clients can't name ports, so they reach only the registered instance.

## Hosts without a portmapper

`serve` registers with the portmapper at `127.0.0.1:111`. If none answers, it warns, naming the ways to get one, and serves unregistered, so clients must name the ports, as in [Several instances](#several-instances). Most hosts have one:

* **macOS:** starts its `rpcbind` on demand, and znfsd wakes it.
* **Linux:** distributions ship `rpcbind` (`systemctl start rpcbind`, or `rc-service rpcbind start` on Alpine).

Where there's none, as in an Alpine container, run znfsd's own, as root, before `serve`:

```sh
sudo znfsd portmap &
znfsd serve ~/media
```

* **Ports:** `znfsd portmap` serves portmapper version 2 on port 111, at the `--bind` addresses. `--port` changes it, for testing only, as clients and `serve` look on 111.
* **Privilege:** it drops root once its ports are bound, for `nobody`, or `--run-as USER`'s; it never serves as root, so a USER whose UID is 0 exits 2.
* **Stopping:** SIGINT or SIGTERM stops it. Started in the background by a script, it ignores SIGINT, so use SIGTERM.
* **One at a time:** it refuses to start where a portmapper already answers, rather than split registrations between two.
* **Memory only:** it forgets registrations when it restarts, so restart `serve` after it.
* **Who may register:** like `rpcbind`, it takes registrations only from the host itself. As under `rpcbind`, the registrations of a `serve` started as its user are only as safe as the host's local users, any of whom could register NFS first or undo them. On Linux, a `serve` started as root registers as root, from a reserved port (before dropping root, with `--run-as`), and no other local user can undo those.

To run with no portmapper at all, without the warning, give `serve` `--no-portmap`; clients then name the ports, as in [Several instances](#several-instances). If the host's own NFS server already holds a port or registration znfsd needs, znfsd exits rather than fight over it.

## File handles and restarts

Clients pause while znfsd is down and carry on once it's back, so restarting to change exports costs a pause, not remounting.

* **Handles survive:** a file handle names a file by its file system and inode, not its path, so it survives renames and restarts.
* **Finding files:** znfsd finds a file by the path it last saw, or failing that, through the kernel. On macOS, any user may. On Linux, it needs `CAP_DAC_READ_SEARCH`, which systemd's `AmbientCapabilities=` grants alone.
* **Without the capability:** on Linux, after a restart or a rename on the host, handles to anything but export roots go stale, and clients look the files up again.
* **Moved files:** on Linux, a file moved to another directory and then dropped from the kernel's cache (after a reboot, say) goes stale even with the capability.
* **Reboots:** file systems are named by their UUID where they have one, so handles survive reboots that renumber devices.
* **Nested file systems:** an export stays on the file system its root is on, as Linux's server does without `crossmnt`. A file system mounted inside it (a bind mount or, on Linux, a Btrfs subvolume included) is listed by name but refused, so `ls -l` shows an error for it; export it too, and clients reach it under its own rule.
* **Writes:** writes reach storage before the reply, except those a client sends as unstable, which reach it at the client's next COMMIT (on `fsync` or close). If znfsd restarts in between, clients notice and send those writes again.
* **Changes to names:** creating, removing, renaming, linking, and changing attributes reach storage before the reply, so a crash loses nothing a client was told of.
* **Mount records:** `showmount -a` shows only mounts since znfsd started. No client relies on them.

## Stopping

Ctrl-C (SIGINT) or SIGTERM stops `serve`: it unregisters from the portmapper and exits 0. It ignores SIGHUP. Started in the background by a script, which starts it with SIGINT ignored, it keeps ignoring SIGINT, so use SIGTERM. `znfsd portmap` stops the same way. Clients pause while znfsd is down and carry on once it's back ([File handles and restarts](#file-handles-and-restarts)).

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

* **Stats:** the client's attribute cache answered those; mounted with `actimeo=0` too, the same client's `stat-latency-p50` was 372.5 us, a round trip to the server.
* **Repeating:** reseed before each repeat, or remount, as the client caches `read-seq`'s file.

**3. Clean up:** unmount on the client:

```sh
sudo umount /var/tmp/bench && rmdir /var/tmp/bench
```

Then stop `serve` (Ctrl-C) and remove the export on the server: `rm -r /var/tmp/bench`.

Options, output, and limits: [reference](docs/reference.md#bench).

## Limits worth knowing

znfsd's memory stays bounded whatever clients send. Limits apply per address, counting IPv6 by /64, and in all:

| What | Per address | In all |
| --- | --- | --- |
| TCP connections | 128 | 1024, and at most half the descriptor limit, which znfsd raises to its hard limit |
| Call and reply buffers | 64 MiB | 256 MiB; calls wait for room |
| Mount records | 256 | 16384, the last 2048 for addresses with under 16 |

* **Mount records:** past the limit, mounting a path not yet recorded fails (SERVERFAULT). An IPv6 /48 gets four addresses' worth in all, as one subscriber may hold a /48.
* **Connections:** each answers up to 16 calls at once. It's closed after 6 minutes idle, 30 seconds stalled partway through a request, or 2 minutes failing to take a reply.
* **Transfers:** reads and writes are up to 1 MiB.
* **Many addresses:** eight addresses (or eight IPv6 /64s) together can fill the connection limit.
* **Inode reuse:** on macOS, FAT and exFAT volumes reuse inode numbers without a generation, so an old handle to a removed file can reach a new one.

## How it was made

znfsd was written with [Claude](https://claude.com).

## License

BSD 3-Clause; see [LICENSE](LICENSE).
