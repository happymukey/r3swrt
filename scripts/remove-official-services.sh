#!/bin/bash
# Remove preinstalled FriendlyWrt extras from an unpacked official rootfs.
# Runs before inject-prebuilt.sh so apk world/installed names no longer
# contain these packages when userspace is injected.
#
# Matching is done against the live apk installed database. Names that
# are not installed (ariang, ksmbd, miniupnpd, ...) are skipped so
# `apk del` never sees a missing package. Removal is offline: empty
# repositories, no network, no maintainer scripts. That keeps official
# package versions untouched and avoids feed upgrades during del.
#
# After the service packages are gone, leftover UCI/init/hotplug/menu
# files are deleted and unused reverse-dependencies that only those
# services needed are pruned. Shared libraries still required by the
# kept system (firewall, diskman, ttyd, LuCI, ...) stay.
# ip-full, tc-tiny, iptables-nft and xtables-nft stay installed: SQM
# was their only apk reverse-dependency, but OpenClash, preinit and
# LuCI still need /sbin/ip, /sbin/tc and /usr/sbin/iptables.
# gawk and coreutils-sort likewise stay so /usr/bin/awk and
# /usr/bin/sort do not become dangling alternatives.
# ppp / ppp-mod-pppoe are removed. luci-proto-ppp stays installed
# because luci-light hard-depends on it; only its LuCI protocol
# frontend files are deleted so PPPoE/PPP/L2TP/PPTP options disappear.
#
# Usage: remove-official-services.sh <rootfs-dir> <apk-binary>
set -euo pipefail

ROOTFS="${1:?usage: remove-official-services.sh <rootfs-dir> <apk-binary>}"
APK_BIN="${2:?usage: remove-official-services.sh <rootfs-dir> <apk-binary>}"
ROOTFS="$(cd "$ROOTFS" && pwd)"
APK_BIN="$(cd "$(dirname "$APK_BIN")" && pwd)/$(basename "$APK_BIN")"
[ -d "$ROOTFS/etc/apk" ] || { echo "ERROR: $ROOTFS is not an apk rootfs" >&2; exit 1; }
[ -x "$APK_BIN" ] || { echo "ERROR: apk not executable: $APK_BIN" >&2; exit 1; }

INSTALLED_DB="$ROOTFS/lib/apk/db/installed"
[ -f "$INSTALLED_DB" ] || { echo "ERROR: no $INSTALLED_DB" >&2; exit 1; }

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

apk_del_installed() {
    local -a pkgs=("$@")
    [ "${#pkgs[@]}" -gt 0 ] || return 0
    : > "$WORK/empty-repositories"
    # Empty feeds + --network=no: del must not pull a newer package
    # from downloads.openwrt.org. --no-scripts: do not run init/uci on
    # the build host. --purge: drop leftover conffiles.
    apk_root --repositories-file "$WORK/empty-repositories" --network=no \
        del --no-scripts --purge "${pkgs[@]}"
}

list_installed() {
    awk '
        /^P:/ { p=$0; sub(/^P:[[:space:]]*/, "", p); next }
        /^V:/ && p != "" { print p; p="" }
    ' "$INSTALLED_DB" | sort -u
}

