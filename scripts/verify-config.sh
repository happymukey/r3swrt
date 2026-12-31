#!/bin/bash
# Fail the build loudly if any required package was silently dropped
# by defconfig (unknown package name, missing dependency, feed change).
# Usage: verify-config.sh <path-to-friendlywrt/.config>
set -euo pipefail

CONFIG="${1:?usage: verify-config.sh <friendlywrt/.config>}"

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

missing=0
for pkg in $REQUIRED; do
    if grep -qx "CONFIG_PACKAGE_${pkg}=y" "$CONFIG"; then
        echo "OK      $pkg"
    else
        echo "MISSING $pkg (not =y in $CONFIG)"
        missing=1
    fi
done

for pkg in $INJECTED; do
    if grep -qx "CONFIG_PACKAGE_${pkg}=y" "$CONFIG"; then
        echo "REVIVED $pkg (prebuilt-injected package back in compile config)" >&2
        missing=1
    else
        echo "OK      $pkg not compiled (prebuilt injection)"
    fi
done

# Reverse gate: fast-build disables must survive defconfig. If BUILDBOT
# defaults revived any of these, fail now instead of timing out at 5h.
for sym in CONFIG_ALL_KMODS CONFIG_ALL_NONSHARED CONFIG_BPF_TOOLCHAIN_BUILD_LLVM CONFIG_SDK_LLVM_BPF CONFIG_USE_LLVM_BUILD; do
    if grep -qx "${sym}=y" "$CONFIG"; then
        echo "REVIVED $sym (fast-build disable lost in defconfig)" >&2
        missing=1
    else
        echo "OK      $sym off"
    fi
done
if grep -qx "CONFIG_BPF_TOOLCHAIN_NONE=y" "$CONFIG"; then
    echo "OK      CONFIG_BPF_TOOLCHAIN_NONE=y"
else
    echo "MISSING CONFIG_BPF_TOOLCHAIN_NONE=y" >&2
    missing=1
fi

if [ "$missing" -ne 0 ]; then
    echo "r3swrt: config verification failed, refusing to build" >&2
    exit 1
fi
echo "r3swrt: all required packages selected"
