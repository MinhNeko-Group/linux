#!/bin/bash
# Run ONCE as root in a native amd64 Debian 12/13 or Ubuntu 22.04/24.04
# virt-customize guest. This is a distribution-source rebuild, not an upstream
# upgrade or a bespoke bug fix. No services/features/configuration are trimmed.
# Publish the complete evidence/sources directory alongside the image release.
# Packaging references checked when writing this script:
# https://sources.debian.org/data/main/s/systemd/252.39-1%7Edeb12u2/debian/rules
# https://git.launchpad.net/ubuntu/+source/systemd/plain/debian/rules?h=ubuntu/jammy
# https://git.launchpad.net/ubuntu/+source/systemd/plain/debian/rules?h=ubuntu/noble
# https://mesonbuild.com/Commands.html
# https://manpages.debian.org/bookworm/dpkg-dev/dpkg-buildflags.1.en.html
set -Eeuo pipefail
export LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive
umask 022

fail() { echo "ERROR: $*" >&2; exit 1; }
[[ $(id -u) == 0 ]] || fail 'Run as root inside the guest.'
[[ $(dpkg --print-architecture) == amd64 && $(uname -m) == x86_64 ]] || fail 'Native AMD64 is required.'
# shellcheck disable=SC1091
. /etc/os-release
case "$ID:$VERSION_ID" in
    debian:12|debian:13|ubuntu:22.04|ubuntu:24.04) ;;
    *) fail "Unsupported distribution: $ID:$VERSION_ID" ;;
esac
for cmd in python3 apt-get apt-cache apt-mark dpkg-query runuser useradd userdel timeout flock; do
    command -v "$cmd" >/dev/null || fail "Missing prerequisite: $cmd"
