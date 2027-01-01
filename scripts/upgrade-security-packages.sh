#!/bin/bash
# Patch selected userspace packages on an unpacked official FriendlyWrt
# rootfs against the OpenWrt 25.12.7 (2026-12-21) security advisories.
#
# Runs after inject-prebuilt.sh so OpenClash (and any other injected
# package) has already settled which dnsmasq variant is installed.
# Only packages that are already present are upgraded. libc, kernel,
# base-files, kmods, and FriendlyElec hardware packages are never
# replaced. busybox, procd and hostapd stay on the official image;
# see the skip notes below.
#
# Feed choice: ImmortalWrt packages-25.12 aarch64_generic/base and
# OpenWrt 25.12.7 aarch64_generic/base both ship the patched versions
# (uhttpd 2026.11.05~93b05e0b-r3, dnsmasq 2.93-r6, odhcpd
# 2026.12.14~f2d9ebda-r1). This script uses the ImmortalWrt feed that
# the rest of the official-rootfs flow already trusts. Packages are
# fetched by exact filename and installed from local files with empty
# repositories, so the solver cannot pull a newer libc or any other
# base library.
#
# Skipped on FriendlyWrt-2026-10-13:
#   busybox 1.37.0-r6 — official BusyBox ships sbin/blkid and
#     sbin/losetup. ImmortalWrt/OpenWrt 1.37.0-r8 does not. Those
#     applets are used by FriendlyElec storage/board scripts.
#     DISTRIB_TAINTS also lists busybox.
#   procd 2026.03.13~58eb263d-r1 — provides sbin/init. Replacing PID 1
#     on the vendor image is not a clean userspace swap.
#   hostapd-openssl / hostapd-common / wpa-supplicant-openssl
#     2025.08.26~ca266cc2-r1 — 25.12.7 hostapd r11 was built against
#     ucode 2026.07.09; this rootfs keeps ucode 2026.01.16. Moving
#     ucode would touch a core library used by LuCI and netifd.
#
# Usage: upgrade-security-packages.sh <rootfs-dir> <apk-binary>
set -euo pipefail

ROOTFS="${1:?usage: upgrade-security-packages.sh <rootfs-dir> <apk-binary>}"
APK_BIN="${2:?usage: upgrade-security-packages.sh <rootfs-dir> <apk-binary>}"
ROOTFS="$(cd "$ROOTFS" && pwd)"
APK_BIN="$(cd "$(dirname "$APK_BIN")" && pwd)/$(basename "$APK_BIN")"
[ -d "$ROOTFS/etc/apk" ] || { echo "ERROR: $ROOTFS is not an apk rootfs" >&2; exit 1; }
[ -x "$APK_BIN" ] || { echo "ERROR: apk not executable: $APK_BIN" >&2; exit 1; }

INSTALLED_DB="$ROOTFS/lib/apk/db/installed"
[ -f "$INSTALLED_DB" ] || { echo "ERROR: no $INSTALLED_DB" >&2; exit 1; }

OPENWRT_SERIES="25.12"
if [ -f "$ROOTFS/etc/openwrt_release" ]; then
    rel="$(grep '^DISTRIB_RELEASE=' "$ROOTFS/etc/openwrt_release" | head -n1 | cut -d= -f2 | tr -d "\"'" || true)"
    if [[ "$rel" =~ ^([0-9]+\.[0-9]+) ]]; then
        OPENWRT_SERIES="${BASH_REMATCH[1]}"
    fi
fi
FEED_BASE="https://downloads.immortalwrt.org/releases/packages-${OPENWRT_SERIES}/aarch64_generic/base"

# Minimum patched versions from OpenWrt 25.12.7 / the upstream advisories.
UHTTPD_MIN="2026.11.05~93b05e0b"
DNSMASQ_MIN="2.93-r6"
ODHCPD_MIN="2026.12.14~f2d9ebda"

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

