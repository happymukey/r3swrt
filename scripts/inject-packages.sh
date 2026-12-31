#!/bin/bash
# r3swrt customization hook.
# Sourced from the FriendlyWrt project root (./project) before
# "DEBUG_DOT_CONFIG=1 ./build.sh friendlywrt", exactly where upstream
# Actions-FriendlyWrt sources scripts/custome_config.sh.
#
# Rules for this project:
#   1. Hardware bottom layer stays 100% FriendlyElec official:
#      kernel-rockchip (nanopi6-v6.1.y), uboot-rockchip, rkbin,
#      device/friendlyelec/rk3566/base.mk and sd-fuse are untouched.
#   2. We only (a) drop third-party LuCI packages into
#      friendlywrt/package/r3swrt/ and (b) append one config fragment
#      configs/rockchip/07-r3swrt selecting the packages.
set -euo pipefail

# Upstream customization, kept verbatim from
# friendlyarm/Actions-FriendlyWrt scripts/custome_config.sh
sed -i -e '/CONFIG_MAKE_TOOLCHAIN=y/d' configs/rockchip/01-nanopi
sed -i -e 's/CONFIG_IB=y/# CONFIG_IB is not set/g' configs/rockchip/01-nanopi
sed -i -e 's/CONFIG_SDK=y/# CONFIG_SDK is not set/g' configs/rockchip/01-nanopi


# --- fast build pruning -----------------------------------------------------
# Ported from happymukey/AutoBuildFriendlyWrt scripts/custome_config.sh
# (fast_build, proven to finish rootfs in ~2h36m on GitHub-hosted runners,
# vs full builds cancelled at the 6h job limit). Only unselected kmods,
# the LLVM BPF toolchain and unused default userspace packages are pruned;
# R3S drivers and selected packages are unaffected. Hardware bottom layer
# (kernel, U-Boot, DTS, device config) is not touched.
PRUNE_PKGS=(
    adblock aria2 aria2-openssl collectd ddns-scripts ddns-scripts-services
    hd-idle minidlna miniupnpd miniupnpd-nftables nlbwmon samba4-libs
    samba4-server smartdns sqm-scripts vsftpd watchcat
    luci-app-adblock luci-app-aria2 luci-app-commands luci-app-ddns
    luci-app-hd-idle luci-app-minidlna luci-app-nlbwmon luci-app-samba4
    luci-app-smartdns luci-app-sqm luci-app-statistics luci-app-upnp
    luci-app-watchcat luci-theme-material luci-theme-openwrt-2020
)
if [ -f configs/rockchip/01-nanopi ]; then
    for pkg in "${PRUNE_PKGS[@]}"; do
        sed -i -E "/^CONFIG_PACKAGE_${pkg}(=y| is not set)?$/d" configs/rockchip/01-nanopi
        sed -i -E "/^# CONFIG_PACKAGE_${pkg} is not set$/d" configs/rockchip/01-nanopi
    done
    sed -i -E '/^#? ?CONFIG_PACKAGE_collectd-mod-/d' configs/rockchip/01-nanopi
    sed -i -E '/^CONFIG_ALL_KMODS=y$/d' configs/rockchip/01-nanopi
    sed -i -E '/^CONFIG_ALL_NONSHARED=y$/d' configs/rockchip/01-nanopi
    sed -i -E '/^CONFIG_BPF_TOOLCHAIN_BUILD_LLVM=y$/d' configs/rockchip/01-nanopi
    sed -i -E '/^CONFIG_HAS_BPF_TOOLCHAIN=y$/d' configs/rockchip/01-nanopi
    sed -i -E '/^CONFIG_NEED_BPF_TOOLCHAIN=y$/d' configs/rockchip/01-nanopi
    sed -i -E '/^CONFIG_USE_LLVM_BUILD=y$/d' configs/rockchip/01-nanopi
    sed -i -E '/^CONFIG_SDK_LLVM_BPF=y$/d' configs/rockchip/01-nanopi
fi
if [ -f configs/rockchip/02-luci_lang ]; then
    sed -i -E '/^CONFIG_LUCI_LANG_/ { /zh_Hans=y$/! { /en=y$/! d } }' configs/rockchip/02-luci_lang
fi
if [ -f configs/rockchip/03-custom ]; then
    sed -i -E '/^#? ?CONFIG_PACKAGE_luci-app-diskman/d' configs/rockchip/03-custom
    sed -i -E '/^#? ?CONFIG_PACKAGE_luci-i18n-diskman-zh-cn/d' configs/rockchip/03-custom
    sed -i -E '/^#? ?CONFIG_PACKAGE_smartmontools(=y| is not set)?$/d' configs/rockchip/03-custom
fi
if [ -f scripts/mk-friendlywrt.sh ]; then
    sed -i -E 's|^([[:space:]]*)(echo[[:space:]]+CONFIG_ALL_KMODS=y[[:space:]]*>>[[:space:]]*\.config)|\1# \2|' scripts/mk-friendlywrt.sh
fi
echo "r3swrt: fast-build pruning applied"

# --- third-party package sources -------------------------------------------
PKG_DIR=friendlywrt/package/r3swrt
mkdir -p "$PKG_DIR"

clone_pkg() {
    # $1 = repo url, $2 = branch, $3 = destination dir
    if [ ! -d "$3/.git" ]; then
        git clone --depth 1 -b "$2" "$1" "$3"
    fi
    echo "r3swrt: $3 @ $(git -C "$3" rev-parse --short HEAD)"
}

