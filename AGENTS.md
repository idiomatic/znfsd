# znfsd

NFS v3 server daemon with few options and sensible defaults: run as one user, exports on its command line, nothing stored. A guide for agents: what znfsd does is specified in the docs below and in the code, each fact once, and this file restates none.

## Where each part is specified

* **Behavior** (scope, usage, the protocol, identity and access, exports, file handles, the portmapper, resource limits, files, the CLI, `serve`, and status): [docs/reference.md](docs/reference.md); its Usage block is `help`'s text, which [layering.zig](src/layering.zig) checks against [usage.txt](src/znfsd/usage.txt).
* **Mechanisms:** [ARCHITECTURE.md](ARCHITECTURE.md), which the reference cites by section (§); its module list is what [layering.zig](src/layering.zig) holds imports to.
* **Build, tests, CI, and releases:** [ARCHITECTURE.md](ARCHITECTURE.md) §14 (Rules, then How); commands and test tiers in [DEVELOPMENT.md](DEVELOPMENT.md).
* **Trust boundaries, secrets, and parsers of untrusted input:** [SECURITY.md](SECURITY.md).
* **The library:** [libnfsd's guide](src/libnfsd/README.md), whose Contract section is binding.
* **Test suites:** [znfst](test/torture/README.md), whose cases cite the reference line or RFC section they check; [process tests](test/process/README.md); [interoperability tests](test/interop/README.md); [performance tools](tools/perf/README.md).
* **Users' guide:** [README.md](README.md).
* **Plans, findings, and test results:** [DEVELOPMENT.md](DEVELOPMENT.md).

## Rules here

* **Language:** all code in Zig 0.17+. Builds need 0.17.1 or later (CI's pin): 0.17.0's IPv6 parser refuses valid addresses (`::ffff:a00:1`), so `serve` would refuse them in `--bind` and export clients.
* **No external library:** znfsd links only libc, so a musl build is fully static.
* **Code blocks:** Markdown code blocks are at most 60 columns wide (a Claude desktop app bug), save those a test holds identical to the code: [docs/reference.md](docs/reference.md)'s Usage block and [ARCHITECTURE.md](ARCHITECTURE.md)'s module list.
* **Docs:** keep [docs/reference.md](docs/reference.md), [README.md](README.md), [DEVELOPMENT.md](DEVELOPMENT.md), [ARCHITECTURE.md](ARCHITECTURE.md), [SECURITY.md](SECURITY.md), and [CHANGELOG.md](CHANGELOG.md) current with each change, and this file's map when a part moves; copy specifications to `docs/specifications/` and index them in its [README.md](docs/specifications/README.md).
* **Local files:** scratch output (fuzzing caches, cross-built binaries, `znfst --server`'s run directories) goes in `var/` (git-ignored).
* **Citations:** a test names the reference line (or RFC section) it checks, as `docs/reference.md, Section, Term`.
* **Shared host:** an exception to the Localhost rule: the host may be shared, and its local users other than the daemon's user and root aren't trusted ([SECURITY.md](SECURITY.md)), so loopback and the host's own addresses get no more trust than a remote host's; keep reserved ports, `*` leaving out the host, and the checks built on them.[^user-shared-host]

## Agent hazards

* **Fixed ports:** on the Mac, run znfsd on its fixed ports or register with its `rpcbind` only under the `nfs-ports` lock (`.coordination/README.md`); kernel clients and root portmappers run in VMs or containers ([DEVELOPMENT.md](DEVELOPMENT.md#test-tiers)), prepared clients saved as new layers.
* **Process tests:** unprivileged, on loopback ports the OS reports free, with `--no-portmap`; never the fixed ports, nor registering with a portmapper.
* **Root process tests:** `ZNFSD_PROCESS_ROOT=1` only in throwaway containers (CI's, and [DEVELOPMENT.md](DEVELOPMENT.md#test-tiers)'s command); never on macOS.

[^user-shared-host]: The user's decisions: reserved source ports unless `insecure`, and `*` without loopback (security audit at `ebc4ce1`), and the host's own addresses left out of `*` (2026-12-18, `dec3c9a`); confirmed as this exception on 2026-12-20.
