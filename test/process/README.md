# Process tests

[process.zig](process.zig) runs the built `znfsd` as processes of its own, unprivileged, and checks what only a real `serve` shows: its signals, its starts and stops, its UID lists as a client sees them, and its descriptor limit; its root cases, only in a throwaway Linux container, check what needs root and a portmapper on port 111. Each test names the [docs/reference.md](../../docs/reference.md) line it checks, as `docs/reference.md, Section, Term`. `zig build test` runs them; `zig build process` runs them alone.

```sh
# these tests only
zig build process
# one of them
zig build process -Dtest-filter=SIGHUP
# zig-out/bin/process-test
zig build process-build
```

| Test | Checks |
| --- | --- |
| SIGHUP is ignored | SIGHUP leaves the daemon serving |
| SIGINT and SIGTERM | each ends `serve` with exit 0, three starts each |
| SIGINT ignored | `serve` started with SIGINT ignored keeps serving after it, and SIGTERM ends it with exit 0 |
| UID lists | with `writers=W,readers=R`: W gets every ACCESS bit asked, creates, writes, commits, and reads; R gets READ and LOOKUP, reads, and is refused WRITE, COMMIT, and CREATE with ACCES; another UID mounts and gets GETATTR, no ACCESS bits, and ACCES for LOOKUP and CREATE; with `writers=,readers=*`, every UID reads and none writes; refused calls change nothing on disk |
| the owner override | a writer sets a file it made to mode 0444 and still writes, commits, and reads it; SETATTR of another owner, or of a group the daemon isn't in (3999999999), answers the OS's PERM; a reader's WRITE and SETATTR answer ACCES |
| reserved ports and loopback | an export to `127.0.0.1` without `insecure` refuses MNT from the tests' unreserved ports with ACCES, one with it mounts, and one to `*` with it refuses loopback |
| the host's own addresses | `serve` bound to the address the host routes from (Linux only: macOS's `--bind` takes no link-local scope, and its LAN address could raise a firewall dialog), with lists sharing nothing: MNT of an export to `*` answers ACCES, and of one naming that address OK |
| `writers=*` and UID 0 | `writers=*` lets any UID, 0 included, create; `readers=0` lets UID 0 look up but not create, and no other UID look up |
| the write verifier | UNSTABLE WRITE and COMMIT carry one verifier through a run, and another after a restart, where the earlier run's root handle still works |
| a bad export | a missing path, `rw`, and `writers=1+znfsd-no-such-user` each exit 2, naming the argument, without the synopsis, the last naming the user no one is |
| the defaults | with no options, the daemon's own UID gets every ACCESS bit, reads, creates, writes, and commits; UIDs 1001 to 1003 and 0 get no ACCESS bits and ACCES for LOOKUP and CREATE; the log shows `writers UID` and `readers none` |
| a user name | `writers=nobody` lets `nobody`'s UID create, as the daemon's own UID, no longer the default, can't look up; the log shows `writers UID (nobody)` |
| empty lists | `writers=,readers=` admits no UID, the daemon's own and 0 included, to LOOKUP or CREATE, though GETATTR answers; the log shows `writers none; readers none` |
| `portmap` | `znfsd portmap`, on a spare port, keeps serving after SIGHUP, and SIGINT and SIGTERM end it with exit 0; started with SIGINT ignored, it keeps serving after SIGINT, and SIGTERM ends it |
| the connection cap | with `RLIMIT_NOFILE` 64, exactly 32 connections are served, the rest closed, and serving resumes once they close |
| accepting backs off | with `RLIMIT_NOFILE` 8, descriptors run out before the cap; queued connections then neither burn CPU (Linux) nor are all reset at once (macOS, where each failed `accept` resets one), and serving resumes once they close |
| no portmapper | `serve` without `--no-portmap` warns that no portmapper answers, naming `rpcbind`, `znfsd portmap`, and `--no-portmap`, serves a MNT, and stops with exit 0; Linux only, and only where nothing answers at `127.0.0.1:111` |
| a taken port | `serve` whose NFS port is taken for TCP exits 1, logging `nfs: 127.0.0.1:PORT is in use`; `portmap` on a port taken for UDP (by a socket answering nothing, so its probe finds no portmapper) exits 1, naming it the same way |
| no exports | `serve` with none starts, refuses MNT of its share and of `/`, and logs that it exports nothing |
| AUTH_NONE | an AUTH_NONE caller gets GETATTR and ACCES for LOOKUP where the lists hold 1001 and 1002, and creates where `writers=65534` |
| root: `serve` refuses root | `serve` started as root without `--run-as`, and with `--run-as root`, exits 2, its log only the refusal (to run as the exports' owner or give `--run-as`; `--run-as root: that user is root`), so no rule was logged nor port bound |
| root: root kept otherwise | `serve` started as `nobody` with a real UID of 0, or with ambient `CAP_CHOWN` (alone, and beside `CAP_DAC_READ_SEARCH`), exits 2, its log only the refusal; with ambient `CAP_DAC_READ_SEARCH` alone it serves, that its only permitted capability, effective in no thread (`/proc/PID/task/*/status`) |
| root: `serve --run-as` | `serve --run-as nobody`, started as root, registers with `znfsd portmap` on port 111, then answers only as `nobody` (`/proc/PID/task/*/status`: every thread's UIDs and GIDs, no group 0, no permitted or effective capability); `nobody`, the default writer, creates a file it owns, UID 0 can't; an UNSET of NFS from an unreserved loopback port answers false, as the registrations are the superuser's, and GETPORT still finds it; SIGTERM unregisters both programs |
| root: `--run-as` a GID-0 user | `serve --run-as sync` (UID 5, GID 0; skipped where `sync` is missing or otherwise) starts, every thread's UIDs 5 and GIDs 0, with no permitted or effective capability, and `sync`, the default writer, creates a file |
| root: registration | `serve` (as `nobody`) registers NFS and MOUNT with `znfsd portmap` on port 111 at its ports, and neither NLM nor NSM, and unregisters both as SIGTERM stops it |
| root: `portmap` refuses root kept | `portmap` started as `nobody` with a real UID of 0 exits 2, its log only the refusal |
| root: `portmap` drops root | `portmap --run-as nobody`, and `portmap` as root without `--run-as`, on port 111 run as `nobody` (`/proc/PID/task/*/status`: every thread's UIDs and GIDs, no group 0, no permitted or effective capability) and still answers GETPORT |

## How it runs

* **Isolation:** each daemon gets loopback ports the OS reports free for TCP and UDP (never the fixed ones), `--no-portmap`, and a directory of its own to export, to `127.0.0.1` with `insecure`, as the tests call from unreserved ports, under `/tmp/znfsd-` and 12 hex digits; a start that loses a port to another process retries with others, so test binaries can run at once
* **Callers:** AUTH_SYS UIDs 1001 (writer), 1002 (reader), and 1003 (neither), which need not exist, as `serve` checks them only against its lists; and the daemon's own UID (the tests', or `nobody`'s as root), the default writer
* **As root:** where the tests run as root (Linux containers), each `serve` but the root cases' runs as `nobody`, so it's unprivileged as elsewhere (`setgroups`, `setgid`, and `setuid` between `fork` and `exec`), exporting a directory of mode 0777, the default writer `nobody`'s UID; as root elsewhere, the tests skip
* **Never:** the Mac's fixed NFS ports, its `rpcbind`, or any portmapper: the no-portmapper test skips on macOS, whose `rpcbind` starts on demand, and wherever one answers
* **Root cases** (named `root: ...`): only on Linux, as root, with `ZNFSD_PROCESS_ROOT=1`, and while nothing answers at `127.0.0.1:111`; otherwise they skip, saying why only when `ZNFSD_PROCESS_ROOT=1` is set, as `zig build` shows a passing test's output as a failed command's. Set it only where root touches nothing shared: CI's containers and the command below, never the Mac. Those needing a portmapper start `znfsd portmap` on `127.0.0.1:111` and stop it
* **Spawning:** by `fork` and `execve`, as `std.process.spawn` can't lower a child's `RLIMIT_NOFILE`, which znfsd raises to its hard limit, nor change its user; the child's SIGINT, SIGTERM, and SIGHUP are reset to their defaults (SIGINT ignored instead where a test asks) and unblocked, as a shell running the tests in the background ignores SIGINT, and `nohup` SIGHUP, which znfsd would inherit
* **Cleanup:** every daemon is stopped, or killed, and reaped before its test returns; on Linux, one whose test process dies is killed with it (`PR_SET_PDEATHSIG`); on macOS, which has nothing like it, a test process killed mid-test leaves its daemon running
* **Client:** [znfst's](../torture/README.md) [harness.zig](../torture/harness.zig) and [client.zig](../torture/client.zig), which see libnfsd only through [wire.zig](../../src/libnfsd/wire.zig); a failed call's reason is printed as its test ends
* **In a Linux container:** as [DEVELOPMENT.md](../../DEVELOPMENT.md#linux-containers-on-a-mac) says, with `ZNFSD` naming the znfsd to run in place of the one [build.zig](../../build.zig) built

## Unchecked

* **ACCESS limited by the daemon's own access:** a reader's or writer's bits on a file the daemon itself may not read or write, which needs a file of another user's