# Resolve a rootfs symlink without following host absolute paths.
# Prints the rootfs-relative path of the final target, or returns 1.
resolve_rootfs_path() {
    python3 - "$ROOTFS" "$1" << 'PY'
import os
import sys
from pathlib import Path

root = Path(sys.argv[1])
rel = sys.argv[2].lstrip("/")
path = root / rel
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

list_bin_symlinks() {
    local dir
    for dir in sbin usr/sbin bin usr/bin; do
        [ -d "$ROOTFS/$dir" ] || continue
        find "$ROOTFS/$dir" -maxdepth 1 -type l -printf '%P\n' \
            | sed "s|^|$dir/|"
    done | sort -u
}

list_dangling_bin_symlinks() {
    local rel
    while read -r rel; do
        [ -n "$rel" ] || continue
        if ! resolve_rootfs_path "$rel" >/dev/null; then
            printf '%s -> %s\n' "$rel" "$(readlink "$ROOTFS/$rel")"
        fi
    done < <(list_bin_symlinks)
}

# Map alternative symlink paths to the package that installed them.
snapshot_alternatives() {
    python3 - "$ROOTFS" << 'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
pkg_dir = root / "lib/apk/packages"
if not pkg_dir.is_dir():
    raise SystemExit(0)
for alt in sorted(pkg_dir.glob("*.alternatives")):
    pkg = alt.name[: -len(".alternatives")]
    text = alt.read_text(errors="replace").strip()
    if not text:
        continue
    for token in text.split():
        parts = token.split(":")
        if len(parts) < 2:
            continue
        link = parts[1].lstrip("/")
        print(f"{link}\t{pkg}")
PY
}

# Keep these even if a future official image ships them next to the
# services below. Patterns must not match luci-app-adguardhome, ttyd,
# Argon, WireGuard, firewall, eMMC helpers, or FriendlyElec base.
is_keep_pkg() {
    case "$1" in
        ttyd|luci-app-ttyd|luci-i18n-ttyd-zh-cn|\
        luci-theme-alpha|luci-app-alpha-config|luci-theme-aurora|luci-theme-bootstrap|\
        luci-app-openclash|luci-app-adguardhome|adguardhome|\
        luci-app-lucky|lucky|luci-i18n-lucky-zh-cn|\
        luci-app-rtp2httpd|luci-i18n-rtp2httpd-zh-cn|rtp2httpd|\
        luci-app-vlmcsd|luci-i18n-vlmcsd-zh-cn|vlmcsd|\
        wireguard-tools|luci-proto-wireguard|kmod-wireguard|\
        luci-app-firewall|luci-i18n-firewall-zh-cn|firewall4|\
        luci-app-package-manager|luci-i18n-package-manager-zh-cn|\
        luci-app-emmc-tools|luci-i18n-emmc-tools-zh-cn|\
        luci-app-diskman|luci-i18n-diskman-zh-cn|\
        luci-app-statistics|luci-i18n-statistics-zh-cn|collectd|collectd-mod-*|\
        r8169-firmware|ip-full|tc-tiny|iptables-nft|xtables-nft|\
        gawk|coreutils-sort|luci-proto-ppp|luci-light|\
        docker|dockerd|luci-app-dockerman|luci-i18n-dockerman-zh-cn|\
        dnsmasq|dnsmasq-full|dropbear|luci|luci-ssl-openssl|block-mount)
            return 0
            ;;
    esac
    return 1
}

