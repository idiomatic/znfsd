# Security

Whom znfsd trusts, each parser of untrusted input with its bounds and fuzz target, and its secrets. [docs/reference.md](docs/reference.md) specifies the guards and holds the accepted weaknesses as `Limit:` lines.

## Reporting a vulnerability

Open a private security advisory on the GitHub repository (Security, then Report a vulnerability), not a public issue.

## Trust

| Who or what | Trusted | Guarded by |
| --- | --- | --- |
| Hosts on the network | No: they send any bytes | Every parser below; [Resource limits](docs/reference.md#resource-limits); strangers answered ACCES before anything is resolved; a handle's export rule checked before it's resolved; a nested export's root reached only under its own rule ([Exports](docs/reference.md#exports)) |
| AUTH_SYS credentials, and AUTH_NONE calls | Only as claims: an admitted host's root can claim any UID, as can any process there under an `insecure` rule or on a macOS client, as with any NFS v3 server; AUTH_NONE is UID 65534 | Export rules by address and, unless `insecure`, a reserved source port first; then `writers` and `readers` by UID; every access the daemon's own, so no claim passes its user's permissions; set-ID bits cleared unless `setid`; on Linux, `CAP_DAC_READ_SEARCH` effective only around `open_by_handle_at` ([Identity and access](docs/reference.md#identity-and-access)) |
| Source addresses | Over TCP, as far as the network routes them; over UDP, as far as it stops spoofing (a `Limit:`) | NFS and MOUNT over TCP alone; limits keyed by address; portmapper SET and UNSET only from loopback, its UDP DUMP only to loopback |
| Servers of the export `bench run` times, and whoever writes it | No: they choose its files, links included | `bench.relay`, below; no symbolic link followed, as one resolves on the client ([bench](docs/reference.md#bench)) |
| Hosts answering the server's portmapper calls | No | Replies count only from the address called, with a random XID |
| Local users other than the daemon's user and root | No | The host's own addresses left out of `*` ([local.zig](src/libnfsd/local.zig)), and reserved ports unless `insecure` (`Limit:` lines on macOS); nothing of znfsd's on disk; paths opened following no link; owner override and mode changes made through the file, not its name; `znfsd portmap`'s mappings unset only by owner or superuser; `serve`'s registrations `unknown`'s unless started as root (a `Limit:`) ([Exports](docs/reference.md#exports), [Portmapper](docs/reference.md#portmapper)) |
| The daemon's user and root | Yes: they administer znfsd | Root only binds and registers, then `--run-as` takes USER's IDs for good, keeping no capability; `serve` and `znfsd portmap` never serve as root ([serve](docs/reference.md#serve), [Portmapper](docs/reference.md#portmapper)) |
| CLI arguments and environment | Yes: the invoking user's (znfsd is never setuid); exports come only from here | Strict parsing, the export table checked whole, exit 2 on a usage error or bad value |
| Embedders of libnfsd | Yes: they supply the `Io`, allocator, export table, and adopted connections, whose AUTH_SYS is taken as given | Their peers' bytes still go through every parser below |
| The kernel, libc, and the user database (`getpwnam`, `getpwuid`) | Yes: administered by root | Names looked up once, at start |

## Parsers of untrusted input

Each bounds-checks every read and refuses rather than traps; [xdr.zig](src/libnfsd/xdr.zig)'s `Decoder` checks each length before taking it (`Truncated`, `TooLong`). Fuzz targets are tests in [fuzz.zig](src/libnfsd/fuzz.zig), but bench's, in [root.zig](src/bench/root.zig), as bench imports nothing of libnfsd's; [DEVELOPMENT.md](DEVELOPMENT.md#fuzzing) says how to run them. A new parser gets a fuzz target and a row here.

| Input | Parser | Bounds | Fuzz target |
| --- | --- | --- | --- |
| TCP record marking | `rpc.record.read`, `server.Connection.readRecord` ([rpc.zig](src/libnfsd/rpc.zig), [server.zig](src/libnfsd/server.zig)) | Records at most 1 MiB + 4 KiB (NFS, MOUNT) or 64 KiB (`znfsd portmap`); a record's buffer grows as its bytes arrive, at most doubling them; 30 s for each part; 1024 connections, 128 per address, 16 calls each; a 256 MiB buffer budget, 64 MiB per address | `fuzz record marking`, `fuzz connection` |
| UDP datagrams (`znfsd portmap`'s, and an embedder's) | `server.serveUdp`, then `server.dispatch` ([server.zig](src/libnfsd/server.zig)) | 65535 bytes, into one buffer per socket, a truncated datagram dropped; one call at a time per socket | `fuzz dispatch` (the receive loop itself isn't fuzzed) |
| RPC call headers | `rpc.decodeCall`, `OpaqueAuth.decode` ([rpc.zig](src/libnfsd/rpc.zig)); NFS's flavors in `nfs.Nfs.handle` ([nfs.zig](src/libnfsd/nfs.zig)) | Credentials and verifiers at most 400 bytes; another RPC version RPC_MISMATCH, bad credentials AUTH_BADCRED; NFS takes AUTH_SYS, and AUTH_NONE with an empty body (else AUTH_BADCRED), other flavors AUTH_TOOWEAK | `fuzz dispatch`, `fuzz connection` |
| AUTH_SYS credentials | `rpc.AuthSys.decode` ([rpc.zig](src/libnfsd/rpc.zig)) | Machine name at most 255 bytes, at most 16 groups | `fuzz dispatch` |
| NFS v3 arguments | `nfs.Nfs.handle` and its decoders (`decodeSattr`, `CreateHow.decode`, `decodeSetTime`) ([nfs.zig](src/libnfsd/nfs.zig)) | Handles at most 64 bytes; names any length within the record, NAMETOOLONG past 255; link targets past `PATH_MAX` NAMETOOLONG; reply buffers sized by what READ, READDIR, and READDIRPLUS ask, within the record limit | `fuzz dispatch` (no `OK` reply the rules don't give, no set-ID bit kept without `setid`, no descriptor left open, no missing nested root made) |
| File handles | `fh.Handle.decode` ([fh.zig](src/libnfsd/fh.zig)) | Exactly 64 bytes, format version 2, kernel handle at most 36 bytes; resolved only within the handle's export, on its root's file system; filesystem IDs remembered for up to 4096 file systems, past which they're worked out afresh | `fuzz dispatch` (changed and random handles, and ones forged to name files outside the export, which no reply may answer `NFS3_OK` or reveal) |
| MOUNT arguments (versions 1 to 3; MNT in version 3 alone) | `mount.Mount.handleCall`, and `byName` for MNT's and UMNT's paths ([mount.zig](src/libnfsd/mount.zig)) | Dirpaths at most 1024 bytes (MNTPATHLEN), else GARBAGE_ARGS; resolved by name, MNT refusing `..` above `/`; 256 mount records per address, 16384 in all | `fuzz dispatch` (nothing looked up for MNT or UMNT of a path no export admitting the caller may hold) |
| Portmapper v2 arguments | `portmap.Server.handleCall`, `Mapping.decode` ([portmap.zig](src/libnfsd/portmap.zig)) | SET and UNSET only from loopback, unset only by owner or superuser; at most 1024 mappings, the last 64 the superuser's; DUMP over UDP only to loopback | `fuzz dispatch` |
| `bench run`'s server facts | `bench.relay` ([root.zig](src/bench/root.zig)) | The export's `znfsd-bench.txt`, which whoever serves it writes: at most 4 KiB and 32 lines read; only `NAME VALUE` lines, NAME at most 32 of `[a-z0-9-]`, VALUE's bytes outside printable ASCII escaped (`\xNN`, `\\`) | `fuzz: bench's server lines` (in [root.zig](src/bench/root.zig)) |
| Replies to the server's calls (GETPORT, SET, UNSET) | `rpc.decodeReply` ([rpc.zig](src/libnfsd/rpc.zig)), from `portmap.Client.call` ([portmap.zig](src/libnfsd/portmap.zig)) | Fixed reply buffers; only from the address called, with the call's random XID; results one XDR word, else `BadReply` | `fuzz replies` |

Trusted, so not fuzzed: CLI arguments and export specs ([cli.zig](src/znfsd/cli.zig), [arguments.zig](src/znfsd/arguments.zig), and `exports.Client.parse`, `exports.Uids.parse`, and `exports.Options.apply` in [exports.zig](src/libnfsd/exports.zig)).

## Secrets

None: AUTH_SYS and AUTH_NONE carry only claimed IDs, and znfsd reads no config, password, or key file. Kerberos (RPCSEC_GSS) is a non-goal ([ARCHITECTURE.md](ARCHITECTURE.md) §1).
