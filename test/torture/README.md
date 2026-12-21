# znfst: protocol tests

`znfst` speaks NFS v3 and MOUNT versions 1 to 3 over TCP (and UDP to check nothing answers there) and checks a server's replies case by case, each citing the [docs/reference.md](../../docs/reference.md) line or RFC section it checks. It sits between libnfsd's unit tests, which call handlers in-process, and the kernel clients of [DEVELOPMENT.md](../../DEVELOPMENT.md#test-tiers)'s later tiers, which can't send what a client wouldn't: forged handles, names past 255 bytes, tiny READDIR counts, a byte-reversed cookie verifier, oversized or half-sent records. It needs no root, VM, or kernel client, and runs on macOS. Its design follows zsmbd's `zsmbt`.

```sh
zig build torture
zig build
zig-out/bin/znfst --server zig-out/bin/znfsd
zig-out/bin/znfst --target 192.168.213.10 \
  --profile linux --nfs-port 2049 --mount-port 20048 \
  --rw /srv/rw --ro /srv/ro
```

* `--server PATH` starts that znfsd as the user running `znfst`, which mustn't be root, as znfsd won't serve as root, bound to `127.0.0.1`, and `::1` where the host has IPv6, on two consecutive ports from one picked at random in 20000–49999 (tried again, up to four times, on a collision), with `--no-portmap`, its exports and log in `var/torture/ID/` (removed afterward unless `--keep`), and judges it as profile `znfsd`, printing its log's tail after a failure. It's ready once NULL answers on its NFS and MOUNT ports and MNT mounts its own `rw`, so no other server can stand in for it.
* `--target ADDR` tests a running server at an IPv4 address and requires `--profile`, its NFS and MOUNT ports, and `--rw`, so a result says what it was judged against. Cases needing what isn't given skip: `--v6` (the server's IPv6 address, for a second client address) and the other exports below. `--uid` and `--gid` set the credentials cases call with, which `--rw` must let write.
* Profiles: `znfsd` and `linux` (the kernel's nfsd and `rpc.mountd`). Cases of znfsd's own choices, where RFC 1813 leaves room (exact FSINFO values, ACCES for missing paths outside exports, BAD_COOKIE, export roots kept in place, who sees EXPORT and DUMP) or where Linux has no counterpart (UID lists, owners kept), skip under `linux`; where servers legitimately differ in a status, a case takes either, or each its own (a read-only export's refusals: znfsd's ACCES, Linux's ROFS).
* UID-list cases call as the `lists` export's writer (UID 4242), reader (4243), another UID (4244), and UID 0, which AUTH_SYS lets any client claim.
* `-f PATTERN` selects cases (`*` and `?`; a bare suite name matches its cases; matching none is a usage error), `--list` lists them with what each checks, `--timeout` bounds each reply (default 5 s), `--slow` also runs `record.half-sent`, which waits out the server's 30 s record timeout, and `-v` shows passing cases' calls.

Output is `PASS`, `FAIL`, or `SKIP` (with why) per case, then a summary; a failure shows the reason, what it checks, and each connection's last calls and replies. Judging znfsd (profile `znfsd`), a case failing for an open finding, listed in [known.zig](known.zig) with why while [DEVELOPMENT.md](../../DEVELOPMENT.md#findings) records it, is `XFAIL` and doesn't fail the run, so CI runs every case; one that passes is `XPASS` and does, until its entry leaves the list with the fix; `zig build test` fails if an entry names no case. The exit status is 1 on any failure, 2 on a usage error; `--version` prints the version.

Exports `--server` makes, and `--target` takes; `--server`'s are `insecure`, as `znfst` calls from unreserved ports, so a `--target` server's must take its ports too:

| Option | Export | Admits |
| --- | --- | --- |
| `--rw` | `writers=*` | both addresses |
| `--nested` | `writers=*`, `rw/outer/nested`: inside `--rw`, two levels down | both |
| `--ro` | `writers=,readers=*`: no writers, every reader, holding a regular file | both |
| `--lists` | `writers=4242,readers=4243` (znfsd only) | both |
| `--v4only` | `writers=*` | `127.0.0.1` only |
| `--hidden` | `writers=*` | neither (`192.0.2.1`) |

## Suites

| Suite | Covers |
| --- | --- |
| `rpc` | NULL for each program, NLM and NSM not served (PROG_UNAVAIL), PROG_MISMATCH, PROG_UNAVAIL, PROC_UNAVAIL, RPC_MISMATCH, AUTH_NONE as UID 65534 (GETATTR answered, LOOKUP refused where the lists don't hold it), AUTH_NONE with a body AUTH_BADCRED, AUTH_DH, RPCSEC_GSS, and unknown flavors AUTH_TOOWEAK, bad AUTH_SYS (17 groups, a 300-byte machine name), GARBAGE_ARGS |
| `record` | Multi-fragment and zero-length fragments, an empty record, 20 pipelined calls answered by XID, a 1 MiB WRITE, records past the limit announced or in fragments, a half-sent record (`--slow`) |
| `udp` | NULL over UDP answers nothing from NFS's or MOUNT's port (znfsd only) |
| `mount` | MNT of an export, a subdirectory, missing paths inside and outside, `..`, links out, in (refused, the target mounting by its own path), and dangling, a file, an export admitting neither or only one address; EXPORT and DUMP showing only the caller's; UMNT with a trailing slash; NULL, EXPORT, DUMP, UMNT, and UMNTALL in versions 1 and 2 answering as version 3's, MNT and EXPORTALL there PROC_UNAVAIL, and version 4 PROG_MISMATCH (1..3) |
| `handle` | Garbage, short, long, and old-format handles, a forged inode, another export's ID, a handle from an address the export doesn't admit, stale after REMOVE, after REMOVE and CREATE reusing the inode, and of a removed directory; handles surviving renames of the file and its directory |
| `nfs` | Each procedure's normal path and documented errors: SETATTR with a guard, LOOKUP of `.` and `..` (at the export root too), NAMETOOLONG past 255, invalid names, ACCESS, links and targets past PATH_MAX, READ past the end, WRITE's stability, verifiers and wcc, COMMIT, CREATE's three modes (EXCLUSIVE's retransmission, UNCHECKED's size, a reader's UNCHECKED refused), MKDIR, MKNOD, REMOVE, RENAME's collisions, LINK, FSSTAT, FSINFO's values, PATHCONF, the owner override (for writers, not readers), SETATTR of another owner or of a group the server's user isn't in (the OS's PERM, judged against a server not run as root) |
| `dir` | 300 entries through READDIR and READDIRPLUS in small replies, TOOSMALL, `dircount` as a hint, BAD_COOKIE, the verifier changing with the directory, a byte-reversed verifier, cookie 0, NOTDIR |
| `exports` | XDEV across exports by RENAME and LINK, a nested export's root handle and its `..`, ACCES for RENAME and RMDIR of a root or its holder and RENAME or LINK onto one, a read-only export's refusals and ACCESS; UID lists: a writer's changes, a reader's reads and refused changes, another UID's and UID 0's attributes and nothing else, ACCESS by list, new files the daemon's, and MNT for any UID |

Not covered: limits past a few connections (record budgets, mount quotas); and anything over a second server address.

## Layout

* [main.zig](main.zig): arguments, the `--server` fixture, the runner.
* [harness.zig](harness.zig): `Env` (the target), `Case`, `T` (opens connections, records failures, skips), and helpers for each program's procedures; scratch directories, made over NFS and removed afterward over a fresh connection, even after a failure.
* [client.zig](client.zig): RPC calls and replies, AUTH_SYS, record marking over TCP (reads time out with `poll`), UDP, and the programs' numbers, arguments, and results, copied from the RFCs, so a wrong constant on either side fails rather than agreeing with itself.
* [suites/](suites): one file per area, each listing its `cases` ([rpc.zig](suites/rpc.zig) holds the `rpc`, `record`, and `udp` suites).
* [selftest.zig](selftest.zig): `zig build test`'s run of the client's encoders and of every case against libnfsd served in-process (NFS and MOUNT on one port, the record timeout a second; run as root, cases needing file modes to refuse the server skip), but those [known.zig](known.zig) lists.
* [known.zig](known.zig): cases failing for open findings, with why.

`znfst` sees libnfsd only through [wire.zig](../../src/libnfsd/wire.zig), its XDR and RPC: [build.zig](../../build.zig) gives it no other module, Zig refuses imports outside a module's directory, and [ARCHITECTURE.md](../../ARCHITECTURE.md#module-dependencies)'s list, which `zig build test` checks, keeps `wire.zig` to those two files. Only the self-tests see the rest, to serve it.

A case is a function `fn (*T) !void` in a suite, listed with its name and the [docs/reference.md](../../docs/reference.md) line (as `docs/reference.md, Section, Term`) or RFC section it checks. Use `t.scratch()` for a directory of the case's own, `t.root(path)` for an export's handle, `t.nfs()`, `t.mount()`, `t.nfsAs(cred)`, and `t.mountAs(cred)` for connections (`h.lists` holds the UID-list export's credentials), `t.expectStatus` and its kin, `t.only(.znfsd)` for a znfsd choice, and `t.needModes()` where file modes must refuse the server. Cases open their own connections and share no state; a new one must fail on the code it guards.
