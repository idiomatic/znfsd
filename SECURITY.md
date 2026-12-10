# Security

Who and what znfsd trusts, every parser of input from outside that trust, with its bounds and fuzz target, and the secrets it holds. [docs/reference.md](docs/reference.md) specifies the guards and records the accepted weaknesses as `Limit:` lines; [ARCHITECTURE.md](ARCHITECTURE.md) describes the design.

## Reporting a vulnerability

Open a private security advisory on the GitHub repository (Security, then Report a vulnerability), not a public issue.

## Trust

| Who or what | Trusted | Guarded by |
| --- | --- | --- |
| Hosts on the network | No: any host reaching the ports sends any bytes | Every parser below; [Resource limits](docs/reference.md#resource-limits) (connections, calls, buffers, mount records); strangers, hosts no export rule covers, answered ACCES before anything is resolved; a handle's export's rule checked before it's resolved, and a nested export's root reached only under its own rule |
| AUTH_SYS credentials, and AUTH_NONE calls | Only as claims: a rule's UID lists trust the hosts it admits to tell their users' UIDs truly, as any NFS v3 server must; an admitted host's root can claim any UID, as can any process there under an `insecure` rule or on a macOS client, and an AUTH_NONE call is UID 65534 | Export rules by address and, unless `insecure`, a reserved source port (below 1024), which on Linux only root binds, first; then `writers` and `readers` by UID for each procedure's class; every access the daemon's own, never a caller's, so no claim reaches past the daemon's user's permissions; set-ID bits cleared from modes clients set unless a rule gives `setid`; on Linux, a granted `CAP_DAC_READ_SEARCH` effective only around `open_by_handle_at`, in its thread, so it reads nothing past modes ([Identity and access](docs/reference.md#identity-and-access)) |
| Source addresses | Over TCP, as far as the network routes them; over UDP, as far as it stops spoofing (a `Limit:` in [docs/reference.md](docs/reference.md)) | NFS and MOUNT over TCP alone, so their large replies can't be aimed at a forged source; mount records and limits keyed by address; portmapper SET and UNSET only from loopback, and its UDP DUMP only to loopback |
| Hosts answering the server's calls (portmapper queries and registrations) | No | Replies count only from the address called, with a random XID |
| Local users other than the daemon's user and root | No | Exports reached over loopback only by rules naming it (`*` leaves it out), and then, unless `insecure`, only from reserved ports, which on Linux they can't bind (on macOS they can, a `Limit:`); nothing of znfsd's on disk for them to reach (no config, state, lock, or socket file); paths opened without following links in any component, so links made in an export lead nowhere outside it; owner override only for writers, on files the daemon owns, its mode changes, and SETATTR's, made through the file itself, not its name, so swapping names can't carry them to another file; `znfsd portmap`'s mappings unset only by their owner or the superuser, whose calls come from reserved ports, except on macOS, where none is; `serve`'s registrations, when started as its user, are `unknown`'s, so any local user can take or undo them (`Limit:` lines in [docs/reference.md](docs/reference.md)); started as root, it registers from a reserved port (before dropping root, with `--run-as`), so on Linux they're the superuser's |
| The daemon's user and root | Yes: they administer znfsd | With `--run-as`, root binds and registers, then takes USER's IDs and groups for good, checked, keeping no capability, before any request is read, so its files are only ever its user's; without it, `serve` serves as whoever started it, and never as root: started as root without `--run-as`, given a UID 0 USER, or started as another user keeping a real or saved UID of 0 or, on Linux, a capability but `CAP_DAC_READ_SEARCH`, it exits 2 before binding anything ([serve](docs/reference.md#serve)); `znfsd portmap` drops root once bound, for `nobody` without `--run-as`, and refuses a UID 0 USER |
| CLI arguments and environment | Yes: the invoking user's, acting as themselves (znfsd is never setuid); exports come only from here | Strict parsing, the export table checked whole, exit status 2 on a usage error or a bad value, such as a user name no user has |
| Embedders of libnfsd | Yes: they supply the `Io`, allocator, export table, and adopted connections, whose AUTH_SYS is taken as given | Their peers' bytes still go through every parser below |
| The kernel and libc, and the user database (`getpwnam`, `getpwuid`: Directory Services, NSS, `/etc/passwd`) | Yes: administered by root | Names looked up once, at start, never while serving |

## Parsers of untrusted input

Each one bounds-checks every read and refuses rather than traps; [xdr.zig](src/libnfsd/xdr.zig)'s `Decoder` checks each length before taking it, failing with `Truncated` or `TooLong`. Fuzz targets are tests in [fuzz.zig](src/libnfsd/fuzz.zig).

| Input | Parser | Bounds | Fuzz target |
| --- | --- | --- | --- |
| TCP record marking | `rpc.record.read`, `server.Connection.readRecord` ([rpc.zig](src/libnfsd/rpc.zig), [server.zig](src/libnfsd/server.zig)) | Records at most 1 MiB + 4 KiB (NFS, MOUNT) or 64 KiB (`znfsd portmap`); a record's buffer grows as its bytes arrive, at most doubling them; 30 s for each part; 1024 connections, 128 per address, 16 calls each; a 256 MiB buffer budget, 64 MiB per address | `fuzz record marking`, `fuzz connection` |
| UDP datagrams (`znfsd portmap`'s, and an embedder's) | `server.serveUdp`, then `server.dispatch` ([server.zig](src/libnfsd/server.zig)) | 65535 bytes, into one buffer allocated per socket, a truncated datagram dropped; one call at a time per socket | `fuzz dispatch` (dispatch over UDP; the receive loop itself isn't fuzzed) |
| RPC call headers | `rpc.decodeCall`, `OpaqueAuth.decode` ([rpc.zig](src/libnfsd/rpc.zig)); NFS's flavors in `nfs.Nfs.handle` ([nfs.zig](src/libnfsd/nfs.zig)) | Credentials and verifiers at most 400 bytes; another RPC version answered RPC_MISMATCH, bad credentials AUTH_BADCRED; NFS takes AUTH_SYS, and AUTH_NONE with an empty body (else AUTH_BADCRED) as UID 65534, other flavors AUTH_TOOWEAK | `fuzz dispatch`, `fuzz connection` |
| AUTH_SYS credentials | `rpc.AuthSys.decode` ([rpc.zig](src/libnfsd/rpc.zig)) | Machine name at most 255 bytes, at most 16 groups | `fuzz dispatch` |
| NFS v3 arguments | `nfs.Nfs.handle` and its decoders (`decodeSattr`, `CreateHow.decode`, `decodeSetTime`) ([nfs.zig](src/libnfsd/nfs.zig)) | Handles at most 64 bytes; names decoded at any length within the record, NAMETOOLONG past 255; link targets past `PATH_MAX` NAMETOOLONG; reply buffers sized by what READ, READDIR, and READDIRPLUS ask, within the record limit | `fuzz dispatch` |
| File handles | `fh.Handle.decode` ([fh.zig](src/libnfsd/fh.zig)) | Exactly 64 bytes, format version 2, kernel handle at most 36 bytes; resolved only within the handle's export, on the file system its root is on; filesystem IDs remembered for up to 4096 file systems, past which they're worked out afresh | `fuzz dispatch` (handles from replies, some with bytes changed; random bytes; and handles forged to name files outside the export, with their inode, generation, and Linux kernel handle, which no reply may answer `NFS3_OK` or reveal) |
| MOUNT v3 arguments | `mount.Mount.handleCall` ([mount.zig](src/libnfsd/mount.zig)) | Dirpaths at most 1024 bytes (MNTPATHLEN), else GARBAGE_ARGS; 256 mount records per address, 16384 in all | `fuzz dispatch` |
| Portmapper v2 arguments | `portmap.Server.handleCall`, `Mapping.decode` ([portmap.zig](src/libnfsd/portmap.zig)) | SET and UNSET only from loopback, each mapping the superuser's (from a reserved source port, except on macOS, where any user binds one) or `unknown`'s, unset only by its owner or the superuser; at most 1024 mappings, the last 64 the superuser's; DUMP over UDP only to loopback | `fuzz dispatch` |
| Replies to the server's calls (GETPORT, SET, UNSET) | `rpc.decodeReply` ([rpc.zig](src/libnfsd/rpc.zig)), from `portmap.Client.call` ([portmap.zig](src/libnfsd/portmap.zig)) | Fixed reply buffers; only from the address called and with the call's random XID; results read as one XDR word, else `BadReply` | `fuzz replies` |

Trusted, so not fuzzed: CLI arguments and export specs ([cli.zig](src/znfsd/cli.zig), [arguments.zig](src/znfsd/arguments.zig), and `exports.Client.parse`, `exports.Uids.parse`, and `exports.Options.apply` in [exports.zig](src/libnfsd/exports.zig)).

A new parser of untrusted input gets a fuzz target and a row here. [DEVELOPMENT.md](DEVELOPMENT.md#fuzzing) says how to run the targets.

## Secrets

znfsd holds none: AUTH_SYS and AUTH_NONE carry no password or key, only claimed IDs ([Trust](#trust)), and znfsd stores nothing, reading no config, password, or key file. Kerberos (RPCSEC_GSS), which would bring keys, is a non-goal ([ARCHITECTURE.md](ARCHITECTURE.md) §1).