qemu_root() {
    if command -v qemu-aarch64-static >/dev/null 2>&1; then
        qemu-aarch64-static -L "$ROOTFS" "$@"
    else
        echo "ERROR: qemu-aarch64-static is required to verify upgraded binaries" >&2
        exit 1
    fi
}

# Print "name version" for every installed package.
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

is_installed() {
    [ -n "$(pkg_version "$1")" ]
}

# True when $1 is already at least the advisory fix. Tokens are
# compared as ints when both sides are numeric, otherwise as strings.
version_at_least() {
    local have="$1" need="$2"
    python3 - "$have" "$need" << 'PY'
import re
import sys

def tokens(v):
    out = []
    for tok in re.split(r"[.~_-]", v):
        if not tok or tok == "r":
            continue
        out.append(int(tok) if tok.isdigit() else tok)
    return out

have, need = tokens(sys.argv[1]), tokens(sys.argv[2])
for a, b in zip(have, need):
    if type(a) is type(b):
        if a > b:
            raise SystemExit(0)
        if a < b:
            raise SystemExit(1)
        continue
    # Mixed types: treat the numeric token as the version component.
    if isinstance(a, int) and isinstance(b, str):
        raise SystemExit(0 if str(a) >= b else 1)
    if isinstance(a, str) and isinstance(b, int):
        raise SystemExit(0 if a >= str(b) else 1)
raise SystemExit(0 if len(have) >= len(need) else 1)
PY
}

# Confirm the downloaded apk is the package and version we asked for.
verify_apk_identity() {
    local apk_file="$1" want_name="$2" want_ver="$3"
    local dump name ver
    dump="$(apk_root adbdump "$apk_file")"
    name="$(printf '%s\n' "$dump" | awk '/^  name: / {print $2; exit}')"
    ver="$(printf '%s\n' "$dump" | awk '/^  version: / {print $2; exit}')"
    if [ "$name" != "$want_name" ] || [ "$ver" != "$want_ver" ]; then
        echo "ERROR: $apk_file is $name $ver, expected $want_name $want_ver" >&2
        exit 1
    fi
}

fetch_apk() {
    local filename="$1" dest="$2"
    curl -fsSL --retry 5 --retry-delay 3 -o "$dest" "$FEED_BASE/$filename"
    [ -s "$dest" ] || { echo "ERROR: empty download $filename" >&2; exit 1; }
}

check_no_missing_symbols() {
    local bin="$1"
    local out
    [ -e "$bin" ] || { echo "ERROR: missing binary $bin" >&2; exit 1; }
    out="$(qemu_root "$ROOTFS/lib/ld-musl-aarch64.so.1" --list "$bin" 2>&1 || true)"
    if printf '%s\n' "$out" | grep -Eq 'not found|Error relocating|Error loading'; then
        echo "ERROR: missing shared library symbols in $bin:" >&2
        printf '%s\n' "$out" >&2
        exit 1
    fi
}

run_qemu_ok() {
    local label="$1"
    shift
    local out rc=0
    out="$(qemu_root "$@" 2>&1)" || rc=$?
    if printf '%s\n' "$out" | grep -Eq 'not found|Error relocating|Error loading shared'; then
        echo "ERROR: $label failed to load:" >&2
        printf '%s\n' "$out" >&2
        exit 1
    fi
    # uhttpd -h treats -h as docroot and may exit non-zero with
    # "No sockets bound"; that still proves the binary started.
    if [ "$rc" -ne 0 ] && ! printf '%s\n' "$out" | grep -Eq 'Usage:|usage:|Dnsmasq version|No sockets bound'; then
        echo "ERROR: $label exited $rc:" >&2
        printf '%s\n' "$out" >&2
        exit 1
    fi
    echo "r3swrt: qemu $label ok"
}

