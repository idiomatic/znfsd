# znfsd

znfsd is an NFS v3 server for Linux and macOS hosts, serving macOS, Linux, and Windows clients. One process provides everything a v3 client needs: NFS, mountd, statd, and lockd; it registers them with the host's portmapper, and on hosts without one, `znfsd portmap` runs one. It has few options, and its defaults are sensible.

> **USE AT YOUR OWN RISK &mdash; DO NOT USE IN PRODUCTION YET**
>
> This is largely written in a pre-1.0 language: Zig 0.17.

> **USE AT YOUR OWN RISK &mdash; DO NOT USE IN PRODUCTION YET**
>
> Significant portions of this code have been authored by AI.

[AGENTS.md](AGENTS.md) is the authoritative specification; this page explains and illustrates it. The protocol specifications znfsd relies on are collected in [docs/specifications](docs/specifications/README.md). znfsd is under construction. Everything [AGENTS.md](AGENTS.md) specifies works, save one thing planned in [DEVELOPMENT.md](DEVELOPMENT.md): matching clients by host name. Linux 7.2 has passed Connectathon's basic, general, special, and lock tests against it and reclaimed its locks after a restart; macOS 27.2 has passed basic, special, and lock, and Windows 11 has mounted it read-write and locked too.

## Why

The NFS servers that ship with Linux and macOS spread one service across a kernel module, several daemons, `/etc/exports`, and an `exportfs` or `nfsd` reload step, each with its own syntax and quirks. znfsd is a single user-space process, configured from its command line and one text file, with changes taking effect immediately.

It's built on `libnfsd`, so other programs can embed the same server and plug in their own state storage; see [its guide](src/libnfsd/README.md).

## Installing

There's no release yet; each [release](https://github.com/idiomatic/znfsd/releases) will have an archive per platform: `znfsd-VERSION-PLATFORM.tar.gz`, for `x86_64-linux-musl` and `aarch64-linux-musl` (static, any Linux), `x86_64-linux-gnu` and `aarch64-linux-gnu` (glibc 2.34 or later, whose malloc is faster under load), and `x86_64-macos` and `aarch64-macos` (macOS 13 or later). Each holds `bin/znfsd`, this README, the license, the changelog, and [examples/znfsd.conf](examples/znfsd.conf). Check one against the release's `SHA256SUMS`, or its build provenance with the GitHub CLI, then install it:

```sh
sha256sum -c --ignore-missing SHA256SUMS
gh attestation verify znfsd-0.1.0-aarch64-linux-musl.tar.gz --repo idiomatic/znfsd
tar -xzf znfsd-0.1.0-aarch64-linux-musl.tar.gz
sudo install znfsd-0.1.0-aarch64-linux-musl/bin/znfsd /usr/local/bin/
znfsd --version
```

