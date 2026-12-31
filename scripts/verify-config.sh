#!/bin/bash
# Fail the build loudly if any required package was silently dropped
# by defconfig (unknown package name, missing dependency, feed change).
# Usage: verify-config.sh <path-to-friendlywrt/.config>
set -euo pipefail

CONFIG="${1:?usage: verify-config.sh <friendlywrt/.config>}"

REQUIRED="
luci-app-openclash
adguardhome
luci-app-adguardhome
lucky
luci-app-lucky
kmod-wireguard
wireguard-tools
luci-proto-wireguard
openvpn-openssl
openvpn-easy-rsa
luci-app-openvpn-server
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

if [ "$missing" -ne 0 ]; then
    echo "r3swrt: required packages missing, refusing to build a firmware without them" >&2
    exit 1
fi
echo "r3swrt: all required packages selected"
