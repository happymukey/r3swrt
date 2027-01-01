#!/bin/bash
# Remove leftover configs, uci-defaults, LuCI bits, and helper files that
# belong only to the ten user-disabled services. Safe to run on the
# compiled rootfs and again after prebuilt injection.
#
# Usage: cleanup-disabled-services.sh <rootfs-dir>
set -euo pipefail

ROOTFS="${1:?usage: cleanup-disabled-services.sh <rootfs-dir>}"
ROOTFS="$(cd "$ROOTFS" && pwd)"
[ -d "$ROOTFS" ] || { echo "ERROR: rootfs not found: $ROOTFS" >&2; exit 1; }

removed=0
rm_path() {
    local path="$1"
    if [ -e "$path" ] || [ -L "$path" ]; then
        rm -rf "$path"
        echo "r3swrt: removed leftover $path"
        removed=1
    fi
}

# UCI configs installed by the disabled backends.
for cfg in aria2 ddns hd-idle nlbwmon watchcat adblock minidlna \
           samba samba4 ksmbd smartdns upnpd; do
    rm_path "$ROOTFS/etc/config/$cfg"
done

# Service data directories / helper trees.
for dir in etc/adblock etc/smartdns etc/samba etc/ksmbd etc/nlbwmon \
           usr/share/nlbwmon usr/share/ddns usr/share/adblock \
           usr/lib/ddns var/etc/minidlna; do
    rm_path "$ROOTFS/$dir"
done

# Init scripts, hotplug, sysctl, cgi leftovers.
for init in aria2 ddns hd-idle nlbwmon watchcat adblock minidlna \
            samba samba4 ksmbd smartdns miniupnpd upnpd wsdd2; do
    rm_path "$ROOTFS/etc/init.d/$init"
done
rm_path "$ROOTFS/etc/hotplug.d/iface/30-nlbwmon"
rm_path "$ROOTFS/etc/hotplug.d/iface/50-miniupnpd"
rm_path "$ROOTFS/etc/sysctl.d/30-minidlna.conf"
rm_path "$ROOTFS/www/cgi-bin/adblock"
rm_path "$ROOTFS/usr/bin/aria2c"
rm_path "$ROOTFS/usr/bin/hd-idle"
rm_path "$ROOTFS/usr/bin/watchcat.sh"
rm_path "$ROOTFS/usr/sbin/nlbwmon"
rm_path "$ROOTFS/usr/sbin/nlbw"
rm_path "$ROOTFS/usr/sbin/minidlnad"
rm_path "$ROOTFS/usr/sbin/miniupnpd"
rm_path "$ROOTFS/usr/sbin/smartdns"
rm_path "$ROOTFS/usr/sbin/wsdd2"

# Package uci-defaults that only exist for the disabled services.
if [ -d "$ROOTFS/etc/uci-defaults" ]; then
    while IFS= read -r f; do
        rm_path "$f"
    done < <(find "$ROOTFS/etc/uci-defaults" -maxdepth 1 -type f \( \
        -name '*watchcat*' -o -name '*adblock*' -o -name '*aria2*' \
        -o -name '*ddns*' -o -name '*hd-idle*' -o -name '*nlbwmon*' \
        -o -name '*minidlna*' -o -name '*samba*' -o -name '*ksmbd*' \
        -o -name '*smartdns*' -o -name '*upnp*' -o -name '*miniupnpd*' \
        -o -name 'luci-app-aria2*' -o -name 'luci-app-ddns*' \
        -o -name 'luci-app-hd-idle*' -o -name 'luci-app-nlbwmon*' \
        -o -name 'luci-app-watchcat*' -o -name 'luci-app-adblock*' \
        -o -name 'luci-app-minidlna*' -o -name 'luci-app-samba4*' \
        -o -name 'luci-app-ksmbd*' -o -name 'luci-app-smartdns*' \
        -o -name 'luci-app-upnp*' \
    \) 2>/dev/null || true)
fi

# LuCI menu / ACL / view leftovers for the disabled apps.
for app in aria2 ariang ddns hd-idle nlbwmon watchcat adblock minidlna \
           samba4 ksmbd smartdns upnp; do
    rm_path "$ROOTFS/usr/share/luci/menu.d/luci-app-${app}.json"
    rm_path "$ROOTFS/usr/share/rpcd/acl.d/luci-app-${app}.json"
    rm_path "$ROOTFS/www/luci-static/resources/view/${app}"
    rm_path "$ROOTFS/usr/lib/lua/luci/controller/${app}.lua"
    rm_path "$ROOTFS/usr/lib/lua/luci/model/cbi/${app}"
    rm_path "$ROOTFS/usr/lib/lua/luci/i18n/${app}"
done

if [ "$removed" -eq 0 ]; then
    echo "r3swrt: no leftover files for disabled services"
else
    echo "r3swrt: disabled-service leftovers cleaned"
fi