# Official R3S 25.12 (FriendlyWrt-2026-10-13) ships these installed names:
#   aria2, aria2-openssl, luci-app-aria2, luci-i18n-aria2-*
#   ddns-scripts, ddns-scripts-services, luci-app-ddns, luci-i18n-ddns-*
#   hd-idle, luci-app-hd-idle, luci-i18n-hd-idle-*
#   nlbwmon, luci-app-nlbwmon, luci-i18n-nlbwmon-*
#   watchcat, luci-app-watchcat, luci-i18n-watchcat-*
#   adblock, luci-app-adblock, luci-i18n-adblock-*
#   minidlna, luci-app-minidlna, luci-i18n-minidlna-*
#   samba4-libs, samba4-server, luci-app-samba4, luci-i18n-samba4-*, wsdd2
#   smartdns, luci-app-smartdns, luci-i18n-smartdns-*
#   miniupnpd-nftables, luci-app-upnp, luci-i18n-upnp-*
# ariang, webui-aria2, ksmbd*, luci-app-ksmbd and miniupnpd are matched
# too, but skipped when the installed db does not contain them.
is_target_pkg() {
    local name="$1"
    is_keep_pkg "$name" && return 1
    case "$name" in
        aria2|aria2-*|ariang|ariang-*|webui-aria2|webui-aria2-*|\
        luci-app-aria2|luci-i18n-aria2|luci-i18n-aria2-*)
            return 0
            ;;
        ddns-scripts|ddns-scripts-*|luci-app-ddns|luci-i18n-ddns|luci-i18n-ddns-*)
            return 0
            ;;
        hd-idle|luci-app-hd-idle|luci-i18n-hd-idle|luci-i18n-hd-idle-*)
            return 0
            ;;
        nlbwmon|luci-app-nlbwmon|luci-i18n-nlbwmon|luci-i18n-nlbwmon-*)
            return 0
            ;;
        watchcat|luci-app-watchcat|luci-i18n-watchcat|luci-i18n-watchcat-*)
            return 0
            ;;
        adblock|luci-app-adblock|luci-i18n-adblock|luci-i18n-adblock-*)
            return 0
            ;;
        minidlna|luci-app-minidlna|luci-i18n-minidlna|luci-i18n-minidlna-*)
            return 0
            ;;
        samba4|samba4-*|ksmbd|ksmbd-*|kmod-fs-ksmbd|\
        luci-app-samba4|luci-app-ksmbd|\
        luci-i18n-samba4|luci-i18n-samba4-*|luci-i18n-ksmbd|luci-i18n-ksmbd-*|\
        wsdd2)
            return 0
            ;;
        smartdns|luci-app-smartdns|luci-i18n-smartdns|luci-i18n-smartdns-*)
            return 0
            ;;
        miniupnpd|miniupnpd-*|luci-app-upnp|luci-i18n-upnp|luci-i18n-upnp-*)
            return 0
            ;;
        sqm-scripts|luci-app-sqm|luci-i18n-sqm|luci-i18n-sqm-*)
            return 0
            ;;
        hostapd-openssl|hostapd-common|wpa-supplicant-openssl|\
        iwlwifi-firmware-ax200|iwlwifi-firmware-ax210|\
        rtl8822be-firmware|rtl8822ce-firmware)
            return 0
            ;;
        ppp|ppp-mod-pppoe|ppp-mod-pppoa|ppp-mod-pppol2tp|\
        ppp-mod-pptp|ppp-mod-passwordfd|ppp-mod-radius|\
        luci-proto-3g|luci-proto-qmi|batctl-default)
            return 0
            ;;
        owut|strace|luci-theme-material|luci-theme-openwrt-2020|\
        luci-theme-argon|luci-app-argon-config|luci-i18n-argon-config|luci-i18n-argon-config-*)
            return 0
            ;;
        luci-i18n-*-zh-cn)
            return 1
            ;;
        luci-i18n-*)
            return 0
            ;;
    esac
    return 1
}

