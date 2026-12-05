# Sourced in CI (Linux containers and macOS runners): installs Zig
# $ZIG_VERSION, refusing a tarball whose SHA-256 isn't the pinned one, and
# puts it on PATH (and, in a GitHub Actions step, on later steps' PATH).
# It installs in $RUNNER_TEMP on a runner, else /opt (as root in a
# container).
#
# The sums are those ziglang.org publishes in
# https://ziglang.org/download/index.json, for the tarballs at
# https://ziglang.org/download/VERSION/zig-ARCH-OS-VERSION.tar.xz; when
# they were pinned (2026-12-04), every tarball's minisign signature
# (VERSION/zig-ARCH-OS-VERSION.tar.xz.minisig) was checked against the key
# https://ziglang.org/download/ gives,
# RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U (the Linux ones'
# then; the macOS ones', file and trusted comment, the same day, with
# OpenSSL's Ed25519 over the BLAKE2b-512 prehash), and its SHA-256 against
# the index. A new ZIG_VERSION needs new sums here.
case "$ZIG_VERSION-$(uname -m)-$(uname -s)" in
  0.17.1-x86_64-Linux) zig_sha256=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a ;;
  0.17.1-aarch64-Linux) zig_sha256=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795 ;;
  0.17.1-x86_64-Darwin) zig_sha256=9af07b20319fbd0c92ee46ad23e81d6a782b1aaea2cfb8dcbff35f1d2c7ddbb7 ;;
  0.17.1-arm64-Darwin) zig_sha256=75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d ;;
  *) echo "no pinned SHA-256 for Zig $ZIG_VERSION on $(uname -m) $(uname -s)" >&2; exit 1 ;;
esac
case "$(uname -s)" in
  Linux) zig_os=linux ;;
  Darwin) zig_os=macos ;;
esac
case "$(uname -m)" in
  arm64) zig_arch=aarch64 ;;
  *) zig_arch=$(uname -m) ;;
esac
zig_name="zig-$zig_arch-$zig_os-$ZIG_VERSION"
zig_dest=${RUNNER_TEMP:-/opt}
curl -fsSLo "$zig_dest/$zig_name.tar.xz" "https://ziglang.org/download/$ZIG_VERSION/$zig_name.tar.xz"
if command -v sha256sum >/dev/null; then
  echo "$zig_sha256  $zig_dest/$zig_name.tar.xz" | sha256sum -c -
else
  echo "$zig_sha256  $zig_dest/$zig_name.tar.xz" | shasum -a 256 -c -
fi
tar -xJf "$zig_dest/$zig_name.tar.xz" -C "$zig_dest"
rm -f "$zig_dest/$zig_name.tar.xz"
export PATH="$zig_dest/$zig_name:$PATH"
if [ -n "${GITHUB_PATH:-}" ]; then echo "$zig_dest/$zig_name" >>"$GITHUB_PATH"; fi
zig version
