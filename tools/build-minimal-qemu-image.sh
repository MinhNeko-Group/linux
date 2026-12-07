#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build a small BIOS-bootable QCOW2 for the custom QEMU kernel, then boot-test
# it with 90 MiB of guest RAM. This is a shell-only test appliance, not a distro
# cloud image: it intentionally contains no systemd, cloud-init, SSH, or NIC.
set -euo pipefail

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[minimal-qemu] %s\n' "$*"; }

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_dir"
[[ "$EUID" -eq 0 ]] || fail "Run with sudo; image creation needs partition/mount privileges."
[[ "$(uname -m)" == x86_64 ]] || fail "Native x86_64 host required for QEMU boot tests."
[[ -s arch/x86/boot/bzImage ]] || fail "Build the kernel first; missing arch/x86/boot/bzImage."
[[ "$(make -s ARCH=x86_64 kernelrelease)" == 6.18.0-qemu ]] || fail "Kernel release must be 6.18.0-qemu."

for tool in qemu-img qemu-nbd qemu-system-x86_64 parted partprobe mkfs.ext4 blkid \
    mount umount modprobe grub-install busybox readelf udevadm sha256sum python3 \
    seq date sleep; do
    command -v "$tool" >/dev/null || fail "Missing required tool: $tool."
done

guest_mib=90
# 90 MiB = 94.37 decimal MB, leaving a margin under the 100 MB limit.
max_guest_kib=97656
out_dir="${OUTPUT_DIR:-$repo_dir/dist-minimal}"
mkdir -p "$out_dir"
out_dir="$(cd "$out_dir" && pwd)"
image="$out_dir/linux-6.18-qemu-minimal-amd64.img"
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
max_part="$(cat /sys/module/nbd/parameters/max_part 2>/dev/null || true)"
[[ "$max_part" =~ ^[0-9]+$ ]] && (( max_part > 0 )) ||
    fail "NBD max_part must be greater than zero; refusing to reload or disrupt the host module."
for candidate in /dev/nbd[0-9]*; do
    [[ -b "$candidate" ]] || continue
    device_name="${candidate##*/}"
    pid_file="/sys/block/$device_name/pid"
    [[ -r "$pid_file" ]] || continue
    device_pid="$(cat "$pid_file")"
    if [[ "$device_pid" == 0 ]]; then
        nbd="$candidate"
        break
    fi
done
[[ -n "$nbd" ]] || fail "No unused NBD device found; existing NBD mappings were left untouched."
qemu-img create -f qcow2 "$image" 128M >/dev/null
qemu-nbd --format=qcow2 --connect="$nbd" "$image"
connected=true
parted --script "$nbd" mklabel msdos mkpart primary ext4 1MiB 100% set 1 boot on
partprobe "$nbd"
udevadm settle
partition="${nbd}p1"
for _ in $(seq 1 50); do [[ -b "$partition" ]] && break; sleep 0.1; done
[[ -b "$partition" ]] || fail "Partition node $partition did not appear."
mkfs.ext4 -q -F -L qemu-minimal -m 0 "$partition"
root_uuid="$(blkid -s UUID -o value "$partition")"
mkdir -p "$mount_dir"
mount "$partition" "$mount_dir"
mounted=true

rootfs="$mount_dir"
mkdir -p "$rootfs"/{boot/grub,bin,sbin,etc/init.d,dev,proc,sys,run,tmp,root}
chmod 1777 "$rootfs/tmp"
busybox_bin="$(command -v busybox)"
install -m 0755 "$busybox_bin" "$rootfs/bin/busybox"
if readelf -l "$rootfs/bin/busybox" 2>/dev/null | grep -q 'INTERP'; then
    fail "BusyBox is dynamically linked; a static binary is required."
fi
for applet in sh mount umount cat grep awk free uname dmesg ps sleep reboot poweroff; do
    ln -sf busybox "$rootfs/bin/$applet"