cleanup_leftovers() {
    # Maintainer scripts are skipped, so enabled services leave dangling
    # rc.d links. Drop those, plus any UCI/init/hotplug/menu leftovers.
    if [ -d "$ROOTFS/etc/rc.d" ]; then
        find "$ROOTFS/etc/rc.d" -xtype l -print -delete \
            | sed 's/^/r3swrt: removed dangling /' || true
    fi

    local rel
    local cleanup_paths=(
        etc/config/aria2 etc/config/ddns etc/config/hd-idle etc/config/nlbwmon
        etc/config/watchcat etc/config/adblock etc/config/minidlna
        etc/config/samba4 etc/config/samba etc/config/ksmbd
        etc/config/smartdns etc/config/upnpd
        etc/init.d/aria2 etc/init.d/ddns etc/init.d/hd-idle etc/init.d/nlbwmon
        etc/init.d/watchcat etc/init.d/adblock etc/init.d/minidlna
        etc/init.d/samba4 etc/init.d/samba etc/init.d/ksmbd
        etc/init.d/smartdns etc/init.d/miniupnpd etc/init.d/wsdd2
        etc/hotplug.d/iface/95-ddns
        etc/hotplug.d/iface/30-nlbwmon
        etc/hotplug.d/iface/50-miniupnpd
        etc/uci-defaults/50-ddns-migrate-retry-count
        etc/uci-defaults/95-adblock-housekeeping
        etc/uci-defaults/95-luci-app-adblock-housekeeping
        etc/uci-defaults/migrate-watchcat
        etc/aria2 etc/samba etc/ksmbd etc/smartdns etc/nlbwmon
        usr/share/adblock usr/share/miniupnpd usr/share/nlbwmon
        usr/share/luci/menu.d/luci-app-aria2.json
        usr/share/luci/menu.d/luci-app-ddns.json
        usr/share/luci/menu.d/luci-app-hd-idle.json
        usr/share/luci/menu.d/luci-app-nlbwmon.json
        usr/share/luci/menu.d/luci-app-watchcat.json
        usr/share/luci/menu.d/luci-app-adblock.json
        usr/share/luci/menu.d/luci-app-minidlna.json
        usr/share/luci/menu.d/luci-app-samba4.json
        usr/share/luci/menu.d/luci-app-ksmbd.json
        usr/share/luci/menu.d/luci-app-smartdns.json
        usr/share/luci/menu.d/luci-app-upnp.json
        usr/share/rpcd/acl.d/luci-app-aria2.json
        usr/share/rpcd/acl.d/luci-app-ddns.json
        usr/share/rpcd/acl.d/luci-app-hd-idle.json
        usr/share/rpcd/acl.d/luci-app-nlbwmon.json
        usr/share/rpcd/acl.d/luci-app-watchcat.json
        usr/share/rpcd/acl.d/luci-app-adblock.json
        usr/share/rpcd/acl.d/luci-app-minidlna.json
        usr/share/rpcd/acl.d/luci-app-samba4.json
        usr/share/rpcd/acl.d/luci-app-ksmbd.json
        usr/share/rpcd/acl.d/luci-app-smartdns.json
        usr/share/rpcd/acl.d/luci-app-upnp.json
        www/luci-static/resources/view/aria2
        www/luci-static/resources/view/ddns
        www/luci-static/resources/view/adblock
        www/luci-static/resources/view/nlbw
        www/luci-static/resources/view/smartdns
        www/luci-static/resources/view/upnp
        www/luci-static/resources/view/samba4
        www/luci-static/resources/view/minidlna.js
        www/luci-static/resources/view/hd_idle.js
        www/luci-static/resources/view/watchcat.js
        www/luci-static/resources/view/status/include/80_upnp.js
        etc/config/sqm etc/init.d/sqm etc/hotplug.d/iface/11-sqm
        usr/share/luci/menu.d/luci-app-sqm.json
        usr/share/rpcd/acl.d/luci-app-sqm.json
        www/luci-static/resources/view/sqm.js
        usr/share/luci/menu.d/luci-proto-3g.json
        usr/share/luci/menu.d/luci-proto-qmi.json
        etc/config/argon usr/share/argon
        usr/share/luci/menu.d/luci-app-argon-config.json
        usr/share/rpcd/acl.d/luci-app-argon-config.json
        usr/lib/lua/luci/model/network/proto_ppp.lua
        usr/lib/lua/luci/model/network/proto_pppossh.lua
        www/luci-static/resources/protocol/ppp.js
        www/luci-static/resources/protocol/pppoe.js
        www/luci-static/resources/protocol/pppoa.js
        www/luci-static/resources/protocol/pptp.js
        www/luci-static/resources/protocol/l2tp.js
        etc/ppp etc/modules.d/ppp etc/modules.d/pppoe
        etc/modules.d/pppoa etc/modules.d/pppol2tp
        usr/sbin/pppd
    )
    for rel in "${cleanup_paths[@]}"; do
        if [ -e "$ROOTFS/$rel" ] || [ -L "$ROOTFS/$rel" ]; then
            rm -rf "$ROOTFS/$rel"
            echo "r3swrt: removed leftover $rel"
        fi
    done

    # Catch renamed leftovers from a future official image without
    # touching kept apps such as ttyd, firewall, diskman or statistics.
    if [ -d "$ROOTFS/etc/uci-defaults" ]; then
        find "$ROOTFS/etc/uci-defaults" -maxdepth 1 \( \
            -iname '*aria2*' -o -iname '*ariang*' -o -iname '*ddns*' -o \
            -iname '*hd-idle*' -o -iname '*hd_idle*' -o -iname '*nlbw*' -o \
            -iname '*watchcat*' -o -iname '*adblock*' -o -iname '*minidlna*' -o \
            -iname '*samba*' -o -iname '*ksmbd*' -o -iname '*wsdd*' -o \
            -iname '*smartdns*' -o -iname '*miniupnp*' -o -iname '*upnp*' \
            \) -print -exec rm -rf {} + \
            | sed 's/^/r3swrt: removed leftover /' || true
    fi
    if [ -d "$ROOTFS/etc/hotplug.d" ]; then
        find "$ROOTFS/etc/hotplug.d" \( \
            -iname '*aria2*' -o -iname '*ddns*' -o -iname '*hd-idle*' -o \
            -iname '*nlbw*' -o -iname '*watchcat*' -o -iname '*adblock*' -o \
            -iname '*minidlna*' -o -iname '*samba*' -o -iname '*ksmbd*' -o \
            -iname '*wsdd*' -o -iname '*smartdns*' -o -iname '*miniupnp*' -o \
            -iname '*upnp*' \
            \) -print -exec rm -rf {} + \
            | sed 's/^/r3swrt: removed leftover /' || true
    fi
}

