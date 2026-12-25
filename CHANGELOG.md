# Changelog

All notable changes to znfsd are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## Unreleased

The first release.

### Added

* `znfsd serve`: an NFS v3 server with MOUNT v3 built in, over TCP alone, so forged sources can't aim its replies at others, on ports 2049 and 20048 at each `--bind` (default every address, IPv4 and IPv6), for macOS 15.8+, Linux 6.12+, and Windows 10+ clients mounting with local locks; all 22 NFS procedures
* One user: `serve` runs as whoever starts it, reading and writing every file as that user, so it needs no privilege, and new files are that user's; it never serves as root, as writers could make set-ID root programs and device nodes and read past file modes: it exits 2 started as root without `--run-as`, or as another user keeping a real or saved UID of 0 or, on Linux, any capability but `CAP_DAC_READ_SEARCH`
* `--run-as USER`: `serve` binds and registers as root, from a reserved port on loopback that skips those host services are assigned (`/etc/bindresvport.blacklist`, as `bindresvport` does), then takes USER's UID, GID (0 included), and groups for good, keeping no capability, before serving, refusing a USER whose UID is 0; without root, naming oneself changes nothing
* Exports on `serve`'s command line, `PATH[:OPTIONS[:CLIENTS]]`, with clients as CIDRs, addresses, or `*` (every address but the host's own, which a rule must name), the most specific winning whole; nothing is stored, and a bad export exits 2, naming it; with no exports, `serve` runs, refusing every mount
* Reserved ports: NFS and MNT take calls only from source ports below 1024, as Linux's server does by default, so a client's unprivileged users can't claim other UIDs; the `insecure` export option takes calls from any port; macOS clients mount with `resvport`, or their rules give `insecure`
* UID lists: each rule's `writers=` and `readers=` name the AUTH_SYS UIDs, or user names, looked up once at start, that may change and read files, `*` for all (among other IDs too), or nothing for none, a list given twice adding to the first; by default the daemon's user writes and no one else reads, so an export is private until shared; other admitted callers get attributes and mounts only, and ACCESS answers by the lists, within the daemon's own access
* AUTH_NONE calls count as UID 65534 (`nobody`), as with Linux's server; other credential flavors are refused as too weak
* `serve` logs each rule at start as resolved: path, client, writers, readers, `setid`, and `insecure`, names beside UIDs, and warns of each that lets every host (`*`, `0.0.0.0/0`, or `::/0`) write
* Confinement: paths are reached without following links in any component, `..` stops at an export root, each export stays on its root's file system, nested exports keep their own rules, their roots and handles told only to callers those rules admit, a handle naming an export that doesn't cover the caller's host answering STALE, as one naming none, so forged handles can't confirm guessed export paths, export roots can't be moved, removed, or replaced, nor made by a parent export's writer where one is missing, or renamed into place within a directory, and hosts no rule covers are refused before anything is resolved; MNT takes paths by name, refusing one outside the caller's exports before looking any of it up (nor does UMNT look one up), and follows no link; MOUNT's EXPORT and DUMP show a caller only its own
* Durability: directory changes, new files, and SETATTR reach storage before their replies, as RFC 1813 asks, a failed sync answering IO; UNSTABLE writes by COMMIT, each starting its writeback on Linux so the disk keeps up with the network, under a write verifier that changes at each start
* File handles that survive renames and restarts, name file systems by UUID so they survive reboots and device renumbering, and go stale when their file is removed, even if its inode number is reused; found by the kernel when their last-known path fails (on Linux with only `CAP_DAC_READ_SEARCH` granted, as systemd's `AmbientCapabilities=` does, which is raised for those lookups alone, so it reads no file past its mode; on macOS with no privilege)
* Owner override: a writer keeps writing a file it made read-only, as with Linux's server, its brief mode change, and SETATTR's, made through the file itself, so renaming the file meanwhile can't change another's mode
* Set-ID bits: modes clients set lose set-UID and set-GID, so writers can't make programs that run as the daemon's user or in its groups, unless the rule's `setid` option keeps them
* Owner changes: SETATTR of an owner or group goes to the OS, so the daemon changes a group to one of its own, and setting the ones a file has changes nothing, so `cp -p` and `rsync -a` work where owners match
* FSINFO offers 1 MiB transfers but prefers 64 KiB writes, sparing macOS clients their stall on larger ones
* Bounds on every client: TCP connections (1024 in all, 128 per address), calls (16 at once per connection), buffers (256 MiB, 64 MiB per address), mount records, timeouts, and throttled logs, IPv6 addresses counted by /64
* Registration of NFS and MOUNT with the host's portmapper, waking macOS's on-demand `rpcbind`, or with none answering, a warning and serving unregistered, from loopback, so stray datagrams from other hosts can't reach it, and none can stretch a call's timeout, unregistering at exit included; `--no-portmap` to run without one, unwarned, and `--nfs-port` and `--mount-port` for further instances
* `znfsd portmap`: a portmapper of its own for hosts without `rpcbind` (Alpine containers), with `--port` and `--run-as USER`; started as root, it runs as `nobody` once bound, or as USER, never as root, and it refuses to start keeping a real or saved UID of 0
* SIGINT and SIGTERM stop the daemon after it unregisters, SIGHUP is ignored, and SIGINT ignored at start (a `&` job of a script) stays ignored, on Linux as on macOS; `--version`, `--help`, and exit statuses 0, 1, and 2
* libnfsd, for embedding the server ([guide](src/libnfsd/README.md)): `service.run`, registering with the portmapper as required, if one answers (`.optional`), or not at all, `server.serveConnection` for connections the embedder accepted, `service.Portmapper`, and `exports.Table.check`, which reports relative, non-canonical, and repeated rules; export options default to no writers and no readers, and UID lists take names only through the embedder's `exports.Uids.Names`
* `znfsd bench seed DIR` and `bench run ROOT`: time any NFS client against a mounted export, from any server, with zsmbd's `bench`'s measurements; `seed` records the server host's build, OS, CPU, and file system (warning when it's in memory), and `run` prints them before its own, with, on Linux, the mount's NFS options
* Release archives for Linux (static musl, and glibc 2.34+) and macOS 13+, on x86_64 and aarch64, with `SHA256SUMS` and build provenance
* Building from source needs Zig 0.17.1 or later (`minimum_zig_version`), as 0.17.0 refuses some IPv6 addresses `--bind` and export clients take
* [README.md](README.md) with everyday tasks, a systemd unit, an OpenRC script, and a launchd property list, the [reference](docs/reference.md), [ARCHITECTURE.md](ARCHITECTURE.md), [SECURITY.md](SECURITY.md), [DEVELOPMENT.md](DEVELOPMENT.md), and the [specifications](docs/specifications/README.md) relied on
* Tests: unit and loopback tests, fuzz targets for every parser of untrusted input, [`znfst`](test/torture/README.md)'s protocol cases, [process tests](test/process/README.md) of the built daemon, and [`interop`](test/interop/README.md) with Linux's NFS client, all in CI

