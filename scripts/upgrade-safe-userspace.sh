#!/bin/bash
# Upgrade an exact allowlist of low-risk userspace packages (TLS, CA certs,
# curl, OpenSSH, compression, and CLI utilities) inside an unpacked official
# FriendlyWrt rootfs during image build.
#
# Safety guarantees:
#   - Uses ONLY the base/packages feeds from the official distfeeds.list
#     (never targets/rockchip/armv8/packages, luci, or routing).
#   - Only upgrades packages that are ALREADY installed.
#   - Runs apk --simulate first and aborts if ANY non-allowlisted package
#     would be upgraded, installed, purged, or downgraded.
#   - Audits before/after installed versions and asserts protected core,
#     networking, LuCI, and statistics packages stayed untouched.
#   - Checks for newly dangling symlinks and verifies upgraded binaries
#     under qemu-aarch64-static.
#
# Usage: upgrade-safe-userspace.sh <rootfs-dir> <apk-binary>
set -euo pipefail

ROOTFS="${1:?usage: upgrade-safe-userspace.sh <rootfs-dir> <apk-binary>}"
APK_BIN="${2:?usage: upgrade-safe-userspace.sh <rootfs-dir> <apk-binary>}"
ROOTFS="$(cd "$ROOTFS" && pwd)"
APK_BIN="$(cd "$(dirname "$APK_BIN")" && pwd)/$(basename "$APK_BIN")"
[ -d "$ROOTFS/etc/apk" ] || { echo "ERROR: $ROOTFS is not an apk rootfs" >&2; exit 1; }
[ -x "$APK_BIN" ] || { echo "ERROR: apk not executable: $APK_BIN" >&2; exit 1; }

INSTALLED_DB="$ROOTFS/lib/apk/db/installed"
DISTFEEDS="$ROOTFS/etc/apk/repositories.d/distfeeds.list"
[ -f "$INSTALLED_DB" ] || { echo "ERROR: no $INSTALLED_DB" >&2; exit 1; }
[ -f "$DISTFEEDS" ] || { echo "ERROR: no $DISTFEEDS" >&2; exit 1; }

ALLOWLIST=(
    ca-bundle
    ca-certificates
    libopenssl3
    libopenssl-conf
    libopenssl-devcrypto
    libopenssl-legacy
    openssl-util
    libmbedtls21
    libnghttp2-14
    zlib
    curl
    libcurl4
    wget-ssl
    openssh-client
    openssh-client-utils
    openssh-keygen
    openssh-sftp-server
    bind-dig
    bind-libs
    bash
    git
    git-http
    gzip
    xz
    xz-utils
    liblzma
    iperf3
    libiperf3
    vim-full
    vim-runtime
)

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

apk_root() {
    if [ -n "${R3SWRT_QEMU_ROOT:-}" ]; then
        qemu-aarch64-static -L "$R3SWRT_QEMU_ROOT" \
            "$APK_BIN" --root "$ROOTFS" \
            --no-cache --no-logfile "$@"
    else
        "$APK_BIN" --root "$ROOTFS" \
            --no-cache --no-logfile "$@"
    fi
}

dump_versions() {
    awk '
        /^P:/ { p=$0; sub(/^P:[[:space:]]*/, "", p); next }
        /^V:/ && p != "" { v=$0; sub(/^V:[[:space:]]*/, "", v); print p " " v; p="" }
    ' "$INSTALLED_DB" | sort
}

pkg_version() {
    local name="$1"
    awk -v n="$name" '
        /^P:/ { p=$0; sub(/^P:[[:space:]]*/, "", p); next }
        /^V:/ && p == n { v=$0; sub(/^V:[[:space:]]*/, "", v); print v; exit }
        /^V:/ { p="" }
    ' "$INSTALLED_DB"
}

resolve_rootfs_path() {
    python3 - "$ROOTFS" "$1" << 'PY'
import os
import sys
from pathlib import Path

root = Path(sys.argv[1])
path = root / sys.argv[2].lstrip("/")
seen = set()
while True:
    key = str(path)
    if key in seen:
        raise SystemExit(1)
    seen.add(key)
    if path.is_symlink():
        target = Path(os.readlink(path))
        path = (root / str(target).lstrip("/")) if target.is_absolute() else (path.parent / target)
        continue
    if path.exists():
        print(path.relative_to(root))
        raise SystemExit(0)
    raise SystemExit(1)
PY
}

