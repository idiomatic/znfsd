# Serve and stop, repeatedly

[loop.sh](loop.sh) starts `znfsd serve` and stops it with `znfsd stop`, ITERATIONS times (default 50), and counts the `stop`s that fail and the daemons that don't exit within 10 seconds, which it kills; it exits 1 if any did. It runs unprivileged, with `--no-portmap` on loopback, ports BASE_PORT to BASE_PORT+3 (default 42049), and a config, state file, and control socket in a temporary directory, so it needs neither root nor the `nfs-ports` lock, and runs on the Mac.

```sh
zig build
tools/stop/loop.sh zig-out/bin/znfsd 300
```

It found a race the unit tests can only pin down once known: `stop` signaled the daemon before writing its reply, and a cancelation landing in the write left the control server waiting forever (about one `stop` in five, on macOS). [control.zig](../../src/znfsd/control.zig)'s tests now cover both halves (a `stop` answered before the server returns, and a cancelation mid-reply ending it); this script checks the whole daemon. On 2026-12-04, before the fix, 18 of 50 iterations failed and hung; after it, 0 of 300 in Debug and 0 of 300 in ReleaseSafe.
