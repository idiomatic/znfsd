# Spec traceability

Each claim in [AGENTS.md](../AGENTS.md), split from its bullet, with the code that implements it and what checks it. Traced at `6781d59` plus the commits that added this file (2026-12-08); [DEVELOPMENT.md](../DEVELOPMENT.md#traceability-findings) holds the findings, and says how to update this file.

Code is cited by file and symbol, tests by file and name (`zig build test -Dtest-filter=NAME` runs one; [process] tests run the built `znfsd` as a process, [test/process/](../test/process/README.md)), [znfst](../test/torture/README.md) cases by name, and [interop](../test/interop/README.md) groups by name; symbols and names survive edits that line numbers don't.

**Status:** `tested`, an automated test checks it (unit, process, znfst, or interop); `routine`, only a by-hand routine in [DEVELOPMENT.md](../DEVELOPMENT.md#routine) checks it; `partial`, part of the claim is checked, the note says which isn't; `untested`, built but nothing checks it; `missing`, not built; `n/a`, a rule for agents or docs, not code.

| Status | Claims |
| --- | ---: |
| tested | 150 |
| routine | 4 |
| partial | 19 |
| untested | 4 |
| missing | 2 |
| n/a | 13 |

`missing` is host-name matching, deferred in AGENTS.md's Status. No code contradicts the spec.

## Requirements

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| NFS v3, mountd, statd, lockd integrated | [nfs], [mount], [nsm], [nlm]; [daemon] `serve` | [selftest] "every suite against libnfsd in-process"; interop `znfst-own-server` | tested |
| `znfsd portmap`, a process of its own | [portmapper] `run`; [service] `Portmapper` | [service] "a portmapper of its own serves UDP and TCP"; interop (its server) | tested |
| Hosts Linux and macOS | [build.zig] `check` targets | `zig build check`; CI Fedora, Alpine, macOS | tested |
| Clients macOS 15.8+, Linux 6.12+, Windows 10+ | n/a | Interoperability routine: macOS 27.2, Linux 7.2, Windows 11 only | partial: the oldest versions unchecked |
| libnfsd embeddable, state-storage hooks | [root]; [nsm] `Store`; [mount] `Store` | [nlm] "a host that can't be stored is refused its lock…"; [state] tests through `store()` | tested |
| Adopted connections: any family, every program, until closed or canceled, then closed | [server] `serveConnection` | [nfs] "a connection the embedder accepted carries MOUNT and NFS"; [fuzz] "fuzz connection" | tested |
| Adopted connections' AUTH_SYS taken as given | [server] `serveConnection` (unspecified address) | [quota] "peers count IPv4 whole, IPv6 by /64, and unspecified addresses not at all" | partial: an adopted call's identity not asserted |
| Trust boundaries | [SECURITY.md](../SECURITY.md) | Security review routine | n/a |
| Agent hazards | [.coordination/README.md](../.coordination/README.md) | | n/a |
| Docs kept current | | Documentation audit routine | n/a |

## Build

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| Zig 0.17+, libc linked, `std.Io` | [build.zig]; [main] `main` | every build | tested |
| `c_allocator`, Debug's checking one; `Io.Threaded` | [main] `main` | Debug test runs find leaks | partial: ReleaseSafe's allocator choice unchecked |
| No task started while acting (asserted) | `assert(sys.actingAsServer())` in [server], [nsm], [nlm], [volumes] | Debug tests as root on Linux (CI) | tested |
| Canceled tasks allocate and start tasks blocked, and pass `Canceled` on | [uncancelable] | the `Swallowing` tests in [server], [service], [nsm], [nlm], [control], [daemon] | tested |
| Layering, tests' imports included | [layering] | [layering] "modules depend one way…", "a new edge, a cycle, and an unlisted file are caught" | tested |
| Entry points (`build`, `test`, `process`, `process-build`, `torture`, `locktest`, `perf`, `crash`, `interop`, `check`) | [build.zig] | CI runs `test` (the process tests included), `check`, `build`, `torture`, `interop` | partial: `locktest`, `perf`, `crash` only by `check` |
| `check`: macOS and Linux (musl, glibc), x86_64 and aarch64 | [build.zig] `check` | `zig build check` | tested |
| znfst sees libnfsd only through `wire.zig` | [build.zig] (znfst's modules) | compile | tested |
| znfst cases cite a line or section | [torture-main] | [torture-main] "every case has a unique name … and a spec" | tested |
| `--target` requires `--profile` | [torture-main] `parseArgs` | | untested |
| Open findings XFAIL; XPASS fails the run | [torture-main]; [known] | [selftest] "every expected failure names a case" | partial: XPASS failing the run unchecked |
| Process tests: the built znfsd unprivileged, OS-chosen loopback ports, `--no-portmap`, a `/tmp` run directory; never the fixed ports nor a portmapper; every daemon stopped and reaped | [process] `Daemon`, `sparePort`, `forkExec` | `zig build test`; 8 runs at once, 3 rounds on macOS and 6 in Linux as a user and as root, by hand (2026-12-08) | tested |
| Root process tests: only on Linux as root with `ZNFSD_PROCESS_ROOT=1` and nothing at `127.0.0.1:111`, else skipped; `portmap` on port 111, commands as `nobody`; never on macOS | [process] `requireIsolatedRoot`, `startPortmap`, `commandAs` | CI (Fedora, Alpine) sets the opt-in; in Apple `container` as root, as a user, without the opt-in, and with a portmapper running, and on macOS (2026-12-08) | tested |
| interop: root on Linux, namespace, `znfsd portmap`, timeouts | [interop] | CI Fedora and Alpine; Interoperability routine | tested |
| Kernel groups skip, or fail with `INTEROP_REQUIRE_KERNEL=1` | [interop] | CI (required) | tested |
| CI: Fedora, Alpine (x86_64, aarch64) as root; macOS; fuzzing 100K and 20M weekly, 5 h | [ci] | CI | tested |
| Docs-only changes skip CI, save ARCHITECTURE.md and AGENTS.md; tags never | [ci] `on.push.paths` | | routine: seen on pushes |
| Pins: actions by commit, images by digest, Zig by SHA-256; token read-only outside release | [ci]; [zig.sh] | | untested: no check rejects an unpinned action |
| Version in `build.zig.zon` only, `--version` | [build.zig] `build_options`; [main] | CI `znfsd --version` | tested |
| Release tag must match version and CHANGELOG section | [ci] `release-check` | | routine: runs only on tags |
| Archives: platforms, contents, `SHA256SUMS`, provenance | [dist.sh]; [ci] `release` | | routine: runs only on tags |

## Network and portmapper

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| Ports 2049, 20048, 32765, 32803, TCP and UDP at every `--bind` | [service] `Ports`, `run`, `listen` | [root] "defaults are AGENTS.md's values"; [service] "register with an existing portmapper…" | tested |
| Default binds `0.0.0.0` and `::`, one dual-stack `::` | [daemon] `parseBinds`; [service] `effectiveBinds` | [service] "both unspecified addresses become one dual-stack address" | tested |
| Any port collision fails | [service] `listen`, `inUse` | [service] "a port taken, over UDP or TCP, fails the start, naming it" | tested |
| Any registration collision fails | [service] `register` | [service] "register with an existing portmapper, serve, and unregister" | tested |
| `serve` registers at `127.0.0.1:111`, waking macOS's `rpcbind` | [service] `probe`; [portmap] `wakeMacos` | Interoperability routine (macOS host) | routine |
| No portmapper: fails, naming `rpcbind`, `znfsd portmap`, `--no-portmap` | [service] `run`; [daemon] `serve` | [service] "no portmapper fails, as root too, unless off"; [process] "serve with no portmapper fails, naming rpcbind, znfsd portmap, and --no-portmap" (Linux only) | tested |
| `serve` never serves a portmapper | [daemon] `serve` | | tested by construction: no portmap program registered |
| As root, registers from a reserved port (512–1023) kept until unregistering | [service] `openRegistrar`; [portmap] `Client.initReserved` | [service] "register with an existing portmapper…" (owner, as root in CI) | tested |
| `--no-portmap`: no registration; NLM and NSM off; monitored hosts kept for the next start with them | [daemon] `serve` (`locking`) | [process] "--no-portmap serves no NLM or NSM, keeps monitored hosts, and advances the state to the next odd number" | tested |
| `portmap`: v2 on UDP and TCP at each `--bind`, port 111 unless `--port` | [portmapper] `start`; [service] `Portmapper.bind`; [cli] `parsePortmap` | [cli] "portmap takes global binds and --run-as, and --port"; [service] "a portmapper of its own serves UDP and TCP" | tested |
| `portmap` until SIGINT or SIGTERM, exit 0 | [portmapper] `run` | [process] "portmap ends with exit 0 on SIGINT and SIGTERM" | tested |
| `portmap --run-as` drops root once bound, gives nothing | [portmapper] `start`; [daemon] `become` | [process] "root: portmap --run-as drops root once bound, and still serves" | tested |
| `portmap` exits 1 where one answers, or a port is taken | [portmapper] `start` | [portmapper] "portmap refuses to start where a portmapper answers" | partial: a taken port unchecked here (see [service]'s) |
| Table: SET and UNSET only from loopback | [portmap] `Owner.of`, `isLocal` | [portmap] "only local callers change the table…" | tested |
| DUMP over UDP only to loopback | [portmap] `handleCall` | [portmap] "DUMP over UDP answers only loopback" | tested |
| At most 1024 mappings, the last 64 the superuser's | [portmap] `Server.set` | [portmap] "the table holds at most max_mappings…" | tested |
| DUMP fits a 64 KiB record | [portmap] `max_dump`; [service] `PortmapConfig` | [portmap] "replies get only the room they need…"; [root] "defaults…" | tested |
| Maps itself | [service] `Portmapper.bind` | [service] "a portmapper of its own serves UDP and TCP" | tested |
| CALLIT answers PROC_UNAVAIL | [portmap] `handleCall` | [portmap] "CALLIT is unavailable…" | tested |
| `portmap`'s TCP limited as the daemon's | [service] `serveAll` (the process pool) | | untested |
| Owners: reserved port is the superuser's, else `unknown`; on macOS always `unknown` | [portmap] `Owner.of`, `ReservedPorts` | [portmap] "only local callers change the table…", "on macOS, where any user binds a reserved port…" | tested |
| SET over any mapping false; UNSET of another's false unless superuser | [portmap] `Server.set`, `unset` | [portmap] "other local users can't unset or replace…" | tested |
| Limit: unprivileged registrations are `unknown`'s | | | n/a: a Limit |
| Limit: a restarted `portmap` forgets registrations | [portmap] `Server` (memory only) | | n/a: a Limit |
| Outgoing calls: random XIDs, replies only from the address called | [portmap] `Client.call`; [callback] `Caller.call`; [nsm] `notify` | [portmap] "GETPORT replies count only from the portmapper"; [callback] "replies count only from where the call went"; [fuzz] "fuzz replies" | tested |

## Exports and access

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| Always sync, crossmnt, no subtree check, AUTH_SYS | [nfs]; [rpc] `decodeCall` | [nfs] "handles to files on a file system mounted in an export…"; znfst `rpc.auth-none` | tested |
| Strangers: ACCES from MNT and any handle, before resolving | [nfs] `Nfs.admits`; [mount] `mnt` | [nfs] "hosts no rule covers get ACCES for any handle…"; znfst `mount.hidden`, `handle.not-admitted` | tested |
| MNT: ACCES unless inside an admitting export, reached without links | [mount] `mnt` | [mount] "mount, list, and unmount"; znfst `mount.outside`, `mount.link-out`, `mount.dangling-link`, `mount.dotdot` | tested |
| MOUNT versions 1–3, MNT in 3 only | [mount] `handleCall` | [mount] "mount, list, and unmount"; znfst `mount.version-1` | tested |
| `..` at an export root answers the root | [nfs] `lookup` | znfst `nfs.lookup-dotdot-at-root` | tested |
| EXPORT and DUMP show only the caller's | [mount] `handleCall` | [mount] "mount, list, and unmount"; znfst `mount.export-list`, `mount.dump-own` | tested |
| Most specific CLIENT wins, whole | [exports] `Table.match`, `Client.rank` | [exports] "the most specific client wins, whole" | tested |
| CLIENT keys canonical, host bits cleared | [config] `clientKey`; [exports] `Cidr` | [config] "options and client keys"; [commands] "clients are one key however they're written" | tested |
| Host and `*.domain` CLIENTs refused | [commands] `client`; [config] `parse`; [ephemeral] | [commands] "host and *.domain clients are refused…"; [config] "bad lines…" | tested |
| Nested exports: the longest exported path | [exports] `Table.exportOf` | znfst `exports.nested-root-handle`; [nfs] "a file reached through two exports…" | tested |
| Another spelling of a root reaches it only under its rules | [exports] `Table.respell` | [nfs] "case-variant names reach a nested export only under its rule", "a handle made up for a case-variant…" | tested |
| Export roots: RENAME, RMDIR, LINK onto answer ACCES | [exports] `holdsRoot`, `takesRootsPlace`; [nfs] `rename`, `rmdir`, `link` | [nfs] "export roots can't be renamed, removed, or replaced…"; znfst `exports.root-rename-rmdir`, `exports.holder-rename`, `exports.onto-root` | tested |
| Paths reached following no link in any component | [sys] `openSafe`, `Parent.open` | [sys] "safe opens refuse links in any component…"; [nfs] "handles don't reach through links put mid-path" | tested |
| As root, act as the caller, without root's capabilities unless root | [sys] `become`, `dropCapabilities`; [nfs] `credsUnder` | [sys] "act as another user, then revert", "acting as a caller drops root's capabilities…" (root, CI); znfst `exports.acting-as-caller` | tested |
| Failing if they can't be dropped | [sys] `become` | [nfs] "a request that can't act as its caller again fails" (resuming) | partial: a failed drop unchecked |
| Owner override, read-write exports only | [sys] `openOwned`; [nfs] | [sys] "an owner opens their own file whatever its mode", "owner overrides at once…", "an override held up on one file…"; [nfs] "read-only exports change no modes…"; znfst `nfs.owner-override`, `exports.ro-access` | tested |
| Maps: one per rule; UIDs and GIDs independent; first REMOTE in replies | [exports] `Map`; [nfs] `outward`, `inward` | [exports] "maps translate UIDs and GIDs independently, with anon"; [nfs] "maps translate callers and owners", "every reply maps owners, failures too" | tested |
| Local names resolve on `add`, and at each read | [config] `resolveLocal` | [config] "bad lines…" (unknown name) | partial: a name's later change unchecked |
| A stored rule names only a stored map; `map del` won't empty a named map | [commands] `exportCommand`, `mapCommand` | [commands] "rules name only maps that exist, and maps in use stay" | tested |
| Anon: unmapped IDs pass through; squash uses `nobody` without one | [exports] `anonUid`; [sys] `nobody`; [nfs] `credsUnder` | [exports] "maps translate…"; znfst `exports.squash-root`, `exports.squash-all` | tested |

## NFS procedures

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| READDIR: TOOSMALL when no entry fits; `dircount` a hint | [nfs] `list`, `fit` | [nfs] "READDIR sends one entry past dircount…"; znfst `dir.toosmall`, `dir.toosmall-long-name`, `dir.dircount-hint` | tested |
| Cookie verifier as sent or byte-reversed | [nfs] `verifierMatches` | [nfs] "a continued READDIR takes its verifier as sent or byte-reversed…"; znfst `dir.reversed-verifier` | tested |
| FSINFO values and properties | [nfs] `fsinfo` | [nfs] "FSINFO offers 1 MiB transfers…"; znfst `nfs.fsinfo` | tested |
| Limit: macOS writes slowly past 128 KiB | | Performance baseline routine | n/a: a Limit |
| CREATE UNCHECKED of an existing file: only the size, if writable or owned; else ACCES | [nfs] `truncateExisting` | [nfs] "CREATE UNCHECKED over an existing file applies only the size", "…truncates only what the caller may write"; znfst `nfs.create-unchecked`, `nfs.create-unchecked-unwritable` | tested |
| Link targets up to `PATH_MAX`, NAMETOOLONG past | [nfs] `symlink`, `readlink` | [nfs] "link targets as long as the host allows, and no longer"; znfst `nfs.symlink-too-long` | tested |
| Names decoded at any length; NAMETOOLONG past 255 | [nfs] `lookup`, `where` | [nfs] "names too long for the host are NAMETOOLONG…"; znfst `nfs.name-too-long` | tested |
| MOUNT dirpaths past 1024 GARBAGE_ARGS | [mount] `handleCall` (`max_path`) | [mount] "dirpaths past MNTPATHLEN are GARBAGE_ARGS" | tested |

## Writes and sync

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| UNSTABLE writes by COMMIT, others before the reply | [nfs] `write`, `commit` | znfst `nfs.write-stable`, `nfs.write-unstable-commit`; [nfs] "SETATTR and COMMIT sync a program while it runs" | partial: FILE_SYNC's `fsync` not seen by a sync log |
| WRITE's wcc has no pre-op attributes | [nfs] `write` | [nfs] "WRITE replies carry post-op attributes but no pre-op ones…"; znfst `nfs.write-no-pre-op` | tested |
| Write verifier: the start time | [nfs] `startVerifier`, called by [daemon] `serve` | [nfs] "the start verifier is the real clock's time"; [process] "the write verifier is constant within a run and changes at each start" | tested |
| Directory changes synced before the reply, both of RENAME's | [nfs] `synced`, `sync`; [sys] `syncDir` | [nfs] "directory changes reach stable storage before their replies" | tested |
| A failed sync answers IO | [nfs] `sync` | | untested: no test makes a sync fail |
| New files and directories synced; retransmitted EXCLUSIVE CREATE syncs again | [nfs] `createNew`, `createExclusive`, `mkdir` | [nfs] "directory changes reach stable storage…"; znfst `nfs.create-exclusive` | tested |
| SETATTR synced; a failed sync answers IO with wcc | [nfs] `setattr`, `syncChanged` | [nfs] "attribute changes reach stable storage before their replies" | partial: the failure path unchecked |
| Limit: links, devices, FIFOs reach storage with their directory | | | n/a: a Limit |
| Limit: macOS link attributes with the directory's sync | [nfs] `syncFileSystemOf` | | n/a: a Limit |

## File handles

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| 64 bytes, format version 2 | [fh] `Handle` | [fh] "round trip, and reject other versions and sizes"; znfst `handle.wrong-length`, `handle.old-version` | tested |
| Survive renames and restarts | [files] `resolve` | [nfs] "handles outlive the server, and changes made on it, but not their files"; znfst `handle.survives-rename` | tested |
| Fileids unique per export across file systems | [nfs] `fileid` | [nfs] "fileids stay inodes on the export root's file system, and differ elsewhere" | tested |
| Generation: a remade file is a different file, its locks too | [sys] `birthGen`; [locks] `File` | [files] "a file remade with its inode number reused is a different file"; [locks] "a file remade…"; znfst `handle.stale-after-recreate`, `nlm.removed-file` | tested |
| Filesystem ID from the UUID, else the device | [volumes] `idOf`; [sys] `volumeOf` | [volumes] "a file system's ID is stable, and found by scanning"; Interoperability routine (Btrfs renumbering) | tested |
| Resolution confined to the export; else STALE | [files] `resolve` | znfst `handle.wrong-export`, `handle.forged-inode`; [fuzz] "fuzz dispatch" (forged handles) | tested |
| Last-known paths: memory, moved by renames, two generations of 65536 paths and 16 MiB | [files] `Generations` (`max_paths`, `max_bytes`), `moveDir` | [files] "the cache stays bounded, keeping what's used", "renaming a directory moves the paths beneath it" | partial: the values themselves unasserted |
| Kernel resolution: Linux needs `CAP_DAC_READ_SEARCH`, macOS none | [files] `byKernel`; [sys] `openByHandle`, `pathById` | [nfs] "handles outlive the server…" (root on Linux, unprivileged macOS) | tested |
| Limits: FAT/exFAT reuse, clock tick, UUID clones, no capability, connectable handles | | Interoperability routine (`--run-as`) | n/a: Limits |
| Remounts keep their ID; macOS forgets unmounted devices at most once a second | [volumes] `pruneUnmounted`, `forgetIfUnmounted` | [volumes] "a file system remounted under another device number keeps its ID", "a device number mounted again is learned again" | tested |

## Locking

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| NLM access: exclusive needs write and read-write, shared read, TEST either, owners exempt; `NLM4_FAILED` | [nlm] `answer`; [nfs] `Nfs.locate` | [nlm] "locks need the access Linux's server opens the file with"; znfst `nlm.access-mode`, `nlm.access-ro` | tested |
| By AUTH_SYS after squash and maps | [nlm]; [nfs] `credsUnder` | [nlm] "locks need the access…" | partial: maps on NLM unasserted |
| Callbacks: 64 at once, 8 per address, last 16 for under 2 | [nlm] `callback_limits`, `sendLater` | [nlm] "one client's callbacks can't hold every slot"; [root] "defaults…" | tested |
| 30 s of dropped `_RES` after a silent portmapper; grants still sent | [nlm] `silence`, `isSilent` | [nlm] "results to a silent host are dropped at once, grants still sent" | tested |
| Callback warnings at most once a second | [nlm] `send` (`throttled`) | [server] "throttled messages are logged at most once a second…" (the mechanism) | partial |
| GRANTED_MSG resent until confirmed or repeated; released after five, a refused only send, or CANCEL; a refused resend kept | [nlm] `track`, `resend`, `confirm` | [nlm] "GRANTED_MSG goes again until confirmed…", "a resent grant refused is kept…", "a client cancelling a grant…"; znfst `nlm.block-grant` | tested |
| Lock-manager port remembered 30 s, or until SM_NOTIFY or FREE_ALL | [callback] `port_life`, `forgetHost` | [nlm] "a host's restart notice and FREE_ALL forget where its lock manager was"; [callback] "a host's ports are forgotten together" | tested |
| Monitored hosts keyed by name and address | [nsm] `Host` | [nlm] "a host giving another's name doesn't keep it from being monitored" | tested |
| SM_NOTIFY and FREE_ALL release only what the names hold from their address | [nsm] `handleCall` (`.notify`); [nlm] `releaseHostAt` | [nsm] "a restart notice from a shared address releases only the names it gives"; [nlm] "a restart notice from a shared address keeps its neighbors' locks"; znfst `nsm.notify`, `nlm.free-all` | tested |
| FREE_ALL whether monitored or not | [nlm] `handleCall` | [nlm] "FREE_ALL frees NM_LOCK's unmonitored locks"; znfst `nlm.nm-lock` | tested |
| SM_NOTIFY's name: case, first label, address literals | [nsm] `sameHost` | [nsm] "names of one host" | tested |
| An address with one monitored name releases it | [nsm] `handleCall` (`.notify`) | [nlm] "a restart notice from an address with one monitored name releases it…" | tested |
| SM_MON answers `stat_fail`, SM_UNMON changes nothing | [nsm] `handleCall` | znfst `nsm.mon-refused` | partial: SM_UNMON unchecked |
| Restart: the next odd state number | [nsm] `nextState`; [state] `advance` | [nsm] "state numbers stay odd"; [state] "the state number advances at each start…"; [process] "--no-portmap serves no NLM or NSM…" | tested |
| SM_NOTIFY once bound and registered, 64 at once, five rounds 2 s apart | [daemon] `notifyRestart`, `Started`; [nsm] `notify` | [nsm] "silent hosts are told of a restart at once…"; [process] "root: a host monitored before a start is sent SM_NOTIFY with the new state number"; Interoperability routine (recovery) | partial: the rounds and their spacing unchecked |
| Grace: reclaims only, ~90 s after the first round, at most 150 s | [nlm] `startGrace`, `noticesSent`, `inGrace` | [nlm] "the grace period lasts past the first round of notices, but only so long", "lock, test, block, unlock, and grace" | tested |
| Grace only when hosts were monitored before the start | [daemon] `serve` (`recovering`) | [process] "root: the grace period opens only when hosts were monitored before the start" | tested |
| At its end, drop hosts monitored before, unless monitored again | [daemon] `notifyRestart`; [nsm] `dropRecorded` | [daemon] "hosts told of a restart stay stored until the grace period ends"; [nsm] "a host recorded before a start stays if monitored again" | tested |
| Limits: a lost refusal of a grant; neighbors' names | | | n/a: Limits |

## Limits on clients

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| Per address: IPv6 by /64, IPv4-mapped as IPv4, unspecified in none; reserves for those holding little | [quota] `peerOf`, `Limits.admits` | [quota] "peers count IPv4 whole…", "the reserve goes to peers holding little" | tested |
| Per /48: four addresses' limits and reserve share | [quota] `siteOf`, `admitsHeld`, `site_share` | [quota] "a site's peers share…"; [locks] "one IPv6 /48's /64s share four /64s' limits"; [mount] "mount records are limited per IPv6 /48 too" | partial: blocked requests and monitored hosts per /48 unchecked |
| Locks 2048, 32768, last 8192 for under 32 | [locks] `default_limits` | [root] "defaults…"; [locks] "limits, per address and in all" | tested |
| Blocked requests 64, 1024, last 256 for under 4 | [nlm] `default_limits` | [root] "defaults…"; [nlm] "limits refuse with denied_nolocks" | tested |
| Monitored hosts 16, 16384, last 2048 for none | [nsm] `default_limits` | [root] "defaults…"; [nsm] "monitor only so many hosts" | tested |
| Past a lock limit `denied_nolocks`; counted after splitting and joining; undoing a grant never refused | [locks] `acquiredChange`, `splits`, `revoke` | [locks] "limits count what taking and releasing a range leaves"; [nlm] "limits refuse with denied_nolocks"; znfst `nlm.split` | partial: `revoke` past a limit unchecked |
| Mount records: memory, canonical, a stranger's UMNT trims only | [mount] `mnt`, `forgetWhere`, `trimmedPath` | [mount] "a stranger's UMNT removes its record without resolving the path"; znfst `mount.umnt` | tested |
| Mount records 256, 16384, last 2048 for under 16; SERVERFAULT past; restored exempt | [mount] `Mount.limits`, `add`, `restore` | [mount] "mount records are limited per address and in all"; [root] "defaults…" | tested |
| TCP: 1024 connections, half the descriptor limit, 128 per address | [server] `Pool`, `descriptorCap`; [main] (raise limit) | [server] "connections from one address are capped…", "listeners sharing a pool share its connection cap"; [root] "defaults…"; [process] "connections are capped at half the descriptor limit…" | tested |
| Accepting backs off while descriptors run out | [server] `serveTcp` (`backoff`) | [process] "accepting backs off while descriptors run out, and resumes once they free" | tested |
| 16 calls per connection, replies by XID | [server] `ConnectionOptions.max_calls`, `answer` | [server] "a connection answers calls concurrently, replies matched by XID"; znfst `record.pipelined` | tested |
| Timeouts: write 2 min, record 30 s, idle 6 min | [server] `ConnectionOptions` | [server] "a peer that stops reading replies is closed", "a record whose next bytes don't come is closed…", "an idle connection is closed"; [root] "defaults…"; znfst `record.half-sent` | tested |
| Wire bounds: records, datagrams, AUTH_SYS, NLM and NSM names | [server]; [rpc] `AuthSys.decode`, `max_auth_bytes`; [nlm] `max_string`; [nsm] | [rpc] "AUTH_SYS round trip and limits", "record marking joins fragments and limits size"; znfst `rpc.auth-badcred`, `record.largest`, `record.oversize-announced` | partial: NLM and NSM name bounds by fuzzing only |
| Logs throttled, once a second, counting the rest | [server] `throttled` | [server] "throttled messages are logged at most once a second…" | tested |
| Buffer budget 256 MiB, 64 MiB per address | [server] `Pool`, `reserve` | [server] "calls wait for room in their pool", "calls from one address wait for its room…"; [root] "defaults…" | tested |
| Limits: many addresses, forged UDP sources | | | n/a: Limits |

## Daemon and commands

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| Exit 0, 1, 2; `stop`, `activity`, `help` take no arguments | [main] `runReporting`; [cli] `parseNoting` | [main] "failures exit 1, and usage errors 2…"; [cli] "commands taking no arguments refuse them…" | tested |
| A usage error prints the command's synopsis, the globals', or the whole usage | [cli] `writeUsageError`, `writeSynopsis` | [cli] "commands taking no arguments refuse them, and usage errors show the command's synopsis"; [portmapper] "portmap's usage errors print its synopsis" | tested |
| A bad value exits 2 without the synopsis | [daemon] `serve`, `parseBinds`; [portmapper] `start` | [portmapper] "portmap's usage errors print its synopsis" (`--bind hal`); [daemon] "ephemeral entries given twice stop serve, naming both"; [process] "--run-as refusals exit 2, naming it, without the synopsis" (not root: needs root; as root: no such user) | tested |
| `add` idempotent, merging; `set` replacing, exit 1 without a rule | [commands] `exportCommand` | [commands] "commands edit the file…", "export set replaces a rule's options, where add merges them" | tested |
| `export add` and `set` need PATH to exist | [commands] `exportPath` | [process] "export add and set through the daemon need PATH to exist" | tested |
| Commands through the socket when the daemon runs, else the file | [main] `run`; [daemon] `command` | [main] "--socket none reaches no daemon, and commands edit the config file"; interop `export-add-through-daemon` | tested |
| `lock` and `mount` need the daemon | [main] `run` | [main] "without the daemon, lock and mount lists are empty and their del fails" | tested |
| `del HOST` drops the monitor; `mount del HOST PATH` only once idle | [daemon] `mountCommand`, `lockCommand`, `idle` | [daemon] "lock del releases a host's locks…", "mount list and del act on this run's records…" | tested |
| Lists escape control characters, non-UTF-8, `\` | [commands] `escape`, `table` | [daemon] "mount and lock lists escape what clients send…" | tested |
| `serve` ephemera: syntax, `\:`, defaults, repeats | [ephemeral]; [cli] `parseServe` | [ephemeral] "exports: path only, options, clients, and escapes", "maps", "groups"; [cli] "serve options, repeated groups and maps, and exports" | tested |
| Ephemeral keys can't take a stored one's (exit 1), nor repeat (exit 2) | [daemon] `serve`; [config] `checkArguments` | [daemon] "an ephemeral entry with a stored one's key stops serve…", "ephemeral entries given twice stop serve, naming both" | tested |
| Lists mark ephemera; changes to them exit 1 | [commands] `listed`, `ephemeral` | [commands] "ephemeral entries are listed, marked, and can't be changed or deleted" | tested |
| Ephemeral rules keep stored maps and groups; a file without them isn't put in force | [commands] `mapUser`, `groupUser`; [daemon] `build` | [commands] "rules name only maps…"; [daemon] "a file taking away a map or group an ephemeral rule names isn't put in force" | tested |
| Limit: a stored entry taking an ephemeral key is left out until restart | [daemon] `build` | [daemon] "a stored entry given an ephemeral one's key later is left out until serve restarts" | tested |
| `--run-as`: drops root after binding; maps off | [daemon] `Drop`, `become`, `Started` | [process] "root: serve --run-as drops root once bound, serves as the user, and gives it its files"; Interoperability routine (`--run-as`, 0f1ba9f) | partial: maps off only by the routine |
| `--run-as`: hands over files and directories only holding znfsd's | [daemon] `Drop.giveFile`, `onlyOurs` | [daemon] "--run-as takes a directory holding the config file and its socket, and nothing else" | tested |
| Control socket at `CONFIG.sock`, mode 0600, directory made | [control] `besideConfig`, `listen`; [daemon] `listen` | [main] "the control socket defaults to the config file's path plus .sock"; [control] "the socket is its owner's alone…"; [process] "SIGINT, SIGTERM, and stop through the socket each end serve with exit 0" (its directory made) | tested |
| Socket path at most 103 or 107 bytes, else exit 2 | [control] `max_path`; [main] `run` | [control] "paths too long for a socket address are refused"; [main] "a socket path too long is refused" | tested |
| Requests at most 4096 words of 16 MiB | [control] `readRequest`, `readPart` | [control] "the socket is its owner's alone, and requests hold at most 4096 words" | tested |
| Peers: only the daemon's user and root; commands trust only theirs | [control] `serve`, `peerUid`, `Trust` | [control] "commands trust only themselves, root, and sockets…", "each end of the control socket knows the other's user"; [process] "root: the control socket refuses a peer that's neither the daemon's user nor root" | tested |
| Claim before changing state; stale replaced under `SOCKET.lock` | [control] `listen`; [daemon] `serve` | [daemon] "a second serve leaves the running daemon's state alone"; [control] "listen replaces only a socket", "a stale socket is claimed under its lock…", "closing removes only the socket file bound"; [process] "a second serve on a running daemon's socket exits 1…" | tested |
| 5 s to send and 5 s to take the reply | [control] `default_deadline`, `watchdog` | [control] "send a command to a listening daemon" (a silent peer) | tested |
| `--socket none`: commands edit the file; `stop`, `activity` fail | [main] `run` | [main] "--socket none reaches no daemon…" | tested |
| `activity`: snapshot contents, `ephemeral` marks | [daemon] `writeSnapshot`; [activity] | [daemon] "a stored entry given an ephemeral one's key later…" (exports); [activity] "record calls, by procedure and client, newest first" | tested |
| `activity` bounds: 200 calls, 1024 clients, one row for unknown procedures | [activity] `recent_max`, `clients_max` | [activity] "unknown procedures share a row, and clients are bounded" | tested |
| Errors include programs' failing statuses | [nfs], [mount], [nlm] `failure` | [nfs] "observers learn NFS and MOUNT errors…"; [nlm] "observers learn NLM refusals…" | tested |

## Config and state files

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| Exports, groups, maps in the config file; state number and monitors in the state file; the rest in memory | [config]; [state] | [config], [state] tests | tested |
| An earlier build's SQLite database ignored | (nothing reads it) | | tested by construction |
| `--config` default | [config] `defaultPath` | [config] "the config file's default path" (Linux branch as root in a container) | tested |
| `--state` default | [state] `defaultPath` | [state] "the state file's default path" | tested |
| Files replaced whole; mode kept (new 0644, 0600); root keeps the owner | [durable] `File.replace` | [durable] "replace syncs the new file, renames it into place…", "a failed sync leaves the old file…"; [process] "root: root's edit keeps the config file's owner and mode…" | tested |
| No other name: links refused | [durable] `ownFile` | [durable] "links are refused, for reading, replacing, and giving" | tested |
| Leftover temporaries removed by exact name, where no writer can own one | [durable] `removeTemporaries`; [state]; [config] `Edit.begin` | [durable] "leftover temporary files are removed by exact name…"; [state] "a start removes temporary files…"; [config] "an edit removes temporary files…" | tested |
| Format: lines in the commands' words; merging; `#`; quoting | [config] `parse`, `splitWords`, `writeWord` | [config] "good lines…", "words that need it are quoted, and read back"; [commands] "clients needing quotes…" | tested |
| CRLF reads as LF | [config] `parse` | [config] "CRLF line endings read as LF" | tested |
| Parsing strict and whole, each problem `PATH:LINE` | [config] `parse`, `readFrom` | [config] "bad lines are each reported with their line", "a map line given remotes of two earlier lines…" | tested |
| At most 16 MiB; no file is empty | [config] `max_size`, `read` | [config] "a file past 16 MiB is refused whole, a missing one is empty" | tested |
| Edits: `flock` of a 0600 `CONFIG.lock`, at most 5 s; fresh read; written only if changed and if it reads back | [durable] `lock`; [config] `Edit` | [durable] "edits lock a 0600 file of their own…"; [config] "an edit that wouldn't read back is refused…"; [commands] "commands edit the file…" | tested |
| Lock file made by root for the directory's owner | [durable] `lock` | [process] "root: root's edit keeps the config file's owner and mode, and gives its lock file to the directory's owner" | tested |
| Changed lines rewritten canonically, comments kept, others byte for byte | [config] `render` | [config] "edits keep comments and untouched lines…" | tested |
| Hand edits never overwritten | [config] `Edit.commit` | [config] "an edit refuses to overwrite a change saved since it read the file" | tested |
| Rereading on need, at most once a second, by identity | [daemon] `refresh`, `refreshAt`; [config] `identify` | [daemon] "hand edits apply when the rules are next needed…", "a hand edit applies as requests arrive…"; interop `hand-edit-applies`, `kernel-mount-rereads-hand-edit` | tested |
| Bad file: each problem logged once per change; rules kept; commands refuse | [daemon] `rereadIfChanged`; [config] `readFrom` | [daemon] "hand edits apply…"; [commands] "a bad file is refused…"; interop `bad-edit-keeps-rules` | tested |
| SIGHUP ignored | [daemon] `serve` (`sigwait` loop) | [process] "SIGHUP is ignored, and a hand edit still applies by reread" | tested |
| Limit: a save in the rename's instant is lost | | | n/a: a Limit |
| State format: `state N`, `monitor NAME ADDRESS`, `%XX` | [state] `render`, `decode` | [state] "the state number advances…"; [fuzz] "fuzz state file" | tested |
| State read once, at most 64 MiB; unknown lines refuse the start | [state] `open`, `max_size` | [state] "a state file past 64 MiB is refused, unread", "a state file znfsd didn't write is refused" | tested |
| Durable at once: the state number, each new host before its lock or grant | [state] `advance`, `store`; [nlm] `lockMonitored` | [state] "new hosts are written durably when synced…"; [nlm] "a host that can't be stored is refused its lock…", "storing one host holds up no other's lock" | tested |
| Dropped hosts marked, written with the next write; `forget` at once | [state] `flush`, `store` | [state] "new hosts are written durably…", "a failed write is retried by the next sync…" | tested |
| Limits: a crash keeps a dropped host; each write rewrites every host | | | n/a: Limits |

## Usage and status

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| The synopsis, as `help` prints | [usage.txt] (a copy of AGENTS.md's Usage) | [layering] "help's usage text is AGENTS.md's Usage block"; [cli] "no arguments means help" | tested |
| Aliases `ls`, `delete`, `rm` | [cli] `parseVerb` | [cli] "verb aliases" | tested |
| Host-name matching | | | missing: deferred ([DEVELOPMENT.md](../DEVELOPMENT.md#to-do)) |
| `host` and `*.domain` CLIENTs matched | | | missing: refused until built |

[activity]: ../src/znfsd/activity.zig
[build.zig]: ../build.zig
[callback]: ../src/libnfsd/callback.zig
[ci]: ../.github/workflows/ci.yml
[cli]: ../src/znfsd/cli.zig
[commands]: ../src/znfsd/commands.zig
[config]: ../src/znfsd/config.zig
[control]: ../src/znfsd/control.zig
[daemon]: ../src/znfsd/daemon.zig
[dist.sh]: ../.github/dist.sh
[durable]: ../src/znfsd/durable.zig
[ephemeral]: ../src/znfsd/ephemeral.zig
[exports]: ../src/libnfsd/exports.zig
[fh]: ../src/libnfsd/fh.zig
[files]: ../src/libnfsd/files.zig
[fuzz]: ../src/libnfsd/fuzz.zig
[interop]: ../test/interop/interop.zig
[known]: ../test/torture/known.zig
[layering]: ../src/layering.zig
[locks]: ../src/libnfsd/locks.zig
[main]: ../src/znfsd/main.zig
[mount]: ../src/libnfsd/mount.zig
[nfs]: ../src/libnfsd/nfs.zig
[nlm]: ../src/libnfsd/nlm.zig
[nsm]: ../src/libnfsd/nsm.zig
[portmap]: ../src/libnfsd/portmap.zig
[portmapper]: ../src/znfsd/portmapper.zig
[process]: ../test/process/process.zig
[quota]: ../src/libnfsd/quota.zig
[root]: ../src/libnfsd/root.zig
[rpc]: ../src/libnfsd/rpc.zig
[selftest]: ../test/torture/selftest.zig
[server]: ../src/libnfsd/server.zig
[service]: ../src/libnfsd/service.zig
[state]: ../src/znfsd/state.zig
[sys]: ../src/libnfsd/sys.zig
[torture-main]: ../test/torture/main.zig
[uncancelable]: ../src/libnfsd/uncancelable.zig
[usage.txt]: ../src/znfsd/usage.txt
[volumes]: ../src/libnfsd/volumes.zig
[zig.sh]: ../.github/zig.sh
