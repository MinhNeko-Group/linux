#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Preserve the vendor cloud image userspace; install only this repo's kernel and
# per-instance-safe SSH/cloud-init policy. Tests run only on disposable overlays.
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
for tool in curl qemu-img virt-customize virt-sparsify guestfish genisoimage qemu-system-x86_64 ssh-keygen; do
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

# Copy without resizing or rebuilding distro packages; keep upstream partition
# layout, default users, init system and userspace packages intact.
cp --sparse=always "$work/base-image" "$work/custom.qcow2"
cat > "$work/ssh-policy.conf" <<'SSHCFG'
PasswordAuthentication yes
PermitRootLogin yes
SSHCFG
cat > "$work/cloud-init-ssh.cfg" <<'CLOUDCFG'
# No credentials are baked into the image. Each VM owner supplies their own
# key/password through cloud-init user-data or instance metadata.
ssh_pwauth: true
disable_root: false
CLOUDCFG
cat > "$work/customize.sh" <<'CUSTOMIZE'
#!/bin/bash
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends /tmp/custom-linux-image.deb
# The official generic cloud images are expected to provide both services.
test -x /usr/sbin/sshd
test -x /usr/bin/cloud-init
install -d -m 0755 /etc/ssh/sshd_config.d /etc/cloud/cloud.cfg.d
install -m 0644 /tmp/minhneko-ssh-policy.conf /etc/ssh/sshd_config.d/00-minhneko-cloud.conf
install -m 0644 /tmp/minhneko-cloud-init-ssh.cfg /etc/cloud/cloud.cfg.d/99-minhneko-ssh.cfg
ssh-keygen -A
sshd -t
systemctl enable ssh.service
# Drop only build/download caches and per-clone identities; do not rebuild
# systemd or remove/change vendor-provided userspace packages.
apt-get clean
rm -rf /var/lib/apt/lists/*
cloud-init clean --logs --seed
rm -f /etc/ssh/ssh_host_*
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id
ln -s /etc/machine-id /var/lib/dbus/machine-id
CUSTOMIZE
chmod 0755 "$work/customize.sh"
virt-customize -v -x -a "$work/custom.qcow2" --network \
    --upload "$kernel_deb:/tmp/custom-linux-image.deb" \
    --upload "$work/ssh-policy.conf:/tmp/minhneko-ssh-policy.conf" \
    --upload "$work/cloud-init-ssh.cfg:/tmp/minhneko-cloud-init-ssh.cfg" \
    --upload "$work/customize.sh:/tmp/minhneko-customize.sh" \
    --run-command 'bash /tmp/minhneko-customize.sh' \
    --delete /tmp/custom-linux-image.deb --delete /tmp/minhneko-ssh-policy.conf \
    --delete /tmp/minhneko-cloud-init-ssh.cfg --delete /tmp/minhneko-customize.sh \
    > "$out/customize.log" 2>&1 || { tail -160 "$out/customize.log"; exit 1; }

# The test helper is temporarily placed on the private build copy and removed
# before the image is finalized. Every test uses a throwaway qcow2 overlay.
virt-customize -a "$work/custom.qcow2" --no-network \
    --upload "$repo_dir/tools/cloud-image-selftest.sh:/usr/local/sbin/minhneko-cloud-image-selftest" \
    --run-command 'chmod 0755 /usr/local/sbin/minhneko-cloud-image-selftest'
ssh-keygen -q -t ed25519 -N '' -f "$work/test-key"
test_public_key="$(cat "$work/test-key.pub")"
cat > "$work/user-data" <<EOF
#cloud-config
users:
  - default
ssh_pwauth: true
disable_root: false
ssh_authorized_keys:
  - $test_public_key
runcmd:
  - [bash, /usr/local/sbin/minhneko-cloud-image-selftest]
power_state:
  mode: poweroff
  delay: now
  timeout: 60
  condition: true
EOF
printf 'instance-id: minhneko-test-%s\nlocal-hostname: cloud-test\n' "$distro" > "$work/meta-data"
bash "$repo_dir/tools/create-qemu-seed-iso.sh" "$work/seed.iso" "$work/user-data" "$work/meta-data"
[[ -c /dev/kvm ]] || { echo 'KVM is required for release boot tests.' >&2; exit 1; }

run_boot_test() {
    local accel="$1" firmware="$2" cpu="$3" name overlay status id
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
        'MINHNEKO_SSH_OK=password-auth,root-policy,ssh-service' \
        'MINHNEKO_RUST_DRIVER_OK=ax88796b_rust.ko'; do
        grep -F "$marker" "$work/boot-$name.log" || { tail -180 "$work/boot-$name.log"; exit 1; }
    done
    grep -E '^MINHNEKO_CLOUD_INIT_OK=' "$work/boot-$name.log" >/dev/null
    kernel_kib="$(sed -n 's/^MINHNEKO_KERNEL_MEMORY_PROXY_KIB=//p' "$work/boot-$name.log" | tail -n 1)"
    memavailable_kib="$(sed -n 's/^MINHNEKO_GUEST_MEMAVAILABLE_KIB=//p' "$work/boot-$name.log" | tail -n 1)"
    [[ "$kernel_kib" =~ ^[0-9]+$ && "$memavailable_kib" =~ ^[0-9]+$ ]]
    (( kernel_kib <= 102400 )) || { echo "Kernel memory proxy over 100 MiB in $name: $kernel_kib KiB" >&2; exit 1; }
    id="$(sed -n 's/^MINHNEKO_MACHINE_ID=//p' "$work/boot-$name.log" | tail -n 1)"
    [[ "$id" =~ ^[0-9a-f]{32}$ ]] || { echo "Invalid machine-id generated during $name" >&2; exit 1; }
    printf '%s distro=%s kernel_memory_proxy_kib=%s guest_memavailable_kib=%s machine_id=%s\n' \
        "$name" "$distro" "$kernel_kib" "$memavailable_kib" "$id" | tee -a "$out/boot-metrics.txt"
}
# KVM is the normal fast path; TCG uses multi-thread translation and the
# broadest CPU model exposed by QEMU. TCG performance is a runtime QEMU choice,
# not a property that can be fully compiled into a disk image.
run_boot_test kvm bios host
run_boot_test kvm uefi host
run_boot_test 'tcg,thread=multi' bios max

# Remove the temporary test binary from the release base, clear all test/cloud
# identity one last time, then sparsify without resizing the upstream disk.
virt-customize -a "$work/custom.qcow2" --no-network \
    --delete /usr/local/sbin/minhneko-cloud-image-selftest \
    --run-command 'cloud-init clean --logs --seed' \
    --run-command 'rm -f /etc/ssh/ssh_host_* /var/lib/dbus/machine-id && truncate -s 0 /etc/machine-id && ln -s /etc/machine-id /var/lib/dbus/machine-id'
virt-sparsify --in-place "$work/custom.qcow2"
qemu-img check "$work/custom.qcow2"
image="$out/$distro-server-minhneko-cloud-amd64.img"
mv "$work/custom.qcow2" "$image"
qemu-img info --output=json "$image" > "$out/image-info.json"
[[ $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["format"])' "$out/image-info.json") == qcow2 ]]
[[ $(stat -c %s "$image") -lt $((2 * 1024 * 1024 * 1024)) ]] || { echo 'Image exceeds GitHub release asset limit.' >&2; exit 1; }
cat > "$out/manifest.txt" <<EOF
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
Custom-change: install kernel package $pkg ($(dpkg-deb -f "$kernel_deb" Version)); SSH/cloud-init policy; clone-identity cleanup
Kernel: $kernel_release
Rust-driver: ax88796b_rust.ko optional Asix PHY module; generic kernel remains C-dominant
SSH: sshd enabled; password auth permitted; no key/password/hash is preloaded
Root-access: per-instance cloud-init configuration required; no shared/default credential
TCG-test: QEMU TCG multi-thread with -cpu max; runtime accelerator settings are external to the image
Kernel-memory-test: /proc/meminfo proxy Slab+KernelStack+PageTables+SecPageTables+Percpu+VmallocUsed <= 100 MiB on boot-test workload
Boot-tests: KVM BIOS, KVM UEFI, QEMU TCG BIOS; SSH/cloud-init/network/Rust-module and RAM checks
Secure-Boot: unsupported; custom kernel is unsigned
Source-commit: $(git -C "$repo_dir" rev-parse HEAD)
EOF
(cd "$out" && sha256sum "$(basename "$image")" > SHA256SUMS)
echo "Built and boot-tested: $image"
