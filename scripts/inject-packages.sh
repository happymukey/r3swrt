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
# AdGuard Home LuCI panel (core binary comes from the packages feed).
clone_pkg https://github.com/kenzok78/luci-app-adguardhome.git main "$PKG_DIR/luci-app-adguardhome"

# --- package selection ------------------------------------------------------
# $R3SWRT_ROOT is the r3swrt repository checkout (set by the workflow).
cp "$R3SWRT_ROOT/configs/07-r3swrt" configs/rockchip/07-r3swrt
echo "r3swrt: installed configs/rockchip/07-r3swrt"
