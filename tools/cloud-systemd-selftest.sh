#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Run on a disposable cloud-init/QEMU test overlay, not on the builder host.
set -euo pipefail
trap 'status=$?; printf "MINHNEKO_SELFTEST_FAIL=line:%s status:%s command:%s\n" "$LINENO" "$status" "$BASH_COMMAND"; systemctl --failed --no-pager || true; exit "$status"' ERR
[[ $EUID == 0 ]] || { echo 'Run this guest self-test as root.' >&2; exit 1; }
[[ $(cat /proc/1/comm) == systemd ]] || { echo 'PID 1 is not systemd' >&2; exit 1; }
version="$(dpkg-query -W -f='${Version}' systemd)"
[[ $version == *+minhneko1* ]] || { echo "Expected rebuilt systemd package, got: $version" >&2; exit 1; }
systemctl --version
grep -qx 'CONFIG_SQUASHFS_XZ=y' "/boot/config-$(uname -r)"
if [[ -d /var/lib/snapd/snaps ]]; then
    snap_file="$(find /var/lib/snapd/snaps -maxdepth 1 -type f -name '*.snap' -print -quit)"
    if [[ -n $snap_file ]]; then
        snap_mount="$(mktemp -d)"
        timeout 30 mount -t squashfs -o ro,loop "$snap_file" "$snap_mount"
        umount "$snap_mount"
        rmdir "$snap_mount"
    fi
fi
systemctl daemon-reload
# Ubuntu may use SSH socket activation; start the service on the test overlay.
systemctl start ssh.service
for unit in ssh.service systemd-udevd.service systemd-journald.service; do
    systemctl is-active --quiet "$unit" || { systemctl status "$unit" --no-pager; exit 1; }
done
udevadm settle --timeout=30
systemd-run --unit=minhneko-smoke.service --property=Type=oneshot --property=RemainAfterExit=yes /bin/true
for attempt in {1..10}; do
    systemctl is-active --quiet minhneko-smoke.service && break
    sleep 1
done
systemctl is-active --quiet minhneko-smoke.service
systemctl restart minhneko-smoke.service
systemctl is-active --quiet minhneko-smoke.service
systemctl stop minhneko-smoke.service
if systemctl is-active --quiet minhneko-smoke.service; then
    echo 'systemctl stop did not stop the transient test service' >&2
    exit 1
fi
# These are integration checks in QEMU's DHCP/DNS environment, not in chroot.
ip -4 route show default | grep -q '^default '
getent ahostsv4 deb.debian.org >/dev/null
[[ -f /etc/systemd/journald.conf.d/60-minhneko-cloud.conf ]]
grep -qx 'RuntimeMaxUse=32M' /etc/systemd/journald.conf.d/60-minhneko-cloud.conf
printf '\n=== Runtime observations, not a performance improvement claim ===\n'
systemd-analyze time || true
systemd-analyze critical-chain || true
awk '/VmRSS|VmSize/ {print "PID1_" $0}' /proc/1/status
systemctl --failed --no-pager || true
printf '\nMINHNEKO_SYSTEMD_OK=%s\n' "$version"
printf 'MINHNEKO_SERVICES_OK=systemctl,udev,journald,ssh,dhcp,dns,cloud-init\n'
printf 'MINHNEKO_SQUASHFS_XZ_OK=1\n'
printf 'MINHNEKO_MACHINE_ID=%s\n' "$(cat /etc/machine-id)"
printf 'MINHNEKO_ARCH=%s\n' "$(uname -m)"
printf 'MINHNEKO_BOOT_OK=%s\n' "$(uname -r)"
