#!/bin/bash
# r3swrt prebuilt package injection (layered scheme, approved 2026-12-31).
#
# Injects userspace packages into an unpacked official FriendlyWrt
# rootfs. Tier 1 (extra LuCI/Go packages) and tier 2 (non-essential
# default userspace) are installed from prebuilt .apk feeds:
#   - ImmortalWrt packages-25.12 feed only (openclash, adguardhome,
#     rtp2httpd, vlmcsd, argon, ruby, ...)
#   - pinned local .apk files for lucky + aurora (not in that feed),
#     version-locked to a wukongdaily/apk commit with sha256 checks.
# Kernel, U-Boot, rkbin and kmods stay on the vendor 6.1 image and
# are never pulled from upstream feeds (those are built for kernel 6.12).
#
# Usage: inject-prebuilt.sh <rootfs-dir> <host-apk-binary>
set -euo pipefail

ROOTFS="${1:?usage: inject-prebuilt.sh <rootfs-dir> <host-apk-binary>}"
APK_BIN="${2:?usage: inject-prebuilt.sh <rootfs-dir> <host-apk-binary>}"
ROOTFS="$(cd "$ROOTFS" && pwd)"
APK_BIN="$(cd "$(dirname "$APK_BIN")" && pwd)/$(basename "$APK_BIN")"
[ -d "$ROOTFS/etc/apk" ] || { echo "ERROR: $ROOTFS is not an apk rootfs" >&2; exit 1; }
[ -x "$APK_BIN" ] || { echo "ERROR: host apk not executable: $APK_BIN" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

apk_root() {
    # R3SWRT_QEMU_ROOT is set when APK_BIN is the aarch64 apk from an
    # official rootfs. qemu sees host paths, so --root and repositories
    # stay on the runner filesystem.
    if [ -n "${R3SWRT_QEMU_ROOT:-}" ]; then
        IPKG_INSTROOT="$ROOTFS" qemu-aarch64-static -L "$R3SWRT_QEMU_ROOT" \
            "$APK_BIN" --root "$ROOTFS" \
            --no-cache --no-logfile --preserve-env "$@"
    else
        IPKG_INSTROOT="$ROOTFS" "$APK_BIN" --root "$ROOTFS" \
            --no-cache --no-logfile --preserve-env "$@"
    fi
}

# Unused FriendlyWrt services are removed first
# (scripts/remove-official-services.sh). Snapshot after that removal so
# the audit below treats those deletions as already done, and so
# INSTALLED_NAMES never re-requests Aria2, Samba, UPnP, ...
# --- snapshot before -------------------------------------------------------
apk_root list --installed 2>/dev/null | awk '{print $1}' | sort > "$WORK/before.txt"
ls "$ROOTFS/etc/init.d" 2>/dev/null | sort > "$WORK/init-before.txt" || true
if [ -f "$ROOTFS/lib/apk/db/scripts.tar" ]; then
    tar -tf "$ROOTFS/lib/apk/db/scripts.tar" | sort > "$WORK/scripts-before.txt" || true
else
    : > "$WORK/scripts-before.txt"
fi
echo "r3swrt: $(wc -l < "$WORK/before.txt") packages in official rootfs"

# Record installed names so feed packages already in the official
# rootfs are skipped. Official versions are not in the ImmortalWrt
# index; `apk add` without --upgrade leaves the base in place, and
# the audit below still rejects any replacement.
INSTALLED_NAMES="$WORK/installed-names.txt"
INSTALLED_DB="$ROOTFS/lib/apk/db/installed"
[ -f "$INSTALLED_DB" ] || { echo "ERROR: no $INSTALLED_DB" >&2; exit 1; }
awk '/^P:/ { p=$0; sub(/^P:[[:space:]]*/, "", p); print p }' "$INSTALLED_DB" \
    > "$INSTALLED_NAMES"
echo "r3swrt: official rootfs, installing without version pins"

# --- repositories ----------------------------------------------------------
# Detect OpenWrt release series from rootfs (fallback 25.12).
OPENWRT_SERIES="25.12"
if [ -f "$ROOTFS/etc/openwrt_release" ]; then
    rel="$(grep '^DISTRIB_RELEASE=' "$ROOTFS/etc/openwrt_release" | head -n1 | cut -d= -f2 | tr -d "\"'" || true)"
    if [[ "$rel" =~ ^([0-9]+\.[0-9]+) ]]; then
        OPENWRT_SERIES="${BASH_REMATCH[1]}"
    fi
