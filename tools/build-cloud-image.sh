#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Native AMD64 builder. Never install the guest kernel on the host.
set -euo pipefail
[[ $# == 2 ]] || { echo "Usage: $0 {debian-12|debian-13|ubuntu-22.04|ubuntu-24.04} kernel.deb" >&2; exit 2; }
distro="$1"
kernel_deb="$(realpath "$2")"
repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${OUTPUT_DIR:-$repo_dir/dist-cloud/$distro}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
[[ $(uname -m) == x86_64 ]] || { echo 'This builder requires native AMD64.' >&2; exit 1; }
[[ $(dpkg-deb -f "$kernel_deb" Architecture) == amd64 ]] || exit 1
pkg="$(dpkg-deb -f "$kernel_deb" Package)"
[[ $pkg == linux-image-* ]] || exit 1
kernel_release="${pkg#linux-image-}"
for tool in curl qemu-img virt-resize virt-customize guestfish cloud-localds qemu-system-x86_64; do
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
export LIBGUESTFS_BACKEND=direct
export LIBGUESTFS_MEMSIZE=2048
# HTTPS plus upstream digest verification; do not label this a GPG verification.
curl -fsSL --retry 3 "$base_url/$sums" -o "$work/$sums"
curl -fL --retry 3 "$base_url/$base_name" -o "$work/base.qcow2"
expected="$(awk -v n="$base_name" '$2 == n || $2 == "*" n {print $1; exit}' "$work/$sums")"
[[ -n $expected ]] || { echo 'Upstream checksum missing' >&2; exit 1; }
printf '%s  %s\n' "$expected" "$work/base.qcow2" | "$sum_cmd" -c -
cp "$work/$sums" "$out/upstream-$sums.txt"
rootdev="$(guestfish --ro -a "$work/base.qcow2" run : inspect-os)"
[[ $rootdev == /dev/* && $rootdev != *$'\n'* ]] || { echo "Unexpected root: $rootdev" >&2; exit 1; }
qemu-img create -f qcow2 "$work/custom.qcow2" 20G
virt-resize --expand "$rootdev" "$work/base.qcow2" "$work/custom.qcow2"
cat > "$work/install.sh" <<'INSTALL'
#!/bin/bash
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
printf '%s\n' virtio virtio_pci virtio_ring virtio_blk virtio_net virtio_scsi >> /etc/initramfs-tools/modules
apt-get update
apt-get install -y --no-install-recommends /tmp/custom-linux-image.deb cloud-init openssh-server
# Debian has no separate Server edition: use the headless generic cloud base.
for desktop_package in gdm3 lightdm sddm xserver-xorg gnome-shell plasma-desktop; do
    if dpkg-query -W -f='${Status}' "$desktop_package" 2>/dev/null | grep -qx 'install ok installed'; then
        echo "Unexpected desktop package: $desktop_package" >&2
        exit 1
    fi
done
# Select the unsigned custom kernel, while retaining the original distro kernel.
cat > /etc/default/grub.d/99-minhneko-cloud.cfg <<'GRUB'
GRUB_DEFAULT=0
GRUB_TIMEOUT=1
GRUB_CMDLINE_LINUX_DEFAULT="console=tty1 console=ttyS0,115200n8"
GRUB
update-initramfs -u -k all
update-grub
rm -f /tmp/custom-linux-image.deb
apt-get clean
rm -rf /var/lib/apt/lists/*
cloud-init clean --logs --seed
rm -f /etc/ssh/ssh_host_*
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id
ln -s /etc/machine-id /var/lib/dbus/machine-id
INSTALL
virt-customize -v -x -a "$work/custom.qcow2" --network \
    --upload "$kernel_deb:/tmp/custom-linux-image.deb" \
    --upload "$work/install.sh:/tmp/install-cloud-kernel.sh" \
    --run-command 'bash /tmp/install-cloud-kernel.sh' --delete /tmp/install-cloud-kernel.sh \
    > "$out/customize.log" 2>&1 || {
        tail -150 "$out/customize.log"
        exit 1
    }
# Test a disposable overlay: no test users, keys, instance IDs or logs enter the release disk.
[[ -c /dev/kvm ]] || { echo 'KVM required for release boot tests.' >&2; exit 1; }
cat > "$work/user-data" <<EOF
#cloud-config
ssh_pwauth: false
runcmd:
  - [sh, -c, 'echo MINHNEKO_ARCH=\$(uname -m) > /dev/ttyS0; echo MINHNEKO_BOOT_OK=\$(uname -r) > /dev/ttyS0']
power_state:
  mode: poweroff
  delay: now
  timeout: 60
  condition: true
EOF
printf 'instance-id: minhneko-test-%s\nlocal-hostname: cloud-test\n' "$distro" > "$work/meta-data"
cloud-localds "$work/seed.img" "$work/user-data" "$work/meta-data"
for firmware in bios uefi; do
    overlay="$work/test-$firmware.qcow2"
    qemu-img create -f qcow2 -F qcow2 -b "$work/custom.qcow2" "$overlay"
    firmware_args=()
    if [[ $firmware == uefi ]]; then
        cp /usr/share/OVMF/OVMF_VARS_4M.fd "$work/OVMF_VARS.fd"
        firmware_args=(-drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd -drive if=pflash,format=raw,file="$work/OVMF_VARS.fd")
    fi
    set +e
    timeout 480 qemu-system-x86_64 -machine q35 -accel kvm -cpu host -m 2048 -smp 2 \
        -display none -monitor none -serial "file:$work/boot-$firmware.log" -no-reboot \
        -drive "if=virtio,format=qcow2,file=$overlay" \
        -drive "if=virtio,format=raw,file=$work/seed.img" \
        -netdev user,id=net0 -device virtio-net-pci,netdev=net0 "${firmware_args[@]}"
    status=$?
    set -e
    cp "$work/boot-$firmware.log" "$out/boot-$firmware.log"
    [[ $status == 0 ]] || { tail -100 "$work/boot-$firmware.log"; echo "QEMU failed: $firmware ($status)" >&2; exit 1; }
    grep -F "MINHNEKO_BOOT_OK=$kernel_release" "$work/boot-$firmware.log"
    grep -F 'MINHNEKO_ARCH=x86_64' "$work/boot-$firmware.log"
done
final="$out/$distro-server-minhneko-cloud-amd64.img"
# The .img filename intentionally contains QCOW2, not a raw disk.
qemu-img convert -p -c -f qcow2 -O qcow2 "$work/custom.qcow2" "$final"
qemu-img check "$final"
qemu-img info --output=json "$final" > "$out/image-info.json"
[[ $(stat -c %s "$final") -lt $((2 * 1024 * 1024 * 1024)) ]] || {
    echo 'Image exceeds the GitHub release per-file limit.' >&2; exit 1;
}
cat > "$out/manifest.txt" <<EOF
Distribution: $distro
Edition: Server / headless cloud image; no desktop environment
Filename-extension: .img
Disk-format: qcow2 (not raw)
Architecture: amd64 / x86_64
Kernel: $kernel_release
Kernel-package: $pkg
Source-commit: $(git -C "$repo_dir" rev-parse HEAD)
Base-image-URL: $base_url/$base_name
Base-image-$sum_cmd: $expected
Virtual-disk-size: 20 GiB
Default-user: $default_user
Login: cloud-init SSH public key required; no fixed credentials
Boot-tests: QEMU/KVM BIOS and UEFI, custom kernel and x86_64 verified
Secure-Boot: unsupported; custom kernel is unsigned
EOF
(cd "$out" && sha256sum "$(basename "$final")" > SHA256SUMS)
echo "Built and boot-tested: $final"
