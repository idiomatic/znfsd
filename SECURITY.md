# Security

Who and what znfsd trusts, and every parser of input from outside that trust, with its bounds and fuzz target. [AGENTS.md](AGENTS.md) specifies the guards and records the accepted weaknesses as `Limit:` lines; [ARCHITECTURE.md](ARCHITECTURE.md) describes the design.

## Reporting a vulnerability

Open a private security advisory on the GitHub repository (Security, then Report a vulnerability), not a public issue.

## Trust

| Who or what | Trusted | Guarded by |
| --- | --- | --- |
| Hosts on the network | No: any host reaching the ports sends any bytes | Every parser below; [Limits on clients](AGENTS.md#limits-on-clients) (connections, calls, buffers, mount records); strangers, hosts no export rule covers, answered ACCES before anything is resolved |
| AUTH_SYS credentials, and AUTH_NONE calls | Only as claims: a rule's UID lists trust the hosts it admits to tell their users' UIDs truly, as any NFS v3 server must; an admitted host can claim any UID, and an AUTH_NONE call is UID 65534 | Export rules by address first; then `writers` and `readers` by UID for each procedure's class; every access the daemon's own, never a caller's, so no claim reaches past the daemon's user's permissions (all of root's, for a `serve` run as root, a `Limit:` in [AGENTS.md](AGENTS.md)) ([Identity and access](AGENTS.md#identity-and-access)) |
| Source addresses | Over TCP, as far as the network routes them; over UDP, as far as it stops spoofing (a `Limit:` in [AGENTS.md](AGENTS.md)) | Mount records and limits keyed by address; portmapper SET and UNSET only from loopback |
| Hosts answering the server's calls (portmapper queries and registrations) | No | Replies count only from the address called, with a random XID |
| Local users other than the daemon's user and root | No | Nothing of znfsd's on disk for them to reach (no config, state, lock, or socket file); paths opened without following links in any component, so links made in an export lead nowhere outside it; owner override only for writers, on files the daemon owns; `znfsd portmap`'s mappings unset only by their owner or the superuser, whose calls come from reserved ports, except on macOS, where none is; `serve`'s registrations, when started as its user, are `unknown`'s, so any local user can take or undo them (`Limit:` lines in [AGENTS.md](AGENTS.md)); started as root, it registers from a reserved port (before dropping root, with `--run-as`), so on Linux they're the superuser's |
| The daemon's user and root | Yes: they administer znfsd | With `--run-as`, root binds and registers, then takes USER's IDs and groups for good, checked, keeping no capability, before any request is read, so its files are only ever its user's; without it, `serve` serves as whoever started it, root included, as root chooses ([Identity and access](AGENTS.md#identity-and-access)) |
| CLI arguments and environment | Yes: the invoking user's, acting as themselves (znfsd is never setuid); exports and groups come only from here | Strict parsing, the export table checked whole, exit status 2 on a usage error or a user name no user has |
| Mount points (Linux's `/proc/self/mountinfo`, macOS's `getfsstat`) | The kernel, yes; the names, no: a USB volume's label or a FUSE mount's directory is chosen by others | Linux's escapes undone without failing; macOS's names taken from fixed-size buffers up to their NUL |
| Embedders of libnfsd | Yes: they supply the `Io`, allocator, export table, and adopted connections, whose AUTH_SYS is taken as given | Their peers' bytes still go through every parser below |
| The kernel and libc, and the user database (`getpwnam`, `getpwuid`: Directory Services, NSS, `/etc/passwd`) | Yes: administered by root | Names looked up once, at start, never while serving |

## Parsers of untrusted input

Each one bounds-checks every read and refuses rather than traps; [xdr.zig](src/libnfsd/xdr.zig)'s `Decoder` checks each length before taking it, failing with `Truncated` or `TooLong`. Fuzz targets are tests in [fuzz.zig](src/libnfsd/fuzz.zig).

| Input | Parser | Bounds | Fuzz target |
| --- | --- | --- | --- |
| TCP record marking | `rpc.record.read`, `server.Connection.readRecord` ([rpc.zig](src/libnfsd/rpc.zig), [server.zig](src/libnfsd/server.zig)) | Records at most 1 MiB + 4 KiB (NFS, MOUNT) or 64 KiB (`znfsd portmap`); a record's buffer grows as its bytes arrive, at most doubling them; 30 s for each part; 1024 connections, 128 per address, 16 calls each; a 256 MiB buffer budget, 64 MiB per address | `fuzz record marking`, `fuzz connection` |
| UDP datagrams | `server.serveUdp`, then `server.dispatch` ([server.zig](src/libnfsd/server.zig)) | 65535 bytes, into one buffer allocated per socket, a truncated datagram dropped; one call at a time per socket | `fuzz dispatch` (dispatch over UDP; the receive loop itself isn't fuzzed) |
| RPC call headers | `rpc.decodeCall`, `OpaqueAuth.decode` ([rpc.zig](src/libnfsd/rpc.zig)); NFS's flavors in `nfs.Nfs.handle` ([nfs.zig](src/libnfsd/nfs.zig)) | Credentials and verifiers at most 400 bytes; another RPC version answered RPC_MISMATCH, bad credentials AUTH_BADCRED; NFS takes AUTH_SYS, and AUTH_NONE with an empty body (else AUTH_BADCRED) as UID 65534, other flavors AUTH_TOOWEAK | `fuzz dispatch`, `fuzz connection` |
| AUTH_SYS credentials | `rpc.AuthSys.decode` ([rpc.zig](src/libnfsd/rpc.zig)) | Machine name at most 255 bytes, at most 16 groups | `fuzz dispatch` |
| NFS v3 arguments | `nfs.Nfs.handle` and its decoders (`decodeSattr`, `CreateHow.decode`, `decodeSetTime`) ([nfs.zig](src/libnfsd/nfs.zig)) | Handles at most 64 bytes; names decoded at any length within the record, NAMETOOLONG past 255; link targets past `PATH_MAX` NAMETOOLONG; reply buffers sized by what READ, READDIR, and READDIRPLUS ask, within the record limit | `fuzz dispatch` |
| File handles | `fh.Handle.decode` ([fh.zig](src/libnfsd/fh.zig)) | Exactly 64 bytes, format version 2, kernel handle at most 36 bytes; resolved only within the handle's export | `fuzz dispatch` (handles from replies, some with bytes changed; random bytes; and handles forged to name files outside the export, with their inode, generation, and Linux kernel handle, which no reply may answer `NFS3_OK` or reveal) |
| MOUNT v1 to v3 arguments | `mount.Mount.handleCall` ([mount.zig](src/libnfsd/mount.zig)) | Dirpaths at most 1024 bytes (MNTPATHLEN), else GARBAGE_ARGS; 256 mount records per address, 16384 in all | `fuzz dispatch` |
| Portmapper v2 arguments | `portmap.Server.handleCall`, `Mapping.decode` ([portmap.zig](src/libnfsd/portmap.zig)) | SET and UNSET only from loopback, each mapping the superuser's (from a reserved source port, except on macOS, where any user binds one) or `unknown`'s, unset only by its owner or the superuser; at most 1024 mappings, the last 64 the superuser's; DUMP over UDP only to loopback | `fuzz dispatch` |
| Replies to the server's calls (GETPORT, SET, UNSET) | `rpc.decodeReply` ([rpc.zig](src/libnfsd/rpc.zig)), from `portmap.Client.call` ([portmap.zig](src/libnfsd/portmap.zig)) | Fixed reply buffers; only from the address called and with the call's random XID; results read as one XDR word, else `BadReply` | `fuzz replies` |
| Mount points on Linux | `sys.unescapeMountPoint`, from `sys.mountPoints` ([sys.zig](src/libnfsd/sys.zig)) | Output no longer than input; the whole table read, as the kernel bounds it, at most once a second (when a handle names a file system not yet known), but only the export roots and the mount points beneath them kept, as many as there are; IDs remembered for up to 4096 file systems, past which they're worked out afresh; `sys.mountedDevices` reads only the kernel's device numbers, which precede the names | `fuzz mount points` |

Trusted, so not fuzzed: CLI arguments and export specs ([cli.zig](src/znfsd/cli.zig), [arguments.zig](src/znfsd/arguments.zig), and `exports.Client.parse`, `exports.Uids.parse`, and `exports.Options.apply` in [exports.zig](src/libnfsd/exports.zig)).

A new parser of untrusted input gets a fuzz target and a row here. [DEVELOPMENT.md](DEVELOPMENT.md#fuzzing) says how to run the targets.
