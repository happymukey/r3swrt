#!/bin/bash
# r3swrt prebuilt package injection (layered scheme, approved 2026-12-31).
#
# Runs in the build_img job after the compiled rootfs is unpacked and
# before ./build.sh sd-img copies it into the image. Tier 1 (extra
# LuCI/Go packages) and tier 2 (non-essential default userspace) are
# installed from prebuilt .apk feeds instead of being compiled:
#   - ImmortalWrt packages-25.12 feed only (openclash, adguardhome,
#     rtp2httpd, vlmcsd, argon, openvpn, easy-rsa, ruby, ...)
#   - pinned local .apk files for lucky + aurora (not in that feed),
#     version-locked to a wukongdaily/apk commit with sha256 checks,
#     the same source the AutoBuildImmortalWrt friendly branch uses.
# Tier 3 (base system) and tier 4 (kmods/kernel/U-Boot) are compiled
# with the FriendlyArm base and are never pulled: upstream feeds are
# built for kernel 6.12, this firmware runs the vendor 6.1 kernel.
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

# Official-rootfs builds remove unused FriendlyWrt services first
# (scripts/remove-official-services.sh). Snapshot after that removal so
# the audit below treats those deletions as already done, and so
# INSTALLED_NAMES / optional pins never re-lock Aria2, Samba, UPnP, ...
# --- snapshot before -------------------------------------------------------
apk_root list --installed 2>/dev/null | awk '{print $1}' | sort > "$WORK/before.txt"
ls "$ROOTFS/etc/init.d" 2>/dev/null | sort > "$WORK/init-before.txt" || true
if [ -f "$ROOTFS/lib/apk/db/scripts.tar" ]; then
    tar -tf "$ROOTFS/lib/apk/db/scripts.tar" | sort > "$WORK/scripts-before.txt" || true
else
    : > "$WORK/scripts-before.txt"
fi
echo "r3swrt: $(wc -l < "$WORK/before.txt") packages in compiled rootfs"

# Pin EVERY compiled package (name=version). apk would otherwise upgrade
# FriendlyWrt libs to whatever is newer on the ImmortalWrt feed. New
# packages may be added; nothing already in the official rootfs may move.
# The compiled packages.adb indexes (shipped next to the rootfs) satisfy
# those exact versions. The ImmortalWrt feed is only for packages that
# were not compiled.
PINS=()
INSTALLED_NAMES="$WORK/installed-names.txt"
INSTALLED_DB="$ROOTFS/lib/apk/db/installed"
[ -f "$INSTALLED_DB" ] || { echo "ERROR: no $INSTALLED_DB" >&2; exit 1; }
: > "$INSTALLED_NAMES"
while IFS=$'\t' read -r name ver; do
    [ -n "$name" ] && [ -n "$ver" ] || continue
    PINS+=("${name}=${ver}")
    echo "$name" >> "$INSTALLED_NAMES"
