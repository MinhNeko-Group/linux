#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Preserve vendor-provided cloud images and configuration; install only this repo's kernel.
# All boot tests run on disposable QCOW2 overlays and never alter the release base.
set -euo pipefail
[[ $# == 2 ]] || { echo "Usage: $0 {debian-12|debian-13|ubuntu-22.04|ubuntu-24.04} kernel.deb" >&2; exit 2; }
distro="$1"
kernel_deb="$(realpath "$2")"
repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${OUTPUT_DIR:-$repo_dir/dist-cloud/$distro}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
[[ $(uname -m) == x86_64 ]] || { echo 'This builder requires native AMD64.' >&2; exit 1; }
[[ $(dpkg-deb -f "$kernel_deb" Architecture) == amd64 ]] || { echo 'Kernel package must be AMD64.' >&2; exit 1; }
pkg="$(dpkg-deb -f "$kernel_deb" Package)"
[[ $pkg == linux-image-* ]] || { echo 'Expected a linux-image package.' >&2; exit 1; }
kernel_release="${pkg#linux-image-}"
[[ $kernel_release == 7.3.0-qemu ]] || { echo "Expected Linux 7.3.0-qemu, got $kernel_release." >&2; exit 1; }
kernel_config="$repo_dir/dist-kernel/kernel.config"
kernel_metadata="$repo_dir/dist-kernel/build-metadata.txt"
[[ -s "$kernel_config" ]] || { echo 'Missing validated dist-kernel/kernel.config.' >&2; exit 1; }
[[ -s "$kernel_metadata" ]] || { echo 'Missing validated dist-kernel/build-metadata.txt.' >&2; exit 1; }
grep -qx 'CONFIG_TUN=y' "$kernel_config"
grep -qx 'CONFIG_NO_HZ_IDLE=y' "$kernel_config"
grep -qx 'CONFIG_HZ_100=y' "$kernel_config"
grep -qx 'CONFIG_HZ=100' "$kernel_config"
grep -qx 'CONFIG_MODULE_COMPRESS_ZSTD=y' "$kernel_config"
grep -qx 'CONFIG_MODULE_COMPRESS_ALL=y' "$kernel_config"
grep -qx 'upstream_tag=v7.3' "$kernel_metadata"
grep -qx 'upstream_default_debug_symbols=DEBUG_BUGVERBOSE,DEBUG_MEMORY_INIT,SLUB_DEBUG' "$kernel_metadata"
grep -qx 'slub_debug_on=disabled' "$kernel_metadata"
network_settings_not_defined_by_v7_3="$(sed -n 's/^network_settings_not_defined_by_v7_3=//p' "$kernel_metadata")"
[[ -n "$network_settings_not_defined_by_v7_3" ]] || { echo 'Missing network config compatibility record in kernel metadata.' >&2; exit 1; }
grep -qx 'kernel_hz=100' "$kernel_metadata"
grep -qx 'module_compression=zstd' "$kernel_metadata"
grep -qx 'tun=y' "$kernel_metadata"
for tool in curl qemu-img virt-customize virt-sparsify genisoimage qemu-system-x86_64; do
    command -v "$tool" >/dev/null || { echo "Missing: $tool" >&2; exit 1; }
done
case "$distro" in
    debian-12) base_url=https://cloud.debian.org/images/cloud/bookworm/latest; base_name=debian-12-generic-amd64.qcow2; sums=SHA512SUMS; sum_cmd=sha512sum; default_user=debian ;;
    debian-13) base_url=https://cloud.debian.org/images/cloud/trixie/latest; base_name=debian-13-generic-amd64.qcow2; sums=SHA512SUMS; sum_cmd=sha512sum; default_user=debian ;;
    ubuntu-22.04) base_url=https://cloud-images.ubuntu.com/releases/jammy/release; base_name=ubuntu-22.04-server-cloudimg-amd64.img; sums=SHA256SUMS; sum_cmd=sha256sum; default_user=ubuntu ;;
    ubuntu-24.04) base_url=https://cloud-images.ubuntu.com/releases/noble/release; base_name=ubuntu-24.04-server-cloudimg-amd64.img; sums=SHA256SUMS; sum_cmd=sha256sum; default_user=ubuntu ;;
    *) echo "Unknown distro: $distro" >&2; exit 2 ;;
esac
mkdir -p "$out"
export LIBGUESTFS_BACKEND=direct LIBGUESTFS_MEMSIZE=3072

