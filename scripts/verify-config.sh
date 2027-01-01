#!/bin/bash
# Fail the build loudly if any required package was silently dropped
# by defconfig (unknown package name, missing dependency, feed change),
# or if a user-disabled service was revived into the compile config /
# packaged rootfs.
#
# Usage:
#   verify-config.sh <path-to-friendlywrt/.config>
#   verify-config.sh --rootfs <path-to-unpacked-rootfs>
set -euo pipefail

# Compiled tier 3/4: kernel modules must match the vendor 6.1 kernel.
REQUIRED="
kmod-tun
kmod-inet-diag
kmod-nft-tproxy
kmod-wireguard
luci-compat
ip-full
"

# Tier 1/2 packages are injected prebuilt in build_img; if defconfig
# pulled any of them back into the compile, fail now (that is the
# slow path this scheme exists to avoid).
INJECTED="
luci-app-openclash
ruby
adguardhome
luci-app-adguardhome
lucky
luci-app-lucky
wireguard-tools
luci-proto-wireguard
openvpn-openssl
luci-app-openvpn-server
luci-theme-aurora
luci-theme-argon
luci-app-rtp2httpd
luci-app-vlmcsd
luci-app-ttyd
ttyd
git
vim-full
iperf3
"

# Ten services the firmware must not compile or package. Prefix match
# covers backends (ddns-scripts*, samba4*, ksmbd*, miniupnpd*, aria2*),
# LuCI apps, and luci-i18n translations.
excluded_pkg() {
    local pkg="$1"
    case "$pkg" in
        aria2|aria2-*|ariang|ariang-*|webui-aria2|luci-app-aria2|luci-app-ariang|luci-i18n-aria2-*|luci-i18n-ariang-*)
            return 0 ;;
        ddns-scripts|ddns-scripts-*|luci-app-ddns|luci-i18n-ddns-*)
            return 0 ;;
        hd-idle|luci-app-hd-idle|luci-i18n-hd-idle-*)
            return 0 ;;
        nlbwmon|luci-app-nlbwmon|luci-i18n-nlbwmon-*|luci-lib-chartjs)
            return 0 ;;
        watchcat|luci-app-watchcat|luci-i18n-watchcat-*)
            return 0 ;;
        adblock|adblock-*|luci-app-adblock|luci-app-adblock-*|luci-i18n-adblock-*)
            return 0 ;;
        minidlna|luci-app-minidlna|luci-i18n-minidlna-*|libexif|libffmpeg|libffmpeg-*|libflac|libid3tag|libjpeg-turbo|libogg|libvorbis)
            return 0 ;;
        samba4|samba4-*|luci-app-samba4|luci-i18n-samba4-*|ksmbd|ksmbd-*|kmod-fs-ksmbd|luci-app-ksmbd|luci-i18n-ksmbd-*|wsdd2)
            return 0 ;;
        smartdns|luci-app-smartdns|luci-i18n-smartdns-*)
            return 0 ;;
        miniupnpd|miniupnpd-*|luci-app-upnp|luci-i18n-upnp-*)
            return 0 ;;
    esac
    return 1
}

verify_dotconfig() {
    local config="$1"
    local missing=0
    local pkg sym revived

    for pkg in $REQUIRED; do
        if grep -qx "CONFIG_PACKAGE_${pkg}=y" "$config"; then
            echo "OK      $pkg"
        else
            echo "MISSING $pkg (not =y in $config)"
            missing=1
        fi
    done

    for pkg in $INJECTED; do
        if grep -qx "CONFIG_PACKAGE_${pkg}=y" "$config"; then
            echo "REVIVED $pkg (prebuilt-injected package back in compile config)" >&2
            missing=1
        else
            echo "OK      $pkg not compiled (prebuilt injection)"
        fi
    done

    # Reverse gate: fast-build disables must survive defconfig. If BUILDBOT
    # defaults revived any of these, fail now instead of timing out at 5h.
    for sym in CONFIG_ALL_KMODS CONFIG_ALL_NONSHARED CONFIG_BPF_TOOLCHAIN_BUILD_LLVM CONFIG_SDK_LLVM_BPF CONFIG_USE_LLVM_BUILD; do
        if grep -qx "${sym}=y" "$config"; then
            echo "REVIVED $sym (fast-build disable lost in defconfig)" >&2
            missing=1
        else
            echo "OK      $sym off"
        fi
    done
    if grep -qx "CONFIG_BPF_TOOLCHAIN_NONE=y" "$config"; then
        echo "OK      CONFIG_BPF_TOOLCHAIN_NONE=y"
    else
        echo "MISSING CONFIG_BPF_TOOLCHAIN_NONE=y" >&2
        missing=1
    fi

    revived=0
    while IFS= read -r line; do
        pkg="${line#CONFIG_PACKAGE_}"
        pkg="${pkg%%=*}"
        if excluded_pkg "$pkg"; then
            echo "INCLUDED $pkg (user-disabled service still selected in $config)" >&2
            revived=1
        fi
    done < <(grep -E '^CONFIG_PACKAGE_.+=(y|m)$' "$config" || true)
    if [ "$revived" -ne 0 ]; then
        missing=1
    else
        echo "OK      user-disabled services absent from compile config"
    fi

    if [ "$missing" -ne 0 ]; then
        echo "r3swrt: config verification failed, refusing to build" >&2
        exit 1
    fi
    echo "r3swrt: all required packages selected"
}

