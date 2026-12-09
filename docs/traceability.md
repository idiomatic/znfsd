# Spec traceability

Each claim in [AGENTS.md](../AGENTS.md), split from its bullet, with the code that implements it and what checks it. Traced at `9ce5d1f` (2026-12-08); [DEVELOPMENT.md](../DEVELOPMENT.md#traceability-findings) holds the findings, and [its Traceability section](../DEVELOPMENT.md#traceability) says how to update this file.

Code is cited by file and symbol, tests by file and name (`zig build test -Dtest-filter=NAME` runs one; [process] tests run the built `znfsd` as a process, [test/process/](../test/process/README.md)), [znfst](../test/torture/README.md) cases by name, and [interop](../test/interop/README.md) tests by name; symbols and names survive edits that line numbers don't.

**Status:** `tested`, an automated test checks it (unit, process, znfst, or interop); `routine`, only a by-hand routine in [DEVELOPMENT.md](../DEVELOPMENT.md#routine) checks it; `partial`, part of the claim is checked, the note says which isn't; `untested`, built but nothing checks it; `missing`, not built; `n/a`, a rule for agents or docs, or a `Limit:`, not code.

| Status | Claims |
| --- | ---: |
| tested | 101 |
| routine | 4 |
| partial | 13 |
| untested | 4 |
| missing | 2 |
| n/a | 19 |

`missing` is host-name matching, deferred in AGENTS.md's Status. No code contradicts the spec.

## Requirements

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| NFS v3 and mountd integrated; no NLM or NSM | [nfs], [mount]; [daemon] `serve` | [selftest] "every suite against libnfsd in-process"; znfst `rpc.no-locking`; [process] "root: serve registers NFS and MOUNT alone, and unregisters as it stops"; interop `registers-nfs-and-mount-only` | tested |
| `znfsd portmap`, a process of its own | [portmapper] `run`; [service] `Portmapper` | [service] "a portmapper of its own serves UDP and TCP"; interop (its server's portmapper) | tested |
| Hosts Linux and macOS | [build.zig] `check` targets | `zig build check`; CI Fedora, Alpine, macOS | tested |
| Clients macOS 15.8+, Linux 6.12+, Windows 10+ | n/a | Interoperability routine (at `0f1ba9f`, before `60fb088`: macOS 27.2, Linux 7.2, Windows 11); interop (Linux 7.2, at `9ce5d1f`) | partial: the oldest versions, and macOS and Windows since `60fb088`, unchecked |
| Clients mount without network locks | n/a (the client's) | interop `kernel-local-locks` (`local_lock=all`) | partial: macOS's `locallocks` and Windows's `-o nolock` by hand only |
| libnfsd embeddable | [root]; [libnfsd guide](../src/libnfsd/README.md) | [root] "the guide's minimal server binds and serves until canceled", "everything the guide names exists, and the guide names nothing else" | tested |
| libnfsd: options default to empty UID lists; UIDs only, names the embedder's | [exports] `Options`, `Uids.parse`, `Uids.Names` | [exports] "options: UID lists" (empty defaults; a name without `Names` refused), "options: names, looked up in the embedder's database; digits a UID" | tested |
| Adopted connections: any family, every program, until closed or canceled, then closed | [server] `serveConnection` | [nfs] "a connection the embedder accepted carries MOUNT and NFS"; [fuzz] "fuzz connection" | tested |
| Adopted connections' AUTH_SYS taken as given | [server] `serveConnection` (unspecified address) | [quota] "peers count IPv4 whole, IPv6 by /64, and unspecified addresses not at all" | partial: an adopted call's identity not asserted |
| Trust boundaries | [SECURITY.md](../SECURITY.md) | Security review routine | n/a |
| Agent hazards | `.coordination/README.md` (the main worktree's, uncommitted) | | n/a |
| Docs kept current | | Documentation audit routine | n/a |

## Build

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| Zig 0.17+, libc linked, `std.Io` | [build.zig]; [main] `main` | every build | tested |
| `c_allocator`, Debug's checking one; `Io.Threaded` | [main] `main` | Debug test runs find leaks | partial: ReleaseSafe's allocator choice unchecked |
| Canceled tasks allocate and start tasks blocked, and pass `Canceled` on | [uncancelable] | the `Swallowing` tests in [server] and [service] ("an allocator swallowing a cancelation…") | tested |
| Layering, tests' imports included | [layering] | [layering] "modules depend one way…", "a new edge, a cycle, and an unlisted file are caught" | tested |
| Entry points (`build`, `test`, `process`, `process-build`, `torture`, `perf`, `interop`, `check`) | [build.zig] | CI runs `test` (the process tests included), `check`, `build`, `torture`, `interop` | partial: `perf` only by `check` |
| `check`: macOS and Linux (musl, glibc), x86_64 and aarch64 | [build.zig] `check` | `zig build check` | tested |
| znfst sees libnfsd only through `wire.zig` | [build.zig] (znfst's modules) | compile | tested |
| znfst cases cite a line or section | [torture-main] | [torture-main] "every case has a unique name … and a spec" | tested |
| `--target` requires `--profile` | [torture-main] `parseArgs` | | untested |
| Open findings XFAIL; XPASS fails the run | [torture-main]; [known] | [selftest] "every expected failure names a case" | partial: XPASS failing the run unchecked |
| Process tests: the built znfsd unprivileged, OS-chosen loopback ports, `--no-portmap`, a `/tmp` run directory; never the fixed ports nor a portmapper; every daemon stopped and reaped | [process] `Daemon` | `zig build test`, on macOS and in CI | tested |
| Root process tests: only on Linux as root with `ZNFSD_PROCESS_ROOT=1` and nothing at `127.0.0.1:111`, else skipped; `serve` as root without `--run-as` (serving as root, changing owners), `serve --run-as`, `portmap --run-as` on 111; never on macOS | [process] (the `root:` tests) | CI (Fedora, Alpine) sets the opt-in; skipped on macOS | tested |
| interop: root on Linux; the server unprivileged, in a namespace with `znfsd portmap`; timeouts | [interop] `Ctx.startNamespace`, `startServer`, `asUser` | CI Fedora and Alpine; a Fedora 45 VM at `9ce5d1f` | tested |
| Kernel groups skip, or fail with `INTEROP_REQUIRE_KERNEL=1` | [interop] `requireKernel`, `skipKernel` | [interop] "INTEROP_REQUIRE_KERNEL takes only 0 and 1"; CI (required) | tested |
| CI: Fedora, Alpine (x86_64, aarch64) as root; macOS; fuzzing 100K and 20M weekly, 5 h | [ci] | CI | tested |
| Docs-only changes skip CI, save ARCHITECTURE.md and AGENTS.md; tags never | [ci] `on.push.paths` | | routine: seen on pushes |
| Pins: actions by commit, images by digest, Zig by SHA-256; token read-only outside release | [ci]; [zig.sh] | | untested: no check rejects an unpinned action |
| Version in `build.zig.zon` only, `--version` | [build.zig] `build_options`; [main] | [main] "help and --version"; CI `znfsd --version` | tested |
| Release tag must match version and CHANGELOG section | [ci] `release-check` | | routine: runs only on tags |
| Archives: platforms, contents (no `examples/`), `SHA256SUMS`, provenance | [dist.sh]; [ci] `release` | | routine: runs only on tags |

## Network and portmapper

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| Ports 2049 and 20048, TCP and UDP at every `--bind` | [service] `Ports`, `run`, `listen` | [root] "defaults are AGENTS.md's values"; [service] "register with an existing portmapper, serve, and unregister" | tested |
| Default binds `0.0.0.0` and `::`, one dual-stack `::` | [daemon] `parseBinds`; [service] `effectiveBinds` | [service] "both unspecified addresses become one dual-stack address" | tested |
| Any port collision fails | [service] `listen`, `inUse` | [service] "a port taken, over UDP or TCP, fails the start, naming it" | tested |
| Any registration collision fails | [service] `register` | [service] "a refused registration undoes the others" | tested |
| `serve` registers NFS and MOUNT at `127.0.0.1:111`, waking macOS's `rpcbind` | [service] `probe`, `register`; [portmap] `wakeMacos` | [process] "root: serve registers NFS and MOUNT alone…"; interop `registers-nfs-and-mount-only`; the macOS wake by the Interoperability routine | tested |
| No portmapper: warns, naming `rpcbind`, `znfsd portmap`, `--no-portmap`, and serves unregistered; `--no-portmap` neither registers nor warns | [service] `run` (`.optional`, `Config.unregistered`); [daemon] `Unregistered` | [service] "no portmapper fails, as root too, unless optional, which says so, or off"; [daemon] "serve's ports, binds, and portmapper from its arguments" (`.optional`, `.off`); [process] "serve with no portmapper warns, naming…, and serves" (Linux only) | tested |
| `serve` never serves a portmapper; `--no-portmap` doesn't register | [daemon] `serve` | [daemon] "serve's ports, binds, and portmapper from its arguments"; every [process] test runs with `--no-portmap` | tested |
| Several instances on other ports, one registered (inferred for Windows) | [cli] `parseServe` (`--nfs-port`, `--mount-port`) | [process] (each daemon on ports of its own); [service] "a refused registration undoes the others" | partial: two `serve`s at one portmapper not run together |
| `portmap`: v2 on UDP and TCP at each `--bind`, port 111 unless `--port` | [portmapper] `start`; [service] `Portmapper.bind`; [cli] `parsePortmap` | [cli] "portmap takes global binds, --port, and --run-as"; [service] "a portmapper of its own serves UDP and TCP" | tested |
| `portmap` until SIGINT or SIGTERM, exit 0 | [portmapper] `run` | [process] "portmap ends with exit 0 on SIGINT and SIGTERM" | tested |
| `portmap --run-as` drops root once bound, gives nothing | [portmapper] `start` | [process] "root: portmap --run-as drops root once bound, and still serves" | tested |
| `portmap` exits 1 where one answers, or a port is taken | [portmapper] `start` | [portmapper] "portmap refuses to start where a portmapper answers"; [service] "a portmapper of its own refuses to start where one answers" | partial: a taken port unchecked here (see [service]'s) |
| Table: SET and UNSET only from loopback | [portmap] `Owner.of`, `isLocal` | [portmap] "only local callers change the table…" | tested |
| DUMP over UDP only to loopback | [portmap] `handleCall` | [portmap] "DUMP over UDP answers only loopback" | tested |
| At most 1024 mappings, the last 64 the superuser's | [portmap] `Server.set` | [portmap] "the table holds at most max_mappings…" | tested |
| DUMP fits a 64 KiB record | [portmap] `max_dump`; [service] `PortmapConfig` | [portmap] "replies get only the room they need…"; [root] "defaults…" | tested |
| Maps itself | [service] `Portmapper.bind` | [service] "a portmapper of its own serves UDP and TCP" | tested |
| CALLIT answers PROC_UNAVAIL | [portmap] `handleCall` | [portmap] "CALLIT is unavailable…" | tested |
| `portmap`'s TCP limited as the daemon's | [service] `serveAll` (the process pool) | | untested |
| Owners: reserved port is the superuser's, else `unknown`; on macOS always `unknown` | [portmap] `Owner.of`, `ReservedPorts` | [portmap] "only local callers change the table…", "on macOS, where any user binds a reserved port…" | tested |
| SET over any mapping false; UNSET of another's false unless superuser | [portmap] `Server.set`, `unset` | [portmap] "other local users can't unset or replace…" | tested |
| Limit: `serve`'s registrations, started as its user, are `unknown`'s | | | n/a: a Limit |
| Limit: a restarted `portmap` forgets registrations | [portmap] `Server` (memory only) | | n/a: a Limit |
| Outgoing calls: random XIDs, replies only from the address called | [portmap] `Client.call` | [portmap] "GETPORT replies count only from the portmapper"; [fuzz] "fuzz replies" | tested |

## Identity and access

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| One user: every access the daemon's (its starter's or `--run-as`'s); never acting as a caller | [nfs] (no credential changes); [sys] | [nfs] "procedures answer by class…"; znfst `exports.new-files-daemons`; [process] "UID lists: a writer writes…" | tested |
| Privilege: none needed; `serve` runs as whoever starts it, root included, its UID the default writer | [daemon] `prepare`; [users] `runAs` (`.stay`) | [process] "root: serve as root without --run-as serves as root, UID 0 its writer, and gives files away"; [daemon] "serve's default writer is its own user, root's too, and names are the system's" (as root in CI) | tested |
| Limit: served as root, every writer acts with root's access within the exports | | | n/a: a Limit |
| `--run-as USER`: binds, then takes USER's UID, GID, and groups for good before serving, keeping no capability; a UID 0 USER keeps root; not as root, one's own user changes nothing and another exits 2; no such user exits 2; `portmap --run-as` likewise | [users] `runAs`, `lookup`, `become`; [daemon] `prepare`, `Drop`; [portmapper] `start`; [service] `Config.after_bind` | [process] "root: serve --run-as drops root once bound, serves as its user, and unregisters" (every thread's IDs, groups, and capabilities), "root: serve --run-as root keeps root and serves"; [users] "--run-as: none or one's own user stays; another needs root; no user is refused"; [daemon] "--run-as: root becomes the user…", "serve's usage errors…"; [portmapper] "portmap's usage errors print its synopsis", "portmap --run-as of its own user, without root, changes nothing" | tested |
| Ports above 1024, no privilege needed | [service] `Ports` | every [process] and znfst `--server` run, unprivileged | tested |
| UID lists: `writers`, `readers`, IDs joined by `+`, `*` (alone or among IDs), nothing for none; defaults the daemon's user's UID and none; a writer reads; UID 0 ordinary; GIDs ignored | [exports] `Uids`, `Options.mayRead`, `mayWrite`, `apply`; [arguments] `parseExport` | [exports] "options: UID lists" (`*+1` all); [arguments] "exports: path only, options, clients, and escapes", "options: writers and readers only, as IDs joined by +, *, or nothing"; [daemon] "serve's default writer is its own user, and names are the system's"; [process] "by default, an export is the daemon's own UID's alone, as its log says", "empty lists admit no one, not even the daemon's own UID", "UID lists: writers=* admits every UID, and UID 0 only as listed", "root: serve --run-as drops root…" (the default writer `--run-as`'s); znfst `exports.uid-zero` | partial: GIDs ignored not asserted |
| User names: digits a UID, others a name, looked up once at start (`getpwnam`); an unknown name exits 2, naming it | [exports] `Uids.parse`; [arguments] `Context`, `table`; [users] `System` | [exports] "options: names, looked up in the embedder's database; digits a UID"; [arguments] "options: user names, looked up as their UIDs; digits a UID; an unknown name named"; [users] "the system's database: root by name, and back"; [process] "a user name in writers stands for its UID", "a bad export exits 2, naming it, without the synopsis or binding a port" | tested |
| Start: each rule logged as resolved, names beside UIDs | [arguments] `writeRules`; [daemon] `serve` | [arguments] "each rule logged as resolved: defaults, names beside UIDs, all, and none"; [process] "by default, an export is the daemon's own UID's alone, as its log says", "a user name in writers stands for its UID" | tested |
| Limit: a name means its server UID; hosts must share UIDs | | | n/a: a Limit |
| Limit: static musl builds read `/etc/passwd` alone | | | n/a: a Limit |
| Procedures by class: any admitted caller, readers, writers; else ACCES | [nfs] `Class`, `classOf`, `find` | [nfs] "procedures answer by class: any admitted caller, readers, or writers", "RENAME's and LINK's second handle needs a writer under its own rule"; znfst `exports.writer`, `exports.reader`, `exports.other-uid`, `exports.ro-refusals`; [process] "UID lists: a writer writes, a reader reads but can't write, and others can't look up"; interop `kernel-uid-lists` | tested |
| ACCESS: by list, within the daemon's own access; nothing for others | [nfs] `accessFor` | [nfs] "ACCESS grants by UID list, as far as the daemon's own access goes"; znfst `exports.access-by-list`, `exports.other-uid`, `exports.ro-access` | tested |
| Owners shown as stored; new files the daemon's with the client's mode | [nfs] `create`, `mkdir` | [nfs] "SETATTR's owner changes go to the OS…" (new files); znfst `exports.new-files-daemons`; interop `kernel-rename` | tested |
| SETATTR of another owner or group goes to the OS (`fchownat`), `EPERM` as PERM; the file's own changes nothing | [nfs] `applySattr`; [sys] `chownIn` | [nfs] "SETATTR's owner changes go to the OS: root's give files away, a user's only its groups, the file's own nothing" (as root in CI, unprivileged on macOS); znfst `nfs.setattr-owner`; [process] "a writer writes a file made read-only, a reader can't, and a user's daemon can't give it away", "root: serve as root without --run-as…" (gives a file away); interop `kernel-cp-a`, `kernel-rsync` (owners matching) | tested |
| Owner override: for writers, on files the daemon owns | [sys] `openOwned`; [nfs] | [nfs] "the owner override is for writers only", "CREATE UNCHECKED truncates for writers, by the owner override"; [sys] "an owner opens their own file whatever its mode", "owner overrides at once…", "an override held up on one file…"; znfst `nfs.owner-override`, `nfs.owner-override-reader` | tested |
| Limit: one owner for every file | | | n/a: a Limit |
| AUTH_NONE: UID and GID 65534, admitted by 65534 or `*`; a non-empty body AUTH_BADCRED; MNT lists AUTH_SYS alone; NFS's other flavors AUTH_TOOWEAK; MOUNT reads no credentials | [nfs] `Nfs.handle`, `anonymous_id`; [mount] (MNT's flavor list) | [nfs] "AUTH_NONE is nobody (65534): admitted as the lists admit it; other flavors too weak"; znfst `rpc.auth-none`, `mount.export-root` (flavors); [process] "AUTH_NONE is 65534: a writer where writers list it, a stranger elsewhere" | tested |
| Limit: UID lists trust AUTH_SYS | | | n/a: a Limit |

## Exports

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| On the command line only: syntax, `\:`, defaults, `--group` merging | [arguments]; [cli] `parseServe` | [arguments] "exports: path only, options, clients, and escapes", "groups"; [cli] "serve options, repeated groups, and exports" | tested |
| Nothing stored; changing exports is a restart | [daemon] `serve` | [process] "the write verifier … and the root handle survives"; interop `kernel-restart` | tested |
| Checks: PATH exists, canonical; repeats, unknown groups, host and `*.domain` exit 2 naming the argument(s); groups hold groups, transitively; a cycle exits 2 naming its groups | [arguments] `table`, `flatten`; [exports] `Table.check` (`unknown_group`, `group_cycle`) | [arguments] "the table: canonical paths, merged groups, and every bad argument named", "groups in groups: flattened, a member naming no group named, and cycles named"; [exports] "check finds what libnfsd assumes a table doesn't hold", "check allows groups in groups, and names the groups of each cycle"; [daemon] "serve's usage errors…" (a cycle); [process] "a bad export exits 2, naming it, without the synopsis or binding a port" | tested |
| No exports: `serve` runs, logging it, every MNT ACCES | [cli] `parseServe`; [daemon] `serve` | [cli] "serve options, repeated groups, and exports"; [arguments] "no exports: an empty table"; [process] "serve with no exports runs, refusing every MNT, as its log says" | tested |
| Always sync, crossmnt, no subtree check, AUTH_SYS (and AUTH_NONE) | [nfs]; [rpc] `decodeCall` | [nfs] "handles to files on a file system mounted in an export…"; znfst `rpc.auth-none` | tested |
| Strangers: ACCES from MNT and any handle, before resolving | [nfs] `find`; [mount] `mnt` | [nfs] "hosts no rule covers get ACCES for any handle, stale or not"; znfst `mount.hidden`, `handle.not-admitted` | tested |
| MNT: links resolved first, then ACCES unless inside an admitting export; UID lists don't apply | [mount] `mnt` | [mount] "mount, list, and unmount"; znfst `mount.outside`, `mount.link-out`, `mount.dangling-link`, `mount.dotdot`, `exports.mnt-any-uid` | tested |
| MOUNT versions 1–3, MNT in 3 only | [mount] `handleCall` | [mount] "mount, list, and unmount"; znfst `mount.version-1` | tested |
| `..` at an export root answers the root | [nfs] `lookup` | znfst `nfs.lookup-dotdot-at-root` | tested |
| EXPORT and DUMP show only the caller's | [mount] `handleCall` | [mount] "mount, list, and unmount"; znfst `mount.export-list`, `mount.dump-own` | tested |
| Most specific CLIENT wins, whole; `@GROUP` matching through the groups it holds | [exports] `Table.match`, `Client.rank`, `Client.groupMatches` | [exports] "the most specific client wins, whole", "groups match through the groups they hold, and cycles end" | tested |
| CLIENT keys canonical, host bits cleared | [exports] `Client.parse`, `format` | [exports] "parse clients", "format clients as written"; [arguments] "the table…" (repeats by canonical key) | tested |
| Host and `*.domain` CLIENTs refused | [arguments] `table` | [arguments] "the table: … every bad argument named" | tested |
| Nested exports: the longest exported path | [exports] `Table.exportOf` | znfst `exports.nested-root-handle`; [nfs] "a file reached through two exports keeps each one's rules" | tested |
| Another spelling of a root reaches it only under its rules | [exports] `Table.respell` | [nfs] "case-variant names reach a nested export only under its rule", "a handle made up for a case-variant…" | tested |
| Export roots: RENAME, RMDIR, LINK onto answer ACCES | [exports] `holdsRoot`, `takesRootsPlace`; [nfs] `rename`, `rmdir`, `link` | [nfs] "export roots can't be renamed, removed, or replaced from a parent export"; znfst `exports.root-rename-rmdir`, `exports.holder-rename`, `exports.onto-root` | tested |
| Paths reached following no link in any component | [sys] `openSafe`, `Parent.open` | [sys] "safe opens refuse links in any component…"; [nfs] "handles don't reach through links put mid-path" | tested |

## NFS procedures

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| READDIR: TOOSMALL when no entry fits; `dircount` a hint | [nfs] `list`, `fit` | [nfs] "READDIR sends one entry past dircount, and too small a maxcount is TOOSMALL"; znfst `dir.toosmall`, `dir.toosmall-long-name`, `dir.dircount-hint` | tested |
| Cookie verifier as sent or byte-reversed | [nfs] `verifierMatches` | [nfs] "a continued READDIR takes its verifier as sent or byte-reversed…"; znfst `dir.reversed-verifier` | tested |
| FSINFO values and properties | [nfs] `fsinfo` | [nfs] "FSINFO offers 1 MiB transfers, preferring 64 KiB writes"; znfst `nfs.fsinfo` | tested |
| Limit: macOS writes slowly past 128 KiB | | Performance baseline routine | n/a: a Limit |
| CREATE UNCHECKED of an existing file: only the size, for writers | [nfs] `truncateExisting` | [nfs] "CREATE UNCHECKED over an existing file applies only the size", "CREATE UNCHECKED truncates for writers…"; znfst `nfs.create-unchecked`, `nfs.create-unchecked-reader` | tested |
| Link targets up to `PATH_MAX`, NAMETOOLONG past | [nfs] `symlink`, `readlink` | [nfs] "link targets as long as the host allows, and no longer"; znfst `nfs.symlink-too-long` | tested |
| Names decoded at any length; NAMETOOLONG past 255 | [nfs] `lookup`, `where` | [nfs] "names too long for the host are NAMETOOLONG…"; znfst `nfs.name-too-long` | tested |
| MOUNT dirpaths past 1024 GARBAGE_ARGS | [mount] `handleCall` (`max_path`) | [mount] "dirpaths past MNTPATHLEN are GARBAGE_ARGS" | tested |

## Writes and sync

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| UNSTABLE writes by COMMIT, others before the reply | [nfs] `write`, `commit` | znfst `nfs.write-stable`, `nfs.write-unstable-commit`; [nfs] "SETATTR and COMMIT sync a program while it runs" | partial: FILE_SYNC's `fsync` not seen by a sync log |
| WRITE's wcc has no pre-op attributes | [nfs] `write` | [nfs] "WRITE replies carry post-op attributes but no pre-op ones…"; znfst `nfs.write-no-pre-op` | tested |
| Write verifier: the start time | [nfs] `startVerifier`, called by [daemon] `serve` | [nfs] "the start verifier is the real clock's time"; [process] "the write verifier is constant within a run and changes at each start…" | tested |
| Directory changes synced before the reply, both of RENAME's | [nfs] `synced`, `sync`; [sys] `syncDir` | [nfs] "directory changes reach stable storage before their replies" | tested |
| A failed sync answers IO | [nfs] `sync` | | untested: no test makes a sync fail |
| New files and directories synced; retransmitted EXCLUSIVE CREATE syncs again | [nfs] `createNew`, `createExclusive`, `mkdir` | [nfs] "directory changes reach stable storage…"; znfst `nfs.create-exclusive` | tested |
| SETATTR synced; a failed sync answers IO with wcc | [nfs] `setattr`, `syncChanged` | [nfs] "attribute changes reach stable storage before their replies" | partial: the failure path unchecked |
| Limit: links, devices, FIFOs reach storage with their directory | | | n/a: a Limit |
| Limit: `syncfs` for directories the daemon may not read | [sys] `syncFileSystem` | [nfs] "directory changes need only write and search permission on the directory" | n/a: a Limit |
| Limit: macOS link attributes with the directory's sync | [sys] `syncFileSystem` | | n/a: a Limit |

## File handles

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| 64 bytes, format version 2 | [fh] `Handle` | [fh] "round trip, and reject other versions and sizes"; znfst `handle.wrong-length`, `handle.old-version` | tested |
| Survive renames and restarts | [files] `resolve` | [nfs] "handles outlive the server, and changes made on it, but not their files"; znfst `handle.survives-rename`; interop `kernel-restart` | tested |
| Fileids unique per export across file systems | [nfs] `fileid` | [nfs] "fileids stay inodes on the export root's file system, and differ elsewhere" | tested |
| Generation: a remade file is a different file | [sys] `birthGen` | [files] "a file remade with its inode number reused is a different file"; znfst `handle.stale-after-recreate` | tested |
| Filesystem ID from the UUID, else the device | [volumes] `idOf`; [sys] `volumeOf` | [volumes] "a file system's ID is stable, and found by scanning"; Interoperability routine (Btrfs renumbering) | tested |
| Resolution confined to the export; else STALE | [files] `resolve` | znfst `handle.wrong-export`, `handle.forged-inode`; [fuzz] "fuzz dispatch" (forged handles) | tested |
| Last-known paths: memory, moved by renames, two generations of 65536 paths and 16 MiB | [files] `Generations` (`max_paths`, `max_bytes`), `moveDir` | [files] "the cache stays bounded, keeping what's used", "renaming a directory moves the paths beneath it" | partial: the values themselves unasserted |
| Kernel resolution: macOS needs nothing; Linux uses `CAP_DAC_READ_SEARCH` when it has it, as root does, or granted alone; `--run-as` gives it up with root | [files] `byKernel`; [sys] `openByHandle`, `pathById` | [nfs] "handles outlive the server…" (as root in CI; unprivileged on macOS); by hand at `9ce5d1f` (a Fedora 45 VM, `AmbientCapabilities=CAP_DAC_READ_SEARCH` alone, and without) | routine: the ambient capability by hand only |
| Limits: FAT/exFAT reuse, clock tick, UUID clones, no capability, connectable handles | | the no-capability Limit seen by hand at `9ce5d1f` | n/a: Limits |
| Remounts keep their ID; macOS forgets unmounted devices at most once a second | [volumes] `pruneUnmounted`, `forgetIfUnmounted` | [volumes] "a file system remounted under another device number keeps its ID", "a device number mounted again is learned again" | tested |
| Limit: macOS device numbers reused within a second | | | n/a: a Limit |

## Limits on clients

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| Per address: IPv6 by /64, IPv4-mapped as IPv4, unspecified in none; reserves for those holding few | [quota] `peerOf`, `Limits.admits` | [quota] "peers count IPv4 whole…", "the reserve goes to peers holding little" | tested |
| Per /48: mount records, four addresses' limits and reserve share | [quota] `siteOf`, `admitsHeld`, `site_share` | [quota] "a site's peers share…"; [mount] "mount records are limited per IPv6 /48 too" | tested |
| Mount records: memory, canonical, a stranger's UMNT trims only | [mount] `mnt`, `forgetWhere`, `trimmedPath` | [mount] "a stranger's UMNT removes its record without resolving the path"; znfst `mount.umnt` | tested |
| Mount records 256, 16384, last 2048 for under 16; SERVERFAULT past; restored exempt | [mount] `Mount.limits`, `add`, `restore` | [mount] "mount records are limited per address and in all"; [root] "defaults…" | tested |
| TCP: 1024 connections, half the descriptor limit, 128 per address | [server] `Pool`, `descriptorCap`; [main] (raise limit) | [server] "connections from one address are capped…", "listeners sharing a pool share its connection cap"; [root] "defaults…"; [process] "connections are capped at half the descriptor limit…" | tested |
| Accepting backs off while descriptors run out | [server] `serveTcp` (`backoff`) | [process] "accepting backs off while descriptors run out, and resumes once they free" | tested |
| 16 calls per connection, replies by XID | [server] `ConnectionOptions.max_calls`, `answer` | [server] "a connection answers calls concurrently, replies matched by XID"; znfst `record.pipelined` | tested |
| Timeouts: write 2 min, record 30 s, idle 6 min | [server] `ConnectionOptions` | [server] "a peer that stops reading replies is closed", "a record whose next bytes don't come is closed…", "an idle connection is closed"; [root] "defaults…"; znfst `record.half-sent` | tested |
| Wire bounds: records, datagrams, AUTH_SYS, AUTH_NONE's empty body | [server]; [rpc] `AuthSys.decode`, `max_auth_bytes`; [nfs] `Nfs.handle` | [rpc] "AUTH_SYS round trip and limits", "record marking joins fragments and limits size"; znfst `rpc.auth-badcred`, `rpc.auth-none`, `record.largest`, `record.oversize-announced` | tested |
| Logs throttled, once a second, counting the rest | [server] `throttled` | [server] "throttled messages are logged at most once a second…" | tested |
| Buffer budget 256 MiB, 64 MiB per address | [server] `Pool`, `reserve` | [server] "calls wait for room in their pool", "calls from one address wait for its room…"; [root] "defaults…" | tested |
| Limits: many addresses, forged UDP sources | | | n/a: Limits |

## Daemon

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| SIGINT or SIGTERM ends `serve` and `portmap`, exit 0 once unregistered | [daemon] `serve` (`sigwait`); [portmapper] `run` | [process] "SIGINT and SIGTERM each end serve with exit 0, start after start", "portmap ends with exit 0 on SIGINT and SIGTERM", "root: serve registers NFS and MOUNT alone, and unregisters as it stops" | tested |
| SIGHUP ignored; no control socket, `stop`, live view, or reload | [daemon] `serve`; [portmapper] `run`; [cli] | [process] "SIGHUP is ignored", "portmap ignores SIGHUP, and ends with exit 0 on SIGINT and SIGTERM"; [cli] "removed options and commands are unknown" | tested |
| Limit: SIGINT kept ignored when started ignored | | | n/a: a Limit |
| Storage: none | [daemon] (writes no file) | [cli] "removed options and commands are unknown" (`--config`, `--state`, `--socket`) | partial: the absence of writes not asserted |
| Exit 0, 1, 2; a usage error prints the command's synopsis, the globals', or the whole usage | [main] `runReporting`; [cli] `writeUsageError`, `writeSynopsis` | [main] "failures exit 1, and usage errors 2 with the command's synopsis"; [cli] "usage errors show the command's synopsis, or the global options'"; [daemon] "serve's usage errors print its synopsis…"; [portmapper] "portmap's usage errors print its synopsis" | tested |
| A bad value exits 2 naming it, without the synopsis (`--bind`, an export, `--run-as`, a user name) | [daemon] `prepare`, `runAs`, `parseBinds`; [arguments]; [portmapper] `start` | [daemon] "serve's usage errors print its synopsis, and bad values name themselves without it"; [process] "a bad export exits 2, naming it, without the synopsis or binding a port"; [portmapper] "portmap's usage errors print its synopsis" (`--bind hal`) | tested |

## Usage and status

| Claim | Code | Checked by | Status |
| --- | --- | --- | --- |
| The synopsis, as `help` prints | [usage.txt] (a copy of AGENTS.md's Usage) | [layering] "help's usage text is AGENTS.md's Usage block"; [cli] "no arguments means help" | tested |
| Host-name matching | | | missing: deferred ([DEVELOPMENT.md](../DEVELOPMENT.md#to-do)) |
| `host` and `*.domain` CLIENTs matched | | | missing: refused until built |
| Deferred: NFS v4, file-system backends | | | n/a |
| Removed (2026-12-08): NLM, NSM, stored state, the socket and commands, acting as callers, squash, maps, `ro`/`rw` | (deleted) | [cli] "removed options and commands are unknown"; znfst `rpc.no-locking`; [arguments] "options: writers and readers only…" | tested |

[arguments]: ../src/znfsd/arguments.zig
[build.zig]: ../build.zig
[ci]: ../.github/workflows/ci.yml
[cli]: ../src/znfsd/cli.zig
[daemon]: ../src/znfsd/daemon.zig
[dist.sh]: ../.github/dist.sh
[exports]: ../src/libnfsd/exports.zig
[fh]: ../src/libnfsd/fh.zig
[files]: ../src/libnfsd/files.zig
[fuzz]: ../src/libnfsd/fuzz.zig
[interop]: ../test/interop/interop.zig
[known]: ../test/torture/known.zig
[layering]: ../src/layering.zig
[main]: ../src/znfsd/main.zig
[mount]: ../src/libnfsd/mount.zig
[nfs]: ../src/libnfsd/nfs.zig
[portmap]: ../src/libnfsd/portmap.zig
[portmapper]: ../src/znfsd/portmapper.zig
[process]: ../test/process/process.zig
[quota]: ../src/libnfsd/quota.zig
[root]: ../src/libnfsd/root.zig
[rpc]: ../src/libnfsd/rpc.zig
[selftest]: ../test/torture/selftest.zig
[server]: ../src/libnfsd/server.zig
[service]: ../src/libnfsd/service.zig
[sys]: ../src/libnfsd/sys.zig
[torture-main]: ../test/torture/main.zig
[uncancelable]: ../src/libnfsd/uncancelable.zig
[usage.txt]: ../src/znfsd/usage.txt
[users]: ../src/znfsd/users.zig
[volumes]: ../src/libnfsd/volumes.zig
[zig.sh]: ../.github/zig.sh
