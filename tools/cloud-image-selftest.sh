#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Read-only checks on a disposable overlay; do not alter image SSH/config/key state.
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
[[ "$kernel_release" == 7.3.0-qemu ]] || { echo "Unexpected kernel: $kernel_release" >&2; exit 1; }
[[ -x /usr/sbin/sshd ]] || { echo 'Upstream image does not provide openssh-server.' >&2; exit 1; }
command -v cloud-init >/dev/null || { echo 'Upstream image does not provide cloud-init.' >&2; exit 1; }
# Accounting proxy, not a universal definition of all kernel-resident bytes.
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
[[ -c /dev/net/tun ]] || { echo '/dev/net/tun is missing; CONFIG_TUN did not initialize.' >&2; exit 1; }
ip tuntap add dev minhneko-tun-test mode tun
ip link show dev minhneko-tun-test >/dev/null
ip tuntap del dev minhneko-tun-test mode tun
ip tuntap add dev minhneko-tap-test mode tap
ip link show dev minhneko-tap-test >/dev/null
ip tuntap del dev minhneko-tap-test mode tap
ip -4 route show default | grep -q '^default '
getent ahostsv4 deb.debian.org >/dev/null
systemctl --failed --no-pager || true
systemd-analyze time || true
awk '/VmRSS|VmSize/ {print "PID1_" $0}' /proc/1/status
printf 'MINHNEKO_KERNEL_MEMORY_PROXY_KIB=%s\n' "$kernel_memory_kib"
printf 'MINHNEKO_GUEST_MEMTOTAL_KIB=%s\n' "$mem_total_kib"
printf 'MINHNEKO_GUEST_MEMAVAILABLE_KIB=%s\n' "$mem_available_kib"
printf 'MINHNEKO_RUST_DRIVER_OK=ax88796b_rust.ko\n'
printf 'MINHNEKO_TUN_OK=tun,tap\n'
printf 'MINHNEKO_SSH_OK=upstream-openssh-server\n'
printf 'MINHNEKO_CLOUD_INIT_OK=%s\n' "$(cloud-init --version 2>/dev/null | head -n 1)"
printf 'MINHNEKO_ARCH=%s\n' "$(uname -m)"
printf 'MINHNEKO_BOOT_OK=%s\n' "$kernel_release"
