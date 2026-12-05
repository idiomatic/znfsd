#!/bin/sh
# Builds one platform's release archive, in dist/:
#   znfsd-VERSION-NAME.tar.gz   bin/znfsd, README.md, LICENSE,
#                               CHANGELOG.md, and examples/znfsd.conf
# NAME names the platform; any further arguments go to `zig build` (such
# as -Dtarget=...). The archive is smoke-tested on the building host:
# `znfsd --version` must print the version in build.zig.zon, and
# `znfsd help` must succeed. Run from the repository root.
set -eu
name=$1
shift
version=$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' build.zig.zon)
[ -n "$version" ] || { echo "dist.sh: no version in build.zig.zon" >&2; exit 1; }
stage=dist/stage-$name
pkg=znfsd-$version-$name
rm -rf "$stage" "dist/$pkg" "dist/$pkg.tar.gz"
zig build -Doptimize=ReleaseSafe --prefix "$stage" "$@"

mkdir -p "dist/$pkg/bin" "dist/$pkg/examples"
cp "$stage/bin/znfsd" "dist/$pkg/bin/"
cp README.md LICENSE CHANGELOG.md "dist/$pkg/"
cp examples/znfsd.conf "dist/$pkg/examples/"

said=$("dist/$pkg/bin/znfsd" --version)
[ "$said" = "znfsd $version" ] || { echo "dist.sh: --version said '$said', not 'znfsd $version'" >&2; exit 1; }
"dist/$pkg/bin/znfsd" help >/dev/null
echo "$said: smoke test passed"

tar -C dist -czf "dist/$pkg.tar.gz" "$pkg"
rm -rf "$stage" "dist/$pkg"
echo "dist/$pkg.tar.gz"
