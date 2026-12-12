#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build this repository's Rust-enabled kernel on an Ubuntu 24.04 x86_64 runner.
# This script never installs packages or downloads toolchains. Workflow setup:
#   sudo apt-get update
#   sudo apt-get install -y --no-install-recommends build-essential bc bison flex \
#     libssl-dev libelf-dev libdw-dev python3 rsync kmod cpio debhelper dpkg-dev \
#     fakeroot pkg-config clang-19 lld-19 llvm-19 libclang-19-dev zstd xz-utils
#   rustup toolchain install 1.85.0 --profile minimal --component rust-src
#   cargo +1.85.0 install --locked --force --version 0.71.1 bindgen-cli
#   echo "$HOME/.cargo/bin" >> "$GITHUB_PATH"
# LLVM 19 packages must already be available from the runner's configured apt
# repositories. If enabling BTF in the input config, also install dwarves.
# Usage: JOBS=4 tools/build-cloud-kernel.sh (defaults to nproc).
# Builds in-tree: .config is minimally adjusted and retained as the build config.
# dist-kernel/kernel.config is deliberately non-hidden so artifact upload includes it.
set -euo pipefail

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[cloud-kernel] %s\n' "$*"; }

[[ $# -eq 0 ]] || fail "No positional arguments supported; use JOBS to limit concurrency."
repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_dir"
[[ "$(uname -m)" == x86_64 ]] || fail "Native x86_64 host required."
[[ -z "${KBUILD_OUTPUT:-}" && -z "${KBUILD_EXTMOD:-}" ]] ||
    fail "Unset KBUILD_OUTPUT and KBUILD_EXTMOD; this helper builds in-tree."
[[ "${KCONFIG_CONFIG:-.config}" == .config ]] || fail "The input configuration must be repo/.config."
[[ -f .config ]] || fail "Missing repository .config."
grep -qx 'CONFIG_RUST=y' .config || fail "Input .config must retain CONFIG_RUST=y."
[[ -f tools/build-kernel-deb.sh ]] || fail "Missing existing Debian kernel build helper."

export PATH="$HOME/.cargo/bin:/usr/local/cargo/bin:$PATH"
jobs="${JOBS:-$(nproc)}"
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || fail "JOBS must be a positive integer."
export JOBS="$jobs" ARCH=x86_64 CROSS_COMPILE='' LLVM=-19 LLVM_IAS=1
export KBUILD_DEBARCH=amd64 KCONFIG_CONFIG=.config
# CONFIG_LOCALVERSION supplies the suffix. Explicitly empty LOCALVERSION also
# suppresses setlocalversion's automatic '+' on untagged or shallow checkouts.
export LOCALVERSION=''
export RUSTUP_TOOLCHAIN=1.85.0 RUSTC=rustc HOSTRUSTC=rustc RUSTDOC=rustdoc
export BINDGEN="${BINDGEN:-bindgen}" LIBCLANG_PATH=/usr/lib/llvm-19/lib
export KDEB_PKGVERSION=7.3.0-minhneko.qemu.1 KDEB_CHANGELOG_DIST=noble
# Clang 19 reports AMD DML2's 2056-byte frame against CONFIG_FRAME_WARN=2048.
# Keep that warning visible and retain the driver; all other WERROR checks stay.
export KCFLAGS="${KCFLAGS:-} -Wno-error=frame-larger-than"
export KDEB_SOURCENAME=linux-upstream
expected_release=7.3.0-qemu

for tool in make git nproc bc bison flex perl python3 rsync depmod cpio \
    pkg-config dpkg-buildpackage dpkg-deb dpkg-architecture dpkg-parsechangelog \
    dh dh_listpackages fakeroot clang-19 clang++-19 ld.lld-19 llvm-ar-19 \
    llvm-nm-19 llvm-objcopy-19 llvm-objdump-19 llvm-readelf-19 llvm-strip-19 \
    rustup rustc rustdoc "$BINDGEN" sha256sum gzip xz zstd; do
    command -v "$tool" >/dev/null || fail "Missing build tool: $tool (see setup at the top of this script)."
done
# Check before invoking rustc: rustup must not auto-fetch an absent toolchain.
rustup toolchain list | grep -Eq '^1\.85\.0(-|[[:space:]]|$)' ||
    fail "Install Rust 1.85.0 with rust-src in the workflow before running this script."
rustc_version="$(rustc --version)"
[[ "$rustc_version" == 'rustc 1.85.0 '* ]] || fail "Expected Rust 1.85.0; found $rustc_version."
bindgen_version="$("$BINDGEN" --version)"
[[ "$bindgen_version" == 'bindgen 0.71.1' ]] ||
    fail "Expected pinned bindgen 0.71.1; found $bindgen_version."
[[ -e "$LIBCLANG_PATH/libclang.so" || -e "$LIBCLANG_PATH/libclang-19.so" ]] ||
    fail "Missing LLVM 19 libclang development library under $LIBCLANG_PATH."
RUST_LIB_SRC="$(rustc --print sysroot)/lib/rustlib/src/rust/library"
export RUST_LIB_SRC
[[ -f "$RUST_LIB_SRC/core/src/lib.rs" ]] || fail "Rust 1.85.0 rust-src component is missing."

source_sha="$(git rev-parse --verify HEAD)"
source_dirty=false
[[ -z "$(git status --porcelain --untracked-files=normal)" ]] || source_dirty=true
input_config_sha256="$(sha256sum .config | cut -d ' ' -f1)"
SOURCE_DATE_EPOCH="$(git show -s --format=%ct "$source_sha")"
export SOURCE_DATE_EPOCH
export TZ=UTC LC_ALL=C
KBUILD_BUILD_TIMESTAMP="$(date -u -d "@$SOURCE_DATE_EPOCH" '+%a %b %d %T UTC %Y')"
export KBUILD_BUILD_TIMESTAMP
export KBUILD_BUILD_USER=minhneko KBUILD_BUILD_HOST=cloud-builder
# debian/rules derives its banner build number from the Debian revision; use
# that same deterministic value rather than an incrementing .version counter.
export KBUILD_BUILD_VERSION=minhneko.qemu.1
# These profiles skip both debug packaging (without losing BTF) and external
# module headers, since only the image package is needed for the cloud image.
export DEB_BUILD_PROFILES='pkg.linux-upstream.nokerneldbg pkg.linux-upstream.nokernelheaders'
export DPKG_FLAGS='-Ppkg.linux-upstream.nokerneldbg,pkg.linux-upstream.nokernelheaders'
export DEB_BUILD_OPTIONS="parallel=$jobs"

# mkdebian otherwise timestamps its changelog with the current wall clock,
# even when SOURCE_DATE_EPOCH is set. Scope a date shim to this build process.
wrapper_dir="$(mktemp -d)"
trap 'rm -rf "$wrapper_dir"' EXIT
cat > "$wrapper_dir/date" <<'DATE_WRAPPER'
#!/bin/sh
if [ "$#" -eq 1 ] && [ "$1" = -R ]; then
    exec /usr/bin/date -u -d "@$SOURCE_DATE_EPOCH" -R
fi
exec /usr/bin/date "$@"
DATE_WRAPPER
chmod +x "$wrapper_dir/date"
export PATH="$wrapper_dir:$PATH"

btf_enabled=false
if grep -qx 'CONFIG_DEBUG_INFO_BTF=y' .config; then
    btf_enabled=true
    command -v pahole >/dev/null || fail "BTF is enabled: install dwarves/pahole; BTF will not be disabled."
fi
if grep -qx 'CONFIG_DEBUG_INFO_NONE=y' .config; then
    log 'Keeping existing CONFIG_DEBUG_INFO_NONE=y; input has no DWARF/BTF debug data.'
else
    log 'Preserving input DWARF/BTF settings; no debug .deb will be built (DWARF compilation may cost space/time).'
fi

log "Checking Rust availability with LLVM 19 and bindgen 0.71.1 (source $source_sha)."
make LLVM=-19 LLVM_IAS=1 ARCH=x86_64 rustavailable

# Do not replace .config with a defconfig: apply only the targeted QEMU,
# debug-trim and optimization changes below. Built-in VirtIO PCI, disk and
# network drivers allow cloud guests to boot without relying on distro modules.
# Built-in ATA/PIIX also lets the standalone BIOS image boot its root disk.
iwlwifi_device_tracing=false
if grep -qx 'CONFIG_IWLWIFI_DEVICE_TRACING=y' .config; then
    iwlwifi_device_tracing=true
fi
scripts/config --file .config --set-str LOCALVERSION -qemu \
    --disable LOCALVERSION_AUTO --enable RUST
# Keep optimized C/Clang and Rust builds, trim broad diagnostic instrumentation,
# and retain the existing iwlwifi tracing setting when it is enabled. DEBUG_WX
# remains enabled as a one-time security check.
# With EXPERT disabled, upstream v7.3 hides and defaults these three options to
# y; do not enable EXPERT solely to change those broader configuration defaults.
debug_symbols=(
    DEBUG_KERNEL DEBUG_BOOT_PARAMS DEBUG_DEVRES DEBUG_ENTRY DEBUG_FS
    DEBUG_FS_ALLOW_ALL DEBUG_MISC DEBUG_STACK_USAGE FUNCTION_TRACER
    BLK_DEV_IO_TRACE TRACEFS_AUTOMOUNT_DEPRECATED
)
for symbol in "${debug_symbols[@]}"; do
    scripts/config --file .config --disable "$symbol"
done
# FTRACE is only the Kconfig parent for ENABLE_DEFAULT_TRACERS here; do not
# enable function tracing or block-I/O tracing. The event-tracing core is
# required to preserve an already-enabled IWLWIFI_DEVICE_TRACING network option.
scripts/config --file .config --disable FTRACE --disable ENABLE_DEFAULT_TRACERS
if [[ "$iwlwifi_device_tracing" == true ]]; then
    scripts/config --file .config --enable FTRACE --enable ENABLE_DEFAULT_TRACERS \
        --enable IWLWIFI_DEVICE_TRACING
fi
# ThinLTO is experimental; use it as a measured C-code optimization trial,
# not as a claim that guest TCG can match KVM.
scripts/config --file .config --disable LTO_NONE --disable LTO_CLANG_FULL \
    --enable LTO_CLANG_THIN
cloud_symbols=(
    X86_64 BLOCK PCI VIRTIO_MENU VIRTIO VIRTIO_PCI VIRTIO_PCI_LEGACY
    VIRTIO_BLK NET INET NETDEVICES VIRTIO_NET VIRTIO_CONSOLE TUN
    SCSI BLK_DEV_SD SCSI_VIRTIO TTY SERIAL_8250 SERIAL_8250_CONSOLE
    ATA ATA_PIIX EXT4_FS DEVTMPFS DEVTMPFS_MOUNT BLK_DEV_INITRD
    # Ubuntu Server's preinstalled snaps use XZ-compressed SquashFS images.
    SQUASHFS SQUASHFS_XZ SQUASHFS_XATTR
)
for symbol in "${cloud_symbols[@]}"; do
    scripts/config --file .config --enable "$symbol"
done
# Keep the timer tick low for reduced server/TCG overhead, while retaining
# NO_HZ_IDLE; compress loadable modules with Zstandard to reduce disk use.
scripts/config --file .config --disable HZ_250 --disable HZ_300 --disable HZ_1000 \
    --enable HZ_100 --enable MODULE_COMPRESS --enable MODULE_COMPRESS_ZSTD \
    --enable MODULE_COMPRESS_ALL
# Build one real Rust-written kernel driver while keeping the general kernel
# and the matching C implementation path as the default for other hardware.
# The module targets Asix AX88796B-family PHYs and is inert on generic QEMU.
scripts/config --file .config --enable RUST_PHYLIB_ABSTRACTIONS \
    --module AX88796B_PHY --enable AX88796B_RUST_PHY
upstream_removed_network_symbols=(
    MDIO_BUS NET_VENDOR_ALTEON NET_VENDOR_FUJITSU NET_VENDOR_NETERION
    NET_VENDOR_PACKET_ENGINES TCP_SIGPOOL
)
kconfig_symbols="$wrapper_dir/kconfig-symbols"
grep -RhoE --exclude-dir=.git --include='Kconfig*' \
    '^[[:space:]]*(menu)?config[[:space:]]+[A-Z0-9_]+' . |
    awk '{ print $2 }' | sort -u > "$kconfig_symbols"
network_config_snapshot="$wrapper_dir/network-config-before-olddefconfig"
{
    awk '
        /^CONFIG_NET=y$/ { networking = 1 }
        /^CONFIG_NETDEVICES=y$/ { devices = 1 }
        /^CONFIG_WLAN=y$/ && devices { devices = 2 }
        (networking || devices) && /^CONFIG_.*=(y|m)$/ { print }
        /^# end of Networking options$/ { networking = 0 }
        /^# Wireless WAN$/ && devices == 2 { devices = 0 }
        /^CONFIG_WIRELESS=y$/ { print }
    ' .config
    grep -E '^CONFIG_(NET[A-Z0-9_]*|INET[A-Z0-9_]*|IP_[A-Z0-9_]*|IP6_[A-Z0-9_]*|IPV[A-Z0-9_]*|TUN|TAP|VETH|BRIDGE|VLAN[A-Z0-9_]*|WIREGUARD|WIRELESS|WLAN[A-Z0-9_]*|CFG80211|MAC80211)=([ym])$' .config || true
} | sort -u > "$network_config_snapshot"
network_config_count="$(wc -l < "$network_config_snapshot")"
make LLVM=-19 LLVM_IAS=1 ARCH=x86_64 olddefconfig
network_config_unsupported=()
while IFS= read -r setting; do
    symbol="${setting#CONFIG_}"
    symbol="${symbol%%=*}"
    is_known_upstream_removed=false
    for removed_symbol in "${upstream_removed_network_symbols[@]}"; do
        if [[ "$symbol" == "$removed_symbol" ]]; then
            is_known_upstream_removed=true
            break
        fi
    done
    if [[ "$is_known_upstream_removed" == true ]] &&
        ! grep -Fqx -- "$symbol" "$kconfig_symbols"; then
        network_config_unsupported+=("$setting")
        continue
    fi
    grep -Fqx -- "$setting" .config || fail "Kconfig dropped enabled network setting: $setting"
done < "$network_config_snapshot"
network_config_supported_count=$((network_config_count - ${#network_config_unsupported[@]}))
network_config_unsupported_list=none
if ((${#network_config_unsupported[@]})); then
    printf -v network_config_unsupported_list '%s,' "${network_config_unsupported[@]}"
    network_config_unsupported_list="${network_config_unsupported_list%,}"
    log "Upstream v7.3 no longer defines these enabled legacy network settings: $network_config_unsupported_list"
fi
log "Preserved $network_config_supported_count enabled network settings still defined by v7.3 through olddefconfig."

validate_config() {
    grep -qx 'CONFIG_RUST=y' .config ||
        fail "Kconfig removed Rust support; fix toolchain/dependencies instead of disabling Rust."
    grep -qx 'CONFIG_LOCALVERSION="-qemu"' .config || fail "Unexpected CONFIG_LOCALVERSION."
    grep -qx '# CONFIG_LOCALVERSION_AUTO is not set' .config || fail "LOCALVERSION_AUTO must be disabled."
    grep -qx 'CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE=y' .config || fail "Kernel must retain -O2 performance optimization."
    grep -qx 'CONFIG_LTO_CLANG_THIN=y' .config || fail "Clang ThinLTO is unavailable or was not enabled."
    grep -qx 'CONFIG_RUST_PHYLIB_ABSTRACTIONS=y' .config || fail "Rust PHYLIB abstractions were not enabled."
    grep -qx 'CONFIG_AX88796B_PHY=m' .config || fail "AX88796B PHY module must remain optional."
    grep -qx 'CONFIG_AX88796B_RUST_PHY=y' .config || fail "Rust AX88796B PHY implementation was not enabled."
    grep -qx 'CONFIG_TUN=y' .config || fail "TUN/TAP support must be built in."
    grep -qx 'CONFIG_NO_HZ_IDLE=y' .config || fail "Idle tick suppression must be retained."
    grep -qx 'CONFIG_HZ_100=y' .config || fail "Expected the reduced 100 Hz timer frequency."
    grep -qx 'CONFIG_HZ=100' .config || fail "Expected a 100 Hz kernel timer."
    grep -qx 'CONFIG_MODULE_COMPRESS=y' .config || fail "Module compression must stay enabled."
    grep -qx 'CONFIG_MODULE_COMPRESS_ZSTD=y' .config || fail "Modules must use Zstandard compression."
    grep -qx 'CONFIG_MODULE_COMPRESS_ALL=y' .config || fail "All loadable modules must be compressed."
    grep -qx '# CONFIG_DEBUG_KERNEL is not set' .config || fail "DEBUG_KERNEL must remain disabled for the lean build."
    for symbol in DEBUG_BUGVERBOSE DEBUG_MEMORY_INIT SLUB_DEBUG; do
        grep -qx "CONFIG_${symbol}=y" .config || fail "Expected upstream v7.3 default CONFIG_${symbol}=y with EXPERT disabled."
    done
    grep -qx '# CONFIG_SLUB_DEBUG_ON is not set' .config || fail "Runtime SLUB debugging must remain disabled."
    grep -qx '# CONFIG_FUNCTION_TRACER is not set' .config || fail "Function tracing must remain disabled."
    grep -qx '# CONFIG_BLK_DEV_IO_TRACE is not set' .config || fail "Block-I/O tracing must remain disabled."
    grep -qx '# CONFIG_TRACEFS_AUTOMOUNT_DEPRECATED is not set' .config || fail "Deprecated tracefs automount must remain disabled."
    if [[ "$iwlwifi_device_tracing" == true ]]; then
        grep -qx 'CONFIG_FTRACE=y' .config || fail "FTRACE Kconfig parent is required to retain iwlwifi event tracing."
        grep -qx 'CONFIG_ENABLE_DEFAULT_TRACERS=y' .config || fail "Minimal event-tracing support was not retained."
        grep -qx 'CONFIG_TRACING=y' .config || fail "Kconfig removed the event-tracing infrastructure required by iwlwifi."
        grep -qx 'CONFIG_EVENT_TRACING=y' .config || fail "Kconfig removed event tracing required by iwlwifi."
        grep -qx 'CONFIG_IWLWIFI_DEVICE_TRACING=y' .config || fail "Enabled iwlwifi device tracing was not preserved."
    else
        grep -qx '# CONFIG_FTRACE is not set' .config || fail "FTRACE must stay disabled when no network device tracing requires it."
        grep -qx '# CONFIG_ENABLE_DEFAULT_TRACERS is not set' .config || fail "Default tracers must stay disabled when not required."
    fi
    if grep -Eq '^CONFIG_DEBUG_INFO=y$|^CONFIG_DEBUG_INFO_DWARF[^=]*=y$|^CONFIG_DEBUG_INFO_BTF[^=]*=y$' .config; then
        fail "DWARF/BTF debug information must remain disabled for the lean build."
    fi
    grep -qx 'CONFIG_DEBUG_WX=y' .config || fail "Keep the one-time W+X mapping security check enabled."
    for symbol in "${debug_symbols[@]}"; do
        if grep -Eq "^CONFIG_${symbol}=(y|m)$" .config; then
            fail "Unexpected debug/tracing instrumentation enabled: CONFIG_${symbol}."
        fi
    done
    for symbol in "${cloud_symbols[@]}"; do
        grep -qx "CONFIG_${symbol}=y" .config || fail "Required built-in CONFIG_${symbol} did not survive olddefconfig."
    done
    if [[ "$btf_enabled" == true ]]; then
        grep -qx 'CONFIG_DEBUG_INFO_BTF=y' .config || fail "Kconfig removed BTF; refusing a silent BTF sacrifice."
    fi
    kernel_release="$(make -s LLVM=-19 LLVM_IAS=1 ARCH=x86_64 kernelrelease)"
    [[ "$kernel_release" == "$expected_release" ]] ||
        fail "Expected $expected_release; got $kernel_release (check localversion* files/Makefile version)."
}
validate_config
log "Building $kernel_release, Debian version $KDEB_PKGVERSION, with $jobs native jobs."
# Compatible with the existing helper: LLVM suffix, Rust pin, packaging
# profiles, reproducibility metadata and JOBS are inherited. Its Noble dpkg
# dependency-check bypass requires all documented real dependencies installed.
bash tools/build-kernel-deb.sh
validate_config

package_name="linux-image-$kernel_release"
package_file="${package_name}_${KDEB_PKGVERSION}_amd64.deb"
package_path="$repo_dir/../$package_file"
[[ -f "$package_path" ]] || fail "Build succeeded but expected image package is missing: $package_path"
[[ "$(dpkg-deb -f "$package_path" Package)" == "$package_name" ]] || fail "Wrong image package name."
[[ "$(dpkg-deb -f "$package_path" Architecture)" == amd64 ]] || fail "Image package is not amd64."
[[ "$(dpkg-deb -f "$package_path" Version)" == "$KDEB_PKGVERSION" ]] || fail "Wrong Debian package version."
# Save the full listing first: grep -q on a pipe can close early, causing
# dpkg-deb/tar to fail with SIGPIPE under this script's pipefail setting.
package_contents="$wrapper_dir/package-contents"
dpkg-deb -c "$package_path" > "$package_contents" || fail "Could not list the kernel package contents."
grep -Eq '/ax88796b_rust\.ko(\.(xz|zst|gz))?$' "$package_contents" ||
    fail "The Rust AX88796B driver is missing from the kernel package."
grep -Eq '/[^/]+\.ko\.zst$' "$package_contents" ||
    fail "No Zstandard-compressed kernel modules were found in the image package."
if [[ -f debian/files ]] && grep -Eq '^linux-image-.*-dbg_.*\.deb[[:space:]]' debian/files; then
    fail "Unexpected debug package was generated despite the nokerneldbg build profile."
fi
[[ -s arch/x86/boot/bzImage ]] || fail "Build succeeded but arch/x86/boot/bzImage is missing."

output_dir="$repo_dir/dist-kernel"
mkdir -p "$output_dir"
cp "$package_path" "$output_dir/$package_file"
cp .config "$output_dir/kernel.config"
artifacts=("$package_file" kernel.config)
if [[ -f System.map ]]; then
    cp System.map "$output_dir/System.map-$kernel_release"
    artifacts+=("System.map-$kernel_release")
fi
config_sha256="$(sha256sum .config | cut -d ' ' -f1)"
kernel_image_sha256="$(sha256sum arch/x86/boot/bzImage | cut -d ' ' -f1)"
package_size_bytes="$(stat -c %s "$package_path")"
bzimage_size_bytes="$(stat -c %s arch/x86/boot/bzImage)"
cat > "$output_dir/build-metadata.txt" <<METADATA
source_sha=$source_sha
source_dirty=$source_dirty
upstream_source=torvalds/linux
upstream_tag=v7.3
upstream_commit=c03c1a14507dfaf8b856c2608f9ac216021fc222
input_config_sha256=$input_config_sha256
config_sha256=$config_sha256
source_date_epoch=$SOURCE_DATE_EPOCH
kernel_release=$kernel_release
package_name=$package_name
package_version=$KDEB_PKGVERSION
package_architecture=amd64
kernel_image_sha256=$kernel_image_sha256
kernel_image_size_bytes=$bzimage_size_bytes
kernel_package_size_bytes=$package_size_bytes
kernel_hz=100
module_compression=zstd
tun=y
rustc=$rustc_version
bindgen=$bindgen_version
clang=$(clang-19 --version | head -n 1)
llvm=-19
c_optimization=-O2
lto=clang-thin-experimental
rust_support=CONFIG_RUST
rust_driver=ax88796b_rust.ko (optional Asix PHY module)
iwlwifi_device_tracing=$iwlwifi_device_tracing
event_tracing_support=$iwlwifi_device_tracing
upstream_default_debug_symbols=DEBUG_BUGVERBOSE,DEBUG_MEMORY_INIT,SLUB_DEBUG
slub_debug_on=disabled
network_settings_not_defined_by_v7_3=$network_config_unsupported_list
function_tracer=disabled
block_io_tracing=disabled
tracefs_automount=disabled
jobs=$jobs
kcflags=$KCFLAGS
deb_build_profiles=$DEB_BUILD_PROFILES
btf_preserved=$btf_enabled
METADATA
artifacts+=(build-metadata.txt)
(cd "$output_dir" && sha256sum "${artifacts[@]}" > SHA256SUMS)
log "Ready: $output_dir/$package_file"
log "Config, optional System.map, source-SHA metadata and SHA256SUMS: $output_dir"
log 'No release was uploaded; the workflow must publish these artifacts and build/boot-test the cloud image.'