# Print unused reverse-deps that only the removed services needed.
# $1 = installed db snapshot from before service removal.
list_orphan_deps() {
    python3 - "$1" "$INSTALLED_DB" << 'PY'
import sys
from collections import defaultdict
from pathlib import Path

def parse_db(path):
    pkgs = []
    cur = {}
    for line in Path(path).read_text(errors="replace").splitlines() + [""]:
        if not line.strip():
            if cur.get("P"):
                pkgs.append(cur)
            cur = {}
            continue
        if ":" not in line:
            continue
        key, value = line.split(":", 1)
        key, value = key.strip(), value.strip()
        cur[key] = (cur.get(key, "") + " " + value).strip()
    return pkgs

def dep_name(token):
    for sep in ("=", "<", ">", "~"):
        token = token.split(sep, 1)[0]
    return token

def is_target(name):
    exact = {
        "aria2", "ariang", "webui-aria2", "luci-app-aria2",
        "ddns-scripts", "luci-app-ddns",
        "hd-idle", "luci-app-hd-idle",
        "nlbwmon", "luci-app-nlbwmon",
        "watchcat", "luci-app-watchcat",
        "adblock", "luci-app-adblock",
        "minidlna", "luci-app-minidlna",
        "samba4", "luci-app-samba4", "luci-app-ksmbd", "wsdd2",
        "smartdns", "luci-app-smartdns",
        "miniupnpd", "luci-app-upnp", "kmod-fs-ksmbd",
        "sqm-scripts", "luci-app-sqm",
        "hostapd-openssl", "hostapd-common", "wpa-supplicant-openssl",
        "iwlwifi-firmware-ax200", "iwlwifi-firmware-ax210",
        "rtl8822be-firmware", "rtl8822ce-firmware",
        "ppp", "luci-proto-3g", "luci-proto-qmi", "batctl-default",
        "owut", "strace", "luci-theme-material", "luci-theme-openwrt-2020",
        "luci-theme-argon", "luci-app-argon-config",
    }
    if name in exact:
        return True
    if name.startswith("luci-i18n-") and not name.endswith("-zh-cn"):
        return True
    prefixes = (
        "aria2-", "ariang-", "webui-aria2-",
        "ddns-scripts-",
        "samba4-", "ksmbd",
        "miniupnpd-",
        "ppp-mod-",
        "luci-i18n-aria2-", "luci-i18n-ddns-", "luci-i18n-hd-idle-",
        "luci-i18n-nlbwmon-", "luci-i18n-watchcat-", "luci-i18n-adblock-",
        "luci-i18n-minidlna-", "luci-i18n-samba4-", "luci-i18n-ksmbd-",
        "luci-i18n-smartdns-", "luci-i18n-upnp-", "luci-i18n-sqm-",
        "luci-i18n-argon-config-",
    )
    return name.startswith(prefixes)

def is_protected(name):
    if name.startswith(("kmod-", "luci-theme-", "luci-app-", "luci-i18n-",
                        "luci-proto-", "luci-mod-", "collectd-mod-")):
        return True
    return name in {
        "kernel", "libc", "busybox", "base-files", "procd", "netifd",
        "ubus", "ubusd", "uci", "firewall4", "dnsmasq", "dnsmasq-full",
        "dropbear", "luci", "luci-base", "luci-light", "luci-ssl-openssl", "block-mount",
        "ttyd", "luci-app-ttyd", "luci-theme-alpha", "luci-app-alpha-config", "luci-theme-bootstrap",
        "wireguard-tools", "luci-proto-wireguard", "luci-proto-ppp",
        "ip-full", "tc-tiny", "iptables-nft", "xtables-nft",
        "gawk", "coreutils-sort",
        "collectd", "luci-app-statistics",
        "r8169-firmware", "r8152-firmware", "brcmfmac-firmware-usb",
        "wifi-scripts", "wireless-regdb", "chat",
        "iwinfo", "libiwinfo20230701", "libiwinfo-lua", "libiwinfo-data",
        "rpcd", "uhttpd", "odhcpd-ipv6only", "odhcp6c",
        "luci-lib-uqr",
    }

before = parse_db(sys.argv[1])
after = parse_db(sys.argv[2])
before_by = {p["P"]: p for p in before}
after_names = {p["P"] for p in after}

provides = defaultdict(set)
for pkg in before:
    provides[pkg["P"]].add(pkg["P"])
    for tok in pkg.get("p", "").split():
        provides[dep_name(tok)].add(pkg["P"])

def providers_of(pkg):
    out = []
    for tok in pkg.get("D", "").split():
        name = dep_name(tok)
        out.extend(provides.get(name, ()))
    return out

targets = {p["P"] for p in before if is_target(p["P"])}
closure = set()
stack = list(targets)
while stack:
    name = stack.pop()
    if name in closure or name not in before_by:
        continue
    closure.add(name)
    for prov in providers_of(before_by[name]):
        if prov not in closure:
            stack.append(prov)

# Reverse deps among packages that are still installed.
rdeps = defaultdict(set)
after_by = {p["P"]: p for p in after}
after_provides = defaultdict(set)
for pkg in after:
    after_provides[pkg["P"]].add(pkg["P"])
    for tok in pkg.get("p", "").split():
        after_provides[dep_name(tok)].add(pkg["P"])

for pkg in after:
    for tok in pkg.get("D", "").split():
        for prov in after_provides.get(dep_name(tok), ()):
            if prov != pkg["P"]:
                rdeps[prov].add(pkg["P"])

remaining = set(after_names)
candidates = []
changed = True
while changed:
    changed = False
    for name in sorted(remaining):
        if name not in closure or name in targets:
            continue
        if is_protected(name):
            continue
        if rdeps[name] & remaining:
            continue
        remaining.remove(name)
        candidates.append(name)
        changed = True

for name in candidates:
    print(name)
PY
}

