#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build a Debian 13 minbase QCOW2 for the custom QEMU kernel, then boot-test it
# with 90 MiB of guest RAM. This is a minimal Debian system image, not one of the
# four distro cloud images published by the separate release workflow.
set -euo pipefail

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[minimal-qemu] %s\n' "$*"; }

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_dir"
[[ "$EUID" -eq 0 ]] || fail "Run with sudo; image creation needs partition/mount privileges."
[[ "$(uname -m)" == x86_64 ]] || fail "Native x86_64 host required for QEMU boot tests."
[[ -s arch/x86/boot/bzImage ]] || fail "Build the kernel first; missing arch/x86/boot/bzImage."

build_metadata="$repo_dir/dist-kernel/build-metadata.txt"
kernel_config="$repo_dir/dist-kernel/kernel.config"
[[ -s "$build_metadata" && -s "$kernel_config" ]] ||
    fail "Missing validated kernel build metadata/config; run tools/build-cloud-kernel.sh first."

for tool in git qemu-img qemu-nbd qemu-system-x86_64 parted partprobe mkfs.ext4 blkid \
    mount umount modprobe grub-install debootstrap systemctl chroot udevadm mknod \
    sha256sum python3 sed head awk grep cut seq date sleep; do
    command -v "$tool" >/dev/null || fail "Missing required tool: $tool."
done

metadata_value() {
    sed -n "s/^$1=//p" "$build_metadata" | head -n 1
}

kernel_release="$(metadata_value kernel_release)"
[[ "$kernel_release" == 6.18.0-qemu ]] ||
    fail "Validated kernel release must be 6.18.0-qemu; found '${kernel_release:-missing}'."
source_dirty="$(metadata_value source_dirty)"
[[ "$source_dirty" == false ]] || fail "Refusing a kernel built from a dirty source tree."
metadata_source_sha="$(metadata_value source_sha)"
current_source_sha="$(git -C "$repo_dir" -c safe.directory="$repo_dir" rev-parse --verify HEAD)"
[[ "$metadata_source_sha" == "$current_source_sha" ]] ||
    fail "Kernel build metadata source commit does not match the current checkout."
metadata_config_sha256="$(metadata_value config_sha256)"
actual_config_sha256="$(sha256sum "$kernel_config" | cut -d ' ' -f1)"
[[ "$metadata_config_sha256" == "$actual_config_sha256" ]] ||
    fail "Kernel config checksum does not match build metadata."
metadata_kernel_sha256="$(metadata_value kernel_image_sha256)"
actual_kernel_sha256="$(sha256sum arch/x86/boot/bzImage | cut -d ' ' -f1)"
[[ "$metadata_kernel_sha256" =~ ^[[:xdigit:]]{64}$ && "$metadata_kernel_sha256" == "$actual_kernel_sha256" ]] ||
    fail "Built bzImage checksum does not match validated kernel metadata."

required_packages=(git curl wget sudo openssh-server systemd qemu-guest-agent procps htop bash)
debian_packages=(git curl wget sudo openssh-server systemd systemd-sysv qemu-guest-agent procps htop bash)
debian_suite=trixie
debian_mirror=http://deb.debian.org/debian

guest_mib=90
# 90 MiB = 94.37 decimal MB, leaving a margin under the 100 MB limit.
max_guest_kib=97656
out_dir="${OUTPUT_DIR:-$repo_dir/dist-minimal}"
mkdir -p "$out_dir"
out_dir="$(cd "$out_dir" && pwd)"
image="$out_dir/linux-6.18-qemu-minimal-amd64.img"
rm -f "$image" "$out_dir/SHA256SUMS" "$out_dir/boot-metrics.txt" \
    "$out_dir/package-list.txt" "$out_dir"/boot-*.log "$out_dir"/qemu-*.stderr
: > "$out_dir/boot-metrics.txt"
work_dir="$(mktemp -d)"
mount_dir="$work_dir/rootfs"
nbd=''
connected=false
mounted=false

cleanup() {
    if [[ "$mounted" == true ]]; then
        sync || true
        umount "$mount_dir" || true
    fi
    if [[ "$connected" == true ]]; then
        qemu-nbd --disconnect "$nbd" >/dev/null 2>&1 || true
        udevadm settle >/dev/null 2>&1 || true
    fi
    rm -rf "$work_dir"
}
trap cleanup EXIT