list_dangling_bin_symlinks() {
    local dir rel
    for dir in sbin usr/sbin bin usr/bin; do
        [ -d "$ROOTFS/$dir" ] || continue
        find "$ROOTFS/$dir" -maxdepth 1 -type l -printf '%P\n' \
            | sed "s|^|$dir/|"
    done | sort -u | while read -r rel; do
        [ -n "$rel" ] || continue
        if ! resolve_rootfs_path "$rel" >/dev/null; then
            printf '%s -> %s\n' "$rel" "$(readlink "$ROOTFS/$rel")"
        fi
    done
}

# Build safe feed list containing ONLY base and packages from distfeeds.list.
grep -E '^https?://[^ ]+/packages/aarch64_generic/(base|packages)/packages\.adb$' "$DISTFEEDS" \
    > "$WORK/safe-repos" || true
if ! grep -q '/aarch64_generic/base/packages\.adb$' "$WORK/safe-repos" \
    || ! grep -q '/aarch64_generic/packages/packages\.adb$' "$WORK/safe-repos"; then
    echo "ERROR: expected base and packages feeds not found in $DISTFEEDS" >&2
    cat "$DISTFEEDS" >&2
    exit 1
fi
echo "r3swrt: safe userspace upgrade feeds:"
sed 's/^/  /' "$WORK/safe-repos"

# Keep only allowlisted packages that are already installed.
TARGETS=()
for pkg in "${ALLOWLIST[@]}"; do
    if [ -n "$(pkg_version "$pkg")" ]; then
        TARGETS+=("$pkg")
    fi
done
if [ "${#TARGETS[@]}" -eq 0 ]; then
    echo "r3swrt: no allowlisted safe userspace packages installed; skipping"
    exit 0
fi
echo "r3swrt: allowlisted installed targets (${#TARGETS[@]}): ${TARGETS[*]}"

dump_versions > "$WORK/before.txt"
list_dangling_bin_symlinks > "$WORK/dangling-before.txt"

# Pre-flight simulation guard: abort before mutating rootfs if anything unexpected appears.
echo "r3swrt: simulating safe userspace upgrade"
apk_root --repositories-file "$WORK/safe-repos" \
    add --arch aarch64_generic --allow-untrusted --no-scripts --upgrade --simulate \
    "${TARGETS[@]}" > "$WORK/sim.txt" 2>&1
sed 's/^/  /' "$WORK/sim.txt"

python3 - "$WORK/sim.txt" "${ALLOWLIST[@]}" << 'PY'
import re
import sys
from pathlib import Path

sim_text = Path(sys.argv[1]).read_text(errors="replace")
allow = set(sys.argv[2:])
action_re = re.compile(r"^\(\s*\d+/\d+\)\s+(Upgrading|Installing|Purging|Downgrading)\s+(\S+)")
bad = []
upgrading = 0
for line in sim_text.splitlines():
    m = action_re.match(line.strip())
    if not m:
        continue
    action, pkg = m.group(1), m.group(2)
    if action != "Upgrading":
        bad.append(f"disallowed action '{action}' on {pkg}")
    elif pkg not in allow:
        bad.append(f"non-allowlisted package {pkg}")
    else:
        upgrading += 1
if bad:
    raise SystemExit("ERROR: simulation guard rejected upgrade:\n  - " + "\n  - ".join(bad))
print(f"r3swrt: simulation guard OK ({upgrading} allowlisted package(s) to upgrade)")
PY

# Execute upgrade with identical flags.
apk_root --repositories-file "$WORK/safe-repos" \
    add --arch aarch64_generic --allow-untrusted --no-scripts --upgrade \
    "${TARGETS[@]}"