cp "$INSTALLED_DB" "$WORK/installed-orig"

list_installed > "$WORK/installed-before.txt"
list_dangling_bin_symlinks > "$WORK/dangling-before.txt"
snapshot_alternatives > "$WORK/alternatives-before.txt"
: > "$WORK/targets.txt"
: > "$WORK/keepers-present.txt"
while read -r pkg; do
    [ -n "$pkg" ] || continue
    if is_keep_pkg "$pkg"; then
        echo "$pkg" >> "$WORK/keepers-present.txt"
    fi
    if is_target_pkg "$pkg"; then
        echo "$pkg" >> "$WORK/targets.txt"
    fi
done < "$WORK/installed-before.txt"

echo "r3swrt: $(wc -l < "$WORK/installed-before.txt") packages in official rootfs"
if [ ! -s "$WORK/targets.txt" ]; then
    echo "r3swrt: no matching preinstalled services to remove"
else
    echo "r3swrt: removing $(wc -l < "$WORK/targets.txt") installed packages for unused services:"
    sed 's/^/  - /' "$WORK/targets.txt"
    mapfile -t TARGETS < "$WORK/targets.txt"
    apk_del_installed "${TARGETS[@]}"
fi

cleanup_leftovers

list_orphan_deps "$WORK/installed-orig" > "$WORK/orphans.txt"
if [ -s "$WORK/orphans.txt" ]; then
    echo "r3swrt: pruning $(wc -l < "$WORK/orphans.txt") unused dependencies of removed services:"
    sed 's/^/  - /' "$WORK/orphans.txt"
    mapfile -t ORPHANS < "$WORK/orphans.txt"
    apk_del_installed "${ORPHANS[@]}"
    cleanup_leftovers
    # dbus/avahi are orphaned with samba on the official image.
    if ! list_installed | grep -qx 'dbus'; then
        rm -rf "$ROOTFS/etc/init.d/dbus" "$ROOTFS/etc/config/dbus"
    fi
    if ! list_installed | grep -qx 'avahi-dbus-daemon'; then
        rm -rf "$ROOTFS/etc/init.d/avahi-daemon"
    fi
    if [ -d "$ROOTFS/etc/rc.d" ]; then
        find "$ROOTFS/etc/rc.d" -xtype l -print -delete \
            | sed 's/^/r3swrt: removed dangling /' || true
    fi
