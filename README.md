# znfsd

znfsd is an NFS v3 server for Linux and macOS hosts, serving macOS, Linux, and Windows clients. One process, run as an ordinary user, serves NFS and mountd for the directories named on its command line, and registers them with the host's portmapper; on hosts without one, `znfsd portmap` runs one. It has few options, stores nothing, and its defaults are sensible.

> **USE AT YOUR OWN RISK &mdash; DO NOT USE IN PRODUCTION YET**
>
> This is largely written in a pre-1.0 language: Zig 0.17.

> **USE AT YOUR OWN RISK &mdash; DO NOT USE IN PRODUCTION YET**
>
> Significant portions of this code have been authored by AI.

[AGENTS.md](AGENTS.md) is the authoritative specification; this page explains and illustrates it. The protocol specifications znfsd relies on are collected in [docs/specifications](docs/specifications/README.md). Everything [AGENTS.md](AGENTS.md) specifies works, save one thing planned in [DEVELOPMENT.md](DEVELOPMENT.md): matching clients by host name.

## Why

The NFS servers that ship with Linux and macOS spread one service across a kernel module, several daemons, `/etc/exports`, and an `exportfs` or `nfsd` reload step, each with its own syntax and quirks, and act as each client user, so sharing a directory means agreeing on UIDs everywhere. znfsd is a single user-space process that runs as you: it reads and writes your files as you, whoever the client says it is, and its command line says which client UIDs may read and which may write. Nothing is stored, so there's nothing to edit but the command that starts it.

It's built on `libnfsd`, so other programs can embed the same server; see [its guide](src/libnfsd/README.md).

## Installing

There's no release yet; each [release](https://github.com/idiomatic/znfsd/releases) will have an archive per platform: `znfsd-VERSION-PLATFORM.tar.gz`, for `x86_64-linux-musl` and `aarch64-linux-musl` (static, any Linux), `x86_64-linux-gnu` and `aarch64-linux-gnu` (glibc 2.34 or later, whose malloc is faster under load), and `x86_64-macos` and `aarch64-macos` (macOS 13 or later). Each holds `bin/znfsd`, this README, the license, and the changelog. Check one against the release's `SHA256SUMS`, or its build provenance with the GitHub CLI, then install it:

```sh
sha256sum -c --ignore-missing SHA256SUMS
gh attestation verify znfsd-0.1.0-aarch64-linux-musl.tar.gz --repo idiomatic/znfsd
tar -xzf znfsd-0.1.0-aarch64-linux-musl.tar.gz
sudo install znfsd-0.1.0-aarch64-linux-musl/bin/znfsd /usr/local/bin/
znfsd --version
```

