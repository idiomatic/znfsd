# znfsd

NFS v3 server daemon with few options and sensible defaults: run as one user, exports on its command line, nothing stored. A guide for agents: what znfsd does is specified in the docs below and in the code, each fact once, and this file restates none.

## Where each part is specified

* **Behavior** (scope, the command line, the portmapper, identity and access, exports, NFS procedures, writes and sync, file handles, limits on clients, the daemon, and status): [docs/reference.md](docs/reference.md); its Usage block is `help`'s text, which [layering.zig](src/layering.zig) checks against [usage.txt](src/znfsd/usage.txt).
* **Mechanisms:** [ARCHITECTURE.md](ARCHITECTURE.md), which the reference cites by section (§); its module list is what [layering.zig](src/layering.zig) holds imports to.
* **Build and test** (language, runtime, entry points, test suites, CI, supply chain, releases): [ARCHITECTURE.md](ARCHITECTURE.md) §11 and §14; commands and test tiers in [DEVELOPMENT.md](DEVELOPMENT.md).
* **Trust and parsers of untrusted input:** [SECURITY.md](SECURITY.md).
* **The library:** [libnfsd's guide](src/libnfsd/README.md).
* **Test suites:** [znfst](test/torture/README.md), whose cases cite the reference line or RFC section they check; [process tests](test/process/README.md); [interoperability tests](test/interop/README.md); [performance tools](tools/perf/README.md).
* **Users' guide:** [README.md](README.md).
* **Plans, findings, and test results:** [DEVELOPMENT.md](DEVELOPMENT.md).

## Rules here

* **Docs:** keep [docs/reference.md](docs/reference.md), [README.md](README.md), [DEVELOPMENT.md](DEVELOPMENT.md), [ARCHITECTURE.md](ARCHITECTURE.md), [SECURITY.md](SECURITY.md), and [CHANGELOG.md](CHANGELOG.md) current with each change, and this file's map when a part moves; copy specifications to `docs/specifications/` and index them in its [README.md](docs/specifications/README.md).
* **Citations:** a test names the reference line (or RFC section) it checks, as `docs/reference.md, Section, Term`.

## Agent hazards

* **Fixed ports:** on the Mac, run znfsd on its fixed ports or register with its `rpcbind` only under the `nfs-ports` lock (`.coordination/README.md`); kernel clients and root portmappers run in VMs or containers ([DEVELOPMENT.md](DEVELOPMENT.md#test-tiers)), prepared clients saved as new layers.
* **Process tests:** unprivileged, on loopback ports the OS reports free, with `--no-portmap`; never the fixed ports, nor registering with a portmapper.
* **Root process tests:** `ZNFSD_PROCESS_ROOT=1` only in throwaway containers (CI's, and [DEVELOPMENT.md](DEVELOPMENT.md#test-tiers)'s command); never on macOS.
