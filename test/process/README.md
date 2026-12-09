# Process tests

[process.zig](process.zig) runs the built `znfsd` as processes of its own, unprivileged, and checks what only a real `serve` shows: its signals, its starts and stops, its state file across them, its control socket, and its descriptor limit; its root cases, only in a throwaway Linux container, check what needs root, a portmapper, and a second user. Each test names the [AGENTS.md](../../AGENTS.md) line it checks. `zig build test` runs them; `zig build process` runs them alone.

```sh
zig build process                               # these tests only
zig build process -Dtest-filter=SIGHUP          # one of them
zig build process-build                         # zig-out/bin/process-test
ZNFSD_STOP_ITERATIONS=300 zig-out/bin/process-test   # stop, 300 times
```

| Test | Checks |
| --- | --- |
| SIGHUP is ignored | SIGHUP leaves the daemon serving, and a hand edit of the config file applies without it |
| the write verifier | UNSTABLE WRITE and COMMIT carry one verifier through a run, and another after a restart |
| `--no-portmap` | the daemon starts with the stat and lock ports held by the test, so binds neither; monitored hosts stay in the state file across a start and stop; the NSM state number advances to the next odd number at each start |
| SIGINT, SIGTERM, and `stop` | each ends `serve` with exit 0, removing its socket, whose missing directory it made |
| stop, start after start | `stop` answers 0 and the daemon exits, 20 times (`ZNFSD_STOP_ITERATIONS`); it once hung about one stop in five on macOS, when `stop` signaled before writing its reply |
| `portmap` | SIGINT and SIGTERM end `znfsd portmap` (on a spare port) with exit 0 |
| a second serve | a second `serve` on a running daemon's socket exits 1 naming it, and leaves the state file alone |
| the connection cap | with `RLIMIT_NOFILE` 64, exactly 32 connections are served, the rest closed, and serving resumes once they close |
| accepting backs off | with `RLIMIT_NOFILE` 14, descriptors run out before the cap; queued connections then neither burn CPU (Linux) nor are all reset at once (macOS, where each failed `accept` resets one), and serving resumes once they close |
| `export add` and `set` | through the daemon, each refuses a missing PATH, exit 1, naming it; `del` takes a path as given |
| `--run-as` refusals | not as root, `--run-as` exits 2 naming it; as root, a user that doesn't exist does |
| no portmapper | `serve` without `--no-portmap` fails, naming `rpcbind`, `znfsd portmap`, and `--no-portmap`; Linux only, and only where nothing answers at `127.0.0.1:111` |
| root: the grace period | with a host in the state file, a LOCK is refused `denied_grace_period` and a reclaim granted; with none, a LOCK is granted at once |
| root: restart notices | a host monitored before the start (at `127.0.0.2`, where the test answers GETPORT and NSM over UDP) gets SM_NOTIFY with the state file's new number |
| root: `portmap --run-as` | `portmap --run-as nobody` on port 111 runs as `nobody` (`/proc/PID/status`: every UID and GID, no group 0) and still answers NULL and GETPORT |
| root: the control socket's peers | with the socket's mode opened to all, `activity` as `nobody` exits 1 unanswered, the daemon logging the refusal, and root is still answered |
| root: root's edits | an `export add` by root keeps the config file's owner (`nobody`) and mode (0640), and makes `CONFIG.lock` a regular file of the directory's owner's, mode 0600 |
| root: `serve --run-as` | `serve --run-as nobody` runs as `nobody`, gives it its config and state directories, state file, and socket, and a caller's new file is `nobody`'s |

## How it runs

* **Isolation:** each daemon gets loopback ports the OS reports free for TCP and UDP (never the fixed ones), `--no-portmap`, and a config file, state file, and control socket in a directory of its own, `/tmp/znfsd-` and 12 hex digits, short enough for macOS's 103-byte socket paths; a start that loses a port to another process retries with others, so test binaries can run at once (8 at once, 3 rounds on macOS and 6 in Linux, all passed)
* **Never:** the Mac's fixed NFS ports, its `rpcbind`, or any portmapper: the no-portmapper test skips on macOS, whose `rpcbind` starts on demand, and wherever one answers
* **Root cases** (named `root: ...`): only on Linux, as root, with `ZNFSD_PROCESS_ROOT=1`, and while nothing answers at `127.0.0.1:111`; otherwise they skip, saying why only when `ZNFSD_PROCESS_ROOT=1` is set, as `zig build` shows a passing test's output as a failed command's. Set it only where root touches nothing shared: CI's containers and the command below, never the Mac. Each starts `znfsd portmap` on `127.0.0.1:111` and stops it, so `serve` registers and serves NLM and NSM; other users are `nobody`, by `setgroups`, `setgid`, and `setuid` between `fork` and `exec`
* **Spawning:** by `fork` and `execve`, as `std.process.spawn` can't lower a child's `RLIMIT_NOFILE`, which znfsd raises to its hard limit; the child's SIGINT, SIGTERM, and SIGHUP are reset to their defaults and unblocked, as a shell running the tests in the background ignores SIGINT, and `nohup` SIGHUP, which znfsd would inherit
* **Cleanup:** every daemon is stopped, or killed, and reaped before its test returns; on Linux, one whose test process dies is killed with it (`PR_SET_PDEATHSIG`); on macOS, which has nothing like it, a test process killed mid-test leaves its daemon running
* **Client:** [znfst's](../torture/README.md) [client.zig](../torture/client.zig), which sees libnfsd only through [wire.zig](../../src/libnfsd/wire.zig)
* **In a Linux container:** `zig build -Dtarget=aarch64-linux-musl --prefix DIR install process-build`, then `container run --rm --memory 1g --cap-add ALL -v DIR/bin:/t -e ZNFSD=/t/znfsd -e ZNFSD_PROCESS_ROOT=1 alpine:latest /t/process-test` as root, root cases included, or with `-u 65534:65534` unprivileged, where they skip; `ZNFSD` names the znfsd to run in place of the one build.zig built. 4 such runs at once as root, 2 rounds, all passed, and one in `fedora:45` built for `aarch64-linux-gnu.2.34` (2026-12-08)

## Unchecked

* **Notice rounds:** the restart notices' five rounds 2 s apart, and 64 at once, which no test checks ([traceability](../../docs/traceability.md): partial)
* **Maps off under `--run-as`:** only the Interoperability routine ([DEVELOPMENT.md](../../DEVELOPMENT.md#routine))