done
ln -sf ../bin/busybox "$rootfs/sbin/init"
ln -sf ../bin/busybox "$rootfs/sbin/reboot"
ln -sf ../bin/busybox "$rootfs/sbin/poweroff"
mknod "$rootfs/dev/console" c 5 1
mknod "$rootfs/dev/null" c 1 3
cat > "$rootfs/etc/inittab" <<'INITTAB'
::sysinit:/etc/init.d/rcS
ttyS0::askfirst:/bin/sh
::restart:/sbin/init
::ctrlaltdel:/sbin/reboot
::shutdown:/bin/umount -a -r
INITTAB
cat > "$rootfs/etc/init.d/rcS" <<'RCS'
#!/bin/sh
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev || true
mount -t tmpfs -o size=4m tmpfs /tmp
mem_kib="$(awk '$1 == "MemTotal:" { print $2 }' /proc/meminfo)"
echo "MINHNEKO_MINIMAL_GUEST_MEM_KIB=${mem_kib}"
echo "MINHNEKO_MINIMAL_BOOT_OK=6.18.0-qemu"
RCS
chmod 0755 "$rootfs/etc/init.d/rcS"
cat > "$rootfs/etc/passwd" <<'PASSWD'
root:x:0:0:root:/root:/bin/sh
PASSWD
cat > "$rootfs/etc/group" <<'GROUP'
root:x:0:
GROUP
install -m 0644 arch/x86/boot/bzImage "$rootfs/boot/vmlinuz-6.18.0-qemu"
cat > "$rootfs/boot/grub/grub.cfg" <<GRUBCFG
set default=0
set timeout=0
menuentry 'Linux 6.18 QEMU minimal' {
    search --no-floppy --fs-uuid --set=root $root_uuid
    linux /boot/vmlinuz-6.18.0-qemu root=UUID=$root_uuid ro rootwait console=ttyS0,115200n8 panic=1 loglevel=4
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
    local log_file="$out_dir/boot-$accelerator.log"
    local stderr_file="$out_dir/qemu-$accelerator.stderr"
    local start_ns end_ns status mem_kib elapsed_ms qemu_pid max_rss_kib current_rss_kib
    log "Boot testing with $accelerator at -m ${guest_mib}M."
    start_ns="$(date +%s%N)"
    qemu-system-x86_64 \
        -machine pc -accel "$accelerator" -cpu "$cpu" -smp 1 -m "${guest_mib}M" \
        -drive "file=$image,format=qcow2,if=ide,readonly=on" \
        -boot order=c,menu=off -display none -monitor none \
        -serial "file:$log_file" -no-reboot -nic none >"$stderr_file" 2>&1 &
    qemu_pid=$!
    max_rss_kib=0
    end_ns=''
    for _ in $(seq 1 900); do
        if ! kill -0 "$qemu_pid" 2>/dev/null; then break; fi
        current_rss_kib="$(awk '/^VmRSS:/ { print $2 }' "/proc/$qemu_pid/status" 2>/dev/null || true)"
        if [[ "$current_rss_kib" =~ ^[0-9]+$ ]] && (( current_rss_kib > max_rss_kib )); then
            max_rss_kib="$current_rss_kib"
        fi
        if grep -Fq 'MINHNEKO_MINIMAL_BOOT_OK=6.18.0-qemu' "$log_file" 2>/dev/null; then
            end_ns="$(date +%s%N)"
            break
        fi
        sleep 0.05
    done
    if [[ -z "$end_ns" ]]; then
        kill -TERM "$qemu_pid" 2>/dev/null || true
        wait "$qemu_pid" 2>/dev/null || true
        cat "$stderr_file" "$log_file" 2>/dev/null || true
        fail "QEMU $accelerator did not boot to userspace within 45 seconds."
    fi
    kill -TERM "$qemu_pid" 2>/dev/null || true
    set +e
    wait "$qemu_pid"
    status=$?
    set -e
    elapsed_ms="$(( (end_ns - start_ns) / 1000000 ))"
    [[ "$status" -eq 0 || "$status" -eq 143 ]] || fail "QEMU $accelerator exited with status $status."
    grep -Fq 'MINHNEKO_MINIMAL_BOOT_OK=6.18.0-qemu' "$log_file" || {
        cat "$log_file" >&2
        fail "QEMU $accelerator did not reach the minimal userspace boot marker."
    }
    grep -Fq 'Linux version 6.18.0-qemu' "$log_file" || fail "Unexpected kernel version in $accelerator log."
    mem_kib="$(sed -n 's/^MINHNEKO_MINIMAL_GUEST_MEM_KIB=\([0-9][0-9]*\)$/\1/p' "$log_file" | tail -n 1)"
    [[ "$mem_kib" =~ ^[0-9]+$ ]] || fail "Guest MemTotal was not reported by $accelerator."
    (( mem_kib <= max_guest_kib )) || fail "Guest MemTotal ${mem_kib} KiB exceeds 100 decimal MB."
    printf '%s elapsed_to_userspace_ms=%s guest_memtotal_kib=%s host_qemu_max_rss_kib=%s\n' \
        "$accelerator" "$elapsed_ms" "$mem_kib" "$max_rss_kib" | tee -a "$out_dir/boot-metrics.txt"
}

run_boot_test 'tcg,thread=single' max
if [[ -c /dev/kvm ]]; then
    run_boot_test kvm host
else
    log 'KVM device unavailable; KVM comparison skipped (TCG boot test still required).'
fi
(cd "$out_dir" && sha256sum "$(basename "$image")" > SHA256SUMS)
log "QCOW2 image ready: $image"