echo "r3swrt: security package inspection (OpenWrt 25.12.7 advisories)"
echo "r3swrt: skipped busybox: official image ships blkid/losetup applets that feed 1.37.0-r8 does not; FriendlyElec board/storage scripts use them"
echo "r3swrt: skipped procd: package provides sbin/init; replacing PID 1 on the FriendlyElec base is not a clean userspace swap"
echo "r3swrt: skipped hostapd/wpa-supplicant: 25.12.7 r11 expects newer ucode than the official rootfs 2026.01.16 build; ucode stays untouched"

dump_versions > "$WORK/before.txt"
cp "$INSTALLED_DB" "$WORK/installed-before"

# Target list: name filename version min_version
TARGETS=()
add_target() {
    local name="$1" filename="$2" version="$3" minimum="$4"
    local have
    have="$(pkg_version "$name")"
    if [ -z "$have" ]; then
        echo "r3swrt: $name is not installed, skip"
        return 0
    fi
    echo "r3swrt: installed $name $have"
    if version_at_least "$have" "$minimum"; then
        echo "r3swrt: $name $have already meets $minimum"
        return 0
    fi
    TARGETS+=("$name|$filename|$version|$minimum|$have")
}

if ! is_installed uhttpd; then
    echo "ERROR: uhttpd is not installed; LuCI web server is required" >&2
    exit 1
fi
add_target uhttpd "uhttpd-2026.11.05~93b05e0b-r3.apk" "2026.11.05~93b05e0b-r3" "$UHTTPD_MIN"
if is_installed uhttpd-mod-ubus; then
    add_target uhttpd-mod-ubus "uhttpd-mod-ubus-2026.11.05~93b05e0b-r3.apk" "2026.11.05~93b05e0b-r3" "$UHTTPD_MIN"
else
    echo "ERROR: uhttpd-mod-ubus is not installed; GHSA-788h-w5m4-j5xv is in this module" >&2
    exit 1
fi
add_target uhttpd-mod-ucode "uhttpd-mod-ucode-2026.11.05~93b05e0b-r3.apk" "2026.11.05~93b05e0b-r3" "$UHTTPD_MIN"
add_target uhttpd-mod-lua "uhttpd-mod-lua-2026.11.05~93b05e0b-r3.apk" "2026.11.05~93b05e0b-r3" "$UHTTPD_MIN"

if is_installed dnsmasq-full; then
    add_target dnsmasq-full "dnsmasq-full-2.93-r6.apk" "2.93-r6" "$DNSMASQ_MIN"
elif is_installed dnsmasq; then
    add_target dnsmasq "dnsmasq-2.93-r6.apk" "2.93-r6" "$DNSMASQ_MIN"
else
    echo "ERROR: neither dnsmasq-full nor dnsmasq is installed" >&2
    exit 1
fi

if is_installed odhcpd-ipv6only; then
    add_target odhcpd-ipv6only "odhcpd-ipv6only-2026.12.14~f2d9ebda-r1.apk" "2026.12.14~f2d9ebda-r1" "$ODHCPD_MIN"
elif is_installed odhcpd; then
    add_target odhcpd "odhcpd-2026.12.14~f2d9ebda-r1.apk" "2026.12.14~f2d9ebda-r1" "$ODHCPD_MIN"
else
    echo "ERROR: neither odhcpd-ipv6only nor odhcpd is installed" >&2
    exit 1
fi

if [ "${#TARGETS[@]}" -eq 0 ]; then
    echo "r3swrt: security packages already at patched versions"