rm -f "$ROOTFS"/etc/config/*.apk-new

dump_versions > "$WORK/after.txt"

echo "r3swrt: safe userspace package versions (before -> after):"
python3 - "$WORK/before.txt" "$WORK/after.txt" "${ALLOWLIST[@]}" << 'PY'
import sys
from pathlib import Path

def load(path):
    out = {}
    for line in Path(path).read_text().splitlines():
        if not line.strip():
            continue
        name, ver = line.split(" ", 1)
        out[name] = ver
    return out

before, after = load(sys.argv[1]), load(sys.argv[2])
allow = set(sys.argv[3:])
changed = []
for name in sorted(set(before) | set(after)):
    b, a = before.get(name), after.get(name)
    if b != a:
        changed.append((name, b, a))
        print(f"  {name}: {b} -> {a}")
        if b is None or a is None:
            raise SystemExit(f"ERROR: package added or removed unexpectedly: {name} ({b} -> {a})")
        if name not in allow:
            raise SystemExit(f"ERROR: non-allowlisted package changed: {name} ({b} -> {a})")

protected = (
    "libc", "kernel", "base-files", "busybox",
    "procd", "procd-seccomp", "procd-ujail", "netifd",
    "libubox20260213", "rpcd", "ucode",
    "uhttpd", "uhttpd-mod-ubus", "dnsmasq-full", "odhcpd-ipv6only",
    "ip-full", "tc-tiny", "iptables-nft", "xtables-nft",
    "gawk", "coreutils-sort",
    "luci", "luci-base", "luci-light",
    "luci-app-statistics", "collectd",
)
for name in protected:
    if before.get(name) != after.get(name):
        raise SystemExit(f"ERROR: protected package moved: {name} ({before.get(name)} -> {after.get(name)})")

print(f"r3swrt: audit OK ({len(changed)} allowlisted package(s) upgraded, protected set untouched)")
PY

list_dangling_bin_symlinks > "$WORK/dangling-after.txt"
new_dangling="$(comm -13 "$WORK/dangling-before.txt" "$WORK/dangling-after.txt" || true)"
if [ -n "$new_dangling" ]; then
    echo "ERROR: newly dangling symlinks in /sbin /usr/sbin /bin /usr/bin:" >&2
    printf '%s\n' "$new_dangling" >&2
    exit 1
fi

if command -v qemu-aarch64-static >/dev/null 2>&1; then
    echo "r3swrt: qemu ABI & smoke check for upgraded binaries"
    check_bin() {
        local rel="$1" real out
        [ -e "$ROOTFS/$rel" ] || [ -L "$ROOTFS/$rel" ] || return 0
        real="$(resolve_rootfs_path "$rel" || true)"
        [ -n "$real" ] || { echo "ERROR: dangling binary /$rel" >&2; exit 1; }
        out="$(qemu-aarch64-static -L "$ROOTFS" "$ROOTFS/lib/ld-musl-aarch64.so.1" --list "$ROOTFS/$real" 2>&1 || true)"
        if printf '%s\n' "$out" | grep -Eq 'not found|Error relocating|Error loading'; then
            echo "ERROR: missing shared library symbols in /$rel:" >&2
            printf '%s\n' "$out" >&2
            exit 1
        fi
    }
    for b in usr/bin/openssl usr/bin/curl usr/libexec/ssh-openssh usr/bin/ssh \
             usr/bin/git bin/bash usr/libexec/gzip-gnu bin/gzip \
             usr/libexec/xz-lzmautils usr/bin/xz usr/bin/iperf3; do
        check_bin "$b"
    done
    smoke() {
        local label="$1" rel="$2"; shift 2
        local real out rc=0
        [ -e "$ROOTFS/$rel" ] || [ -L "$ROOTFS/$rel" ] || return 0
        real="$(resolve_rootfs_path "$rel" || true)"
        [ -n "$real" ] || { echo "ERROR: dangling $label (/$rel)" >&2; exit 1; }
        out="$(qemu-aarch64-static -L "$ROOTFS" "$ROOTFS/$real" "$@" 2>&1)" || rc=$?
        if [ "$rc" -ne 0 ] || printf '%s\n' "$out" | grep -Eq 'not found|Error relocating|Error loading shared'; then
            echo "ERROR: qemu smoke failed for $label (rc=$rc):" >&2
            printf '%s\n' "$out" >&2
            exit 1
        fi
        echo "  [OK] $label: $(printf '%s\n' "$out" | head -n 1)"
    }
    smoke "openssl" usr/bin/openssl version
    smoke "curl"    usr/bin/curl --version
    smoke "bash"    bin/bash --version
    smoke "git"     usr/bin/git --version
    smoke "iperf3"  usr/bin/iperf3 --version
fi

echo "r3swrt: safe userspace upgrade done"
