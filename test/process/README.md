# Process tests

[process.zig](process.zig) runs the built `znfsd` as unprivileged processes and checks what only a real `serve` shows: signals, starts and stops, UID lists as a client sees them, and the descriptor limit; its root cases, only in a throwaway Linux container, need root and a portmapper on port 111. Each test cites its line as `docs/reference.md, Section, Term`. `zig build test` runs them.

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
| SIGHUP is ignored | the daemon keeps serving |
| SIGINT and SIGTERM | each ends `serve` with exit 0, three starts each |
| SIGINT ignored | SIGINT leaves it serving; SIGTERM ends it with exit 0 |
| UID lists | with `writers=W,readers=R`: W gets every ACCESS bit, creates, writes, commits, and reads; R gets READ and LOOKUP, reads, and gets ACCES for WRITE, COMMIT, and CREATE; others mount and get GETATTR, no ACCESS bits, and ACCES for LOOKUP and CREATE; `writers=,readers=*` lets all read and none write; refusals change nothing |
| the owner override | a writer still writes, commits, and reads its file at mode 0444; SETATTR to another owner, or a group the daemon isn't in (3999999999), answers PERM; a reader's WRITE and SETATTR answer ACCES |
| reserved ports and loopback | an export to `127.0.0.1` refuses MNT from unreserved ports (ACCES) unless `insecure`; one to `*` with it refuses loopback |
| the host's own addresses | bound to the host's routed address (Linux only: macOS's `--bind` takes no link-local scope, and a LAN address could raise a firewall dialog): MNT of an export to `*` answers ACCES, of one naming the address OK |
| `writers=*` and UID 0 | `writers=*` lets any UID, 0 included, create; `readers=0` lets UID 0 look up but not create, and no other UID look up |
| the write verifier | UNSTABLE WRITE and COMMIT carry one verifier per run, another after a restart, where the root handle still works |
| a bad export | a missing path, `rw`, and `writers=1+znfsd-no-such-user` each exit 2, naming the argument (the last, the user), without the synopsis |
| the README's walkthrough | step 1's `serve` logs the README's sample, unwrapped, with the test's share and user; SIGINT ends it with exit 0 |
| the defaults | the daemon's UID gets every ACCESS bit, reads, creates, writes, and commits; UIDs 1001–1003 and 0 get no bits and ACCES for LOOKUP and CREATE; the log shows `writers UID` and `readers none` |
| a user name | `writers=nobody` lets `nobody`'s UID create and the daemon's not look up; the log shows `writers UID (nobody)` |
| empty lists | `writers=,readers=` admits no UID, the daemon's and 0 included, to LOOKUP or CREATE, though GETATTR answers; the log shows `writers none; readers none` |
| GIDs ignored | a stranger with GID and groups 1001 and 1002 gets no ACCESS bits and ACCES for LOOKUP and CREATE where lists hold those UIDs; 1001 and 1002 with GID 1003 and no groups get their full access |
| no files | with HOME, TMPDIR, `XDG_RUNTIME_DIR`, and its working directory one empty directory, `serve` mounts, creates, writes, commits, unmounts, and stops leaving that directory empty, the share holding the client's file alone, and nothing new beside it |
| `portmap` | on a spare port, survives SIGHUP, ends with exit 0 on SIGINT and SIGTERM; with SIGINT ignored, survives it |
| `portmap`'s TCP limits | a 64 KiB record gets a reply and one byte more closes the connection; with `RLIMIT_NOFILE` 64, exactly 32 connections are served, and serving resumes once they close |
| the connection cap | with `RLIMIT_NOFILE` 64, exactly 32 connections are served, the rest closed, and serving resumes once they close |
| accepting backs off | with `RLIMIT_NOFILE` 8, descriptors run out first; queued connections neither burn CPU (Linux) nor are all reset at once (macOS, where each failed `accept` resets one); serving resumes |
| no portmapper | `serve` warns, naming `rpcbind`, `znfsd portmap`, and `--no-portmap`, serves a MNT, and exits 0; Linux only, where nothing answers at `127.0.0.1:111` |
| a taken port | `serve` with its NFS TCP port taken exits 1, logging `nfs: 127.0.0.1:PORT is in use`; `portmap` with its UDP port taken (silently, so the probe finds none) likewise |
| no exports | `serve` starts, refuses MNT of its share and `/`, and logs that it exports nothing |
| AUTH_NONE | gets GETATTR and ACCES for LOOKUP where lists hold 1001 and 1002, and creates where `writers=65534` |
| root: `serve` refuses root | as root without `--run-as`, or `--run-as root`, exits 2, logging only the refusal (`--run-as root: that user is root`), no rule logged nor port bound |
| root: root kept otherwise | as `nobody` with real UID 0, or ambient `CAP_CHOWN` (alone or beside `CAP_DAC_READ_SEARCH`), exits 2, logging only the refusal; with ambient `CAP_DAC_READ_SEARCH` alone it serves, that its only permitted capability, effective in no thread |
| root: `serve --run-as` | `--run-as nobody` registers with `znfsd portmap` on port 111, then runs only as `nobody` (every thread's UIDs and GIDs, no group 0, no permitted or effective capability); `nobody` creates a file it owns, UID 0 can't; an UNSET from an unreserved loopback port answers false, GETPORT still finds NFS; SIGTERM unregisters both |
| root: `--run-as` a GID-0 user | `--run-as sync` (UID 5, GID 0; skipped otherwise) runs with UIDs 5 and GIDs 0, no capability, and `sync` creates a file |
| root: registration | `serve` as `nobody` registers NFS and MOUNT at its ports, not NLM or NSM, and unregisters both on SIGTERM |
| root: a second registration | a second `serve` exits 1, logging that MOUNT's or NFS's program is already registered at the first's port, whose registrations stay |
| root: `portmap` refuses root kept | as `nobody` with real UID 0, exits 2, logging only the refusal |
| root: `portmap` drops root | with `--run-as nobody`, or as root without it, on port 111 runs as `nobody` (as for `serve --run-as`) and answers GETPORT |

Threads' IDs and capabilities are read from `/proc/PID/task/*/status`.

## How it runs

* **Isolation:** each daemon gets loopback ports the OS reports free for TCP and UDP, `--no-portmap`, and its own export under `/tmp/znfsd-` plus 12 hex digits, to `127.0.0.1` with `insecure`; a start losing a port retries with others, so test binaries can run at once.
* **Callers:** AUTH_SYS UIDs 1001 (writer), 1002 (reader), and 1003 (neither), needing no accounts, and the daemon's own UID, the default writer.
* **As root:** in Linux containers, each `serve` but the root cases' runs as `nobody` (`setgroups`, `setgid`, `setuid` between `fork` and `exec`), exporting a mode-0777 directory; as root elsewhere, tests skip.
* **Never:** the Mac's fixed NFS ports or any portmapper: the no-portmapper test skips on macOS, whose `rpcbind` starts on demand, and wherever one answers.
* **Root cases:** `root: ...`, only on Linux as root, with `ZNFSD_PROCESS_ROOT=1`, while nothing answers at `127.0.0.1:111`; else skipped, saying why only when it's set. Set it only in CI's containers and the command below, never the Mac.
* **Spawning:** `fork` and `execve`, as `std.process.spawn` can't lower `RLIMIT_NOFILE` (znfsd raises it to its hard limit) or change user; SIGINT, SIGTERM, and SIGHUP are reset to default (or SIGINT ignored) and unblocked, so a backgrounded or `nohup` test run doesn't pass its ignores on.
* **Cleanup:** every daemon is stopped or killed and reaped before its test returns; on Linux, killed with a dying test process (`PR_SET_PDEATHSIG`); on macOS, a killed test process leaves its daemon running.
* **Client:** [znfst's](../torture/README.md) [harness.zig](../torture/harness.zig) and [client.zig](../torture/client.zig), seeing libnfsd only through [wire.zig](../../src/libnfsd/wire.zig); a failed call's reason prints as its test ends.
* **In a Linux container:** as [DEVELOPMENT.md](../../DEVELOPMENT.md#linux-containers-on-a-mac) says, with `ZNFSD` naming the znfsd to run instead of [build.zig](../../build.zig)'s.

## Unchecked

* **ACCESS limited by the daemon's own access:** bits on a file the daemon can't read or write, which needs another user's file.
