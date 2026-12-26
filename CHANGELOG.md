# Changelog

All notable changes to znfsd are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## [0.1.0] - 2026-12-26

The first release.

### Added

* `znfsd serve`: an NFS v3 server with MOUNT built in, over TCP alone, so forged sources can't aim its replies at others, on ports 2049 and 20048 at each `--bind` (default every IPv4 and IPv6 address), for macOS 15.8+, Linux 6.12+, and Windows 10+ clients mounting with local locks; all 22 NFS procedures
* One user: `serve` reads and writes every file as whoever starts it, so it needs no privilege and new files are that user's; it refuses to serve as root, or keeping a real or saved UID of 0 or, on Linux, any capability but `CAP_DAC_READ_SEARCH`
* `--run-as USER`: `serve` binds, and registers from a reserved port, as root, then takes USER's IDs and groups for good, keeping no capability
* Exports on the command line, `PATH[:OPTIONS[:CLIENTS]]`, clients as CIDRs, addresses, or `*` (every address but the server's own), the most specific winning whole; nothing stored, and a bad export exits 2, naming it
* `writers=` and `readers=`: the UIDs or user names (looked up once, at start) that may change and read files, `*` for all; by default only the daemon's user, so an export is private until shared; ACCESS answers by the lists, within the daemon's own access
* Reserved source ports required unless a rule is `insecure`; AUTH_NONE as UID 65534; other flavors refused
* `setid` keeps set-UID and set-GID bits, which clients' modes otherwise lose
* `serve` logs each rule as resolved, warning of each that lets every host write
* Confinement: no symbolic link followed, `..` stopping at an export root, each export on its root's file system, nested exports under their own rules, export roots unmovable, forged handles unable to confirm guessed paths, and hosts no rule covers refused before anything is resolved; MOUNT's EXPORT and DUMP show a caller only its own
* Durability: directory changes, new files, and SETATTR synced before their replies; UNSTABLE writes by COMMIT, their writeback started at once on Linux
* File handles that survive renames, restarts, reboots, and device renumbering (file systems named by UUID), and go stale when their file is removed, even if its inode number is reused; found by the kernel on macOS, and on Linux given only `CAP_DAC_READ_SEARCH` (systemd's `AmbientCapabilities=`), raised for those lookups alone
* Owner override: a writer keeps writing a file it made read-only, as with Linux's server
* Owner changes: SETATTR of an owner or group goes to the OS, and setting the ones a file has changes nothing, so `cp -p` and `rsync -a` work where owners match
* FSINFO offers 1 MiB transfers but prefers 64 KiB writes, sparing macOS clients their stall on larger ones
* Bounds on every client: TCP connections (1024 in all, 128 per address), calls (16 at once per connection), buffers (256 MiB, 64 MiB per address), mount records, timeouts, and throttled logs, IPv6 addresses counted by /64
* Registration with the host's portmapper, waking macOS's on-demand `rpcbind`, or a warning and serving unregistered when none answers; `--no-portmap`, `--nfs-port`, and `--mount-port` for further instances
* `znfsd portmap`: a portmapper for hosts without `rpcbind` (Alpine containers), with `--port` and `--run-as USER`, never serving as root
* SIGINT and SIGTERM stop the daemon after it unregisters; SIGHUP is ignored; `--version`, `--help`, and exit statuses 0, 1, and 2
* `znfsd bench seed` and `bench run`: time any NFS client against a mounted export, from any server, with zsmbd's `bench`'s measurements, printing the server's and client's build, OS, and CPU, the server's file system, and on Linux the mount's NFS options; `run` follows no symbolic link in the export
* libnfsd, for embedding the server ([guide](src/libnfsd/README.md)): `service.run`, `server.serveConnection` for connections the embedder accepted, `service.Portmapper`, and `exports.Table.check`
* Release archives for Linux (static musl, and glibc 2.34+) and macOS 13+, on x86_64 and aarch64, holding the README, guide, and reference, with `SHA256SUMS` and build provenance; building needs Zig 0.17.1 or later
* Docs: [README.md](README.md), the [guide](docs/guide.md) with service files for systemd, OpenRC, and launchd, the [reference](docs/reference.md), and [SECURITY.md](SECURITY.md)
* Tests: unit and loopback tests, fuzz targets for every parser of untrusted input, [`znfst`](test/torture/README.md)'s protocol cases, [process tests](test/process/README.md), and [`interop`](test/interop/README.md) with Linux's client, all in CI

### Changed

For those who ran an earlier, untagged build:

* `serve` acts as no caller and won't serve as root: list clients' UIDs in `writers=` and `readers=`, and run it as the exports' owner or with `--run-as`, now an option of `serve`
* Exports default to no readers but the daemon's user; give `readers=*` for the earlier default
* Exports are given only as `serve`'s arguments, `PATH:OPTIONS:CLIENT` for each old `export` line; changing them means a restart
* NFS and MOUNT are served over TCP alone, and NFS and MNT only from reserved ports unless `insecure`; mount macOS with `resvport`
* `*` no longer covers the server's own addresses, loopback, its LAN addresses, and macOS's lo0 `fe80::1` included: name the address to mount from the server itself
* Modes clients set lose set-ID bits unless the rule gives `setid`
* File handles are format version 2: clients remount once

### Removed

* NLM and NSM, with `--lock-port` and `--stat-port`: mount with local locks (`nolock`, `locallocks`, `-o nolock`)
* The config file, state file, and control socket (`--config`, `--state`, `--socket`) and their commands: use `serve`'s arguments, signals to stop, and `showmount -a` for mounts
* `rw`, `ro`, `squash=`, and maps: use `writers=` and `readers=`
* Groups (`--group`, `@GROUP`), and host and `*.domain` clients: list CIDRs or addresses
* MNT in MOUNT versions 1 and 2; their other procedures remain, for `showmount` and macOS's `/net`
* Crossing mount points: export each file system inside an export too
* libnfsd's `nlm`, `nsm`, `locks`, and `callback` modules; `exports.Map`, `MapEntry`, `Maps`, `Squash`, `Ids`, `Groups`, `Table.maps`, `Table.groups`, and `Options.read_only` (use `writers` and `readers`); `Mount.snapshot`; `Files.pathOf`; and the helpers for acting as callers