fi
# ImmortalWrt packages-<series> only. No OpenWrt feed: a newer libubox /
# ucode / ca-bundle there would fight the official base.
cat <<EOF > "$WORK/repositories"
https://downloads.immortalwrt.org/releases/packages-${OPENWRT_SERIES}/aarch64_generic/base/packages.adb
https://downloads.immortalwrt.org/releases/packages-${OPENWRT_SERIES}/aarch64_generic/luci/packages.adb
https://downloads.immortalwrt.org/releases/packages-${OPENWRT_SERIES}/aarch64_generic/packages/packages.adb
https://downloads.immortalwrt.org/releases/packages-${OPENWRT_SERIES}/aarch64_generic/routing/packages.adb
https://downloads.immortalwrt.org/releases/packages-${OPENWRT_SERIES}/aarch64_generic/telephony/packages.adb
EOF
echo "r3swrt: no local package indexes (official rootfs, series=$OPENWRT_SERIES)"

# Tier 1 + tier 2. Names already in the official rootfs are skipped;
# asking the feed for them as well can conflict with the installed
# version (ca-bundle, firewall i18n, ...). luci-i18n-adguardhome-zh-cn
# is not published on this ImmortalWrt feed, so it is not requested.
FEED_PACKAGES="
luci-app-openclash ruby ruby-yaml
adguardhome luci-app-adguardhome
luci-theme-argon
luci-app-rtp2httpd luci-i18n-rtp2httpd-zh-cn
luci-app-vlmcsd luci-i18n-vlmcsd-zh-cn
wireguard-tools luci-proto-wireguard
luci-app-ttyd luci-i18n-ttyd-zh-cn
luci-i18n-firewall-zh-cn luci-i18n-package-manager-zh-cn
openssh-sftp-server ca-bundle
git git-http vim-full iperf3 coremark qrencode
"
REQUESTED=()
for pkg in $FEED_PACKAGES; do
    if grep -qx "$pkg" "$INSTALLED_NAMES"; then
        echo "r3swrt: keep installed $pkg"
    else
        REQUESTED+=("$pkg")
    fi
done

# Pinned local packages: filename sha256 url
PINNED="
lucky-2.27.2-r1.apk 74a412c96af7b1fcd9d14485393a294353c91aa14ae41ae9cfcb7ab7b8ae4389 https://raw.githubusercontent.com/wukongdaily/apk/3afe3eff1c59757d41df99496ec808a86518ce25/run/arm64/lucky/lucky-2.27.2-r1.apk
luci-app-lucky-3.0.3-r15.apk a205d32cd33d6b660e322f14627dd7cd1c68bb4f761dcf808937ce8a8644830b https://raw.githubusercontent.com/wukongdaily/apk/3afe3eff1c59757d41df99496ec808a86518ce25/run/arm64/lucky/luci-app-lucky-3.0.3-r15.apk
luci-i18n-lucky-zh-cn.apk c3d424234c866416b41a249b8907111a5892dcbd534acc25922bf309aa60b692 https://raw.githubusercontent.com/wukongdaily/apk/3afe3eff1c59757d41df99496ec808a86518ce25/run/arm64/lucky/luci-i18n-lucky-zh-cn-26.021.55893%7E28c17bc.apk
luci-theme-aurora-0.11.0-r20260208.apk 0e07aeb2d47273d15d6d499e037dac74089ddd500d13c004e636efd86bebccca https://raw.githubusercontent.com/wukongdaily/apk/3afe3eff1c59757d41df99496ec808a86518ce25/run/arm64/aurora/luci-theme-aurora-0.11.0-r20260208.apk
"
# NOTE: aurora/argon theme *config* plugins are intentionally excluded
# (user direction 2026-12-31); only the themes themselves are installed.

