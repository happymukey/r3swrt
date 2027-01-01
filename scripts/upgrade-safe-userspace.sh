#!/bin/bash
# Upgrade installed userspace packages inside an unpacked official
# FriendlyWrt rootfs during image build, using a dynamic protect-list
# (blacklist) instead of a fixed allowlist.
#
# Safety guarantees:
#   - Uses ONLY the base/packages/luci/routing feeds from the official
#     distfeeds.list (never targets/rockchip/armv8/packages).
#   - Protects kernel/firmware, FriendlyElec hardware/boot packages,
#     core runtime libs, injected third-party packages, luci-mod-system
#     (FriendlyElec flash.js eMMC Tools redirect), and any package that
#     owns files under /boot, /lib/modules, /lib/firmware, /etc/board.d,
#     or /lib/upgrade/platform.sh.
#   - Does not permanently pin the protect-list into /etc/apk/world.
#   - Runs apk upgrade --simulate first and aborts unless the plan
#     contains only Upgrading actions on non-protected packages.
#   - Audits before/after installed versions, protected files, dangling
#     symlinks, and qemu-aarch64-static smoke tests.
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
WORLD_FILE="$ROOTFS/etc/apk/world"
[ -f "$INSTALLED_DB" ] || { echo "ERROR: no $INSTALLED_DB" >&2; exit 1; }
[ -f "$DISTFEEDS" ] || { echo "ERROR: no $DISTFEEDS" >&2; exit 1; }
[ -f "$WORLD_FILE" ] || { echo "ERROR: no $WORLD_FILE" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

apk_root() {
    if [ -n "${R3SWRT_QEMU_ROOT:-}" ]; then
        qemu-aarch64-static -L "$R3SWRT_QEMU_ROOT" \
            "$APK_BIN" --root "$ROOTFS" \
            --no-cache --no-logfile --interactive=no --pretty-print=no "$@"
    else
        "$APK_BIN" --root "$ROOTFS" \
            --no-cache --no-logfile --interactive=no --pretty-print=no "$@"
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

hash_if_present() {
    local rel="$1"
    if [ -e "$ROOTFS/$rel" ] || [ -L "$ROOTFS/$rel" ]; then
        sha256sum "$ROOTFS/$rel" | awk '{print $1}'
    else
        echo "MISSING"
    fi
}

# Build a temporary repositories file with ONLY the four safe feeds.
python3 - "$DISTFEEDS" "$WORK/safe-repos" << 'PY'
import re
import sys
from pathlib import Path

distfeeds, dest = Path(sys.argv[1]), Path(sys.argv[2])
need = ("base", "packages", "luci", "routing")
found = {}
feed_re = re.compile(
    r"^https://downloads\.openwrt\.org/releases/\S+/packages/aarch64_generic/(base|packages|luci|routing)/packages\.adb$"
)
for raw in distfeeds.read_text().splitlines():
    line = raw.strip()
    if not line or line.startswith("#"):
        continue
    if "immortalwrt" in line.lower():
        raise SystemExit("ERROR: ImmortalWrt feed is not allowed in distfeeds.list: " + line)
    if "/targets/rockchip/armv8/packages" in line:
        continue
    match = feed_re.fullmatch(line)
    if match:
        found[match.group(1)] = line
        continue
    # Official distfeeds also list telephony/video. Those stay unused
    # here; only reject a non-OpenWrt aarch64_generic packages feed.
    if "/packages/aarch64_generic/" in line and not line.startswith(
        "https://downloads.openwrt.org/"
    ):
        raise SystemExit(
            "ERROR: userspace upgrade feed must be official OpenWrt: " + line
        )
missing = [name for name in need if name not in found]
if missing:
    raise SystemExit(
        "ERROR: expected feeds missing from distfeeds.list: " + ", ".join(missing)
    )
dest.write_text("".join(found[name] + "\n" for name in need))
text = dest.read_text()
if "targets/rockchip/armv8/packages" in text:
    raise SystemExit("ERROR: target feed leaked into temporary repositories list")
if "immortalwrt" in text.lower() or "downloads.openwrt.org" not in text:
    raise SystemExit("ERROR: temporary repositories list must use official OpenWrt feeds")
if len(text.splitlines()) != 4:
    raise SystemExit("ERROR: temporary repositories list must contain exactly 4 feeds")
PY
echo "r3swrt: safe userspace upgrade feeds:"
sed 's/^/  /' "$WORK/safe-repos"

# Dynamically compute the installed protect-list from the current rootfs.
python3 - "$INSTALLED_DB" "$WORK/protected.txt" "$WORK/protect-reasons.txt" << 'PY'
import fnmatch
import sys
from pathlib import Path

installed_db, dest, reasons_path = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
patterns = (
    "kernel", "kmod", "kmod-*", "libkmod*",
    "*firmware*", "wireless-regdb",
    "base-files", "uboot*", "fstools", "block-mount", "fwtool", "busybox",
    "procd", "procd-*", "wifi-scripts", "luci-mod-system",
    "libc", "libgcc1", "libstdcpp6", "libatomic1",
    "*friendly*", "friendlywrt-*",
    "luci-app-emmc-tools", "luci-i18n-emmc-tools-*",
    "luci-app-diskman", "luci-i18n-diskman-*",
    "lucky", "luci-app-lucky", "luci-i18n-lucky-*",
    "luci-app-openclash", "luci-i18n-openclash-*",
    "luci-theme-alpha", "luci-app-alpha-config",
    "luci-theme-aurora",
    "rtp2httpd", "luci-app-rtp2httpd", "luci-i18n-rtp2httpd-*",
    "vlmcsd", "luci-app-vlmcsd", "luci-i18n-vlmcsd-*",
)
owned_prefixes = ("boot", "lib/modules", "lib/firmware", "etc/board.d")
owned_exact = {"lib/upgrade/platform.sh"}
friendly_tokens = ("friendlyelec", "friendlyarm", "friendlywrt")

def owns_protected_path(path):
    if path in owned_exact:
        return True
    for prefix in owned_prefixes:
        if path == prefix or path.startswith(prefix + "/"):
            return True
    return False

packages = []
name = None
meta = {}
files = []
folder = ""

def flush():
    if name:
        packages.append((name, dict(meta), list(files)))

for raw in installed_db.read_text(errors="replace").splitlines():
    if raw.startswith("P:"):
        flush()
        name = raw[2:].strip()
        meta = {"P": name}
        files = []
        folder = ""
        continue
    if name is None:
        continue
    if raw.startswith("F:"):
        folder = raw[2:].strip()
        files.append(folder)
    elif raw.startswith("R:"):
        files.append((folder + "/" if folder else "") + raw[2:].strip())
    elif len(raw) > 2 and raw[1] == ":":
        meta[raw[0]] = raw[2:].strip()
flush()

protected = []
reasons = []
for pkg, meta, files in packages:
    why = []
    if any(fnmatch.fnmatch(pkg, pat) for pat in patterns):
        why.append("name")
    blob = " ".join((meta.get("o", ""), meta.get("m", ""))).lower()
    if any(token in blob for token in friendly_tokens):
        why.append("friendlyelec-origin")
    owned = next((path for path in files if owns_protected_path(path)), None)
    if owned:
        why.append("owns:" + owned)
    if why:
        protected.append(pkg)
        reasons.append(f"{pkg}\t{','.join(why)}")

if not protected:
    raise SystemExit("ERROR: protect-list is empty")
required = ("kernel", "base-files", "busybox", "libc", "luci-mod-system")
installed_names = {pkg for pkg, _, _ in packages}
missing_required = [pkg for pkg in required if pkg in installed_names and pkg not in protected]
if missing_required:
    raise SystemExit("ERROR: required packages missing from protect-list: " + ", ".join(missing_required))

dest.write_text("\n".join(sorted(protected)) + "\n")
reasons_path.write_text("\n".join(sorted(reasons)) + "\n")
print(f"r3swrt: installed {len(packages)} package(s); protecting {len(protected)}")
PY

mapfile -t PROTECTED < "$WORK/protected.txt"
if [ "${#PROTECTED[@]}" -eq 0 ]; then
    echo "ERROR: protect-list is empty" >&2
    exit 1
fi
echo "r3swrt: protect-list (${#PROTECTED[@]}):"
sed 's/^/  /' "$WORK/protected.txt"

dump_versions > "$WORK/before.txt"
list_dangling_bin_symlinks > "$WORK/dangling-before.txt"
cp "$WORLD_FILE" "$WORK/world-before"
FLASH_JS_BEFORE="$(hash_if_present www/luci-static/resources/view/system/flash.js)"
NETWORK_DEFAULTS_BEFORE="$(hash_if_present etc/uci-defaults/99-r3swrt-network)"
BUSYBOX_BLKID_BEFORE="$(hash_if_present sbin/blkid)"
BUSYBOX_LOSETUP_BEFORE="$(hash_if_present sbin/losetup)"

run_upgrade() {
    local simulate_flag="$1"
    shift
    local -a extra=()
    if [ "$simulate_flag" = "simulate" ]; then
        extra+=(--simulate)
    fi
    apk_root --repositories-file "$WORK/safe-repos" \
        --arch aarch64_generic --allow-untrusted \
        upgrade --no-scripts "${extra[@]}" --ignore "${PROTECTED[@]}" "$@"
}

parse_upgrade_plan() {
    local plan_file="$1" out_file="$2"
    python3 - "$plan_file" "$WORK/protected.txt" "$out_file" << 'PY'
import re
import sys
from pathlib import Path

plan_text = Path(sys.argv[1]).read_text(errors="replace")
protected = set(Path(sys.argv[2]).read_text().split())
out_path = Path(sys.argv[3])
action_re = re.compile(
    r"^\(\s*\d+/\d+\)\s+"
    r"(Upgrading|Installing|Deleting|Purging|Downgrading|Replacing)\s+(\S+)"
)
bad = []
upgrading = []
for line in plan_text.splitlines():
    match = action_re.match(line.strip())
    if not match:
        continue
    action, pkg = match.group(1), match.group(2)
    if action != "Upgrading":
        bad.append(f"disallowed action '{action}' on {pkg}")
    elif pkg in protected:
        bad.append(f"protected package {pkg} appeared in the upgrade plan")
    else:
        upgrading.append(pkg)
if bad:
    raise SystemExit("ERROR: simulation guard rejected upgrade:\n  - " + "\n  - ".join(bad))
out_path.write_text("\n".join(upgrading) + ("\n" if upgrading else ""))
print(f"r3swrt: simulation guard OK ({len(upgrading)} package(s) to upgrade)")
PY
}

echo "r3swrt: simulating safe userspace upgrade"
if ! run_upgrade simulate > "$WORK/sim.txt" 2> "$WORK/sim.err"; then
    echo "ERROR: apk upgrade --simulate failed" >&2
    sed 's/^/  /' "$WORK/sim.err" >&2
    sed 's/^/  /' "$WORK/sim.txt" >&2
    exit 1
fi
if [ -s "$WORK/sim.err" ]; then
    echo "r3swrt: simulate stderr:"
    sed 's/^/  /' "$WORK/sim.err"
fi
sed 's/^/  /' "$WORK/sim.txt"
cat "$WORK/sim.txt" "$WORK/sim.err" > "$WORK/sim-all.txt"
parse_upgrade_plan "$WORK/sim-all.txt" "$WORK/planned.txt"

echo "r3swrt: executing safe userspace upgrade"
if ! run_upgrade execute > "$WORK/upgrade.txt" 2> "$WORK/upgrade.err"; then
    echo "ERROR: apk upgrade failed" >&2
    sed 's/^/  /' "$WORK/upgrade.err" >&2
    sed 's/^/  /' "$WORK/upgrade.txt" >&2
    exit 1
fi
sed 's/^/  /' "$WORK/upgrade.txt"
if [ -s "$WORK/upgrade.err" ]; then
    sed 's/^/  /' "$WORK/upgrade.err"
fi

# Drop leftover conffile backups created by the upgrade.
find "$ROOTFS" -name '*.apk-new' -print -delete | sed 's/^/r3swrt: removed /' || true
if find "$ROOTFS" -name '*.apk-new' | grep -q .; then
    echo "ERROR: leftover *.apk-new files remain after cleanup" >&2
    find "$ROOTFS" -name '*.apk-new' >&2
    exit 1
fi

dump_versions > "$WORK/after.txt"

echo "r3swrt: safe userspace package versions (before -> after):"
python3 - "$WORK/before.txt" "$WORK/after.txt" "$WORK/protected.txt" "$WORK/planned.txt" << 'PY'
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
protected = set(Path(sys.argv[3]).read_text().split())
planned = [line for line in Path(sys.argv[4]).read_text().splitlines() if line.strip()]
planned_set = set(planned)

if set(before) != set(after):
    added = sorted(set(after) - set(before))
    removed = sorted(set(before) - set(after))
    raise SystemExit(
        "ERROR: installed package set changed: "
        f"added={added} removed={removed}"
    )

changed = []
for name in sorted(before):
    b, a = before[name], after[name]
    if b != a:
        changed.append((name, b, a))
        print(f"  {name}: {b} -> {a}")
        if name in protected:
            raise SystemExit(f"ERROR: protected package changed: {name} ({b} -> {a})")
        if name not in planned_set:
            raise SystemExit(f"ERROR: package changed but was not in the simulation: {name}")

changed_names = {name for name, _, _ in changed}
missing_planned = sorted(planned_set - changed_names)
extra_changed = sorted(changed_names - planned_set)
if missing_planned or extra_changed:
    raise SystemExit(
        "ERROR: actual upgrades do not match simulation: "
        f"missing={missing_planned} extra={extra_changed}"
    )

for name in sorted(protected):
    if name in before and before.get(name) != after.get(name):
        raise SystemExit(f"ERROR: protected package moved: {name}")

print(
    f"r3swrt: audit OK ({len(changed)} package(s) upgraded, "
    f"{len(protected)} protected package(s) untouched)"
)
PY

# Every changed package must be a strict version upgrade.
python3 - "$WORK/before.txt" "$WORK/after.txt" "$APK_BIN" "$ROOTFS" "${R3SWRT_QEMU_ROOT:-}" << 'PY'
import os
import subprocess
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
apk_bin, rootfs, qemu_root = sys.argv[3], sys.argv[4], sys.argv[5]

def version_cmp(left, right):
    cmd = [apk_bin, "version", "-t", left, right]
    if qemu_root:
        cmd = ["qemu-aarch64-static", "-L", qemu_root, *cmd]
    out = subprocess.check_output(cmd, text=True).strip()
    return out

for name in sorted(before):
    b, a = before[name], after[name]
    if b == a:
        continue
    cmp = version_cmp(a, b)
    if cmp != ">":
        raise SystemExit(
            f"ERROR: {name} did not strictly upgrade ({b} -> {a}, apk version -t => {cmp!r})"
        )
print("r3swrt: every changed package strictly upgraded")
PY

if ! cmp -s "$WORLD_FILE" "$WORK/world-before"; then
    echo "ERROR: /etc/apk/world changed during protect-list upgrade" >&2
    diff -u "$WORK/world-before" "$WORLD_FILE" >&2 || true
    exit 1
fi

FLASH_JS_AFTER="$(hash_if_present www/luci-static/resources/view/system/flash.js)"
NETWORK_DEFAULTS_AFTER="$(hash_if_present etc/uci-defaults/99-r3swrt-network)"
BUSYBOX_BLKID_AFTER="$(hash_if_present sbin/blkid)"
BUSYBOX_LOSETUP_AFTER="$(hash_if_present sbin/losetup)"
if [ "$FLASH_JS_BEFORE" != "$FLASH_JS_AFTER" ]; then
    echo "ERROR: luci-mod-system flash.js changed during upgrade" >&2
    exit 1
fi
if [ "$FLASH_JS_AFTER" != "MISSING" ] && ! grep -q 'emmc-tools' "$ROOTFS/www/luci-static/resources/view/system/flash.js"; then
    echo "ERROR: flash.js lost the FriendlyElec eMMC Tools redirect" >&2
    exit 1
fi
if [ "$NETWORK_DEFAULTS_BEFORE" != "MISSING" ] && [ "$NETWORK_DEFAULTS_BEFORE" != "$NETWORK_DEFAULTS_AFTER" ]; then
    echo "ERROR: 99-r3swrt-network changed during upgrade" >&2
    exit 1
fi
if [ "$BUSYBOX_BLKID_BEFORE" != "$BUSYBOX_BLKID_AFTER" ] || [ "$BUSYBOX_LOSETUP_BEFORE" != "$BUSYBOX_LOSETUP_AFTER" ]; then
    echo "ERROR: FriendlyElec busybox blkid/losetup changed during upgrade" >&2
    exit 1
fi
if [ -z "$(pkg_version luci-mod-system)" ]; then
    echo "ERROR: luci-mod-system disappeared during upgrade" >&2
    exit 1
fi
echo "r3swrt: protected luci-mod-system/flash.js and 99-r3swrt-network untouched"

list_dangling_bin_symlinks > "$WORK/dangling-after.txt"
new_dangling="$(comm -13 "$WORK/dangling-before.txt" "$WORK/dangling-after.txt" || true)"
if [ -n "$new_dangling" ]; then
    echo "ERROR: newly dangling symlinks in /sbin /usr/sbin /bin /usr/bin:" >&2
    printf '%s\n' "$new_dangling" >&2
    exit 1
fi
dangling_count="$(grep -c . "$WORK/dangling-after.txt" || true)"
echo "r3swrt: dangling bin symlinks after upgrade: ${dangling_count:-0}"

for rel in sbin/ip sbin/tc usr/sbin/iptables; do
    if [ ! -e "$ROOTFS/$rel" ] && [ ! -L "$ROOTFS/$rel" ]; then
        echo "ERROR: required networking tool missing: /$rel" >&2
        exit 1
    fi
    if ! resolve_rootfs_path "$rel" >/dev/null; then
        echo "ERROR: required networking tool is a dangling symlink: /$rel" >&2
        exit 1
    fi
done
for pkg in luci luci-light luci-proto-ppp luci-compat luci-mod-system; do
    if [ -z "$(pkg_version "$pkg")" ]; then
        echo "ERROR: required package missing after upgrade: $pkg" >&2
        exit 1
    fi
done
echo "r3swrt: /sbin/ip /sbin/tc /usr/sbin/iptables luci luci-light remain intact"

if ! command -v qemu-aarch64-static >/dev/null 2>&1; then
    echo "ERROR: qemu-aarch64-static is required for smoke tests" >&2
    exit 1
fi
echo "r3swrt: qemu ABI & smoke check"
check_bin() {
    local rel="$1" real out
    [ -e "$ROOTFS/$rel" ] || [ -L "$ROOTFS/$rel" ] || {
        echo "ERROR: missing binary /$rel" >&2
        exit 1
    }
    real="$(resolve_rootfs_path "$rel" || true)"
    [ -n "$real" ] || { echo "ERROR: dangling binary /$rel" >&2; exit 1; }
    out="$(qemu-aarch64-static -L "$ROOTFS" "$ROOTFS/lib/ld-musl-aarch64.so.1" --list "$ROOTFS/$real" 2>&1 || true)"
    if printf '%s\n' "$out" | grep -Eq 'not found|Error relocating|Error loading'; then
        echo "ERROR: missing shared library symbols in /$rel:" >&2
        printf '%s\n' "$out" >&2
        exit 1
    fi
}
smoke() {
    local label="$1" rel="$2"; shift 2
    local real out rc=0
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
for b in usr/bin/openssl usr/bin/curl bin/bash usr/bin/git usr/bin/iperf3 \
         sbin/ip sbin/tc usr/sbin/dnsmasq usr/bin/ucode; do
    check_bin "$b"
done
smoke "openssl" usr/bin/openssl version
smoke "curl"    usr/bin/curl --version
smoke "bash"    bin/bash --version
smoke "git"     usr/bin/git --version
smoke "iperf3"  usr/bin/iperf3 --version
smoke "ip"      sbin/ip -V
smoke "tc"      sbin/tc -V
smoke "dnsmasq" usr/sbin/dnsmasq --version
smoke "ucode"   usr/bin/ucode -h

echo "r3swrt: verifying no remaining non-protected upgrades"
if ! run_upgrade simulate > "$WORK/sim-after.txt" 2> "$WORK/sim-after.err"; then
    echo "ERROR: post-upgrade apk upgrade --simulate failed" >&2
    sed 's/^/  /' "$WORK/sim-after.err" >&2
    sed 's/^/  /' "$WORK/sim-after.txt" >&2
    exit 1
fi
cat "$WORK/sim-after.txt" "$WORK/sim-after.err" > "$WORK/sim-after-all.txt"
parse_upgrade_plan "$WORK/sim-after-all.txt" "$WORK/planned-after.txt"
remaining="$(grep -c . "$WORK/planned-after.txt" || true)"
if [ "${remaining:-0}" -ne 0 ]; then
    echo "ERROR: $remaining non-protected package(s) still upgradable after upgrade:" >&2
    sed 's/^/  /' "$WORK/planned-after.txt" >&2
    exit 1
fi

upgraded_count="$(python3 - "$WORK/before.txt" "$WORK/after.txt" << 'PY'
import sys
from pathlib import Path

def load(path):
    out = {}
    for line in Path(path).read_text().splitlines():
        if line.strip():
            name, ver = line.split(" ", 1)
            out[name] = ver
    return out
before, after = load(sys.argv[1]), load(sys.argv[2])
print(sum(1 for name in before if before[name] != after.get(name)))
PY
)"
echo "r3swrt: upgraded ${upgraded_count} package(s); protected ${#PROTECTED[@]} package(s); remaining non-protected upgrades: 0"
echo "r3swrt: safe userspace upgrade done"