done < <(awk '
    /^P:/ { p=$0; sub(/^P:[[:space:]]*/, "", p); next }
    /^V:/ && p != "" { v=$0; sub(/^V:[[:space:]]*/, "", v); print p "\t" v; p="" }
' "$INSTALLED_DB")
echo "r3swrt: pinning ${#PINS[@]} compiled packages (base will not be upgraded)"
if [ "${R3SWRT_OFFICIAL:-}" = 1 ]; then
    # Official rootfs versions are not in the ImmortalWrt index. Pinning
    # them makes the solver fail. `apk add` without --upgrade kept the
    # base in a simulate against this image; the audit below still
    # rejects any replacement.
    PINS=()
    echo "r3swrt: official rootfs, installing without version pins"
else
    [ "${#PINS[@]}" -gt 0 ] || { echo "ERROR: installed db had no packages to pin" >&2; exit 1; }
fi

# --- repositories ----------------------------------------------------------
# Local indexes first: they contain the official FriendlyWrt build.
# ImmortalWrt 25.12 after that, and no OpenWrt feed (a newer libubox /
# ucode / ca-bundle there would fight the pinned base).
# root-rockchip -> target-* -> build_dir -> friendlywrt. An unpacked
# official rootfs has no sibling bin/ of compiled indexes.
LOCAL_INDEXES=()
if [ "${R3SWRT_OFFICIAL:-}" != 1 ]; then
    FW_ROOT=""
    if [ -d "$ROOTFS/../../.." ]; then
        FW_ROOT="$(cd "$ROOTFS/../../.." && pwd)"
    fi
    if [ -n "$FW_ROOT" ] && [ -d "$FW_ROOT/bin" ]; then
        mapfile -t LOCAL_INDEXES < <(find "$FW_ROOT/bin" -name packages.adb | sort)
    fi
    if [ "${#LOCAL_INDEXES[@]}" -eq 0 ]; then
        echo "ERROR: no compiled packages.adb under ${FW_ROOT:-<unset>}/bin" >&2
        exit 1
    fi
fi
{
    if [ "${#LOCAL_INDEXES[@]}" -gt 0 ]; then
        printf '%s\n' "${LOCAL_INDEXES[@]}"
    fi
    cat <<'EOF'
https://downloads.immortalwrt.org/releases/packages-25.12/aarch64_generic/base/packages.adb
https://downloads.immortalwrt.org/releases/packages-25.12/aarch64_generic/luci/packages.adb
https://downloads.immortalwrt.org/releases/packages-25.12/aarch64_generic/packages/packages.adb
https://downloads.immortalwrt.org/releases/packages-25.12/aarch64_generic/routing/packages.adb
https://downloads.immortalwrt.org/releases/packages-25.12/aarch64_generic/telephony/packages.adb
EOF
} > "$WORK/repositories"
if [ "${#LOCAL_INDEXES[@]}" -gt 0 ]; then
    echo "r3swrt: local package indexes:"
    printf '  %s\n' "${LOCAL_INDEXES[@]}"
else
    echo "r3swrt: no local package indexes (official rootfs)"
fi

# Tier 1 + tier 2. Names already in the official rootfs are left pinned;
# asking the feed for them as well conflicts with the pin (ca-bundle,
# firewall i18n, ...). luci-i18n-adguardhome-zh-cn is not published on
# this ImmortalWrt feed, so it is not requested.
FEED_PACKAGES="
luci-app-openclash ruby ruby-yaml
adguardhome luci-app-adguardhome
luci-theme-argon
luci-app-rtp2httpd luci-i18n-rtp2httpd-zh-cn
luci-app-vlmcsd luci-i18n-vlmcsd-zh-cn
wireguard-tools luci-proto-wireguard
openvpn-openssl openvpn-easy-rsa luci-app-openvpn-server luci-i18n-openvpn-server-zh-cn
luci-app-ttyd luci-i18n-ttyd-zh-cn
luci-i18n-firewall-zh-cn luci-i18n-package-manager-zh-cn
openssh-sftp-server ca-bundle
git git-http vim-full iperf3 coremark qrencode
"
REQUESTED=()
for pkg in $FEED_PACKAGES; do
    if [ "${R3SWRT_OFFICIAL:-}" = 1 ] && [[ "$pkg" == *openvpn* ]]; then
        # ImmortalWrt openvpn 2.7 depends on kmod-ovpn-backports. The
        # official 6.1 kernel has tun.ko and wireguard.ko, not ovpn.ko.
        echo "r3swrt: skip $pkg (official kernel has no ovpn module)"
        continue
    fi
    if grep -qx "$pkg" "$INSTALLED_NAMES"; then
        echo "r3swrt: keep compiled $pkg"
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
    ${REQUESTED[@]+"${REQUESTED[@]}"} "${LOCAL_FILES[@]}" "${PINS[@]}"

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
    echo "ERROR: injection removed/replaced compiled packages:" >&2
    echo "$removed" >&2
    exit 1
fi
echo "r3swrt: injected packages:"
comm -13 "$WORK/before.txt" "$WORK/after.txt" | sed 's/^/  + /'
echo "r3swrt: prebuilt injection done, $(wc -l < "$WORK/after.txt") packages total"