mkdir -p "$WORK/pkgs"
LOCAL_FILES=()
while read -r fname sha url; do
    [ -n "$fname" ] || continue
    curl -fsSL --retry 5 --retry-delay 3 -o "$WORK/pkgs/$fname" "$url"
    echo "$sha  $WORK/pkgs/$fname" | sha256sum -c - >/dev/null \
        || { echo "ERROR: sha256 mismatch for $fname" >&2; exit 1; }
    LOCAL_FILES+=("$WORK/pkgs/$fname")
    echo "r3swrt: pinned $fname verified"
done <<< "$PINNED"
if [ -n "${R3SWRT_EXTRA_APKS:-}" ]; then
    for extra in $R3SWRT_EXTRA_APKS; do
        [ -f "$extra" ] || { echo "ERROR: extra apk missing: $extra" >&2; exit 1; }
        LOCAL_FILES+=("$extra")
        echo "r3swrt: extra apk $extra"
    done
fi

# --- install ---------------------------------------------------------------
# --allow-untrusted: feed indexes are signed but we do not ship the
# ImmortalWrt/OpenWrt keys in the build job; integrity for pinned files
# is via sha256 above, feed packages via TLS. --no-scripts: postinst
# scripts must not run on the build host; we run the new ones below
# with IPKG_INSTROOT set, exactly like ImageBuilder's prepare_rootfs.
apk_root --repositories-file "$WORK/repositories" \
    add --arch aarch64_generic --allow-untrusted --no-scripts \
    ${REQUESTED[@]+"${REQUESTED[@]}"} "${LOCAL_FILES[@]}"

# --- postinst for newly added packages only --------------------------------
if [ -f "$ROOTFS/lib/apk/db/scripts.tar" ]; then
    tar -tf "$ROOTFS/lib/apk/db/scripts.tar" | sort > "$WORK/scripts-after.txt" || true
    comm -13 "$WORK/scripts-before.txt" "$WORK/scripts-after.txt" \
        | grep '\.post-install$' > "$WORK/scripts-new.txt" || true
    if [ -s "$WORK/scripts-new.txt" ]; then
        mkdir -p "$WORK/scripts"
        tar -xf "$ROOTFS/lib/apk/db/scripts.tar" -C "$WORK/scripts" \
            -T "$WORK/scripts-new.txt" 2>/dev/null || true
        while read -r s; do
            [ -f "$WORK/scripts/$s" ] || continue
            echo "r3swrt: post-install $s"
            IPKG_INSTROOT="$ROOTFS" bash "$WORK/scripts/$s" || true
        done < "$WORK/scripts-new.txt"
    fi
fi

# --- enable newly added services -------------------------------------------
ls "$ROOTFS/etc/init.d" 2>/dev/null | sort > "$WORK/init-after.txt" || true
comm -13 "$WORK/init-before.txt" "$WORK/init-after.txt" > "$WORK/init-new.txt" || true
while read -r svc; do
    [ -n "$svc" ] || continue
    if grep -q "rc.common" "$ROOTFS/etc/init.d/$svc" 2>/dev/null; then
        echo "r3swrt: enable service $svc"
        IPKG_INSTROOT="$ROOTFS" bash "$ROOTFS/etc/rc.common" \
            "$ROOTFS/etc/init.d/$svc" enable || true
    fi
done < "$WORK/init-new.txt"

# --- audit: only additions, no swaps/removals ------------------------------
apk_root list --installed 2>/dev/null | awk '{print $1}' | sort > "$WORK/after.txt"
removed="$(comm -23 "$WORK/before.txt" "$WORK/after.txt")"
if [ -n "$removed" ]; then
    echo "ERROR: injection removed/replaced official packages:" >&2
    echo "$removed" >&2
    exit 1
fi
echo "r3swrt: injected packages:"
comm -13 "$WORK/before.txt" "$WORK/after.txt" | sed 's/^/  + /'
echo "r3swrt: prebuilt injection done, $(wc -l < "$WORK/after.txt") packages total"
