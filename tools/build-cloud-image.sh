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
for tool in curl qemu-img virt-resize virt-customize virt-copy-out virt-sparsify guestfish genisoimage qemu-system-x86_64; do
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
export LIBGUESTFS_MEMSIZE=3072
reused_image=false
if [[ -n ${REUSE_IMAGE_DIR:-} ]]; then
    reused_image=true
    reuse_dir="$(realpath "$REUSE_IMAGE_DIR")"
    [[ $reuse_dir != "$(realpath "$out")" ]] || { echo 'Reuse and output directories must differ.' >&2; exit 1; }
    (cd "$reuse_dir" && sha256sum -c SHA256SUMS)
    grep -qx 'Status: success' "$reuse_dir/minhneko-systemd-build/manifest.txt"
    cp -a "$reuse_dir/." "$out/"
    cp "$reuse_dir/manifest.txt" "$out/previous-image-manifest.txt"
    expected="$(awk -v key="Base-image-$sum_cmd:" '$1 == key {print $2}' "$reuse_dir/manifest.txt")"
    [[ -n $expected ]] || { echo 'Missing original upstream digest.' >&2; exit 1; }
    test -s "$out/$distro-systemd-source.tar.gz"
    qemu-img convert -f qcow2 -O qcow2 "$reuse_dir/$distro-server-minhneko-cloud-amd64.img" "$work/custom.qcow2"
else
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
fi
cat > "$work/install.sh" <<'INSTALL'
#!/bin/bash
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
# The Ubuntu libguestfs appliance may have a dangling resolv.conf symlink.
# Use QEMU SLIRP's DNS only for this build command; the guest's original
# resolver is restored by this trap and by libguestfs's command wrapper.
resolver_backup="$(mktemp -d /tmp/minhneko-resolver.XXXXXX)"
had_resolver=0
if [[ -e /etc/resolv.conf || -L /etc/resolv.conf ]]; then
    mv /etc/resolv.conf "$resolver_backup/resolv.conf"
    had_resolver=1
fi
restore_resolver() {
    rm -f /etc/resolv.conf
    if [[ $had_resolver == 1 ]]; then mv "$resolver_backup/resolv.conf" /etc/resolv.conf; fi
    rmdir "$resolver_backup"
}
trap restore_resolver EXIT
printf 'nameserver 169.254.2.3\noptions timeout:3 attempts:3\n' > /etc/resolv.conf
getent ahostsv4 deb.debian.org
printf '%s\n' virtio virtio_pci virtio_ring virtio_blk virtio_net virtio_scsi >> /etc/initramfs-tools/modules
apt-get update
apt-get install -y --no-install-recommends /tmp/custom-linux-image.deb cloud-init openssh-server
. /etc/os-release
if [[ $ID == ubuntu ]]; then
    apt-get install -y --no-install-recommends grub-pc-bin grub-efi-amd64-bin grub2-common
fi
bash /tmp/rebuild-systemd-in-guest.sh
# Bound journald disk/tmpfs usage without disabling logs or core cloud services.
install -d /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/60-minhneko-cloud.conf <<'JOURNALD'
[Journal]
Compress=yes
SystemMaxUse=128M
RuntimeMaxUse=32M
SystemMaxFileSize=16M
RuntimeMaxFileSize=8M
JOURNALD
install -D -m 0755 /tmp/cloud-systemd-selftest.sh /usr/local/libexec/minhneko-cloud-selftest
rm -f /tmp/rebuild-systemd-in-guest.sh /tmp/cloud-systemd-selftest.sh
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
if [[ $ID == ubuntu ]]; then
    # virt-resize renumbers Ubuntu's GPT entries; refresh embedded GRUB prefixes.
    # These commands target only the guest disk. Secure Boot is intentionally off.
    grub-install --target=i386-pc --boot-directory=/boot --recheck /dev/sda
    grub-install --target=x86_64-efi --efi-directory=/boot/efi --boot-directory=/boot \
        --removable --no-nvram --recheck --no-uefi-secure-boot --force
fi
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
if [[ $reused_image == true ]]; then
    cat > "$work/refresh.sh" <<'REFRESH'
#!/bin/bash
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
# Same package dependencies as the original custom kernel; preserve rebuilt systemd.
dpkg -i /tmp/custom-linux-image.deb
install -D -m 0755 /tmp/cloud-systemd-selftest.sh /usr/local/libexec/minhneko-cloud-selftest
update-initramfs -u -k all
update-grub
rm -f /tmp/custom-linux-image.deb /tmp/cloud-systemd-selftest.sh
cloud-init clean --logs --seed
rm -f /etc/ssh/ssh_host_*
rm -f /var/lib/dbus/machine-id
ln -s /etc/machine-id /var/lib/dbus/machine-id
REFRESH
    virt-customize -v -x -a "$work/custom.qcow2" --no-network \
        --upload "$kernel_deb:/tmp/custom-linux-image.deb" \
        --upload "$work/refresh.sh:/tmp/refresh-cloud-kernel.sh" \
        --upload "$repo_dir/tools/cloud-systemd-selftest.sh:/tmp/cloud-systemd-selftest.sh" \
        --run-command 'bash /tmp/refresh-cloud-kernel.sh' --delete /tmp/refresh-cloud-kernel.sh \
        > "$out/kernel-refresh.log" 2>&1 || {
            tail -150 "$out/kernel-refresh.log"
            exit 1
        }
