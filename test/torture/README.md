# znfst: protocol tests

`znfst` speaks NFS v3 and MOUNT v1–3 over TCP (and UDP, to check nothing answers) and checks a server's replies case by case, each citing its [docs/reference.md](../../docs/reference.md) line or RFC section. Unlike [kernel clients](../../DEVELOPMENT.md#test-tiers), it sends what no client would: forged handles, long names, tiny READDIR counts, reversed verifiers, bad records. It needs no root, VM, or kernel client. Its design follows zsmbd's `zsmbt`.

```sh
zig build torture
zig build
zig-out/bin/znfst --server zig-out/bin/znfsd
zig-out/bin/znfst --target 192.168.213.10 \
  --profile linux --nfs-port 2049 --mount-port 20048 \
  --rw /srv/rw --ro /srv/ro
```

`znfst --help` gives every option.

* **`--server PATH`:** starts that znfsd as the (non-root) caller, `--no-portmap`, on `127.0.0.1` (and `::1` if present), at two consecutive ports from a random one in 20000–49999 (up to four retries), exports and log in `var/torture/ID/` (`--keep` keeps them).
* **Ready:** once MNT mounts its own `rw`; judged as profile `znfsd`, its log's tail printed after a failure.
* **`--target ADDR`:** tests a running server at an IPv4 address, requiring `--profile`, both ports, and `--rw`; cases needing `--v6` (a second client address) or other exports skip without them. `--uid` and `--gid` set credentials `--rw` must let write.
* **Profiles:** `znfsd`, and `linux` (nfsd and `rpc.mountd`), which skips znfsd's own choices (`t.only`: FSINFO values, ACCES outside exports, BAD_COOKIE, roots kept, EXPORT and DUMP visibility, UID lists, owners).
* **Differences:** where servers differ, cases take either status, or each its own (read-only: ACCES or ROFS).
* **UID lists:** cases call as the `lists` export's writer (UID 4242), reader (4243), another (4244), and UID 0.
* **Options:** `-f PATTERN` (`*`, `?`, or a suite name; matching none is a usage error), `--list`, `--timeout` per reply (5 s), `--slow` adding `record.half-sent` (waits out the 30 s record timeout), and `-v`.
* **Output:** `PASS`, `FAIL` (with the reason and each connection's last calls), or `SKIP` (with why) per case, then a summary; exit 0, 1 on a failure, 2 on a usage error.
* **Known failures:** for profile `znfsd`, a case [known.zig](known.zig) lists for an open [finding](../../DEVELOPMENT.md#findings) is `XFAIL`, not failing the run, or `XPASS`, failing it until removed; `zig build test` fails if an entry names no case.

Exports `--server` makes and `--target` takes, all accepting unreserved ports:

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
| `rpc` | NULL per program; NLM and NSM PROG_UNAVAIL; PROG_MISMATCH, PROG_UNAVAIL, PROC_UNAVAIL, RPC_MISMATCH; AUTH_NONE as UID 65534 (GETATTR answered, LOOKUP refused where lists lack it), with a body AUTH_BADCRED; AUTH_DH, RPCSEC_GSS, and unknown flavors AUTH_TOOWEAK; bad AUTH_SYS (17 groups, a 300-byte machine name); GARBAGE_ARGS |
| `record` | multi-fragment and zero-length fragments, an empty record, 20 pipelined calls answered by XID, a 1 MiB WRITE, records past the limit announced or in fragments, a half-sent record (`--slow`) |
| `udp` | NULL over UDP answers nothing from NFS's or MOUNT's port (znfsd only) |
| `mount` | MNT of an export, a subdirectory, missing paths inside and outside, `..`, links out, in (refused; the target mounts by its own path), and dangling, a file, an export admitting neither or one address; EXPORT and DUMP showing only the caller's; UMNT with a trailing slash; versions 1 and 2's NULL, EXPORT, DUMP, UMNT, and UMNTALL as version 3's, MNT and EXPORTALL PROC_UNAVAIL; version 4 PROG_MISMATCH (1..3) |
| `handle` | garbage, short, long, and old-format handles, a forged inode, another export's ID, an unadmitted address's handle, stale after REMOVE, after REMOVE and CREATE reusing the inode, and of a removed directory; handles surviving renames of the file and its directory |
| `nfs` | each procedure's normal path and errors: SETATTR's guard, LOOKUP of `.` and `..` (at the root too), NAMETOOLONG past 255, invalid names, ACCESS, links and targets past PATH_MAX, READ past the end, WRITE's stability, verifiers, and wcc, COMMIT, CREATE's modes (EXCLUSIVE's retransmission, UNCHECKED's size, a reader's UNCHECKED refused), MKDIR, MKNOD, REMOVE, RENAME's collisions, LINK, FSSTAT, FSINFO, PATHCONF, the owner override (writers, not readers), SETATTR to another owner or a group the server's user lacks (PERM, against a non-root server) |
| `dir` | 300 entries through READDIR and READDIRPLUS in small replies, TOOSMALL, `dircount` as a hint, BAD_COOKIE, the verifier changing with the directory, a byte-reversed verifier, cookie 0, NOTDIR |
| `exports` | XDEV across exports by RENAME and LINK, a nested root's handle and its `..`, ACCES for RENAME and RMDIR of a root or its holder and RENAME or LINK onto one, a read-only export's refusals and ACCESS; UID lists: a writer's changes, a reader's reads and refused changes, another UID's and UID 0's attributes only, ACCESS by list, new files the daemon's, MNT for any UID |

Not covered: limits past a few connections (record budgets, mount quotas), and anything over a second server address.

## Layout

* **[main.zig](main.zig):** arguments, the `--server` fixture, the runner.
* **[harness.zig](harness.zig):** `Env` (the target), `Case`, `T`, procedure helpers, and scratch directories, removed even after a failure.
* **[client.zig](client.zig):** RPC, record marking, UDP, and constants copied from the RFCs, so a wrong one on either side fails.
* **[suites/](suites):** one file per area, each listing its `cases` ([rpc.zig](suites/rpc.zig) holds `rpc`, `record`, and `udp`).
* **[selftest.zig](selftest.zig):** `zig build test` runs every case but known ones against libnfsd in-process (one port, a 1 s record timeout; as root, `t.needModes()` cases skip).
* **[known.zig](known.zig):** cases failing for open findings, with why.
* **Isolation:** `znfst` sees libnfsd only through [wire.zig](../../src/libnfsd/wire.zig) (XDR and RPC), as [build.zig](../../build.zig) and [ARCHITECTURE.md](../../ARCHITECTURE.md#module-dependencies)'s checked list enforce; only the self-tests see the rest.
* **Writing a case:** a `fn (*T) !void` with its name and citation (`docs/reference.md, Section, Term`, or RFC), with `t.scratch()`, `t.root(path)`, `t.nfs()`, `t.mount()`, `t.nfsAs(cred)`, `t.mountAs(cred)`, `h.lists`'s credentials, `t.expectStatus`, `t.only(.znfsd)`, and `t.needModes()`.
* **Independence:** cases share no state; a new one must fail on the code it guards.