# OpenClash: dev branch is where current releases (0.48.x) are built.
clone_pkg https://github.com/vernesong/OpenClash.git dev "$PKG_DIR/OpenClash"
# Lucky: official core + LuCI panel, supports 25.12/APK.
clone_pkg https://github.com/gdy666/luci-app-lucky.git main "$PKG_DIR/lucky-src"
# AdGuard Home + OpenVPN server LuCI panels from ImmortalWrt luci
# (openwrt-25.12), the same source happymukey/AutoBuildFriendlyWrt uses
# for its FriendlyWrt builds. Core binaries come from the packages feed.
if [ ! -d "$PKG_DIR/luci-app-adguardhome" ]; then
    rm -rf /tmp/immortalwrt-luci
    git clone --depth 1 --filter=blob:none --sparse -b openwrt-25.12 \
        https://github.com/immortalwrt/luci.git /tmp/immortalwrt-luci
    git -C /tmp/immortalwrt-luci sparse-checkout set \
        applications/luci-app-adguardhome applications/luci-app-openvpn-server
    for app in luci-app-adguardhome luci-app-openvpn-server; do
        cp -a "/tmp/immortalwrt-luci/applications/$app" "$PKG_DIR/$app"
        sed -i 's|include \.\./\.\./luci\.mk|include $(TOPDIR)/feeds/luci/luci.mk|g' \
            "$PKG_DIR/$app/Makefile"
    done
    # Avoid apk file-ownership conflict with openvpn-openssl
    # (both ship /etc/config/openvpn).
    rm -f "$PKG_DIR/luci-app-openvpn-server/root/etc/config/openvpn"
    echo "r3swrt: immortalwrt/luci @ $(git -C /tmp/immortalwrt-luci rev-parse --short HEAD)"
    rm -rf /tmp/immortalwrt-luci
fi


# --- software synced from happymukey/AutoBuildImmortalWrt friendly branch ---
# Aurora theme + config (eamonxg), same as friendly branch enables.
clone_pkg https://github.com/eamonxg/luci-theme-aurora.git master "$PKG_DIR/luci-theme-aurora"
clone_pkg https://github.com/eamonxg/luci-app-aurora-config.git master "$PKG_DIR/luci-app-aurora-config"
# rtp2httpd + vlmcsd LuCI apps from immortalwrt/luci, cores from
# immortalwrt/packages (friendly branch enables rtp2httpd and vlmcsd i18n).
if [ ! -d "$PKG_DIR/luci-app-rtp2httpd" ]; then
    rm -rf /tmp/immortalwrt-luci2 /tmp/immortalwrt-packages
    git clone --depth 1 --filter=blob:none --sparse -b openwrt-25.12 \
        https://github.com/immortalwrt/luci.git /tmp/immortalwrt-luci2
    git -C /tmp/immortalwrt-luci2 sparse-checkout set \
        applications/luci-app-rtp2httpd applications/luci-app-vlmcsd
    for app in luci-app-rtp2httpd luci-app-vlmcsd; do
        cp -a "/tmp/immortalwrt-luci2/applications/$app" "$PKG_DIR/$app"
        sed -i 's|include \.\./\.\./luci\.mk|include $(TOPDIR)/feeds/luci/luci.mk|g' \
            "$PKG_DIR/$app/Makefile"
    done
    git clone --depth 1 --filter=blob:none --sparse -b openwrt-25.12 \
        https://github.com/immortalwrt/packages.git /tmp/immortalwrt-packages
    git -C /tmp/immortalwrt-packages sparse-checkout set net/rtp2httpd net/vlmcsd
    cp -a /tmp/immortalwrt-packages/net/rtp2httpd "$PKG_DIR/rtp2httpd"
    cp -a /tmp/immortalwrt-packages/net/vlmcsd "$PKG_DIR/vlmcsd"
    echo "r3swrt: immortalwrt rtp2httpd/vlmcsd synced"
    rm -rf /tmp/immortalwrt-luci2 /tmp/immortalwrt-packages
fi
# OpenClash Mihomo Smart core + Geo data preinstalled, as friendly branch.
mkdir -p friendlywrt/files/etc/openclash/core
if [ ! -f friendlywrt/files/etc/openclash/core/clash_meta ]; then
    curl -fsSL --retry 5 --retry-delay 3 \
        https://raw.githubusercontent.com/vernesong/OpenClash/core/master/smart/clash-linux-arm64.tar.gz \
        | tar xOz > friendlywrt/files/etc/openclash/core/clash_meta
    chmod +x friendlywrt/files/etc/openclash/core/clash_meta
    curl -fsSL --retry 5 --retry-delay 3 \
        https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat \
        -o friendlywrt/files/etc/openclash/GeoIP.dat
    curl -fsSL --retry 5 --retry-delay 3 \
        https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat \
        -o friendlywrt/files/etc/openclash/GeoSite.dat
    echo "r3swrt: OpenClash smart core + Geo data preinstalled"
fi

# --- package selection ------------------------------------------------------
# $R3SWRT_ROOT is the r3swrt repository checkout (set by the workflow).
cp "$R3SWRT_ROOT/configs/07-r3swrt" configs/rockchip/07-r3swrt
echo "r3swrt: installed configs/rockchip/07-r3swrt"