verify_rootfs() {
    local rootfs="$1"
    local db="$rootfs/lib/apk/db/installed"
    local missing=0
    local pkg name

    [ -d "$rootfs" ] || { echo "ERROR: rootfs not found: $rootfs" >&2; exit 1; }

    if [ -f "$db" ]; then
        while IFS= read -r pkg; do
            [ -n "$pkg" ] || continue
            if excluded_pkg "$pkg"; then
                echo "INCLUDED $pkg (user-disabled service present in $rootfs)" >&2
                missing=1
            fi
        done < <(awk '/^P:/ { p=$0; sub(/^P:[[:space:]]*/, "", p); print p }' "$db")
    elif [ -f "$rootfs/usr/lib/opkg/status" ]; then
        while IFS= read -r pkg; do
            [ -n "$pkg" ] || continue
            if excluded_pkg "$pkg"; then
                echo "INCLUDED $pkg (user-disabled service present in $rootfs)" >&2
                missing=1
            fi
        done < <(awk '/^Package:/ { print $2 }' "$rootfs/usr/lib/opkg/status")
    else
        echo "ERROR: no apk installed db or opkg status under $rootfs" >&2
        exit 1
    fi

    # Init scripts / LuCI leftovers if a package db entry was stripped.
    for name in aria2 ariang ddns hd-idle nlbwmon watchcat adblock minidlna \
                samba samba4 ksmbd smartdns miniupnpd upnpd wsdd2; do
        if [ -e "$rootfs/etc/init.d/$name" ]; then
            echo "INCLUDED init.d/$name (user-disabled service present in $rootfs)" >&2
            missing=1
        fi
    done

    # Leftover default configs / uci-defaults / LuCI menus for those services.
    for cfg in aria2 ddns hd-idle nlbwmon watchcat adblock minidlna \
               samba samba4 ksmbd smartdns upnpd; do
        if [ -e "$rootfs/etc/config/$cfg" ]; then
            echo "INCLUDED etc/config/$cfg (leftover config of a disabled service)" >&2
            missing=1
        fi
    done
    for app in aria2 ariang ddns hd-idle nlbwmon watchcat adblock minidlna \
               samba4 ksmbd smartdns upnp; do
        if [ -e "$rootfs/usr/share/luci/menu.d/luci-app-${app}.json" ]; then
            echo "INCLUDED luci menu luci-app-${app}.json (leftover of a disabled service)" >&2
            missing=1
        fi
    done
    if [ -d "$rootfs/etc/uci-defaults" ]; then
        while IFS= read -r f; do
            echo "INCLUDED ${f#$rootfs/} (leftover uci-defaults of a disabled service)" >&2
            missing=1
        done < <(find "$rootfs/etc/uci-defaults" -maxdepth 1 -type f \( \
            -name '*watchcat*' -o -name '*adblock*' -o -name '*aria2*' \
            -o -name '*ddns*' -o -name '*hd-idle*' -o -name '*nlbwmon*' \
            -o -name '*minidlna*' -o -name '*samba*' -o -name '*ksmbd*' \
            -o -name '*smartdns*' -o -name '*upnp*' -o -name '*miniupnpd*' \
        \) 2>/dev/null || true)
    fi

    # After luci-proto-wireguard is injected, the menu must sit under Services.
    local wg_menu="$rootfs/usr/share/luci/menu.d/luci-proto-wireguard.json"
    local wg_acl="$rootfs/usr/share/rpcd/acl.d/luci-wireguard.json"
    if [ -f "$wg_menu" ]; then
        if grep -q '"admin/status/wireguard"' "$wg_menu"; then
            echo "INCLUDED WireGuard still under LuCI Status" >&2
            missing=1
        elif ! grep -q '"admin/services/wireguard"' "$wg_menu"; then
            echo "MISSING WireGuard LuCI menu under Services" >&2
            missing=1
        else
            echo "OK      WireGuard LuCI menu under Services"
        fi
        if [ -f "$wg_acl" ]; then
            echo "OK      WireGuard ACL present"
        else
            echo "MISSING WireGuard ACL $wg_acl" >&2
            missing=1
        fi
    fi

    if [ "$missing" -ne 0 ]; then
        echo "r3swrt: rootfs verification failed, refusing to package" >&2
        exit 1
    fi
    echo "r3swrt: user-disabled services absent from rootfs"
}

if [ "${1:-}" = "--rootfs" ]; then
    verify_rootfs "${2:?usage: verify-config.sh --rootfs <rootfs-dir>}"
else
    CONFIG="${1:?usage: verify-config.sh <friendlywrt/.config>}"
    verify_dotconfig "$CONFIG"
fi