done
mkdir -p /run/lock
exec 9>/run/lock/minhneko-systemd-build.lock
flock -n 9 || fail 'Another rebuild is running.'
[[ -z $(dpkg --audit) ]] || fail 'The guest package database is not fully configured.'
EVIDENCE=/var/lib/minhneko-systemd-build
[[ ! -e $EVIDENCE ]] || fail "$EVIDENCE already exists; use a clean image, not an in-place rerun."
mkdir -p "$EVIDENCE/sources"
exec > >(tee -a "$EVIDENCE/rebuild.log") 2>&1
WORK=$(mktemp -d /var/tmp/minhneko-systemd.XXXXXX)
BUILDER="mnksystemd$$"
USER_CREATED=0
POLICY_SAVED=0
POLICY_INSTALLED=0
SOURCES_CREATED=0
CLEANUP_FAILED=0
# A shared 45-minute budget for dependency/download/build/test/install work.
# Safety cleanup can take another nine minutes and must not be killed midway
# by a shorter parent timeout. Allow at least 55 minutes for virt-customize.
DEADLINE=$(( $(date +%s) + 2700 ))
APT=(apt-get -y --no-install-recommends -o Acquire::Retries=2
     -o Acquire::http::Timeout=60 -o Acquire::https::Timeout=60
     -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
limited() {
    local remaining=$(( DEADLINE - $(date +%s) ))
    (( remaining > 0 )) || fail 'The 45-minute work budget expired.'
    timeout --signal=TERM --kill-after=30s "${remaining}s" "$@"
}
installed() {
    dpkg-query -W -f='${db:Status-Abbrev}\t${binary:Package}\t${Version}\t${source:Package}\t${Architecture}\t${Section}\n' |
        awk -F '\t' '$1 ~ /^ii/ {print $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6}' | sort
}
installed > "$EVIDENCE/packages-before.tsv"
cut -f1 "$EVIDENCE/packages-before.tsv" > "$EVIDENCE/baseline-packages.txt"
apt-mark showmanual | sort > "$EVIDENCE/manual-before.txt"
apt-mark showauto | sort > "$EVIDENCE/auto-before.txt"
cp /etc/os-release "$EVIDENCE/os-release"
cp -- "$0" "$EVIDENCE/rebuild-script.sh"
printf '%s\n' "Distribution: $ID $VERSION_ID" "Architecture: amd64" \
    "Started UTC: $(date -u +%FT%TZ)" 'Status: running' \
    'Packaging/features: original distribution defaults; only changelog version changed.' \
    'No bespoke bug fixes or measured boot/RAM improvement are claimed.' \
    > "$EVIDENCE/manifest.txt"

# Protect ALL baseline packages (including originally automatic ones) while
# finding newly-added leaf build dependencies. Never execute autoremove.
# First simulate autoremove with the protected baseline, then explicitly purge
# only its newly-added candidates, and validate the second resolver plan too.
cleanup_packages() {
    installed > "$EVIDENCE/packages-before-cleanup.tsv" || return 1
    cut -f1 "$EVIDENCE/packages-before-cleanup.tsv" > "$WORK/current-packages"
    comm -13 "$EVIDENCE/baseline-packages.txt" "$WORK/current-packages" > "$EVIDENCE/new-packages.txt"
    xargs -r -a "$EVIDENCE/baseline-packages.txt" apt-mark manual >/dev/null || return 1
    xargs -r -a "$EVIDENCE/new-packages.txt" apt-mark auto >/dev/null || return 1
    timeout --kill-after=30s 120s apt-get -s autoremove > "$EVIDENCE/cleanup-autoremove-plan.txt" || return 1
    python3 - "$EVIDENCE" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
new = set((p / 'new-packages.txt').read_text().splitlines())
base = set((p / 'baseline-packages.txt').read_text().splitlines())
# APT may omit :amd64 for native-architecture package names.
def key(s): return s.split(':', 1)[0]
new_names, base_names = {key(x) for x in new}, {key(x) for x in base}
remove = []
for line in (p / 'cleanup-autoremove-plan.txt').read_text().splitlines():
    m = re.match(r'^(?:Remv|Purg) (\S+)', line)
    if m:
        name = m[1]
        if key(name) in base_names or key(name) not in new_names:
            raise SystemExit('Refusing cleanup that could remove a baseline package: ' + name)
        remove.append(name)
(p / 'purge-build-packages.txt').write_text(''.join(x + '\n' for x in sorted(set(remove))))
PY
    [[ $? == 0 ]] || return 1
    local -a purge=()
    mapfile -t purge < "$EVIDENCE/purge-build-packages.txt"
    if (( ${#purge[@]} )); then
        timeout --kill-after=30s 120s apt-get -s purge "${purge[@]}" > "$EVIDENCE/cleanup-purge-plan.txt" || return 1
        python3 - "$EVIDENCE" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
allowed = {x.split(':', 1)[0] for x in (p / 'purge-build-packages.txt').read_text().splitlines()}
for line in (p / 'cleanup-purge-plan.txt').read_text().splitlines():
    m = re.match(r'^(?:Remv|Purg) (\S+)', line)
    if m and m[1].split(':', 1)[0] not in allowed:
        raise SystemExit('Refusing expanded purge transaction: ' + m[1])
    if line.startswith('Inst '):
        raise SystemExit('Refusing cleanup that installs/upgrades packages: ' + line)
PY
        [[ $? == 0 ]] || return 1
        timeout --signal=TERM --kill-after=30s 300s "${APT[@]}" \
            -o APT::Get::AutomaticRemove=false purge "${purge[@]}" || return 1
    fi
}
cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    set +e
    echo 'Restoring package marks and temporary build environment.'
    cleanup_packages || CLEANUP_FAILED=1
    xargs -r -a "$EVIDENCE/auto-before.txt" apt-mark auto >/dev/null || CLEANUP_FAILED=1
    xargs -r -a "$EVIDENCE/manual-before.txt" apt-mark manual >/dev/null || CLEANUP_FAILED=1
    if (( POLICY_INSTALLED )); then rm -f /usr/sbin/policy-rc.d; fi
    if (( POLICY_SAVED )); then mv "$WORK/policy-rc.d" /usr/sbin/policy-rc.d || CLEANUP_FAILED=1; fi
    if (( SOURCES_CREATED )); then
        rm -f /etc/apt/sources.list.d/minhneko-systemd-build.list /etc/apt/sources.list.d/minhneko-systemd-build.sources
    fi
    if (( USER_CREATED )); then
        userdel "$BUILDER" || CLEANUP_FAILED=1
        if getent group "$BUILDER" >/dev/null; then groupdel "$BUILDER" || CLEANUP_FAILED=1; fi
    fi
    installed > "$EVIDENCE/packages-after.tsv" || CLEANUP_FAILED=1
    # A successful cleanup may retain newly added *runtime-required* libraries.
    python3 - "$EVIDENCE" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
before = set((p / 'baseline-packages.txt').read_text().splitlines())
after = {x.split('\t')[0] for x in (p / 'packages-after.tsv').read_text().splitlines()}
missing = before - after
if missing:
    raise SystemExit('Baseline packages unexpectedly absent: ' + ', '.join(sorted(missing)))
(p / 'retained-new-packages.txt').write_text(''.join(x + '\n' for x in sorted(after - before)))
PY
    [[ $? == 0 ]] || CLEANUP_FAILED=1
    (( CLEANUP_FAILED == 0 )) || { echo 'ERROR: Cleanup incomplete; inspect evidence and discard this image.'; rc=1; }
    printf '%s\n' "Finished UTC: $(date -u +%FT%TZ)" "Exit status: $rc" \
        "Cleanup complete: $(( 1 - CLEANUP_FAILED ))" >> "$EVIDENCE/manifest.txt"
    if (( rc == 0 )); then echo 'Status: success' >> "$EVIDENCE/manifest.txt"; else echo 'Status: failed' >> "$EVIDENCE/manifest.txt"; fi
    # Source archives and logs remain under EVIDENCE; build tree/binaries do not.
    rm -rf -- "$WORK"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

[[ $(df -Pk /var/tmp | awk 'END {print $4}') -ge 6291456 ]] || fail 'At least 6 GiB free build space is required.'
limited "${APT[@]}" check
# Enable source entries by adding temporary mirrors, never rewriting the user's
# originals. Preserve deb822 URI/suite/components/options/inline Signed-By keys.
for file in /etc/apt/sources.list.d/minhneko-systemd-build.{list,sources}; do
    [[ ! -e $file ]] || fail "Reserved temporary apt source already exists: $file"
done
SOURCES_CREATED=1
python3 - "$EVIDENCE" <<'PY'
import pathlib, re, sys
root = pathlib.Path('/etc/apt')
files = [root / 'sources.list'] + sorted((root / 'sources.list.d').glob('*.list')) + sorted((root / 'sources.list.d').glob('*.sources'))
lines, stanzas = [], []
for path in files:
    if not path.exists() or path.name.startswith('minhneko-systemd-build.'):
        continue
    text = path.read_text()
    if path.suffix != '.sources':
        for line in text.splitlines():
            if re.match(r'^\s*deb\s+', line):
                lines.append(re.sub(r'^(\s*)deb(\s+)', r'\1deb-src\2', line))
    else:
        for block in re.split(r'\n\s*\n', text):
            enabled = re.search(r'^Enabled:\s*(\S+)', block, re.M | re.I)
            if enabled and enabled[1].lower() == 'no':
                continue
            # Fields may have continuation lines. Preserve everything except
            # Types, including multi-line embedded signing keys.
            types = re.search(r'^Types:[^\n]*(?:\n[ \t]+[^\n]*)*', block, re.M | re.I)
            if not types:
                continue
            values = types[0].split(':', 1)[1].split()
            if 'deb' in values and 'deb-src' not in values:
                stanzas.append(block[:types.start()] + 'Types: deb-src' + block[types.end():])
if lines:
    (root / 'sources.list.d/minhneko-systemd-build.list').write_text('\n'.join(dict.fromkeys(lines)) + '\n')
if stanzas:
    (root / 'sources.list.d/minhneko-systemd-build.sources').write_text('\n\n'.join(dict.fromkeys(stanzas)) + '\n')
evidence = pathlib.Path(sys.argv[1])
(evidence / 'enabled-source-entries.txt').write_text('\n'.join(lines) + '\n\n' + '\n\n'.join(stanzas) + '\n')
PY
limited "${APT[@]}" -o APT::Update::Error-Mode=any update
apt-cache policy systemd > "$EVIDENCE/apt-policy-systemd.txt"
CANDIDATE=$(awk '/Candidate:/ {print $2; exit}' "$EVIDENCE/apt-policy-systemd.txt")
[[ -n $CANDIDATE && $CANDIDATE != '(none)' && $CANDIDATE != *+minhneko* ]] || fail 'No unmodified distribution systemd candidate is available.'
dpkg --compare-versions "$CANDIDATE" ge "$(dpkg-query -W -f='${Version}' systemd)" || fail 'Candidate would downgrade the installed systemd; check apt sources/pins.'
apt-cache show "systemd=$CANDIDATE" > "$EVIDENCE/candidate-control.txt"
SOURCE_VERSION=$(python3 - "$EVIDENCE/candidate-control.txt" "$CANDIDATE" <<'PY'
import pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text()
for stanza in text.split('\n\n'):
    fields = dict(re.findall(r'^(\S+): (.*)$', stanza, re.M))
    if fields.get('Version') == sys.argv[2] and fields.get('Architecture') == 'amd64':
        source = fields.get('Source', 'systemd')
        m = re.fullmatch(r'systemd(?: \(([^)]+)\))?', source)
        if not m:
            raise SystemExit('Candidate does not come from the systemd source package.')
        print(m[1] or sys.argv[2])
        break
else:
    raise SystemExit('No native candidate metadata found.')
PY
)
LOCAL_VERSION="${SOURCE_VERSION}+minhneko1"
printf '%s\n' "Distribution binary candidate: $CANDIDATE" "Original source version: $SOURCE_VERSION" \
    "Rebuilt source/binary version: $LOCAL_VERSION" >> "$EVIDENCE/manifest.txt"
python3 - "$EVIDENCE" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1]); targets = []
for line in (p / 'packages-before.tsv').read_text().splitlines():
    name, version, source, arch, section = line.split('\t')
    if source != 'systemd':
        continue
    if arch not in ('amd64', 'all'):
        raise SystemExit('Foreign-architecture systemd package cannot be rebuilt: ' + name)
    # Noble's official Server cloud base includes systemd-dev metadata. Preserve
    # and rebuild that already-installed all-architecture package, not new -devs.
    preinstalled_metadata = name.split(':', 1)[0] == 'systemd-dev'
    if not preinstalled_metadata and (re.search(r'-(dev|dbg|dbgsym|doc|tests?|udeb)(?::|$)', name) or section.split('/')[-1] in ('debug', 'doc', 'devel', 'libdevel')):
        raise SystemExit('Use a runtime-only base image; preinstalled non-runtime systemd package: ' + name)
    targets.append(name)
if 'systemd' not in {x.split(':', 1)[0] for x in targets}:
    raise SystemExit('systemd must already be installed.')
(p / 'runtime-targets.txt').write_text(''.join(x + '\n' for x in targets))
PY
apt-mark showhold > "$EVIDENCE/holds-before.txt"
[[ -z $(comm -12 <(sort "$EVIDENCE/runtime-targets.txt") <(sort "$EVIDENCE/holds-before.txt")) ]] || fail 'A runtime systemd package is held.'
# Suppress service starts/restarts in the appliance. Restore even on failure.
if [[ -e /usr/sbin/policy-rc.d || -L /usr/sbin/policy-rc.d ]]; then
    mv /usr/sbin/policy-rc.d "$WORK/policy-rc.d"
    POLICY_SAVED=1
fi
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
chmod 755 /usr/sbin/policy-rc.d
POLICY_INSTALLED=1
# Do not use nocheck/nodoc/noinsttest build *profiles*: they can omit packages,
# test binaries or build dependencies. All distro Build-Depends are resolved.
limited "${APT[@]}" --no-remove install build-essential devscripts dpkg-dev fakeroot meson ninja-build
limited "${APT[@]}" --no-remove build-dep "systemd=$SOURCE_VERSION"
useradd --system --user-group --no-create-home --home-dir "$WORK/home" --shell /usr/sbin/nologin "$BUILDER"
USER_CREATED=1
mkdir "$WORK/home" "$WORK/build"
chmod 755 "$WORK"
chown -R "$BUILDER:$BUILDER" "$WORK/home" "$WORK/build"
# Clear inherited build overrides; use dpkg's distro hardening/default flags.
BUILD_ENV=(env -i "PATH=/usr/sbin:/usr/bin:/sbin:/bin" "HOME=$WORK/home" "LC_ALL=C.UTF-8"
    'DEB_BUILD_OPTIONS=parallel=2 nocheck' 'DEB_BUILD_PROFILES='
    'DEB_CFLAGS_APPEND=-O2 -march=x86-64 -mtune=generic'
    'DEB_CXXFLAGS_APPEND=-O2 -march=x86-64 -mtune=generic')
as_builder() {
    runuser -u "$BUILDER" -- "${BUILD_ENV[@]}" bash -c 'cd "$1"; shift; exec "$@"' bash "$BUILD_DIR" "$@"
}
BUILD_DIR="$WORK/build"
# Functions cannot be invoked by timeout directly; wrap runuser explicitly.
build_run() {
    limited runuser -u "$BUILDER" -- "${BUILD_ENV[@]}" bash -c 'cd "$1"; shift; exec "$@"' bash "$BUILD_DIR" "$@"
}
build_run apt-get --print-uris source "systemd=$SOURCE_VERSION" > "$EVIDENCE/source-uris.txt"
build_run apt-get -o Acquire::Retries=2 -o Acquire::http::Timeout=60 -o Acquire::https::Timeout=60 source "systemd=$SOURCE_VERSION"
mapfile -t trees < <(find "$WORK/build" -mindepth 2 -maxdepth 2 -path '*/debian' -type d -printf '%h\n')
(( ${#trees[@]} == 1 )) || fail 'Expected exactly one extracted systemd source tree.'
BUILD_DIR=${trees[0]}
[[ $(as_builder dpkg-parsechangelog -SVersion) == "$SOURCE_VERSION" ]] || fail 'Downloaded source version mismatch.'
# Keep the original signed .dsc and all downloaded source components, including
# any multiple orig tarballs; apt enforces repository metadata authentication.
find "$WORK/build" -maxdepth 1 -type f ! -name '*.deb' -exec cp -p -t "$EVIDENCE/sources" {} +
cp "$BUILD_DIR/debian/changelog" "$EVIDENCE/changelog-original"
cp "$BUILD_DIR/debian/rules" "$EVIDENCE/distribution-rules"
cp "$BUILD_DIR/debian/control" "$EVIDENCE/distribution-control"
cp "$BUILD_DIR/debian/copyright" "$EVIDENCE/source-copyright"
# Preserve distro LTO if enabled, but cap GCC LTO workers to match the two-job
# build. This avoids -flto=auto using every appliance-visible host CPU.
if grep -Eq 'b_lto=true|optimize=\+lto' "$BUILD_DIR/debian/rules"; then
    BUILD_ENV+=( 'DEB_CFLAGS_APPEND=-O2 -march=x86-64 -mtune=generic -flto=2'
        'DEB_CXXFLAGS_APPEND=-O2 -march=x86-64 -mtune=generic -flto=2' 'DEB_LDFLAGS_APPEND=-flto=2' )
fi
printf '%s\n' "${BUILD_ENV[@]}" > "$EVIDENCE/build-environment.txt"
gcc --version > "$EVIDENCE/compiler.txt"
as_builder dpkg-buildflags --export=sh > "$EVIDENCE/dpkg-buildflags.txt"
# dch changes only the Debian revision, with no unsafe new upstream version.
build_run env DEBFULLNAME='Minhneko image build' DEBEMAIL='build@minhneko.invalid' \
    dch --newversion "$LOCAL_VERSION" --distribution "${VERSION_CODENAME:-unstable}" --force-distribution \
    'Rebuild current distribution source with generic x86-64 -O2; no bespoke fixes or feature changes.'
diff -u --label debian/changelog.original --label debian/changelog \
    "$EVIDENCE/changelog-original" "$BUILD_DIR/debian/changelog" > "$EVIDENCE/local-changelog.patch" || [[ $? == 1 ]]
# Archive the changed source BEFORE binary build generates temporary files.
build_run dpkg-source -b .
find "$WORK/build" -maxdepth 1 -type f ! -name '*.deb' -exec cp -p -t "$EVIDENCE/sources" {} +
cp "$EVIDENCE/rebuild-script.sh" "$EVIDENCE/build-environment.txt" "$EVIDENCE/dpkg-buildflags.txt" \
    "$EVIDENCE/compiler.txt" "$EVIDENCE/source-uris.txt" "$EVIDENCE/sources/"
cat > "$EVIDENCE/sources/README.build" <<'EOF'
This directory is the complete source-release artifact for the local rebuild.
It includes the original distribution source components and .dsc, plus the
new local-version .dsc/debian archive, build-control script and compiler flags.
No code fix or feature-removal patch was added: the changelog alone changed.
Extract the +minhneko1 source .dsc with dpkg-source -x, install the distribution
Build-Depends, and build unprivileged with dpkg-buildpackage -b -us -uc -j2,
using the DEB_* environment assignments recorded in build-environment.txt.
Do not append the local suffix again to this already-versioned source.
The full guest orchestration script requires a fresh image and downloads the
original distribution version itself; it is included as compilation evidence.
The release must additionally gate on genuine BIOS/UEFI QEMU integration tests.
EOF
(cd "$EVIDENCE/sources"; sha256sum -- * > ../source-sha256sums.txt)
cp "$EVIDENCE/source-sha256sums.txt" "$EVIDENCE/sources/SHA256SUMS"
printf '%s\n' 'Local source patch: changelog only; distributor patches retained in source archive.' \
    'Source redistribution: publish sources/ with the release, not just a source-version URL.' \
    'Updates: no holds/pins are added. A +minhneko1 suffix can sort above the SAME distro revision;' \
    'later distro revisions normally supersede it. Rebuild promptly on security updates and verify apt policy.' \
    >> "$EVIDENCE/manifest.txt"
build_run dpkg-buildpackage -b -us -uc -j2
find "$WORK/build" -maxdepth 1 -type f \( -name '*.buildinfo' -o -name '*.changes' \) -exec cp -p -t "$EVIDENCE" {} +

# Run a deliberately bounded, environment-independent UNIT subset, unprivileged
# and without fakeroot, against the actual distro package build tree. Full
# dh_auto_test is skipped with nocheck because PID1/cgroups/namespaces/devices in
# a libguestfs appliance are NOT representative of the finished cloud guest.
TEST_DIR=""
for candidate in "$BUILD_DIR/build-deb" "$BUILD_DIR/obj-x86_64-linux-gnu"; do
    if [[ -f $candidate/meson-info/intro-tests.json ]]; then TEST_DIR=$candidate; break; fi
done
[[ -n $TEST_DIR ]] || fail 'No package Meson test metadata found; unit tests cannot be verified.'
cp -a "$TEST_DIR/meson-info" "$EVIDENCE/meson-info"
# compile_commands records the actual packaging-generated compiler flags,
# including maintainer hardening overrides not visible in dpkg-buildflags alone.
cp "$TEST_DIR/compile_commands.json" "$EVIDENCE/compile_commands.json"
python3 - "$TEST_DIR/meson-info/intro-tests.json" "$EVIDENCE" <<'PY'
import json, pathlib, sys
items = json.loads(pathlib.Path(sys.argv[1]).read_text()); p = pathlib.Path(sys.argv[2])
# Pure data-structure/string/parser tests: no manager, devices, host networking,
# mounts, privileged namespaces or live cgroup assumptions.
allow = {'test-hashmap', 'test-set', 'test-ordered-set', 'test-list', 'test-prioq',
         'test-bitmap', 'test-unaligned', 'test-string-util', 'test-strv', 'test-utf8',
         'test-escape', 'test-extract-word', 'test-hexdecoct', 'test-alloc-util',
         'test-siphash24', 'test-env-util', 'test-dns-domain', 'test-in-addr-util'}
names = {x['name'] for x in items}; chosen = sorted(names & allow)
if not {'test-string-util', 'test-strv', 'test-hashmap'} <= set(chosen):
    raise SystemExit('Required core unit tests are unavailable in distro packaging.')
(p / 'unit-tests-selected.txt').write_text(''.join(x + '\n' for x in chosen))
(p / 'unit-tests-skipped.txt').write_text(''.join(x + '\n' for x in sorted(names - set(chosen))))
(p / 'test-limitations.txt').write_text(
    'The package dh_auto_test/full Meson suite was skipped via DEB_BUILD_OPTIONS=nocheck.\n'
    'Only unit-tests-selected.txt ran, as the dedicated unprivileged build user, without fakeroot.\n'
    'unit-tests-skipped.txt lists every other registered package Meson test.\n'
    'No integration/autopkgtests were run: libguestfs chroot has appliance PID1 and restricted kernel interfaces.\n'
    'SKIP results are not passes; retain Meson JSON/text logs for exact per-test outcomes.\n'
    'Release gate: boot QEMU BIOS and UEFI with the custom kernel; check systemd PID1/version,\n'
    'systemctl transient oneshot/start/stop, udev, journald, SSH, cloud-init, DHCP route/DNS, and boot/RAM metrics.\n')
PY
mapfile -t unit_tests < "$EVIDENCE/unit-tests-selected.txt"
set +e
build_run meson test -C "$TEST_DIR" --no-rebuild --print-errorlogs --num-processes 2 "${unit_tests[@]}"
TEST_RC=$?
set -e
cp -a "$TEST_DIR/meson-logs" "$EVIDENCE/meson-logs"
(( TEST_RC == 0 )) || fail "Selected unit tests failed (exit $TEST_RC); refusing installation."
# Require real successful core tests, not an all-SKIP success return from Meson.
python3 - "$EVIDENCE/meson-logs/testlog.json" <<'PY'
import json, pathlib, sys
results = [json.loads(s) for s in pathlib.Path(sys.argv[1]).read_text().splitlines() if s.strip()]
# Meson versions differ in whether the log name includes project/suite prefixes.
passed = {r['name'].rsplit(' / ', 1)[-1].rsplit(':', 1)[-1] for r in results if r.get('result') == 'OK'}
if not {'test-string-util', 'test-strv', 'test-hashmap'} <= passed:
    raise SystemExit('Required core unit tests did not actually pass.')
PY
printf '%s\n' 'Unit tests: selected unprivileged subset passed; full suite/integration explicitly not certified.' >> "$EVIDENCE/manifest.txt"

# Index every generated binary, but install ONLY the baseline runtime subset.
# No -dev/-dbg/-dbgsym/-tests/-doc packages or blanket *.deb installation.
python3 - "$WORK/build" "$EVIDENCE" "$LOCAL_VERSION" <<'PY'
import pathlib, subprocess, sys
root, p, version = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
needed = set((p / 'runtime-targets.txt').read_text().splitlines()); selected = {}; rows = []
for deb in sorted(root.glob('*.deb')):
    data = subprocess.check_output(['dpkg-deb', '-f', str(deb), 'Package', 'Version', 'Architecture', 'Source'], text=True)
    fields = dict(line.split(': ', 1) for line in data.splitlines() if ': ' in line)
    name, arch = fields['Package'], fields['Architecture']
    rows.append('\t'.join((name, fields['Version'], arch, str(deb))))
    matches = [n for n in needed if n.split(':', 1)[0] == name]
    for identity in matches:
        if fields['Version'] != version or arch not in ('amd64', 'all') or fields.get('Source', 'systemd').split()[0] != 'systemd':
            raise SystemExit('Unexpected rebuilt binary metadata: ' + str(deb))
        if identity in selected:
            raise SystemExit('Duplicate rebuilt runtime binary: ' + identity)
        selected[identity] = str(deb)
if needed != set(selected):
    raise SystemExit('Missing rebuilt runtime packages: ' + ', '.join(sorted(needed - set(selected))))
(p / 'built-binaries.tsv').write_text('\n'.join(rows) + '\n')
(p / 'install-debs.txt').write_text(''.join(selected[n] + '\n' for n in sorted(selected)))
PY
mapfile -t runtime_debs < "$EVIDENCE/install-debs.txt"
sha256sum -- "${runtime_debs[@]}" | sed "s|$WORK/build/||" > "$EVIDENCE/package-sha256sums.txt"
# Build-Depends can add official libudev-dev/libsystemd-dev packages with exact
# old-runtime version dependencies. Remove unused NEW build deps before replacing
# runtime libraries; baseline packages remain protected and .deb files stay in WORK.
cleanup_packages || fail 'Unable to remove temporary build dependencies before runtime replacement.'
limited "${APT[@]}" --no-remove -s install "${runtime_debs[@]}" > "$EVIDENCE/runtime-install-plan.txt"
python3 - "$EVIDENCE" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
all_names = {x.split('\t')[0] for x in (p / 'built-binaries.tsv').read_text().splitlines()}
allowed = {x.split(':', 1)[0] for x in (p / 'runtime-targets.txt').read_text().splitlines()}
for line in (p / 'runtime-install-plan.txt').read_text().splitlines():
    if line.startswith(('Remv ', 'Purg ')):
        raise SystemExit('Refusing runtime install that removes packages: ' + line)
    m = re.match(r'^Inst (\S+)', line)
    if m and m[1].split(':', 1)[0] in all_names - allowed:
        raise SystemExit('Refusing to add an unrequested systemd-source package: ' + line)
PY
limited "${APT[@]}" --no-remove install "${runtime_debs[@]}"
limited "${APT[@]}" check
[[ -z $(dpkg --audit) ]] || fail 'Package audit is not clean after runtime installation.'
while IFS= read -r package; do
    [[ $(dpkg-query -W -f='${Version}' "$package") == "$LOCAL_VERSION" ]] || fail "Runtime version mismatch: $package"
done < "$EVIDENCE/runtime-targets.txt"
# This is a CLI/linkage smoke check, NOT a PID1/boot/integration test.
systemctl --version > "$EVIDENCE/systemctl-version.txt"
udevadm --version > "$EVIDENCE/udevadm-version.txt"
printf '%s\n' 'Runtime installation: all preinstalled systemd-source runtime packages rebuilt at one local version.' \
    'CLI smoke checks: systemctl --version and udevadm --version; no live manager claimed.' >> "$EVIDENCE/manifest.txt"
echo 'Rebuild and limited tests completed; parent QEMU integration checks remain mandatory.'