# Fetch the current official image and verify its published checksum over HTTPS.
curl -fsSL --retry 3 "$base_url/$sums" -o "$work/$sums"
curl -fL --retry 3 "$base_url/$base_name" -o "$work/base-image"
expected="$(awk -v n="$base_name" '$2 == n || $2 == "*" n {print $1; exit}' "$work/$sums")"
[[ -n "$expected" ]] || { echo 'Upstream checksum entry missing.' >&2; exit 1; }
printf '%s  %s\n' "$expected" "$work/base-image" | "$sum_cmd" -c -
cp "$work/$sums" "$out/upstream-$sums.txt"
base_format="$(qemu-img info --output=json "$work/base-image" | python3 -c 'import json,sys; print(json.load(sys.stdin)["format"])')"
[[ $base_format == qcow2 ]] || { echo "Unexpected upstream disk format: $base_format" >&2; exit 1; }

# Preserve the upstream image configuration and filesystem state. Only install
# our kernel and remove the transient package download cache created at install.
cp --sparse=always "$work/base-image" "$work/custom.qcow2"
cat > "$work/customize.sh" <<'CUSTOMIZE_SCRIPT'
#!/bin/bash
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
# Install the local kernel package without refreshing large vendor indexes.
# The kernel package has no extra dependencies in these cloud images.
apt-get install -y --no-install-recommends /tmp/custom-linux-image.deb
# The vendor images are expected to ship their original SSH server/cloud-init.
test -x /usr/sbin/sshd
test -x /usr/bin/cloud-init
apt-get clean
rm -rf /var/lib/apt/lists/*
CUSTOMIZE_SCRIPT
chmod 0755 "$work/customize.sh"
virt-customize -v -x -a "$work/custom.qcow2" --network \
    --upload "$kernel_deb:/tmp/custom-linux-image.deb" \
    --upload "$work/customize.sh:/tmp/minhneko-customize.sh" \
    --run-command 'bash /tmp/minhneko-customize.sh' \
    --delete /tmp/custom-linux-image.deb --delete /tmp/minhneko-customize.sh \
    > "$out/customize.log" 2>&1 || { tail -160 "$out/customize.log"; exit 1; }

# A temporary self-test is used only on throwaway overlays, then removed.
virt-customize -a "$work/custom.qcow2" --no-network \
    --upload "$repo_dir/tools/cloud-image-selftest.sh:/usr/local/sbin/minhneko-cloud-image-selftest" \
    --run-command 'chmod 0755 /usr/local/sbin/minhneko-cloud-image-selftest'
cat > "$work/user-data" <<'TEST_USER_DATA'
#cloud-config
runcmd:
  - [bash, /usr/local/sbin/minhneko-cloud-image-selftest]
power_state:
  mode: poweroff
  delay: now
  timeout: 60
  condition: true
TEST_USER_DATA
printf 'instance-id: minhneko-test-%s\nlocal-hostname: cloud-test\n' "$distro" > "$work/meta-data"
bash "$repo_dir/tools/create-qemu-seed-iso.sh" "$work/seed.iso" "$work/user-data" "$work/meta-data"
[[ -c /dev/kvm ]] || { echo 'KVM is required for release boot tests.' >&2; exit 1; }

run_boot_test() {
    local accel="$1" firmware="$2" cpu="$3" name overlay status kernel_kib memavailable_kib
    name="${accel%%,*}-$firmware"
    overlay="$work/test-$name.qcow2"
    qemu-img create -q -f qcow2 -F qcow2 -b "$work/custom.qcow2" "$overlay"
    local firmware_args=()
    if [[ $firmware == uefi ]]; then
        cp /usr/share/OVMF/OVMF_VARS_4M.fd "$work/OVMF_VARS-$name.fd"
        firmware_args=(-drive "if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd"
                       -drive "if=pflash,format=raw,file=$work/OVMF_VARS-$name.fd")
    fi
    echo "Boot-testing $distro via $accel / $firmware / CPU $cpu"
    set +e
    timeout 900 qemu-system-x86_64 -machine q35 -accel "$accel" -cpu "$cpu" -m 2048 -smp 2 \
        -display none -monitor none -serial "file:$work/boot-$name.log" -no-reboot \
        -drive "if=virtio,format=qcow2,file=$overlay" \
        -drive "if=virtio,format=raw,file=$work/seed.iso,readonly=on" \
        -netdev user,id=net0 -device virtio-net-pci,netdev=net0 "${firmware_args[@]}"
    status=$?
    set -e
    cp "$work/boot-$name.log" "$out/boot-$name.log"
    [[ $status == 0 ]] || { tail -180 "$work/boot-$name.log"; echo "QEMU failed: $name ($status)" >&2; exit 1; }
    for marker in \
        "MINHNEKO_BOOT_OK=$kernel_release" \
        'MINHNEKO_ARCH=x86_64' \
        'MINHNEKO_SSH_OK=upstream-openssh-server' \
        'MINHNEKO_RUST_DRIVER_OK=ax88796b_rust.ko' \
        'MINHNEKO_TUN_OK=tun,tap'; do
        grep -F "$marker" "$work/boot-$name.log" || { tail -180 "$work/boot-$name.log"; exit 1; }
    done
    grep -F 'MINHNEKO_CLOUD_INIT_OK=' "$work/boot-$name.log" >/dev/null
    kernel_kib="$(sed -n 's/.*MINHNEKO_KERNEL_MEMORY_PROXY_KIB=\([0-9][0-9]*\).*/\1/p' "$work/boot-$name.log" | tail -n 1)"
    memavailable_kib="$(sed -n 's/.*MINHNEKO_GUEST_MEMAVAILABLE_KIB=\([0-9][0-9]*\).*/\1/p' "$work/boot-$name.log" | tail -n 1)"
    [[ "$kernel_kib" =~ ^[0-9]+$ && "$memavailable_kib" =~ ^[0-9]+$ ]]
    (( kernel_kib <= 102400 )) || { echo "Kernel memory proxy over 100 MiB in $name: $kernel_kib KiB" >&2; exit 1; }
    printf '%s distro=%s kernel_memory_proxy_kib=%s guest_memavailable_kib=%s\n' \
        "$name" "$distro" "$kernel_kib" "$memavailable_kib" | tee -a "$out/boot-metrics.txt"
}
# TCG accelerator tuning is runtime QEMU configuration, not an image setting.
run_boot_test kvm bios host
run_boot_test kvm uefi host
run_boot_test 'tcg,thread=multi' bios max