else
virt-customize -v -x -a "$work/custom.qcow2" --network \
    --upload "$kernel_deb:/tmp/custom-linux-image.deb" \
    --upload "$work/install.sh:/tmp/install-cloud-kernel.sh" \
    --upload "$repo_dir/tools/rebuild-systemd-in-guest.sh:/tmp/rebuild-systemd-in-guest.sh" \
    --upload "$repo_dir/tools/cloud-systemd-selftest.sh:/tmp/cloud-systemd-selftest.sh" \
    --run-command 'bash /tmp/install-cloud-kernel.sh' --delete /tmp/install-cloud-kernel.sh \
    > "$out/customize.log" 2>&1 || {
        tail -150 "$out/customize.log"
        exit 1
    }
virt-copy-out -a "$work/custom.qcow2" /var/lib/minhneko-systemd-build "$out"
tar -czf "$out/$distro-systemd-source.tar.gz" -C "$out/minhneko-systemd-build" sources
fi
# Source is available separately on the release; do not fill the runtime disk with build artifacts.
virt-customize -a "$work/custom.qcow2" --no-network \
    --delete /var/lib/minhneko-systemd-build/sources --truncate /etc/machine-id
[[ $(guestfish --ro -a "$work/custom.qcow2" -i filesize /etc/machine-id) == 0 ]] || {
    echo 'Cloud image must have an empty machine-id before cloning.' >&2
    exit 1
}
virt-sparsify --in-place "$work/custom.qcow2"
# Test a disposable overlay: no test users, keys, instance IDs or logs enter the release disk.
candidate="$out/$distro-candidate-untested.img"
qemu-img convert -p -c -f qcow2 -O qcow2 "$work/custom.qcow2" "$candidate"
printf 'UNTETSTED diagnostic candidate; never publish as a successful release image.\nKernel: %s\nSource-commit: %s\n' \
    "$kernel_release" "$(git -C "$repo_dir" rev-parse HEAD)" > "$out/candidate-status.txt"
[[ -c /dev/kvm ]] || { echo 'KVM required for release boot tests.' >&2; exit 1; }
cat > "$work/user-data" <<EOF
#cloud-config
ssh_pwauth: false
runcmd:
  - [sh, -c, 'bash /usr/local/libexec/minhneko-cloud-selftest > /dev/ttyS0 2>&1']
power_state:
  mode: poweroff
  delay: now
  timeout: 60
  condition: true
EOF
printf 'instance-id: minhneko-test-%s\nlocal-hostname: cloud-test\n' "$distro" > "$work/meta-data"
bash "$repo_dir/tools/create-qemu-seed-iso.sh" "$work/seed.iso" "$work/user-data" "$work/meta-data"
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
        -drive "if=virtio,format=raw,file=$work/seed.iso,readonly=on" \
        -netdev user,id=net0 -device virtio-net-pci,netdev=net0 "${firmware_args[@]}"
    status=$?
    set -e
    cp "$work/boot-$firmware.log" "$out/boot-$firmware.log"
    [[ $status == 0 ]] || { tail -100 "$work/boot-$firmware.log"; echo "QEMU failed: $firmware ($status)" >&2; exit 1; }
    if ! {
        grep -F "MINHNEKO_BOOT_OK=$kernel_release" "$work/boot-$firmware.log" &&
        grep -F 'MINHNEKO_ARCH=x86_64' "$work/boot-$firmware.log" &&
        grep -E 'MINHNEKO_SYSTEMD_OK=.*\+minhneko1' "$work/boot-$firmware.log" &&
        grep -F 'MINHNEKO_SERVICES_OK=systemctl,udev,journald,ssh,dhcp,dns,cloud-init' "$work/boot-$firmware.log" &&
        grep -F 'MINHNEKO_SQUASHFS_XZ_OK=1' "$work/boot-$firmware.log"
    }; then
        echo "Runtime selftest did not pass: $firmware" >&2
        tail -220 "$work/boot-$firmware.log"
        exit 1
    fi
done
bios_id="$(sed -n 's/^MINHNEKO_MACHINE_ID=\([0-9a-f]\{32\}\).*/\1/p' "$work/boot-bios.log")"
uefi_id="$(sed -n 's/^MINHNEKO_MACHINE_ID=\([0-9a-f]\{32\}\).*/\1/p' "$work/boot-uefi.log")"
[[ -n $bios_id && -n $uefi_id && $bios_id != "$uefi_id" ]] || {
    echo 'Clone identity test failed: BIOS/UEFI overlays must generate distinct machine IDs.' >&2
    exit 1
}
final="$out/$distro-server-minhneko-cloud-amd64.img"
# The .img filename intentionally contains QCOW2, not a raw disk.
mv "$candidate" "$final"
rm -f "$out/candidate-status.txt"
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
Kernel-package-version: $(dpkg-deb -f "$kernel_deb" Version)
Source-commit: $(git -C "$repo_dir" rev-parse HEAD)
Reused-tested-image: $reused_image; original provenance retained in previous-image-manifest.txt when true
Systemd: rebuilt distro-patched source package; systemctl included, see systemd evidence
Optimizations: generic distro build flags; bounded journald 128M disk / 32M runtime
Performance: boot and PID1 memory observations recorded; no speedup claimed without baseline
Base-image-URL: $base_url/$base_name
Base-image-$sum_cmd: $expected
Virtual-disk-size: 20 GiB
Default-user: $default_user
Login: cloud-init SSH public key required; no fixed credentials
Cloud-identity: empty /etc/machine-id; SSH host keys generated per instance
Boot-tests: QEMU/KVM BIOS and UEFI; kernel, systemd PID1, systemctl service lifecycle, udev, journald, SSH, DHCP/DNS and cloud-init
Secure-Boot: unsupported; custom kernel is unsigned
EOF
(cd "$out" && sha256sum "$(basename "$final")" > SHA256SUMS)
echo "Built and boot-tested: $final"
