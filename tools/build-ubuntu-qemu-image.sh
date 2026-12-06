#!/usr/bin/env bash
set -euo pipefail

# Create a standalone Ubuntu Server 24.04 AMD64 qcow2 with this repository's
# kernel package installed. The base disk is never modified in place.

if [[ $# -ne 1 ]]; then
    echo "Usage: $0 /path/to/linux-image-<version>_amd64.deb" >&2
    exit 2
fi

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
kernel_deb="$(realpath "$1")"
output_dir="${OUTPUT_DIR:-"$repo_dir/../dist-ubuntu-24.04-amd64"}"
work_dir="${WORK_DIR:-"$output_dir/work"}"
base_url="${UBUNTU_CLOUD_IMAGE_BASE:-https://cloud-images.ubuntu.com/releases/noble/release}"
base_name="ubuntu-24.04-server-cloudimg-amd64.img"
base_image="$work_dir/$base_name"
final_image="$output_dir/ubuntu-24.04-custom-kernel-amd64.qcow2"
ssh_key="$output_dir/ubuntu-24.04-qemu-key"
firstboot_script="$work_dir/install-custom-kernel-firstboot.sh"

for tool in curl sha256sum qemu-img virt-customize ssh-keygen dpkg-deb; do
    command -v "$tool" >/dev/null || {
        echo "Missing required command: $tool" >&2
        exit 1
    }
done

[[ -f "$kernel_deb" ]] || { echo "Kernel package not found: $kernel_deb" >&2; exit 1; }
pkg_arch="$(dpkg-deb -f "$kernel_deb" Architecture)"
pkg_name="$(dpkg-deb -f "$kernel_deb" Package)"
[[ "$pkg_arch" == amd64 ]] || { echo "Expected amd64 package; got $pkg_arch" >&2; exit 1; }
[[ "$pkg_name" == linux-image-* ]] || { echo "Expected linux-image package; got $pkg_name" >&2; exit 1; }

mkdir -p "$output_dir" "$work_dir"
curl -fsSL --retry 3 "$base_url/SHA256SUMS" -o "$work_dir/SHA256SUMS"
curl -fL --retry 3 "$base_url/$base_name" -o "$base_image"
expected="$(awk -v name="$base_name" '$2 == name || $2 == "*" name {print $1; exit}' "$work_dir/SHA256SUMS")"
[[ -n "$expected" ]] || { echo "No checksum found for $base_name" >&2; exit 1; }
printf '%s  %s\n' "$expected" "$base_image" | sha256sum -c -

if [[ ! -f "$ssh_key" ]]; then
    ssh-keygen -q -t ed25519 -N '' -C 'Ubuntu 24.04 QEMU test VM only' -f "$ssh_key"
    chmod 600 "$ssh_key"
fi

# Convert to a separate disk so the Canonical base image remains untouched.
qemu-img convert -p -f qcow2 -O qcow2 "$base_image" "$final_image"
qemu-img resize "$final_image" 20G

# Cross-architecture virt-customize cannot execute AMD64 guest commands from
# this ARM64 builder. Install the kernel on the guest's first boot instead.
cat > "$firstboot_script" <<'FIRSTBOOT'
#!/bin/bash
set -euo pipefail

id ubuntu >/dev/null 2>&1 || useradd -m -s /bin/bash ubuntu
usermod -aG sudo ubuntu
install -d -m 0700 -o ubuntu -g ubuntu /home/ubuntu/.ssh
install -m 0600 -o ubuntu -g ubuntu /tmp/qemu-authorized-key.pub /home/ubuntu/.ssh/authorized_keys
passwd -l ubuntu || true

printf '%s\n' virtio virtio_pci virtio_ring virtio_blk virtio_net >> /etc/initramfs-tools/modules
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y /tmp/custom-linux-image.deb
rm -f /tmp/custom-linux-image.deb /tmp/qemu-authorized-key.pub /root/install-custom-kernel-firstboot.sh
apt-get clean
touch /var/lib/custom-kernel-firstboot-complete
FIRSTBOOT

virt-customize --network -a "$final_image" \
    --upload "$kernel_deb:/tmp/custom-linux-image.deb" \
    --upload "$ssh_key.pub:/tmp/qemu-authorized-key.pub" \
    --firstboot "$firstboot_script"

sha256sum "$final_image" > "$final_image.sha256"
printf '\nCreated: %s\nKernel package: %s (%s)\nLogin: ubuntu via the private key %s\n' \
    "$final_image" "$pkg_name" "$pkg_arch" "$ssh_key"
printf 'Virtual disk capacity: 20 GiB. First boot installs the kernel; reboot the guest afterward.\n'
printf 'SSH key is for this VM only and is not committed to Git.\n'