To build from source, with [Zig](https://ziglang.org/download/) 0.17: `zig build -Doptimize=ReleaseSafe`, which leaves `zig-out/bin/znfsd`. `znfsd --version` prints the version, and `znfsd --help` (or `help`) the usage.

## Quick start

As yourself, not root, share a directory with everyone on the network, read-only, for as long as the command runs:

```sh
znfsd serve ~/media
```

Let client UIDs 501 and 1000 write, everyone on `10.0.0.0/8` read, and no one else mount:

```sh
znfsd serve ~/projects:writers=501+1000:10.0.0.0/8
```

An export is `PATH[:OPTIONS[:CLIENTS]]`, options and clients comma-separated; clients come last so IPv6 addresses need no escaping, and only a `:` inside the path needs `\:`. Several exports, and several rules for one path, may be given at once:

```sh
znfsd serve --group lab:10.1.0.0/16,fd00:1::/64 \
            ~/projects:writers=501:@lab \
            ~/projects:readers=501:10.9.0.0/16 \
            ~/media
```

znfsd runs in the foreground, logging to stderr, until SIGINT or SIGTERM; it ignores SIGHUP. To change exports, restart it: clients pause while it's down and carry on once it's back, as their file handles survive restarts. It listens on every address (`0.0.0.0` and `::`) unless given `--bind`, which repeats.

## Access

znfsd never acts as its clients' users. Every file is read and written as the user who started it, so the host's permissions are that user's, and new files and directories belong to that user, with the mode the client asked for. Run it as the owner of what it exports; as root, it refuses to start, saying so.

What a client may do is set per rule, by the UID it sends (AUTH_SYS):

* `readers=UID+UID...` or `readers=*` (the default): who may look up names, list directories, and read files and links.
* `writers=UID+UID...` or `writers=*`: who may also create, write, change attributes of, rename, link, and remove. No writers is the default, so an export is read-only unless it names some. A writer is a reader too.
* UID 0 is an ordinary UID: list it to let a client's root in, or leave it out.
* GIDs are ignored.

Getting a file's attributes, FSINFO, FSSTAT, PATHCONF, and ACCESS answer any caller the host rule admits, as clients mount as root; ACCESS tells readers they may read, look up, and execute, and writers they may also modify, extend, and delete, each only as far as the daemon's own permissions on the file allow. Others get ACCES.

Files show their owners as stored. A client may set a file's owner or group only to what it already is, so `cp -p` and `rsync -a` work where owners match and otherwise fail with "Operation not permitted" for the owner change alone. As Linux's server lets an owner, a writer may keep writing a file it made read-only: the daemon opens a file it owns whatever its mode, briefly granting itself read and write.

This is the model of Samba's `force user` with `write list` and `read list`, and of macOS File Sharing's "Ignore ownership". It suits a directory shared among a few people or machines; it doesn't suit home directories, or any tree owned by several users, which would all appear as one: any writer can change or remove any file in the export, sticky directories included, and quotas and permissions between client users aren't enforced.

UID lists trust what the client says. Any host a rule admits can claim any UID, so the host rule is the security boundary, as for every NFS v3 server using AUTH_SYS; the UID lists keep honest clients' users apart.

## Exports

An export rule pairs a path with a client and options:

* Clients are a CIDR, a `@group` (defined with `--group NAME:CLIENT,...`, which repeats and merges by name), or `*`. When several rules for one export match, the most specific wins outright, a longer CIDR beating a shorter one, down to `@group` and then `*`; the winning rule's options aren't merged with others'.
* Host names and `*.domain` wildcards will be checked with forward-confirmed reverse DNS, so a forged PTR record alone can't claim a name. That isn't built yet, so `serve` refuses them: use addresses or CIDRs.
* Clients are compared in one canonical form, so `10.0.0.1`, `10.0.0.1/32`, and `::ffff:10.0.0.1` name one rule, as do `10.0.0.1/8` and `10.0.0.0/8`; giving one path and client twice exits 2, naming both arguments.

Every export is synchronous, crosses mount points, and skips subtree checking; clients authenticate with AUTH_SYS. These aren't options because the alternatives trade safety or correctness for little benefit.

Clients learn nothing of what they can't mount. A host no rule covers gets ACCES from MOUNT and for any file handle, before znfsd looks anything up; MNT answers ACCES for any path that isn't inside an export admitting the caller's host, reached without symbolic links, so its errors can't reveal what exists elsewhere; and `showmount` shows a host only the exports it may mount (each with the client of the rule it gets) and its own mounts. UID lists don't apply to MNT, as clients mount as root.

Exports can nest: a file belongs to the deepest export holding it, so `~/projects/secret` can admit fewer clients than `~/projects`. znfsd recognizes export roots by device and inode, not by spelling, so on a case-insensitive file system (macOS's default, or a Linux casefold directory) a client of `~/projects` that asks for `SECRET` still gets `~/projects/secret`'s rules. Clients of the outer export can't rename or remove an inner one's root, or a directory holding it, or put another file in its place; they get ACCES, as Linux's server answers for an export root that's a mount point.

## Mounting

znfsd has no lock manager, so clients must lock locally: a lock then coordinates programs on one client, not across clients or with the server's own. Mount without network locks, or the first `flock` or `fcntl` lock will hang or fail.

macOS:

```sh
sudo mount -t nfs -o vers=3,locallocks,rsize=1048576,wsize=65536 hal:/Users/art/projects /Volumes/projects
```

macOS reads and writes 32 KiB at a time unless told otherwise, whatever the server offers, so ask for more; `nfsstat -m` shows what the client settled on. Reads go fastest at 1 MiB, but writes past 128 KiB can stall in macOS's own client, against any server. It builds each WRITE from 16 KiB network buffers (mbuf clusters), holding them until the reply, and when its pool runs short, the writing process sleeps for seconds at a time, though the connection is idle. In a 4 GB macOS 27.2 VM, about 1250 of the pool's 2048 stayed in use with no NFS mounted, so the 1 MiB WRITEs it keeps in flight soon used up the rest, and writes ran 5 MiB/s against znfsd and 18 MiB/s against Linux's kernel server. At 64 KiB, up to 128 WRITEs in flight need at most 512 of those buffers, and the same writes ran 200 to 470 MiB/s against znfsd.

znfsd tells clients it prefers 64 KiB writes (FSINFO's `wtpref`), and macOS lowers any larger `wsize` to that, so even `wsize=1048576` writes at 64 KiB against znfsd (1 GiB in about 3 s from the same VM); `wsize=65536` asks for it outright, which other servers need too. Without a `wsize`, macOS stays at 32 KiB (1 GiB in about 5 s). Linux takes 64 KiB as well unless told otherwise, at the same speed as 1 MiB but with about twice the server's CPU, so `wsize=1048576` on Linux spares the server; Windows writes 1 MiB regardless.

Linux (`local_lock=all` keeps locks local; `nolock` does the same):

```sh
sudo mount -t nfs -o vers=3,local_lock=all hal:/home/art/projects /mnt/projects
```

Windows, with the Client for NFS feature installed; `-o anon` sends UID and GID 4294967294, so list that UID in `readers` or `writers` to admit it:

```bat
mount -o anon,nolock \\hal\home\art\projects P:
```

## Running as a service

znfsd has no daemon mode of its own; let the service manager start it as the exports' owner.

systemd, as `/etc/systemd/system/znfsd.service`:

```ini
[Unit]
Description=znfsd NFS v3 server
Wants=network-online.target rpcbind.service
After=network-online.target rpcbind.service

[Service]
User=art
ExecStart=/usr/local/bin/znfsd serve /home/art/projects:writers=1000:10.0.0.0/8
# Lets the kernel find files by handle after a restart or a rename on the host (see File handles); optional.
AmbientCapabilities=CAP_DAC_READ_SEARCH
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

launchd, as `/Library/LaunchDaemons/com.example.znfsd.plist`, loaded with `sudo launchctl bootstrap system /Library/LaunchDaemons/com.example.znfsd.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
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
        <string>/Users/art/projects:writers=501:10.0.0.0/8</string>
    </array>
    <key>KeepAlive</key>
    <true/>
    <key>StandardErrorPath</key>
    <string>/Users/art/Library/Logs/znfsd.log</string>
</dict>
</plist>
```

macOS asks before a process reads `~/Documents`, `~/Desktop`, `~/Downloads`, or external volumes; a launchd daemon can't answer, so export elsewhere, or grant `znfsd` Full Disk Access in System Settings.

## Several instances

Each user may run a `serve` of their own, exporting their own files, on ports of their own (`--nfs-port` and `--mount-port`; the defaults are nfs 2049 and mount 20048). A portmapper holds one port per program, though, so only one `serve` per host can register; the others run with `--no-portmap`, and their clients name the ports:

```sh
znfsd serve --no-portmap --nfs-port 12049 --mount-port 12048 ~/scratch
sudo mount -t nfs -o vers=3,port=12049,mountport=12048,local_lock=all perihelion:/home/hal/scratch /mnt/scratch
```

Windows clients can't name ports, so they reach only the registered one.

## Hosts without a portmapper

`serve` registers with the host's portmapper and exits if none answers. Most hosts have one: macOS starts its `rpcbind` on demand, and znfsd wakes it; Linux distributions ship `rpcbind` (`systemctl start rpcbind`, or `rc-service rpcbind start` on Alpine), which accepts ordinary users' registrations. Where there's none, as in an Alpine container, run znfsd's own, as root, before `serve`:

```sh
sudo znfsd portmap --run-as nobody &
znfsd serve ~/media
```

`znfsd portmap` serves portmapper version 2 on port 111 (`--port` changes it, for testing, as clients and `serve` look on 111) at the `--bind` addresses, all by default, and stops on SIGINT or SIGTERM (SIGTERM only, if started with SIGINT ignored, as a script's `znfsd portmap &` is). With `--run-as USER` it drops to USER once its ports are bound. Like `rpcbind`, it lets only local programs register, and only root's (those calling from a reserved port) can unregister or replace a root program's registrations; `serve` never runs as root, so its registrations are, as under `rpcbind`, only as safe as the host's local users, who could register NFS's programs first or undo them. It refuses to start where a portmapper already answers, rather than split registrations between two. It keeps registrations only in memory: if it restarts, restart `serve` too, so it registers again.

Where you'd rather run no portmapper at all, `--no-portmap` skips registration; clients must then name the ports, as above. If the host's own NFS server already holds a port or RPC registration znfsd needs, znfsd exits rather than fight over it.

## File handles and restarts

znfsd stores nothing: no config, no state, no socket. Mount records live only in memory, so `showmount -a` shows what clients mounted since the daemon started; no client relies on them, and NFS v3 already lets them go stale.

File handles identify a file by file system and inode rather than path, so they survive renames and restarts. They find the file through its last-known path, and where that fails, through the kernel: on macOS by inode, which any user may, and on Linux by the kernel's own file handle, which needs `CAP_DAC_READ_SEARCH`. znfsd uses that capability when it has it, as systemd's `AmbientCapabilities=` can grant it alone; without it, after a restart or a rename on the host, handles to anything but export roots go stale and clients look the files up again. One case can't be found on Linux even with it: a file moved to another directory, then dropped from the kernel's cache (after a reboot, say), goes stale. A file system is named by an ID from its UUID where it has one, so handles also survive reboots that renumber devices. Exports cross into file systems mounted inside them; files there get inode numbers with their file system's ID folded in, so tools that spot hard links by device and inode (`tar`, `rsync -H`, backups) don't mistake files in two file systems for one.

Writes reach storage before the reply, except those a client sends as unstable, which reach it by the client's next COMMIT (on `fsync` or close), as Linux's kernel server does for `sync` exports. If znfsd restarts in between, clients see that and send those writes again. Creating, removing, renaming, linking, and changing attributes reach storage before the reply too, so a crash loses no name a client was told of.

## Limits

Whatever clients send, znfsd's memory stays bounded. Each limit applies per address (IPv6 by /64, which one subscriber typically holds) and in all; mount records also per IPv6 /48, whose /64s together get four addresses' worth, and the last part of their total is kept for addresses holding few, so a few busy hosts can't shut out the rest.

| What | Per address | In all |
| --- | --- | --- |
| TCP connections | 128 | 1024, and half the descriptor limit (raised to its hard limit at start) |
| Call and reply buffers | 64 MiB | 256 MiB; calls wait for room |
| Mount records | 256 | 16384, the last 2048 for addresses with under 16 |

Past a mount limit, MNT of a path not already recorded answers SERVERFAULT. Each connection answers up to 16 calls at once, replying as each finishes, and closes after 6 minutes idle, 30 seconds stalled partway through a request, or 2 minutes failing to take a reply.

Two limits remain. Over UDP, a source address can be forged, so whatever is keyed by address (mount records and these limits) holds only as far as the network stops spoofing, as for any NFS v3 server using AUTH_SYS. And many addresses together (eight IPv6 /64s, of which one /48 holds 65536) can still fill the connection caps.

## How it was made

znfsd was written with [Claude](https://claude.com).

## License

BSD 3-Clause; see [LICENSE](LICENSE).