### Changed

For those who ran an earlier, untagged build:

* `serve` runs as one user, whoever starts it or `--run-as USER`, and acts as no caller: list clients' UIDs in `writers=` and `readers=`, and run it as the exports' owner (systemd's `User=`, launchd's `UserName`, or `--run-as`), as it won't serve as root
* Exports default to the daemon's user as their only writer and no readers, not every reader: give `readers=*` for the earlier default
* Exports are given only on `serve`'s command line; changing them means a restart
* Clients mount without network locks (`nolock`, `locallocks`, `-o nolock`)
* `serve` registers NFS and MOUNT alone
* File handles are format version 2, so earlier builds' handles go stale once and clients remount
* NFS and MOUNT are served over TCP alone, not UDP
* NFS and MNT take calls only from reserved source ports unless the rule is `insecure` (Reserved ports, above)
* `*` no longer covers loopback: name `127.0.0.1` or `::1` to mount from the server itself
* `*` no longer covers the server's other addresses either (its LAN addresses, macOS's lo0 `fe80::1`, any its interfaces have), through which its own users reached exports, from a reserved port on macOS: name the address they call from
* Modes clients set lose set-UID and set-GID unless the rule gives `setid`
* [README.md](README.md) holds a walkthrough and everyday use; service files, release archives, client details, several instances, hosts without a portmapper, restarts, and `bench` moved to [docs/guide.md](docs/guide.md), and building from source to [DEVELOPMENT.md](DEVELOPMENT.md#building)

### Removed

* NLM and NSM (lockd and statd), with `--lock-port` and `--stat-port`
* The config file, the state file, and the control socket (`--config`, `--state`, `--socket`), and with them the `export`, `group`, `map`, `mount`, `lock`, `stop`, and `activity` commands
* `rw`, `ro`, `squash=`, and maps (`map=`, `--map`)
* Groups (`--group`, `@GROUP` clients), and host and `*.domain` clients: list CIDRs or addresses in each export
* MNT in MOUNT versions 1 and 2, which answers PROC_UNAVAIL; their other procedures remain, answering as version 3's, so `showmount -e` and macOS's `/net` list exports, and macOS's `umount`, sending version 1's UMNT, drops its record
* Crossing mount points: an export covers the file system its root is on, as Linux's server does without `crossmnt`, listing a file system mounted inside it (a bind mount or Btrfs subvolume included) but refusing it, ACCES, unless it's exported too; fileids are plain inode numbers
* libnfsd's `nlm`, `nsm`, `locks`, and `callback` modules; `exports.Map`, `MapEntry`, `Maps`, `Squash`, `Ids`, and `Groups`, `Table.maps`, `Table.groups`, `Client.needsName`, `Options.read_only`, and `Problem.Place` (`Problem.at` and `Problem.first` are rule indexes); `Mount.snapshot`; `Files.pathOf`; `quota.Tally` and `Limits.admits` (`Limits.admitsHeld` remains); `Volumes.idOfDev`, `Volumes.candidates`, `sys.mountPoints`, and `sys.unescapeMountPoint`; and the helpers in `sys`, `nfs`, and `files` for acting as callers, which the guide never named; `Table.match` and `Table.admits` take no caller's name

### Converting from earlier builds

znfsd now reads no config or state file and has no control socket: each export is an argument to `serve`, and changing one means restarting it, which costs clients a pause, not a remount. Each `export PATH CLIENT [OPTION ...]` line of the old config file becomes one argument, `PATH:OPTIONS:CLIENT`; quote any holding `*`. Then:

| Earlier builds | Now |
| --- | --- |
| `export add`, `set`, and `del`, and hand edits of the config file | `serve`'s arguments, and a restart |
| `--config`, `--state`, and `--socket` | Nothing; delete the old files |
| `rw`, the default, acting as each caller | `writers=` listing the UIDs that may write, or `*` for all; by default only `serve`'s user writes |
| `ro` | `writers=` empty, and `readers=` listing the UIDs that may read, or `*` for all; by default no one else reads |
| `squash=root`, `all`, or `none` | Nothing: every access is `serve`'s user's; list UID 0 to let a client's root in |
| `map=MAP`, `--map`, and `map` commands | `writers=` and `readers=`, whose user names are looked up on the server |
| `--group`, `@GROUP` clients, and `group` commands | The group's CIDRs, repeated in each export |
| Host and `*.domain` clients | CIDRs or addresses |
| `znfsd --run-as USER serve`, and `serve` as root | `znfsd serve --run-as USER`, or `serve` started as the exports' owner; it won't serve as root |
| NLM and NSM, `--lock-port`, `--stat-port`, and `lock` commands | Mounts with local locks: `nolock` (Linux), `locallocks` (macOS), `-o nolock` (Windows) |
| `mount list` and `mount del` | `showmount -a` lists this run's mounts; a restart forgets them |
| `stop` | SIGINT or SIGTERM |
| `activity` | Nothing; `serve` logs to stderr |
| MNT in MOUNT versions 1 and 2 | Version 3 |
| crossmnt | Each file system inside an export, exported too |