else
    echo "r3swrt: no unused service dependencies to prune"
fi

list_installed > "$WORK/installed-after.txt"

# apk del --no-scripts skips OpenWrt alternative updates, so removed
# providers can leave dangling links such as /usr/sbin/batctl.
comm -23 "$WORK/installed-before.txt" "$WORK/installed-after.txt" \
    > "$WORK/removed-now.txt" || true
if [ -s "$WORK/alternatives-before.txt" ]; then
    while IFS=$'\t' read -r link pkg; do
        [ -n "$link" ] || continue
        grep -qx "$pkg" "$WORK/removed-now.txt" || continue
        if [ -L "$ROOTFS/$link" ] && ! resolve_rootfs_path "$link" >/dev/null; then
            rm -f "$ROOTFS/$link"
            echo "r3swrt: removed dangling leftover $link from $pkg"
        fi
    done < "$WORK/alternatives-before.txt"
fi

leftover=0
while read -r pkg; do
    [ -n "$pkg" ] || continue
    if is_target_pkg "$pkg"; then
        echo "ERROR: $pkg is still installed" >&2
        leftover=1
    fi
done < "$WORK/installed-after.txt"

if [ -s "$WORK/orphans.txt" ]; then
    while read -r pkg; do
        [ -n "$pkg" ] || continue
        if grep -qx "$pkg" "$WORK/installed-after.txt"; then
            echo "ERROR: orphaned dependency still installed: $pkg" >&2
            leftover=1
        fi
    done < "$WORK/orphans.txt"
fi

missing_keep=0
while read -r pkg; do
    [ -n "$pkg" ] || continue
    if ! grep -qx "$pkg" "$WORK/installed-after.txt"; then
        echo "ERROR: kept package disappeared: $pkg" >&2
        missing_keep=1
    fi
done < "$WORK/keepers-present.txt"

for menu in luci-app-aria2 luci-app-ddns luci-app-hd-idle luci-app-nlbwmon \
    luci-app-watchcat luci-app-adblock luci-app-minidlna luci-app-samba4 \
    luci-app-ksmbd luci-app-smartdns luci-app-upnp luci-app-sqm luci-app-argon-config; do
    if [ -e "$ROOTFS/usr/share/luci/menu.d/${menu}.json" ]; then
        echo "ERROR: LuCI menu still present: ${menu}.json" >&2
        leftover=1
    fi
done

for rel in etc/config/aria2 etc/config/ddns etc/config/hd-idle etc/config/nlbwmon \
    etc/config/watchcat etc/config/adblock etc/config/minidlna etc/config/samba4 \
    etc/config/smartdns etc/config/upnpd etc/init.d/aria2 etc/init.d/ddns \
    etc/init.d/smartdns etc/init.d/miniupnpd etc/hotplug.d/iface/95-ddns \
    etc/hotplug.d/iface/30-nlbwmon etc/hotplug.d/iface/50-miniupnpd \
    www/luci-static/resources/protocol/pppoe.js \
    www/luci-static/resources/protocol/ppp.js \
    www/luci-static/resources/protocol/pppoa.js \
    www/luci-static/resources/protocol/pptp.js \
    www/luci-static/resources/protocol/l2tp.js \
    usr/lib/lua/luci/model/network/proto_ppp.lua \
    usr/lib/lua/luci/model/network/proto_pppossh.lua; do
    if [ -e "$ROOTFS/$rel" ]; then
        echo "ERROR: leftover file still present: $rel" >&2
        leftover=1
    fi
