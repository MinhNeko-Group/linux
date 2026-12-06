#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_dir"

jobs="${JOBS:-$(nproc)}"
arch="${ARCH:-x86_64}"
if [[ -n "${CROSS_COMPILE+x}" ]]; then
    cross_compile="$CROSS_COMPILE"
elif [[ "$(uname -m)" == x86_64 ]]; then
    cross_compile=""
else
    cross_compile="x86_64-linux-gnu-"
fi
llvm="${LLVM:-1}"

for tool in make dpkg-buildpackage dpkg-deb dpkg-architecture; do
    command -v "$tool" >/dev/null || { echo "Missing build tool: $tool" >&2; exit 1; }
done

wrapper_dir="$(mktemp -d)"
trap 'rm -rf "$wrapper_dir"' EXIT
cat > "$wrapper_dir/dpkg-buildpackage" <<'WRAPPER'
#!/bin/sh
# Ubuntu Noble does not package debhelper-compat (= 12) separately. Keep
# build dependencies explicit in the documented apt install step; bypass only
# dpkg's strict dependency-version gate for this upstream-generated metadata.
exec /usr/bin/dpkg-buildpackage -d "$@"
WRAPPER
chmod +x "$wrapper_dir/dpkg-buildpackage"

export PATH="$wrapper_dir:/usr/local/cargo/bin:$PATH"
export ARCH="$arch"
export CROSS_COMPILE="$cross_compile"
export LLVM="$llvm"
export KBUILD_DEBARCH=amd64
export KDEB_PKGVERSION="${KDEB_PKGVERSION:-6.18.0-minhneko1}"
export KDEB_CHANGELOG_DIST="${KDEB_CHANGELOG_DIST:-noble}"

if command -v rustup >/dev/null && rustup toolchain list | grep -q '^1\.82\.0'; then
    export RUSTUP_TOOLCHAIN="${RUSTUP_TOOLCHAIN:-1.82.0}"
fi

make -j"$jobs" bindeb-pkg
