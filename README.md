# znfsd

[![CI](https://github.com/idiomatic/znfsd/actions/workflows/ci.yml/badge.svg)](https://github.com/idiomatic/znfsd/actions/workflows/ci.yml)

znfsd is an NFS v3 server for Linux and macOS hosts, serving macOS, Linux, and Windows clients. It's a single process, run as one user, serving the directories named on its command line, with no config file or stored state.

> **USE AT YOUR OWN RISK &mdash; DO NOT USE IN PRODUCTION YET**
>
> This is largely written in a pre-1.0 language: Zig 0.17.

> **USE AT YOUR OWN RISK &mdash; DO NOT USE IN PRODUCTION YET**
>
> Significant portions of this code have been authored by AI.

[docs/guide.md](docs/guide.md) covers services, release archives, clients in detail, and benchmarks; [docs/reference.md](docs/reference.md) specifies everything znfsd does. The server is the `libnfsd` library, which other programs can embed; see [its guide](src/libnfsd/README.md).

## Install

There's no release yet, so [build it from source](DEVELOPMENT.md#building). Once there is, download the archive for your system from the [releases page](https://github.com/idiomatic/znfsd/releases) ([which archive](docs/guide.md#install-from-a-release)), then install the program:

```sh
tar -xzf znfsd-VERSION-PLATFORM.tar.gz
sudo install znfsd-VERSION-PLATFORM/bin/znfsd \
  /usr/local/bin/
```

## Walkthrough

**1. Share a folder,** as yourself, for as long as the command runs:

```sh
znfsd serve ~/media
```

znfsd logs each rule as it understood it, by its canonical path, which is the one clients mount. A rule that lets every host write is followed by a warning (one line, wrapped here):

```
znfsd: /Users/art/media *: writers 501 (art); readers none
znfsd: warning: /Users/art/media: every host but this
  one may write as a writer's UID; give its clients as
  CIDRs or addresses
```

By default the export is yours alone: your UID writes, and no one else reads. A client's user gets in by sending your UID, so this works where you have the same UID on both machines; macOS numbers users from 501 and Linux from 1000, so otherwise list the client's UID, as [Usage](#usage) shows.

**2. Mount it** from another machine, here a Linux one, with `hal` the server. `mount` prints nothing when it succeeds:

```sh
sudo mkdir -p /mnt/media
sudo mount -t nfs -o vers=3,nolock \
  hal:/Users/art/media /mnt/media
```

**3. Use it:** `ls /mnt/media` lists the folder's files, and what you write there appears on `hal`.

**4. Stop:** unmount on the client with `sudo umount /mnt/media`, then press Ctrl-C on the server; `serve` unregisters and exits 0.

## Usage

`znfsd help` (or `--help`) prints the full usage; the [reference](docs/reference.md#usage) has the same text.

* **One user:** znfsd reads and writes every file as the user who started it (or `--run-as USER`, started as root), whatever UID the client sends, and never as root ([reference](docs/reference.md#identity-and-access)).
* **Exports:** each is `PATH[:OPTIONS[:CLIENTS]]`, options and clients comma-separated, clients `*` (every host but the server itself) unless given as CIDRs or addresses ([reference](docs/reference.md#exports)). Quote any argument holding `*`.
* **UID lists:** `writers=` (default: znfsd's user) and `readers=` (default: no one besides the writers) list UIDs or user names joined by `+`, `*` for every UID, or nothing for no one.
* **Changing exports:** stop `serve` and start it with new arguments; clients pause meanwhile and carry on without remounting ([File handles and restarts](docs/guide.md#file-handles-and-restarts)).
* **Ports:** NFS on 2049 and mount on 20048, over TCP alone, on every address; change them with `--nfs-port`, `--mount-port`, and `--bind`.
* **Exit status:** 0 on success, 1 on a failure such as a port already taken, and 2 on a usage error or a bad argument, such as a user name no user has.

**Add a writer:** a `writers=` list replaces the default, so name yourself too (here as `art`, adding `hal`):

```sh
znfsd serve ~/projects:writers=art+hal
```

**Read-only for everyone:**

```sh
znfsd serve ~/media:"writers=,readers=*"
```

**Limit hosts:** let `art` and `hal` write, everyone on `10.0.0.0/8` read, and keep everyone else out; give several exports, or several rules for one path, at once:

```sh
znfsd serve \
  ~/projects:"writers=art+hal,readers=*:10.0.0.0/8" \
  ~/media:writers=501:10.1.0.0/16,fd00:1::/64
```

**Mount from macOS,** with `resvport`, as znfsd takes calls only from reserved ports unless the rule is `insecure` ([Mounting](docs/guide.md#mounting) has `/net` and the sizes):

```sh
sudo mount -t nfs \
  -o vers=3,locallocks,resvport,rsize=1048576,wsize=65536 \
  hal:/Users/art/projects /Volumes/projects
```

**Mount from Linux:**

```sh
sudo mount -t nfs -o vers=3,nolock \
  hal:/home/art/projects /mnt/projects
```

**Mount from Windows,** with Client for NFS installed and its anonymous UID set to znfsd's user's ([Mounting](docs/guide.md#mounting)):

```bat
mount -o anon,nolock \\hal\home\art\projects P:
```

**Stop:** Ctrl-C (SIGINT) or SIGTERM; `serve` unregisters from the portmapper and exits 0. Started in the background by a script, it ignores SIGINT, so use SIGTERM.

**More:** [run it as a service](docs/guide.md#run-it-as-a-service), [run several instances](docs/guide.md#several-instances), [run without a portmapper](docs/guide.md#hosts-without-a-portmapper), and [measure your own network](docs/guide.md#measure-your-own-network).

## What to expect

`znfsd bench run` ([docs/guide.md](docs/guide.md#measure-your-own-network)) from Linux's kernel client, `vers=3,nolock`, default mount options, 2 GiB (4 GiB over loopback), at `0b0ab5d`:

| Measurement | Into an N150, ext4, over 2.5 GbE | Into an i9-13900K, btrfs, over 2.5 GbE | i9 to itself, loopback |
| --- | ---: | ---: | ---: |
| Sequential write (MiB/s) | 270.3 | 265.0 | 1,258.7 |
| Sequential read (MiB/s) | 280.2 | 280.3 | 2,661.6 |
| Create 4 KiB files (files/s) | 93.9 | 322.1 | 434.6 |
| Read 4 KiB files (files/s) | 1,168.5 | 1,431.7 | 8,892.6 |
| Delete files (files/s) | 225.6 | 757.8 | 1,037.3 |
| Directory listing (entries/s) | 164,672.2 | 224,085.7 | 331,341.2 |

* **Network:** sequential transfers run at the link's rate (`iperf3`: 2.35 Gbit/s, about 280 MiB/s); the loopback read comes from the server's page cache.
* **Small files:** each create and delete reaches the server's disk before its reply, as NFS requires, so the server's file system sets their pace.
* **Stats:** the client's attribute cache answers most; mounted with `actimeo=0`, a stat takes about one network round trip.
* **Details:** hosts, mounts, and every run in [DEVELOPMENT.md](DEVELOPMENT.md#homelab-at-a1db658).

## Limits

* **Not for:** home directories, or any tree owned by several users: every file is served as one user's, so any writer can change or remove any file in the export, and client users can't be kept out of each other's files ([Limit](docs/reference.md#identity-and-access)).
* **Trust:** UID lists trust the UID a client sends, so any host a rule admits can claim any UID; the host rule is the real boundary, as for every NFS v3 server using AUTH_SYS ([Limit](docs/reference.md#identity-and-access)).
* **Reserved ports:** calls come only from ports below 1024 unless the rule is `insecure`; macOS clients need `resvport`, and on macOS any user can use reserved ports anyway ([Limit](docs/reference.md#exports)).
* **Local locks:** there's no lock manager (NLM), so clients mount with `nolock` or `locallocks`; a lock coordinates programs on one client, not across clients.
* **Windows:** with its default anonymous UID, every file looks read-only to Windows ([Limit](docs/reference.md#identity-and-access)); set it as [Mounting](docs/guide.md#mounting) says.
* **Resources:** connections, buffers, and mount records are bounded per address and in all ([reference](docs/reference.md#resource-limits)); reads and writes are up to 1 MiB.

## How it was made

znfsd was written with [Claude](https://claude.com).

## License

BSD 3-Clause; see [LICENSE](LICENSE).