To build from source, with [Zig](https://ziglang.org/download/) 0.17: `zig build -Doptimize=ReleaseSafe`, which leaves `zig-out/bin/znfsd`. `znfsd --version` prints the version, and `znfsd --help` (or `help`) the usage.

## Quick start

Share a directory with everyone on the network, read-only, for as long as the command runs:

```sh
sudo znfsd serve /srv/media:ro
```

Keep exports in the config file, then serve them:

```sh
sudo znfsd export add /srv/projects 10.0.0.0/8
sudo znfsd export add /srv/projects 10.0.0.9 rw squash=none
sudo znfsd serve
```

While the daemon runs, commands reach it through its control socket and take effect at once; without it, `export`, `group`, and `map` edit the config file directly, but `lock del` and `mount del` need the daemon (and `lock list` and `mount list` print nothing, as no locks or mounts are held). Only the daemon's user and root may use the socket, and a command refuses one that someone else could have put there, such as another user's in `/tmp`. The socket lives beside the config file, at its path plus `.sock` (`/etc/znfsd/znfsd.conf.sock` as root), so each config file has its own daemon; `--socket PATH` puts it elsewhere, and `--socket none` runs without one: then `stop` and `activity` can't reach the daemon, and `export`, `group`, and `map` edit the config file, which the daemon picks up as it does a hand edit.

Where things live, unless `--config`, `--state`, and `--socket` say otherwise:

| | Root | Others |
| --- | --- | --- |
| Config file, Linux | `/etc/znfsd/znfsd.conf` | `$XDG_CONFIG_HOME/znfsd/znfsd.conf` (`~/.config` by default) |
| Config file, macOS | `/etc/znfsd/znfsd.conf` | `~/Library/Application Support/znfsd/znfsd.conf` |
| State file, Linux | `/var/lib/znfsd/state` | `$XDG_STATE_HOME/znfsd/state` (`~/.local/state` by default) |
| State file, macOS | `/var/db/znfsd/state` | `~/Library/Application Support/znfsd/state` |
| Socket | the config file's path plus `.sock` | the config file's path plus `.sock` |

A socket path must fit a Unix socket address (103 bytes on macOS, 107 on Linux); a longer one, the default included, is refused, so pick a shorter `--socket PATH`, or `--socket none`. znfsd listens on every address (`0.0.0.0` and `::`) unless given `--bind`, which repeats.

## Mounting

macOS:

```sh
sudo mount -t nfs -o vers=3,rsize=1048576,wsize=65536 hal:/srv/projects /Volumes/projects
```

macOS reads and writes 32 KiB at a time unless told otherwise, whatever the server offers, so ask for more; `nfsstat -m` shows what the client settled on. Reads go fastest at 1 MiB, but writes past 128 KiB can stall in macOS's own client, against any server. It builds each WRITE from 16 KiB network buffers (mbuf clusters), holding them until the reply, and when its pool runs short, the writing process sleeps for seconds at a time, though the connection is idle. In a 4 GB macOS 27.2 VM, about 1250 of the pool's 2048 stayed in use with no NFS mounted, so the 1 MiB WRITEs it keeps in flight soon used up the rest, and writes ran 5 MiB/s against znfsd and 18 MiB/s against Linux's kernel server. At 64 KiB, up to 128 WRITEs in flight need at most 512 of those buffers, and the same writes ran 200 to 470 MiB/s against znfsd.

znfsd tells clients it prefers 64 KiB writes (FSINFO's `wtpref`), and macOS lowers any larger `wsize` to that, so even `wsize=1048576` writes at 64 KiB against znfsd (1 GiB in about 3 s from the same VM); `wsize=65536` asks for it outright, which other servers need too. Without a `wsize`, macOS stays at 32 KiB (1 GiB in about 5 s). Linux takes 64 KiB as well unless told otherwise, at the same speed as 1 MiB but with about twice the server's CPU, so `wsize=1048576` on Linux spares the server; Windows writes 1 MiB regardless.

Linux:

```sh
sudo mount -t nfs -o vers=3 hal:/srv/projects /mnt/projects
```

Windows, with the Client for NFS feature installed; `-o anon` sends UID and GID 4294967294, which a map can make a host user:

```bat
mount -o anon \\hal\srv\projects P:
```

## Config file

Exports, groups, and maps live in a text file, one to a line, in the same words the commands take, so editing it by hand and running commands come to the same thing:

```sh
# /etc/znfsd/znfsd.conf
group  lab 10.1.0.0/16 fd00:1::/64
map    art 501 1000                     # client UID 1000 acts as host UID 501
map    art 65534                        # anon: everything else acts as 65534
export /srv/media * ro squash=root
export /srv/home/art @lab rw squash=root map=art
export "/srv/team files" 10.0.0.0/8 rw squash=none
```

[examples/znfsd.conf](examples/znfsd.conf) is a fuller example, with every option and its default explained; `zig build test` checks that it parses.

`#` starts a comment; a word with spaces, quotes, or backslashes goes in double quotes, with `\\`, `\"`, and `\n` inside. Host-side user and group names work in a map's LOCAL, resolved each time the file is read. The file is checked strictly and whole: a line znfsd can't read, a rule given twice, or a `map=` naming a map the file lacks is reported with its line number, and the file is refused rather than half applied.

Commands edit the file in place. A line they change is rewritten in a standard form (the client as `export list` shows it, every option spelled out) but keeps its trailing comment; a new line goes after the last line for the same path, group, or map; comments, blank lines, and every other line stay exactly as written. Each edit is written to a temporary file beside it, synced, and renamed over it, so a crash leaves the old file or the new. The file must be a plain file, not a symbolic or hard link, since that rename would replace a link with a copy.

Edits made by hand apply without a restart or a reload: the daemon notices the file changed (its inode, size, or modification time) when a client's request next needs the rules, checking at most once a second, and rereads it. A file with problems is reported in the daemon's log, each problem with its line number, and the rules already in force stay until it's fixed; `znfsd export list` reports them too. A command sent to the daemon puts the file into force as it stands, hand edits included. Commands never overwrite a hand edit: if the file changed between a command reading and writing it, the command writes nothing, says so, and exits 1; run it again. SIGHUP is ignored.

## Exports

An export rule pairs a path with a client and options:

* Clients are a host name, a `*.domain` wildcard, a CIDR, a `@group`, or `*`. When several rules match, the most specific wins outright: an exact host beats a CIDR, a longer CIDR beats a shorter one, and so on down to `*`. The winning rule's options aren't merged with others.
* Host names will be checked with forward-confirmed reverse DNS, so a forged PTR record alone can't claim a name. That isn't built yet: for now, host and `*.domain` rules would match no one, so new rules and groups refuse them: use addresses or CIDRs.
* `rw` is the default; `ro` makes the export read-only.
* `squash=root` (the default) treats the client's root as an anonymous user; `squash=all` does so for every user; `squash=none` trusts client IDs as sent.

Every export is synchronous, crosses mount points, and skips subtree checking; clients authenticate with AUTH_SYS. These aren't options because the alternatives trade safety or correctness for little benefit.

`export add` is idempotent and merges new options into an existing rule; `export set` replaces them. Clients are stored in one canonical form, so `10.0.0.1`, `10.0.0.1/32`, and `::ffff:10.0.0.1` name one rule, as do `10.0.0.1/8` and `10.0.0.0/8`.

Clients learn nothing of what they can't mount. A host no rule covers gets ACCES from MOUNT and for any file handle, before znfsd looks anything up; MNT answers ACCES for any path that isn't inside an export admitting the caller, reached without symbolic links, so its errors can't reveal what exists elsewhere; and `showmount` shows a host only the exports it may mount (each with the client of the rule it gets) and its own mounts.

Exports can nest: a file belongs to the deepest export holding it, so `/srv/home/art` can admit fewer clients than `/srv`. znfsd recognizes export roots by device and inode, not by spelling, so on a case-insensitive file system (macOS's default, or a Linux casefold directory) a client of `/srv` that asks for `HOME` still gets `/srv/home`'s rules. Clients of the outer export can't rename or remove an inner one's root, or a directory holding it, or put another file in its place; they get ACCES, as Linux's server answers for an export root that's a mount point.

## Groups

Groups name a set of clients for reuse across rules:

```sh
znfsd group add lab 10.1.0.0/16 fd00:1::/64
znfsd export add /srv/scratch @lab
```

## Maps

Maps translate client IDs to host IDs, which helps when the same person has different UIDs on different machines. UIDs and GIDs translate independently; write `UID`, `:GID`, or `UID:GID`, and on the host side, user and group names work too, resolved to numbers when the entry is added (and, in a hand-edited file, when it's read).

```sh
znfsd map add art art 501 1000     # client UIDs 501 and 1000 act as host user art
znfsd map add art :staff :20       # client GID 20 acts as host group staff
znfsd map add art nobody           # anon: everything else acts as nobody
znfsd export add /srv/home/art 10.1.2.3 map=art
```

Replies translate back: files owned by `art` appear to the client as owned by UID 501, the first listed. Without an anon entry, unmapped IDs pass through unchanged, and squashed users become the host's `nobody`. Add a map before the rules that name it: `export add` refuses `map=` for a map that isn't stored (even one a running `serve --map` provides, which a later start might not, and then couldn't serve the rule), and `map del` refuses to delete a map, or its last entry, while rules name it.

`--run-as` disables maps, because an unprivileged server can't act as other users.

## Ephemeral exports

Arguments to `serve` add exports, groups, and maps for that run only:

```sh
znfsd serve --group lab:10.1.0.0/16,fd00::/8 \
            --map art:art=501,1000 \
            /srv/home/art:rw,map=art:@lab
```

An export argument is `PATH[:OPTIONS[:CLIENTS]]`. Clients come last so IPv6 addresses need no escaping; only a `:` inside the path needs `\:`.

Ephemeral entries are read-only and never take a stored entry's place: an export for a path and client the config file already has a rule for (`10.0.0.1` and `10.0.0.1/32` count as one client), or a group or map the file already names, stops `serve` with an error naming both. While it runs, `znfsd export list`, `group list`, and `map list` show its ephemeral entries marked `ephemeral`, and commands refuse to change or delete them; restart `serve` without them instead. A stored entry that takes an ephemeral one's place later, by a hand edit or a command run without the daemon, is left out of the rules in force and of the lists, with a warning in the daemon's log, until `serve` restarts, when the clash stops it.

## Running unprivileged

With `--run-as USER`, znfsd binds its ports and then drops to USER, accessing files as that user. USER gets the state file and the config file first, and each one's directory if that holds nothing else (the defaults don't), as replacing a file needs its directory writable, so give `--state` and `--config` directories of their own; the daemon then rewrites the state file, and commands sent to it edit the config file, as USER. znfsd refuses either file if it's a symbolic or hard link, which USER could otherwise aim at files root owns. With or without root, it needs a portmapper to register with. Linux distributions' `rpcbind` accepts registrations from ordinary users, and on macOS, znfsd wakes the system's on-demand `rpcbind` itself, so an unprivileged znfsd normally registers, locking included. Its ports are fixed rather than assigned at each start (nfs 2049, mount 20048, stat 32765, lock 32803, each changeable with `serve --nfs-port` and the like), all unprivileged, which also keeps firewall rules stable.

As root, each request acts as its caller, after squashing and maps, so the OS checks access and new files belong to the caller; on Linux, a caller other than root gets none of root's capabilities, so squashed users can't write past quotas or into root's reserved blocks. Unprivileged (or with `--run-as`), files are reached as znfsd's own user, and clients can't set owners, so a root client's `cp -a` loses ownership. And as new files belong to znfsd's user while access is checked against each caller, a client user whose UID isn't USER's can't write in a directory they just made, unless its mode admits everyone; with maps off, `--run-as` suits clients whose users share USER's UID. Either way, as Linux's server does, a file's owner may open it whatever its mode (a program keeps writing a file it made read-only), on read-write exports only, since this briefly changes the mode.

## Hosts without a portmapper

`serve` registers with the host's portmapper and exits if none answers. Most hosts have one: macOS starts its `rpcbind` on demand, and znfsd wakes it; Linux distributions ship `rpcbind` (`systemctl start rpcbind`, or `rc-service rpcbind start` on Alpine). Where there's none, as in an Alpine container, run znfsd's own, as root, before `serve`:

```sh
znfsd portmap &
znfsd serve /srv/media
```

`znfsd portmap` serves portmapper version 2 on port 111 (`--port` changes it, for testing, as clients and `serve` look on 111) at the `--bind` addresses, all by default, and stops on SIGINT or SIGTERM (SIGTERM only, if started with SIGINT ignored, as a script's `znfsd portmap &` is). Like `rpcbind`, it lets only local programs register, and only root's (those calling from a reserved port, as a root `serve` does) can unregister or replace a root program's registrations. On macOS, where any user can bind a reserved port on a wildcard address, it takes no caller for root, so there a root `serve`'s registrations are only as safe as the host's local users, as an unprivileged one's are everywhere; the same holds on a Linux host that lets any user bind ports below 1024 (`net.ipv4.ip_unprivileged_port_start`), as containers often do. It refuses to start where a portmapper already answers, rather than split registrations between two, and with `--run-as USER` it drops to USER once its ports are bound. It's a process of its own, sharing nothing with `serve` but the binary, and it keeps registrations only in memory: if it restarts, restart `serve` too, so it registers again.

Where you'd rather run no portmapper at all, `--no-portmap` skips registration altogether. Clients must then name the ports, and file locking is off; hosts that held locks before stay in the state file, and the next start with locking tells them of the restart:

```sh
znfsd serve --no-portmap ~/scratch
sudo mount -t nfs -o vers=3,port=2049,mountport=20048,nolock perihelion:/Users/art/scratch /mnt/scratch
```

If the host's own NFS server or kernel lock manager already holds a port or RPC registration znfsd needs, znfsd exits rather than fight over it.

## State and recovery

znfsd keeps exports, groups, and maps in its config file, and statd's monitor list and NSM state number in a small state file of its own, which it replaces whole each time, synced before it moves on: the state number before serving, and a newly monitored host before its lock is granted, so a crash can't make a client holding a lock miss the restart's notice. Hosts dropped from the list reach the file later (with the next write, at the end of a grace period, or at exit), so unlocking costs no disk sync; after a crash, a host that had unlocked may hear one restart notice too many, which does no harm. Edit the config file, never the state file: a state file znfsd can't read stops it from starting rather than risk repeating a state number. Mount records live only in memory, so `showmount -a` and `znfsd mount list` show what clients mounted since the daemon started; no client relies on them, and NFS v3 already lets them go stale (a client that crashes leaves its records behind). Locks live only in memory: after a restart, once every service is up, znfsd notifies its clients, 64 at once, retrying those that don't answer, and they reclaim their locks during a grace period lasting about 90 seconds past the first round of notices (150 seconds at most). Locks coordinate NFS clients with each other; processes on the server itself don't see them.

A lock needs the access Linux's server opens the file with: an exclusive lock, write permission on a read-write export; a shared one, read permission; owners may lock their files whatever the mode. Clients are monitored by the name they give and the address they call from together, so when one restarts and says so, only its own locks go, not those of a neighbor behind the same NAT. `znfsd lock del HOST` releases a host's locks by hand, HOST being the name it gives or the address it calls from, and `znfsd mount del HOST` forgets its mount records; each, given no path, also drops it from the monitor list, as does `mount del HOST PATH` once the host has no mounts or locks left.

File handles identify a file by filesystem and inode rather than path, so they survive renames. They find the file through its last-known path, and where that fails, through the kernel: on Linux by the kernel's own file handle, which needs root (`CAP_DAC_READ_SEARCH`), and on macOS by inode, which any user may. So handles survive files renamed or moved directly on the host, and restarts, though always only to files inside the handle's export. A file system is named by an ID from its UUID where it has one, so handles also survive reboots that renumber devices. One case can't be found on Linux: a file moved to another directory, then dropped from the kernel's cache (after a reboot, say), goes stale, and the client looks it up again. Last-known paths live only in memory, so on Linux a server without root (or with `--run-as`) loses them at a restart, and its clients look files up again, though locks they held aren't reclaimed: the reclaim is refused as stale, and the client's program carries on as if it still held the lock; nothing about handles is stored. Exports cross into file systems mounted inside them; since a client sees the whole mount as one device, files there get inode numbers with their file system's ID folded in, so tools that spot hard links by device and inode (`tar`, `rsync -H`, backups) don't mistake files in two file systems for one.

Writes reach storage before the reply, except those a client sends as unstable, which reach it by the client's next COMMIT (on `fsync` or close), as Linux's kernel server does for `sync` exports. If znfsd restarts in between, clients see that and send those writes again. Creating, removing, renaming, linking, and changing attributes (modes, owners, and times) reach storage before the reply too, so a crash loses no name a client was told of.

## Limits

Whatever clients send, znfsd's memory and state file stay bounded. Each limit applies per address (IPv6 by /64, which one subscriber typically holds) and in all, and those on locks, blocked requests, monitored hosts, and mount records also per IPv6 /48, whose /64s together get four addresses' worth, as a subscriber may hold a whole /48; the lock and mount limits keep the last part of their total for addresses holding little, so a few busy hosts can't shut out the rest.

| What | Per address | In all |
| --- | --- | --- |
| TCP connections | 128 | 1024, and half the descriptor limit (raised to its hard limit at start) |
| Call and reply buffers | 64 MiB | 256 MiB; calls wait for room |
| Locks | 2048 | 32768, the last 8192 for addresses with under 32 |
| Blocked lock requests | 64 | 1024, the last 256 for addresses with under 4 |
| Monitored host names | 16 | 16384, the last 2048 for addresses with none |
| Mount records | 256 | 16384, the last 2048 for addresses with under 16 |

Past a lock limit, the request is refused (`denied_nolocks`); past a mount limit, MNT of a path not already recorded answers SERVERFAULT. Each connection answers up to 16 calls at once, replying as each finishes, and closes after 6 minutes idle, 30 seconds stalled partway through a request, or 2 minutes failing to take a reply.

Two limits remain. Over UDP, a source address can be forged, so whatever is keyed by address (lock owners, releases, and these limits) holds only as far as the network stops spoofing, as for any NFS v3 server using AUTH_SYS. And many addresses together (eight IPv6 /64s, of which one /48 holds 65536) can still fill the connection caps.

## Activity

While serving, `znfsd activity` prints a snapshot of live activity as JSON: clients, calls by procedure with their timing, the latest calls, exports (`serve`'s ephemeral ones marked `"ephemeral": true`), mounts, and locks. It goes through the control socket, so only you (and root) can read it. For a live view, run it again, as often as you like.

## How it was made

znfsd was written with [Claude](https://claude.com).

## License

BSD 3-Clause; see [LICENSE](LICENSE).