done

for pkg in ip-full tc-tiny iptables-nft xtables-nft gawk coreutils-sort; do
    if grep -qx "$pkg" "$WORK/installed-before.txt" \
        && ! grep -qx "$pkg" "$WORK/installed-after.txt"; then
        echo "ERROR: required package disappeared: $pkg" >&2
        leftover=1
    fi
done

for pkg in ppp ppp-mod-pppoe; do
    if grep -qx "$pkg" "$WORK/installed-after.txt"; then
        echo "ERROR: PPPoE package still installed: $pkg" >&2
        leftover=1
    fi
done

for pkg in luci luci-light luci-proto-ppp; do
    if grep -qx "$pkg" "$WORK/installed-before.txt" \
        && ! grep -qx "$pkg" "$WORK/installed-after.txt"; then
        echo "ERROR: LuCI package disappeared: $pkg" >&2
        leftover=1
    fi
done

for rel in sbin/ip sbin/tc usr/sbin/iptables; do
    if [ ! -e "$ROOTFS/$rel" ] && [ ! -L "$ROOTFS/$rel" ]; then
        echo "ERROR: required networking tool missing: /$rel" >&2
        leftover=1
    elif ! resolve_rootfs_path "$rel" >/dev/null; then
        echo "ERROR: required networking tool is a dangling symlink: /$rel -> $(readlink "$ROOTFS/$rel" 2>/dev/null || true)" >&2
        leftover=1
    fi
done

if command -v qemu-aarch64-static >/dev/null 2>&1; then
    # qemu follows host absolute symlinks, so resolve inside the rootfs
    # first: /sbin/ip -> /usr/libexec/ip-full is not a host path.
    ip_real="$(resolve_rootfs_path sbin/ip || true)"
    tc_real="$(resolve_rootfs_path sbin/tc || true)"
    iptables_real="$(resolve_rootfs_path usr/sbin/iptables || true)"
    if [ -z "$ip_real" ] || ! qemu-aarch64-static -L "$ROOTFS" "$ROOTFS/$ip_real" -V >/dev/null 2>&1; then
        echo "ERROR: /sbin/ip failed to run" >&2
        leftover=1
    fi
    if [ -z "$tc_real" ] || ! qemu-aarch64-static -L "$ROOTFS" "$ROOTFS/$tc_real" -V >/dev/null 2>&1; then
        echo "ERROR: /sbin/tc failed to run" >&2
        leftover=1
    fi
    # iptables-nft initializes nf_tables even for -V; qemu/user hosts
    # often lack that protocol, but a launched binary still prints iptables.
    iptables_out=""
    if [ -n "$iptables_real" ]; then
        iptables_out="$(qemu-aarch64-static -L "$ROOTFS" "$ROOTFS/$iptables_real" -V 2>&1 || true)"
    fi
    if ! printf '%s\n' "$iptables_out" | grep -qiE 'iptables|xtables'; then
        echo "ERROR: /usr/sbin/iptables failed to run: $iptables_out" >&2
        leftover=1
    fi
fi

list_dangling_bin_symlinks > "$WORK/dangling-after.txt"
new_dangling="$(comm -13 "$WORK/dangling-before.txt" "$WORK/dangling-after.txt" || true)"
if [ -n "$new_dangling" ]; then
    echo "ERROR: newly dangling symlinks in /sbin /usr/sbin /bin /usr/bin:" >&2
    printf '%s\n' "$new_dangling" >&2
    leftover=1
fi

if [ "$leftover" -ne 0 ] || [ "$missing_keep" -ne 0 ]; then
    echo "r3swrt: official service removal failed verification" >&2
    exit 1
fi

removed="$(comm -23 "$WORK/installed-before.txt" "$WORK/installed-after.txt" || true)"
echo "r3swrt: removed packages:"
if [ -n "$removed" ]; then
    printf '%s\n' "$removed" | sed 's/^/  - /'
else
    echo "  (none)"
fi
echo "r3swrt: $(wc -l < "$WORK/installed-after.txt") packages remain"
echo "r3swrt: official service removal done"