virt-customize -a "$work/custom.qcow2" --no-network \
    --delete /usr/local/sbin/minhneko-cloud-image-selftest
virt-sparsify --in-place "$work/custom.qcow2"
qemu-img check "$work/custom.qcow2"
image="$out/$distro-server-minhneko-cloud-amd64.img"
mv "$work/custom.qcow2" "$image"
qemu-img info --output=json "$image" > "$out/image-info.json"
[[ $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["format"])' "$out/image-info.json") == qcow2 ]]
[[ $(stat -c %s "$image") -lt $((2 * 1024 * 1024 * 1024)) ]] || { echo 'Image exceeds GitHub release asset limit.' >&2; exit 1; }
cat > "$out/manifest.txt" <<IMAGE_MANIFEST
Distribution: $distro
Edition: Upstream generic server/headless cloud image
Architecture: amd64 / x86_64
Filename-extension: .img
Disk-format: qcow2
Upstream-image-URL: $base_url/$base_name
Upstream-$sum_cmd: $expected
Virtual-disk-size-bytes: $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["virtual-size"])' "$out/image-info.json")
Upstream-userspace: preserved; no systemd rebuild, package removal or general distro upgrade
Default-user: $default_user (from the upstream cloud image)
Custom-change: install kernel package $pkg ($(dpkg-deb -f "$kernel_deb" Version)); remove package download cache only
Kernel: $kernel_release
Kernel-source: torvalds/linux v7.3 (final release tag)
Rust-driver: ax88796b_rust.ko optional Asix PHY module; generic kernel remains C-dominant
TUN-TAP: CONFIG_TUN=y; guest smoke test created and removed one tun and one tap interface
Kernel-timer: CONFIG_HZ=100 with idle tick suppression retained for reduced periodic overhead
Module-compression: Zstandard for all loadable modules
Upstream-default-debug-support: CONFIG_DEBUG_BUGVERBOSE=y, CONFIG_DEBUG_MEMORY_INIT=y, CONFIG_SLUB_DEBUG=y with EXPERT disabled; CONFIG_SLUB_DEBUG_ON=n so runtime SLUB debugging is off
Legacy-network-config-not-defined-by-v7.3: $network_settings_not_defined_by_v7_3
Kernel-package-size-bytes: $(stat -c %s "$kernel_deb")
Image-file-size-bytes: $(stat -c %s "$image")
Image-allocated-file-bytes: $(du -B1 "$image" | cut -f1)
SSH-and-cloud-init: upstream packages, keys and configuration untouched
Root-access: upstream image default retained
TCG-test: QEMU TCG multi-thread with -cpu max; runtime accelerator settings are external to the image
Kernel-memory-test: /proc/meminfo proxy Slab+KernelStack+PageTables+SecPageTables+Percpu+VmallocUsed <= 100 MiB on boot-test workload
Boot-tests: KVM BIOS, KVM UEFI, QEMU TCG BIOS; SSH/cloud-init/network/Rust-module and RAM checks
Secure-Boot: unsupported; custom kernel is unsigned
Source-commit: $(git -C "$repo_dir" rev-parse HEAD)
IMAGE_MANIFEST
(cd "$out" && sha256sum "$(basename "$image")" > SHA256SUMS)
echo "Built and boot-tested: $image"
