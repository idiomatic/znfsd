# Security

Who and what znfsd trusts, and every parser of input from outside that trust, with its bounds and fuzz target. [AGENTS.md](AGENTS.md) specifies the guards and records the accepted weaknesses as `Limit:` lines; [ARCHITECTURE.md](ARCHITECTURE.md) describes the design.

## Reporting a vulnerability

Open a private security advisory on the GitHub repository (Security, then Report a vulnerability), not a public issue.

## Trust

| Who or what | Trusted | Guarded by |
| --- | --- | --- |
| Hosts on the network | No: any host reaching the ports sends any bytes | Every parser below; [Limits on clients](AGENTS.md#limits-on-clients) (connections, calls, buffers, locks, mounts, monitored hosts); strangers, hosts no export rule covers, answered ACCES before anything is resolved; names and paths they chose escaped in `lock list` and `mount list` |
| AUTH_SYS credentials | Only as claims: an export rule trusts the hosts it admits to tell their users' IDs truly, as any NFS v3 server must | Export rules by address, squash (root by default), and maps; acting as the caller, as root, so the host's permissions apply ([Exports and access](AGENTS.md#exports-and-access)) |
| Source addresses | Over TCP, as far as the network routes them; over UDP, as far as it stops spoofing (a `Limit:` in [AGENTS.md](AGENTS.md)) | NLM `_MSG` callbacks only to hosts an export covers; portmapper SET and UNSET only from loopback |
| Hosts answering the server's calls (portmapper queries, SM_NOTIFY, NLM callbacks) | No | Replies count only from the address called, with a random XID; `_RES` and GRANTED_RES arrive as calls, parsed as below |
| Local users other than the daemon's user and root | No | The control socket (mode 0600, peers checked by user ID before a byte is read); paths opened without following links in any component, so links made in an export lead nowhere outside it; owner override only on read-write exports; `znfsd portmap`'s mappings unset only by their owner or the superuser, whose calls come from reserved ports, except on macOS, where none is (a `Limit:` in [AGENTS.md](AGENTS.md)); config edits lock a 0600 file of the daemon's user's, never a link, waiting for it at most 5 s, not a directory others can lock |
| The daemon's user and root | Yes: they administer znfsd | The control socket admits only them, and a command trusts a socket only theirs ([Daemon and commands](AGENTS.md#daemon-and-commands)) |
| CLI arguments and environment | Yes: the invoking user's, acting as themselves (znfsd is never setuid) | Strict parsing, exit status 2 on a usage error |
| The config file | Yes: its writer administers znfsd (root's, or the daemon's user's) | Parsed strictly and whole, at most 16 MiB, a bad file refused and the rules in force kept |
| The state file | Yes, as znfsd's own: written only by znfsd, but its monitored hosts' names are as clients gave them | Names escaped as `%XX` outside printable ASCII; read strictly, at most 64 MiB, any line znfsd doesn't write refusing the start |
| Mount points (Linux's `/proc/self/mountinfo`, macOS's `getfsstat`) | The kernel, yes; the names, no: a USB volume's label or a FUSE mount's directory is chosen by others | Linux's escapes undone without failing; macOS's names taken from fixed-size buffers up to their NUL |
| Embedders of libnfsd | Yes: they supply the `Io`, allocator, state-storage hooks, and adopted connections, whose AUTH_SYS is taken as given | Their peers' bytes still go through every parser below |
| The kernel and libc | Yes | |

## Parsers of untrusted input

Each one bounds-checks every read and refuses rather than traps; [xdr.zig](src/libnfsd/xdr.zig)'s `Decoder` checks each length before taking it, failing with `Truncated` or `TooLong`. Fuzz targets are tests in [fuzz.zig](src/libnfsd/fuzz.zig), save `fuzz state file` in [state.zig](src/znfsd/state.zig).

| Input | Parser | Bounds | Fuzz target |
| --- | --- | --- | --- |
| TCP record marking | `rpc.record.read`, `server.Connection.readRecord` ([rpc.zig](src/libnfsd/rpc.zig), [server.zig](src/libnfsd/server.zig)) | Records at most 1 MiB + 4 KiB (NFS, MOUNT, NLM, NSM) or 64 KiB (`znfsd portmap`); a record's buffer grows as its bytes arrive, at most doubling them; 30 s for each part; 1024 connections, 128 per address, 16 calls each; a 256 MiB buffer budget, 64 MiB per address | `fuzz record marking`, `fuzz connection` |
| UDP datagrams | `server.serveUdp`, then `server.dispatch` ([server.zig](src/libnfsd/server.zig)) | 65535 bytes, into one buffer allocated per socket, a truncated datagram dropped; one call at a time per socket | `fuzz dispatch` (dispatch over UDP; the receive loop itself isn't fuzzed) |
| RPC call headers | `rpc.decodeCall`, `OpaqueAuth.decode` ([rpc.zig](src/libnfsd/rpc.zig)) | Credentials and verifiers at most 400 bytes; another RPC version answered RPC_MISMATCH, bad credentials AUTH_BADCRED | `fuzz dispatch`, `fuzz connection` |
| AUTH_SYS credentials | `rpc.AuthSys.decode` ([rpc.zig](src/libnfsd/rpc.zig)) | Machine name at most 255 bytes, at most 16 groups | `fuzz dispatch` |
| NFS v3 arguments | `nfs.Nfs.handleCall` and its decoders (`decodeSattr`, `CreateHow.decode`, `decodeSetTime`) ([nfs.zig](src/libnfsd/nfs.zig)) | Handles at most 64 bytes; names decoded at any length within the record, NAMETOOLONG past 255; link targets past `PATH_MAX` NAMETOOLONG; reply buffers sized by what READ, READDIR, and READDIRPLUS ask, within the record limit | `fuzz dispatch` |
| File handles | `fh.Handle.decode` ([fh.zig](src/libnfsd/fh.zig)) | Exactly 64 bytes, format version 2, kernel handle at most 36 bytes; resolved only within the handle's export | `fuzz dispatch` (handles from replies, some with bytes changed; random bytes; and handles forged to name files outside the export, with their inode, generation, and Linux kernel handle, which no reply may answer `NFS3_OK` or reveal) |
| MOUNT v3 arguments | `mount.Mount.handleCall` ([mount.zig](src/libnfsd/mount.zig)) | Dirpaths at most 1024 bytes (MNTPATHLEN), else GARBAGE_ARGS; 256 mount records per address, 16384 in all | `fuzz dispatch` |
| NLM v4 arguments, `_RES`, and GRANTED_RES | `nlm.Nlm.handleCall`, `LockArgs.decode` ([nlm.zig](src/libnfsd/nlm.zig)) | Names at most 1024 bytes, netobjs 1024; lock, blocked-request, and monitored-host limits | `fuzz dispatch` (the `_MSG` procedures share their synchronous twins' decoders and are skipped themselves, as their callbacks wait on the caller's portmapper) |
| NSM arguments | `nsm.Nsm.handleCall` ([nsm.zig](src/libnfsd/nsm.zig)) | Names at most 1024 bytes; SM_MON refused, as statd is built in | `fuzz dispatch` |
| Portmapper v2 arguments | `portmap.Server.handleCall`, `Mapping.decode` ([portmap.zig](src/libnfsd/portmap.zig)) | SET and UNSET only from loopback, each mapping the superuser's (from a reserved source port, except on macOS, where any user binds one) or `unknown`'s, unset only by its owner or the superuser; at most 1024 mappings, the last 64 the superuser's; DUMP over UDP only to loopback | `fuzz dispatch` |
| Replies to the server's calls (GETPORT, SET, UNSET, SM_NOTIFY) | `rpc.decodeReply` ([rpc.zig](src/libnfsd/rpc.zig)), from `portmap.Client.call` and `callback.Caller.call` ([portmap.zig](src/libnfsd/portmap.zig), [callback.zig](src/libnfsd/callback.zig)) | Fixed reply buffers; only from the address called and with the call's random XID; a port past 65535 is no port | `fuzz replies` |
| Mount points on Linux | `sys.unescapeMountPoint`, from `sys.mountPoints` ([sys.zig](src/libnfsd/sys.zig)) | Output no longer than input; the whole table read, as the kernel bounds it, at most once a second (when a handle names a file system not yet known), but only the export roots and the mount points beneath them kept, as many as there are; IDs remembered for up to 4096 file systems, past which they're worked out afresh; `sys.mountedDevices` reads only the kernel's device numbers, which precede the names | `fuzz mount points` |
| The state file's monitored hosts | `State.parse`, `decode`, and `render` ([state.zig](src/znfsd/state.zig)) | At most 64 MiB; names at most 1024 bytes; strict, refusing the start on any line znfsd doesn't write | `fuzz state file` (any hosts round-trip; any text is read or refused) |

Trusted, so not fuzzed: the config file ([config.zig](src/znfsd/config.zig) `parse`), the control socket's requests and replies ([control.zig](src/znfsd/control.zig) `answer` and `readPart`: at most 4096 words of at most 16 MiB each, 5 s each way, read only from the daemon's user or root), and CLI arguments and ephemeral specs ([cli.zig](src/znfsd/cli.zig), [ephemeral.zig](src/znfsd/ephemeral.zig), and `exports.Client.parse` and `exports.Ids.parse` in [exports.zig](src/libnfsd/exports.zig)).

A new parser of untrusted input gets a fuzz target and a row here. [DEVELOPMENT.md](DEVELOPMENT.md#fuzzing) says how to run the targets.
