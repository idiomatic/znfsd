# znfsd

[![CI](https://github.com/idiomatic/znfsd/actions/workflows/ci.yml/badge.svg)](https://github.com/idiomatic/znfsd/actions/workflows/ci.yml)

znfsd is an NFS v3 server for Linux and macOS, serving macOS, Linux, and Windows clients: one process, run as one user, serving the directories on its command line, storing nothing. See also the [guide](docs/guide.md), the [reference](docs/reference.md), and [libnfsd](https://github.com/idiomatic/znfsd/blob/main/src/libnfsd/README.md), the server as a library.

> [!WARNING]
> **USE AT YOUR OWN RISK &mdash; DO NOT USE IN PRODUCTION YET**
>
> This is largely written in a pre-1.0 language: Zig 0.17.

<!-- keep warnings separate -->

> [!WARNING]
> **USE AT YOUR OWN RISK &mdash; DO NOT USE IN PRODUCTION YET**
>
> Significant portions of this code have been authored by AI.

## Install

Install your system's [release](https://github.com/idiomatic/znfsd/releases) archive ([which](docs/guide.md#install-from-a-release)), or [build it from source](https://github.com/idiomatic/znfsd/blob/main/DEVELOPMENT.md#building):

```sh
tar -xzf znfsd-VERSION-PLATFORM.tar.gz
sudo install znfsd-VERSION-PLATFORM/bin/znfsd \
  /usr/local/bin/
```

## Walkthrough

**1. Share a folder** as yourself, while the command runs:

```sh
znfsd serve ~/media
```

It logs each rule by the canonical path clients mount, and warns when every host may write (wrapped here):

```
znfsd: /Users/art/media *: writers 501 (art); readers none
znfsd: warning: /Users/art/media: every host but this
  one may write as a writer's UID; give its clients as
  CIDRs or addresses
```

Only your UID gets in; macOS numbers users from 501 and Linux from 1000, so list a client's differing UID as [Usage](#usage) shows.

**2. Mount it** from Linux, `hal` the server; `mount` prints nothing on success:

```sh
sudo mkdir -p /mnt/media
sudo mount -t nfs -o vers=3,nolock \
  hal:/Users/art/media /mnt/media
```

**3. Use it:** `ls /mnt/media` lists the folder; what you write appears on `hal`.

**4. Stop:** `sudo umount /mnt/media` on the client, then Ctrl-C on the server; `serve` unregisters and exits 0.

## Usage

`znfsd help` (or `--help`) prints the [usage](docs/reference.md#usage).

* **One user:** files are accessed as znfsd's user (or `--run-as USER`, started as root), never root, whatever UID the client sends ([reference](docs/reference.md#identity-and-access)).
* **Exports:** `PATH[:OPTIONS[:CLIENTS]]`, lists comma-separated, clients CIDRs, addresses, or `*` (default: every host but the server) ([reference](docs/reference.md#exports)); quote `*`.
* **UID lists:** `writers=` (default: znfsd's user) and `readers=` (default: only writers) take UIDs or user names joined by `+`, `*` for all, or nothing.
* **Changing exports:** restart `serve`; clients pause, not remount ([guide](docs/guide.md#file-handles-and-restarts)).
* **Ports:** NFS 2049 and mount 20048, TCP only, on every address (`--nfs-port`, `--mount-port`, `--bind`).
* **Stop:** SIGINT or SIGTERM; a script's background job ignores SIGINT.
* **Exit status:** 0, 1 on a failure (a taken port), 2 on a bad argument (an unknown user).

```sh
# a writers= list replaces the default, so name yourself too
znfsd serve ~/projects:writers=art+hal
# read-only for everyone
znfsd serve ~/media:"writers=,readers=*"
# art and hal write, 10.0.0.0/8 reads, no one else; several rules at once
znfsd serve \
  ~/projects:"writers=art+hal,readers=*:10.0.0.0/8" \
  ~/media:writers=501:10.1.0.0/16,fd00:1::/64
```

From macOS, `resvport` is needed unless the rule is `insecure`; from Windows, set Client for NFS's anonymous UID to znfsd's user's ([Mounting](docs/guide.md#mounting)):

```sh
sudo mount -t nfs \
  -o vers=3,locallocks,resvport,rsize=1048576,wsize=65536 \
  hal:/Users/art/projects /Volumes/projects
```

```bat
mount -o anon,nolock \\hal\home\art\projects P:
```

More: [services](docs/guide.md#run-it-as-a-service), [several instances](docs/guide.md#several-instances), [no portmapper](docs/guide.md#hosts-without-a-portmapper).

## What to expect

[`znfsd bench run`](docs/guide.md#measure-your-own-network) from Linux, `vers=3,nolock`, 2 GiB (4 over loopback), at `0b0ab5d` ([details](https://github.com/idiomatic/znfsd/blob/main/DEVELOPMENT.md#homelab-at-a1db658)):

| Measurement | Into an N150, ext4, over 2.5 GbE | Into an i9-13900K, btrfs, over 2.5 GbE | i9 to itself, loopback |
| --- | ---: | ---: | ---: |
| Sequential write (MiB/s) | 270.3 | 265.0 | 1,258.7 |
| Sequential read (MiB/s) | 280.2 | 280.3 | 2,661.6 |
| Create 4 KiB files (files/s) | 93.9 | 322.1 | 434.6 |
| Read 4 KiB files (files/s) | 1,168.5 | 1,431.7 | 8,892.6 |
| Delete files (files/s) | 225.6 | 757.8 | 1,037.3 |
| Directory listing (entries/s) | 164,672.2 | 224,085.7 | 331,341.2 |

* **Network:** transfers run at line rate (`iperf3`: 2.35 Gbit/s, about 280 MiB/s); loopback reads hit the page cache.
* **Small files:** creates and deletes reach disk before replying, as NFS requires, so the server's file system sets the pace.
* **Stats:** the client's cache answers most; with `actimeo=0`, one round trip each.

## Limits

* **Not for:** trees owned by several users, such as home directories: any writer can change any file ([Limit](docs/reference.md#identity-and-access)).
* **Trust:** an admitted host can claim any UID; the host rule is the boundary, as for any AUTH_SYS server.
* **Reserved ports:** required unless `insecure`, though any macOS user can use them ([Limit](docs/reference.md#exports)).
* **Local locks:** no NLM, so mount with `nolock` or `locallocks`; locks don't span clients.
* **Windows:** with its default anonymous UID, every file looks read-only ([Mounting](docs/guide.md#mounting)).
* **Resources:** transfers up to 1 MiB; connections, buffers, and mounts [bounded](docs/reference.md#resource-limits).

## How it was made

znfsd was written with [Claude](https://claude.com).

## License

BSD 3-Clause; see [LICENSE](LICENSE).