modprobe nbd max_part=8 || fail "Could not load the NBD kernel module."
udevadm settle --timeout=10 >/dev/null 2>&1 || true
max_part="$(cat /sys/module/nbd/parameters/max_part 2>/dev/null || true)"
[[ "$max_part" =~ ^[0-9]+$ ]] && (( max_part > 0 )) ||
    fail "NBD max_part must be greater than zero; refusing to reload or disrupt the host module."
qemu-img create -f qcow2 "$image" 2G >/dev/null
sys_nbd_count=0
for sys_device in /sys/block/nbd[0-9]*; do
    [[ -d "$sys_device" ]] || continue
    ((sys_nbd_count += 1))
    device_name="${sys_device##*/}"
    candidate="/dev/$device_name"
    if [[ ! -b "$candidate" ]]; then
        device_numbers="$(cat "$sys_device/dev" 2>/dev/null || true)"
        if [[ "$device_numbers" =~ ^[0-9]+:[0-9]+$ ]]; then
            device_major="${device_numbers%%:*}"
            device_minor="${device_numbers##*:}"
            mknod "$candidate" b "$device_major" "$device_minor" 2>/dev/null || true
            chmod 0600 "$candidate" 2>/dev/null || true
        fi
    fi
    [[ -b "$candidate" ]] || continue
    pid_file="$sys_device/pid"
    # The NBD pid attribute is created only while a device is connected, so
    # its absence is normal on idle devices. Require zero capacity as well,
    # then let qemu-nbd atomically claim the device; a concurrent claimant is
    # rejected without disconnecting or replacing its mapping.
    [[ ! -e "$pid_file" ]] || continue
    device_size="$(cat "$sys_device/size" 2>/dev/null || true)"
    [[ "$device_size" =~ ^[0-9]+$ ]] && (( device_size == 0 )) || continue
    log "Trying idle NBD candidate $device_name (no pid attribute, size=0)."
    if qemu-nbd --format=qcow2 --connect="$candidate" "$image"; then
        nbd="$candidate"
        connected=true
        udevadm settle --timeout=10 >/dev/null 2>&1 || true
        device_size="$(cat "$sys_device/size" 2>/dev/null || true)"
        if [[ "$device_size" =~ ^[0-9]+$ ]] && (( device_size > 0 )); then
            break
        fi
        log "NBD claim on $candidate did not expose image capacity; disconnecting our own claim."
        qemu-nbd --disconnect "$nbd" >/dev/null 2>&1 || true
        connected=false
        nbd=''
    else
        log "Could not claim $candidate; leaving the device untouched and trying another."
    fi
done
if [[ -z "$nbd" ]]; then
    for sys_device in /sys/block/nbd[0-9]*; do
        [[ -d "$sys_device" ]] || continue
        device_name="${sys_device##*/}"
        device_pid="$(cat "$sys_device/pid" 2>/dev/null || printf absent)"
        device_size="$(cat "$sys_device/size" 2>/dev/null || printf unknown)"
        printf 'NBD candidate %s: pid=%s, size=%s sectors, node=%s\n' \
            "$device_name" "$device_pid" "$device_size" \
            "$([[ -b "/dev/$device_name" ]] && printf present || printf absent)" >&2
    done
    fail "No unused NBD device found among $sys_nbd_count sysfs devices; existing NBD mappings were left untouched."
fi
parted --script "$nbd" mklabel msdos mkpart primary ext4 1MiB 100% set 1 boot on
partprobe "$nbd"
udevadm settle
partition="${nbd}p1"
for _ in $(seq 1 50); do [[ -b "$partition" ]] && break; sleep 0.1; done
[[ -b "$partition" ]] || fail "Partition node $partition did not appear."
mkfs.ext4 -q -F -L qemu-minimal -m 0 "$partition"
root_uuid="$(blkid -s UUID -o value "$partition")"
root_partuuid="$(blkid -s PARTUUID -o value "$partition")"
[[ -n "$root_partuuid" ]] || fail "Could not read the MBR partition PARTUUID for the kernel root= argument."
mkdir -p "$mount_dir"
mount "$partition" "$mount_dir"
mounted=true
rootfs="$mount_dir"

package_csv="$(IFS=,; printf '%s' "${debian_packages[*]}")"
log "Installing Debian $debian_suite minbase and required packages: ${required_packages[*]}"
debootstrap --arch=amd64 --variant=minbase --include="$package_csv" \
    "$debian_suite" "$rootfs" "$debian_mirror"