else
    if [ "$OPENWRT_SERIES" != "25.12" ]; then
        echo "ERROR: pinned 25.12.7 security advisory filenames cannot be fetched from packages-${OPENWRT_SERIES}; update scripts/upgrade-security-packages.sh for series ${OPENWRT_SERIES}" >&2
        exit 1
    fi
    mkdir -p "$WORK/pkgs"
    LOCAL_FILES=()
    for spec in "${TARGETS[@]}"; do
        IFS='|' read -r name filename version minimum have <<< "$spec"
        echo "r3swrt: fetch $filename ($have -> $version)"
        fetch_apk "$filename" "$WORK/pkgs/$filename"
        verify_apk_identity "$WORK/pkgs/$filename" "$name" "$version"
        LOCAL_FILES+=("$WORK/pkgs/$filename")
    done

    : > "$WORK/empty-repositories"
    # Empty feeds + local files: apk cannot upgrade libc, kernel,
    # base-files, or any other installed package as a side effect.
    apk_root --repositories-file "$WORK/empty-repositories" --network=no \
        add --arch aarch64_generic --allow-untrusted --no-scripts --upgrade \
        "${LOCAL_FILES[@]}"
fi

dump_versions > "$WORK/after.txt"

echo "r3swrt: security package versions (before -> after):"
python3 - "$WORK/before.txt" "$WORK/after.txt" << 'PY'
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
allowed = {
    "uhttpd", "uhttpd-mod-ubus", "uhttpd-mod-ucode", "uhttpd-mod-lua",
    "dnsmasq", "dnsmasq-full", "odhcpd", "odhcpd-ipv6only",
}
changed = []
for name in sorted(set(before) | set(after)):
    b, a = before.get(name), after.get(name)
    if b != a:
        changed.append((name, b, a))
        print(f"  {name}: {b} -> {a}")
        if name not in allowed:
            raise SystemExit(f"ERROR: unexpected package change: {name}")
        if b is None or a is None:
            raise SystemExit(f"ERROR: {name} was added or removed")

protected = ("libc", "kernel", "base-files", "busybox", "procd",
             "procd-seccomp", "procd-ujail", "hostapd-openssl",
             "hostapd-common", "wpa-supplicant-openssl")
for name in protected:
    if before.get(name) != after.get(name):
        raise SystemExit(f"ERROR: protected package moved: {name}")
    if name in before:
        print(f"  kept {name} {after[name]}")

for name in sorted(allowed):
    if name in after:
        print(f"  now {name} {after[name]}")

if not changed:
    print("  (no package versions changed)")
PY

# Enforce advisory floors after the upgrade.
require_min() {
    local name="$1" minimum="$2"
    local have
    have="$(pkg_version "$name")"
    [ -n "$have" ] || return 0
    if ! version_at_least "$have" "$minimum"; then
        echo "ERROR: $name $have is still below $minimum" >&2
        exit 1
    fi
}
require_min uhttpd "$UHTTPD_MIN"
require_min uhttpd-mod-ubus "$UHTTPD_MIN"
require_min dnsmasq-full "$DNSMASQ_MIN"
require_min dnsmasq "$DNSMASQ_MIN"
require_min odhcpd-ipv6only "$ODHCPD_MIN"
require_min odhcpd "$ODHCPD_MIN"

echo "r3swrt: qemu ABI check for upgraded binaries"
if is_installed uhttpd; then
    check_no_missing_symbols "$ROOTFS/usr/sbin/uhttpd"
    run_qemu_ok "uhttpd -h" "$ROOTFS/usr/sbin/uhttpd" -h "$ROOTFS/www"
fi
if is_installed uhttpd-mod-ubus; then
    check_no_missing_symbols "$ROOTFS/usr/lib/uhttpd_ubus.so"
fi
if is_installed dnsmasq-full || is_installed dnsmasq; then
    check_no_missing_symbols "$ROOTFS/usr/sbin/dnsmasq"
    run_qemu_ok "dnsmasq --version" "$ROOTFS/usr/sbin/dnsmasq" --version
fi
if is_installed odhcpd-ipv6only || is_installed odhcpd; then
    check_no_missing_symbols "$ROOTFS/usr/sbin/odhcpd"
    run_qemu_ok "odhcpd -h" "$ROOTFS/usr/sbin/odhcpd" -h
fi

echo "r3swrt: security package upgrade done"
