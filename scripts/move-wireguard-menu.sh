#!/bin/bash
# Move the LuCI WireGuard status page from Status to Services.
# Only the menu path changes; ACL luci-wireguard.json is left intact.
#
# Usage: move-wireguard-menu.sh <rootfs-dir>
set -euo pipefail

ROOTFS="${1:?usage: move-wireguard-menu.sh <rootfs-dir>}"
ROOTFS="$(cd "$ROOTFS" && pwd)"
MENU="$ROOTFS/usr/share/luci/menu.d/luci-proto-wireguard.json"
ACL="$ROOTFS/usr/share/rpcd/acl.d/luci-wireguard.json"

if [ ! -f "$MENU" ]; then
    echo "r3swrt: luci-proto-wireguard menu not present yet, skip"
    exit 0
fi

if grep -q '"admin/status/wireguard"' "$MENU"; then
    sed -i 's|"admin/status/wireguard"|"admin/services/wireguard"|' "$MENU"
    echo "r3swrt: moved WireGuard LuCI menu to admin/services/wireguard"
elif grep -q '"admin/services/wireguard"' "$MENU"; then
    echo "r3swrt: WireGuard LuCI menu already under Services"
else
    echo "ERROR: unexpected WireGuard menu layout in $MENU" >&2
    cat "$MENU" >&2
    exit 1
fi

if [ ! -f "$ACL" ]; then
    echo "ERROR: WireGuard ACL missing at $ACL" >&2
    exit 1
fi
echo "r3swrt: WireGuard ACL left intact"