cat > "$rootfs/etc/hostname" <<'HOSTNAME'
qemu-minimal
HOSTNAME
cat > "$rootfs/etc/hosts" <<'HOSTS'
127.0.0.1 localhost
127.0.1.1 qemu-minimal
::1 localhost ip6-localhost ip6-loopback
HOSTS
printf 'UUID=%s / ext4 defaults 0 1\n' "$root_uuid" > "$rootfs/etc/fstab"
mkdir -p "$rootfs/usr/local/sbin" "$rootfs/etc/systemd/system"
cat > "$rootfs/usr/local/sbin/minimal-qemu-boot-marker" <<'MARKER'
#!/bin/sh
kernel_release="$(uname -r)"
mem_kib="$(awk '$1 == "MemTotal:" { print $2 }' /proc/meminfo)"
printf 'MINHNEKO_MINIMAL_KERNEL_RELEASE=%s\n' "$kernel_release"
printf 'MINHNEKO_MINIMAL_GUEST_MEM_KIB=%s\n' "$mem_kib"
printf 'MINHNEKO_MINIMAL_BOOT_OK=%s\n' "$kernel_release"
MARKER
chmod 0755 "$rootfs/usr/local/sbin/minimal-qemu-boot-marker"
cat > "$rootfs/etc/systemd/system/minimal-qemu-boot-marker.service" <<'UNIT'
[Unit]
Description=Report minimal QEMU guest boot and memory metrics
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/minimal-qemu-boot-marker
StandardOutput=append:/dev/ttyS0
StandardError=append:/dev/ttyS0

[Install]
WantedBy=multi-user.target
UNIT
systemctl --root="$rootfs" set-default multi-user.target
systemctl --root="$rootfs" enable serial-getty@ttyS0.service \
    qemu-guest-agent.service minimal-qemu-boot-marker.service
# Keep the SSH server package installed without enabling unauthenticated access
# or consuming guest memory before an operator supplies credentials/networking.
chroot "$rootfs" passwd --lock root >/dev/null
systemctl --root="$rootfs" disable ssh.service ssh.socket >/dev/null 2>&1 || true

for package in "${debian_packages[@]}"; do
    package_status="$(chroot "$rootfs" dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || true)"
    [[ "$package_status" == installed ]] || fail "Required Debian package is not installed: $package."
done
chroot "$rootfs" /bin/bash -c '
for cmd in git curl wget sudo sshd systemctl qemu-ga top htop bash; do
    command -v "$cmd" >/dev/null || { echo "Missing required command: $cmd" >&2; exit 1; }
done
'
cat > "$out_dir/package-list.txt" <<'PACKAGES'
Required packages:
git
curl
wget
sudo
openssh-server
systemd (provides systemctl)
qemu-guest-agent
procps (provides top)
htop
bash
Additional boot dependency: systemd-sysv
SSH service is installed but disabled until credentials and networking are configured.
PACKAGES

install -m 0644 arch/x86/boot/bzImage "$rootfs/boot/vmlinuz-6.18.0-qemu"
mkdir -p "$rootfs/boot/grub"
cat > "$rootfs/boot/grub/grub.cfg" <<GRUBCFG
set default=0
set timeout=0
menuentry 'Linux 6.18 QEMU minimal' {
    search --no-floppy --fs-uuid --set=root $root_uuid
    linux /boot/vmlinuz-6.18.0-qemu root=PARTUUID=$root_partuuid ro rootwait console=ttyS0,115200n8 panic=1 loglevel=4 systemd.show_status=no
}
GRUBCFG
# The 1 MiB partition offset leaves GRUB enough post-MBR space for core.img.
grub-install --target=i386-pc --boot-directory="$rootfs/boot" --recheck "$nbd"
sync
umount "$mount_dir"
mounted=false
qemu-nbd --disconnect "$nbd"
connected=false
udevadm settle
chmod 0644 "$image"
qemu-img check -f qcow2 "$image"
python3 - "$image" <<'PY'
import json, subprocess, sys
info = json.loads(subprocess.check_output(["qemu-img", "info", "--output=json", sys.argv[1]]))
assert info["format"] == "qcow2", info
assert not info.get("backing-filename"), info
PY

