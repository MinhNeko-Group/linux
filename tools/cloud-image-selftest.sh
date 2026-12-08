#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Run by cloud-init on a disposable QEMU overlay; never on the release base disk.
set -euo pipefail
on_error() {
    local status=$?
    printf 'MINHNEKO_SELFTEST_FAIL=line:%s status:%s command:%s\n' "$LINENO" "$status" "$BASH_COMMAND"
    systemctl --failed --no-pager || true
    exit "$status"
}
trap on_error ERR
[[ $EUID == 0 ]] || { echo 'Run this guest self-test as root.' >&2; exit 1; }
[[ $(cat /proc/1/comm) == systemd ]] || { echo 'PID 1 is not systemd' >&2; exit 1; }

kernel_release="$(uname -r)"
[[ "$kernel_release" == 6.18.0-qemu ]] || { echo "Unexpected kernel: $kernel_release" >&2; exit 1; }
[[ -x /usr/sbin/sshd ]] || { echo 'Upstream image does not provide openssh-server.' >&2; exit 1; }
command -v cloud-init >/dev/null || { echo 'Upstream image does not provide cloud-init.' >&2; exit 1; }
sshd -t
systemctl is-active --quiet ssh.service || { systemctl status ssh.service --no-pager; exit 1; }
sshd_effective="$(sshd -T)"
grep -qx 'passwordauthentication yes' <<<"$sshd_effective" || { echo 'SSH password authentication is not enabled.' >&2; exit 1; }
grep -qx 'permitrootlogin yes' <<<"$sshd_effective" || { echo 'Root SSH policy is not configurable as requested.' >&2; exit 1; }

# This is an explicit accounting proxy, not a universal definition of all
# kernel-resident bytes: include slab, page tables, per-CPU data, kernel stacks
# and vmalloc allocations reported by this kernel's /proc/meminfo.
kernel_memory_kib="$(awk '
    /^(Slab|KernelStack|PageTables|SecPageTables|Percpu|VmallocUsed):/ { total += $2 }
    END { print total + 0 }
' /proc/meminfo)"
mem_available_kib="$(awk '$1 == "MemAvailable:" { print $2 }' /proc/meminfo)"
mem_total_kib="$(awk '$1 == "MemTotal:" { print $2 }' /proc/meminfo)"
[[ "$kernel_memory_kib" =~ ^[0-9]+$ && "$mem_available_kib" =~ ^[0-9]+$ && "$mem_total_kib" =~ ^[0-9]+$ ]]
(( kernel_memory_kib <= 102400 )) || {
    echo "Kernel-memory proxy ${kernel_memory_kib} KiB exceeds the 100 MiB ceiling." >&2
    exit 1
}

modinfo ax88796b_rust >/dev/null || { echo 'The optional Rust PHY driver is missing.' >&2; exit 1; }
ip -4 route show default | grep -q '^default '
getent ahostsv4 deb.debian.org >/dev/null
systemctl --failed --no-pager || true
systemd-analyze time || true
awk '/VmRSS|VmSize/ {print "PID1_" $0}' /proc/1/status
printf 'MINHNEKO_KERNEL_MEMORY_PROXY_KIB=%s\n' "$kernel_memory_kib"
printf 'MINHNEKO_GUEST_MEMTOTAL_KIB=%s\n' "$mem_total_kib"
printf 'MINHNEKO_GUEST_MEMAVAILABLE_KIB=%s\n' "$mem_available_kib"
printf 'MINHNEKO_RUST_DRIVER_OK=ax88796b_rust.ko\n'
printf 'MINHNEKO_SSH_OK=password-auth,root-policy,ssh-service\n'
printf 'MINHNEKO_CLOUD_INIT_OK=%s\n' "$(cloud-init --version 2>/dev/null | head -n 1)"
printf 'MINHNEKO_MACHINE_ID=%s\n' "$(cat /etc/machine-id)"
printf 'MINHNEKO_ARCH=%s\n' "$(uname -m)"
printf 'MINHNEKO_BOOT_OK=%s\n' "$kernel_release"
