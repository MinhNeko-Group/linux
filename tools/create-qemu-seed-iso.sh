#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build a per-instance cloud-init NoCloud seed ISO for a QEMU guest.
set -euo pipefail

usage() {
    echo "Usage: $0 OUTPUT.iso USER-DATA META-DATA [NETWORK-CONFIG]" >&2
    exit 2
}
[[ $# == 3 || $# == 4 ]] || usage
output_arg=$1
user_data=$2
meta_data=$3
network_config=${4:-}

for input in "$user_data" "$meta_data"; do
    [[ -f $input && -r $input ]] || { echo "Input file is missing or unreadable: $input" >&2; exit 1; }
done
if [[ -n $network_config ]]; then
    [[ -f $network_config && -r $network_config ]] || { echo "Input file is missing or unreadable: $network_config" >&2; exit 1; }
fi
command -v genisoimage >/dev/null || {
    echo 'Missing genisoimage; install genisoimage (included by common cloud-image-utils packages).' >&2
    exit 1
}

out_dir=$(dirname -- "$output_arg")
mkdir -p -- "$out_dir"
out_dir=$(cd -- "$out_dir" && pwd)
output="$out_dir/$(basename -- "$output_arg")"
[[ $output == *.iso ]] || { echo 'Output filename must end in .iso.' >&2; exit 2; }
[[ ! -e $output ]] || { echo "Refusing to overwrite existing file: $output" >&2; exit 1; }

umask 077
tmpdir=$(mktemp -d "$out_dir/.qemu-seed.XXXXXX")
trap 'rm -rf -- "$tmpdir"' EXIT
cp -- "$user_data" "$tmpdir/user-data"
cp -- "$meta_data" "$tmpdir/meta-data"
files=(user-data meta-data)
if [[ -n $network_config ]]; then
    cp -- "$network_config" "$tmpdir/network-config"
    files+=(network-config)
fi
(
    cd -- "$tmpdir"
    genisoimage -quiet -output seed.iso -volid CIDATA -joliet -rock "${files[@]}"
)
mv -- "$tmpdir/seed.iso" "$output"
chmod 0600 "$output"
printf 'Created NoCloud seed ISO: %s\n' "$output"
printf 'Volume label: CIDATA; included files: %s\n' "${files[*]}"
