#!/usr/bin/env bash
# The file of a gvfs-hide-mounts release, made by the release run (`cidr release build`; the tests ran on the commit):
#   gvfs-hide-mounts tags every mount of a configured filesystem type with x-gvfs-hide in /run/mount/utab
#   so GVfs never shows it as an ejectable Device
# The file is one static x86_64 Linux binary (musl, linked by the toolchain's own rust-lld), named gvfs-hide-mounts-v<version>-x86_64-unknown-linux-musl.
# The version and the output directory come from the release run; promotion adds SHA256SUMS.
set -euo pipefail
: "${CIDR_RELEASE_DIR:?run by cidr release build}"
: "${CIDR_RELEASE_VERSION:?run by cidr release build}"
: "${CIDR_RELEASE_PROGRAM:?run by cidr release build}"
target=x86_64-unknown-linux-musl
# cidr hands one program per build (`CIDR_RELEASE_PROGRAM` is that program's name in .ci/release.toml); only it is built,
# and this release has the one program, so the guard is a direct check.
[ "$CIDR_RELEASE_PROGRAM" = "gvfs-hide-mounts" ] || { echo "CIDR_RELEASE_PROGRAM=$CIDR_RELEASE_PROGRAM names no released program" >&2; exit 1; }
root=$(git rev-parse --show-toplevel)
# Resolve a relative output directory against the caller's directory now: the build below cd's into the temp dir
# (in a subshell), and a relative path expanded after that would drop the artifact inside the temp dir instead.
case "$CIDR_RELEASE_DIR" in
  /*) ;;
  *) CIDR_RELEASE_DIR="$PWD/$CIDR_RELEASE_DIR" ;;
esac
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git -C "$root" archive HEAD | tar -x -C "$work"
export CARGO_TARGET_DIR="$work/target"
# No compiler cache, wrapper or incremental setting of the job's environment may touch the release's bytes: the same commit must
# give the same file on any machine (a rebuild by a reviewer compares the checksum).
export RUSTC_WRAPPER='' RUSTC_WORKSPACE_WRAPPER='' CARGO_BUILD_RUSTC_WRAPPER='' CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER=''
# The runner slot's cache profile sets CARGO_INCREMENTAL=1, which lays the code out differently: the release is never incremental.
export CARGO_INCREMENTAL=0

# The locked sources are fetched first, so that every directory the build reads from exists when the path prefixes are listed below
# (a cargo home that has never built this tree holds none of them yet, and its paths would stay in the binary).
# The package is its own crate (no workspace at the repository root), so the fetch runs inside its directory.
(cd "$work/gvfs-hide-mounts" && cargo fetch --locked --target "$target")

sysroot=$(rustc --print sysroot)
host=$(rustc -vV | sed -n 's/^host: //p')
cargo_home=${CARGO_HOME:-$HOME/.cargo}
# Build paths end up in panic messages: map every local prefix to a neutral one, so the binary names no machine.
remap=(--remap-path-prefix="$work=/src" --remap-path-prefix="$sysroot=/rustc")
for src in "$cargo_home"/registry/src/*/ "$cargo_home"/git/checkouts/; do
  [ -d "$src" ] && remap+=(--remap-path-prefix="${src%/}=/cargo")
done
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER="$sysroot/lib/rustlib/$host/bin/rust-lld"
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C linker-flavor=ld.lld -C target-feature=+crt-static -C strip=symbols ${remap[*]}"

grep -q "^version = \"$CIDR_RELEASE_VERSION\"$" "$work/gvfs-hide-mounts/Cargo.toml" \
  || { echo "gvfs-hide-mounts/Cargo.toml does not say version $CIDR_RELEASE_VERSION" >&2; exit 1; }
# The toolchain is part of what the checksum means: say which one made these files.
rustc -vV >&2
# The package is its own crate (no workspace at the repository root), so the build runs inside its directory.
(cd "$work/gvfs-hide-mounts" && cargo build --locked --release --target "$target")
bin=gvfs-hide-mounts
out="$CIDR_RELEASE_DIR/$bin-v${CIDR_RELEASE_VERSION}-$target"
install -m 0755 "$CARGO_TARGET_DIR/$target/release/$bin" "$out"
# A release binary must be static and carry no build path.
file -b "$out" | grep -q 'static' || { echo "$out is not statically linked: $(file -b "$out")" >&2; exit 1; }
if grep -a -q -E "$work|$cargo_home|$sysroot" "$out"; then echo "a build path is left in $out" >&2; exit 1; fi
# It starts and ends by itself with no arguments (only PATH, which a program that runs git or another tool needs to find it):
# with no fstypes argument the program stops at once on its usage panic (status 101) — it has no --help flag, and an argument
# would be taken as a filesystem type and enter the watch loop, touching /run/mount/utab.lock and never exiting, so no
# argument is passed here. Nothing here may stay running or reach a network.
set +e
timeout 20 env -i PATH="$PATH" "$out" </dev/null >/dev/null 2>&1; rc=$?
set -e
if [ "$rc" -ne 101 ]; then echo "$out with no arguments did not stop at once with its usage panic (status $rc)" >&2; exit 1; fi