run_boot_test() {
    local accelerator="$1" cpu="$2"
    local log_file="$out_dir/boot-$cpu.log"
    local stderr_file="$out_dir/qemu-$cpu.stderr"
    local normalized_log="$work_dir/boot-$cpu.normalized.log"
    local qga_socket="$work_dir/qga-$cpu.sock"
    local start_ns end_ns status mem_kib elapsed_ms qemu_pid max_rss_kib current_rss_kib
    local guest_kernel_release
    rm -f "$qga_socket"
    log "Boot testing with $accelerator at -m ${guest_mib}M."
    start_ns="$(date +%s%N)"
    qemu-system-x86_64 \
        -machine pc -accel "$accelerator" -cpu "$cpu" -smp 1 -m "${guest_mib}M" \
        -snapshot \
        -drive "file=$image,format=qcow2,if=ide" \
        -boot order=c,menu=off -display none -monitor none \
        -serial "file:$log_file" \
        -chardev "socket,id=qga0,path=$qga_socket,server=on,wait=off" \
        -device virtio-serial-pci \
        -device virtserialport,chardev=qga0,name=org.qemu.guest_agent.0 \
        -no-reboot -nic none >"$stderr_file" 2>&1 &
    qemu_pid=$!
    max_rss_kib=0
    end_ns=''
    for _ in $(seq 1 3600); do
        if ! kill -0 "$qemu_pid" 2>/dev/null; then break; fi
        current_rss_kib="$(awk '/^VmRSS:/ { print $2 }' "/proc/$qemu_pid/status" 2>/dev/null || true)"
        if [[ "$current_rss_kib" =~ ^[0-9]+$ ]] && (( current_rss_kib > max_rss_kib )); then
            max_rss_kib="$current_rss_kib"
        fi
        if grep -Fq 'MINHNEKO_MINIMAL_BOOT_OK=' "$log_file" 2>/dev/null; then
            end_ns="$(date +%s%N)"
            break
        fi
        sleep 0.05
    done
    if [[ -z "$end_ns" ]]; then
        kill -TERM "$qemu_pid" 2>/dev/null || true
        wait "$qemu_pid" 2>/dev/null || true
        cat "$stderr_file" "$log_file" 2>/dev/null || true
        fail "QEMU $accelerator did not boot to userspace within 180 seconds."
    fi
    kill -TERM "$qemu_pid" 2>/dev/null || true
    set +e
    wait "$qemu_pid"
    status=$?
    set -e
    elapsed_ms="$(( (end_ns - start_ns) / 1000000 ))"
    [[ "$status" -eq 0 || "$status" -eq 143 ]] || fail "QEMU $accelerator exited with status $status."
    sed 's/\r$//' "$log_file" > "$normalized_log"
    grep -Fq 'MINHNEKO_MINIMAL_BOOT_OK=' "$normalized_log" || {
        cat "$log_file" >&2
        fail "QEMU $accelerator did not reach the minimal Debian userspace boot marker."
    }
    guest_kernel_release="$(sed -n 's/^MINHNEKO_MINIMAL_KERNEL_RELEASE=//p' "$normalized_log" | tail -n 1)"
    [[ "$guest_kernel_release" == 6.18.0-qemu ]] || {
        cat "$normalized_log" >&2
        fail "Unexpected guest kernel release in $accelerator: '${guest_kernel_release:-missing}'."
    }
    mem_kib="$(sed -n 's/^MINHNEKO_MINIMAL_GUEST_MEM_KIB=\([0-9][0-9]*\)$/\1/p' "$normalized_log" | tail -n 1)"
    [[ "$mem_kib" =~ ^[0-9]+$ ]] || fail "Guest MemTotal was not reported by $accelerator."
    (( mem_kib <= max_guest_kib )) || fail "Guest MemTotal ${mem_kib} KiB exceeds 100 decimal MB."
    printf '%s guest_kernel_release=%s elapsed_to_userspace_ms=%s guest_memtotal_kib=%s host_qemu_max_rss_kib=%s\n' \
        "$accelerator" "$guest_kernel_release" "$elapsed_ms" "$mem_kib" "$max_rss_kib" \
        | tee -a "$out_dir/boot-metrics.txt"
}

run_boot_test 'tcg,thread=single' max
if [[ -c /dev/kvm ]]; then
    run_boot_test kvm host
else
    log 'KVM device unavailable; KVM comparison skipped (TCG boot test still required).'
fi
(cd "$out_dir" && sha256sum "$(basename "$image")" package-list.txt boot-metrics.txt > SHA256SUMS)
log "Debian $debian_suite QCOW2 image ready: $image"
