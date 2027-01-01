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
#   2. We only (a) prune the compile config, (b) append one config
#      fragment configs/rockchip/07-r3swrt selecting the compiled
#      tier 3/4 packages, and (c) drop the OpenClash core + Geo data
#      into friendlywrt/files/. Tier 1/2 userspace is installed from
#      prebuilt .apk packages later (scripts/inject-prebuilt.sh).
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
#
# FriendlyWrt master-v25.12 configs/rockchip/01-nanopi enables the ten
# user-disabled services as CONFIG_PACKAGE_<name>=y. Deleting those lines
# is not enough: configs/07-r3swrt then forces "# ... is not set", and
# verify-config.sh fails the build if defconfig selected any of them.
PRUNE_PKGS=(
    adblock aria2 aria2-openssl ariang luci-app-ariang webui-aria2
    collectd ddns-scripts ddns-scripts-services
    hd-idle minidlna miniupnpd miniupnpd-nftables miniupnpd-iptables
    nlbwmon samba4-libs samba4-server samba4-client samba4-admin samba4-utils
    ksmbd-server ksmbd-avahi-service ksmbd-hotplug kmod-fs-ksmbd wsdd2
    smartdns sqm-scripts vsftpd watchcat
    libexif libffmpeg libffmpeg-audio-dec libffmpeg-mini libflac libid3tag
    libjpeg-turbo libogg libvorbis luci-lib-chartjs
    luci-app-adblock luci-app-aria2 luci-app-commands luci-app-ddns
    luci-app-hd-idle luci-app-minidlna luci-app-nlbwmon luci-app-samba4
    luci-app-ksmbd luci-app-smartdns luci-app-sqm luci-app-statistics
    luci-app-upnp luci-app-watchcat luci-theme-material luci-theme-openwrt-2020
    luci-app-ttyd ttyd openssh-sftp-server git git-http
    vim-full vim-runtime iperf iperf3 coremark qrencode
)
if [ -f configs/rockchip/01-nanopi ]; then
    for pkg in "${PRUNE_PKGS[@]}"; do
        sed -i -E "/^CONFIG_PACKAGE_${pkg}(=y| is not set)?$/d" configs/rockchip/01-nanopi
        sed -i -E "/^# CONFIG_PACKAGE_${pkg} is not set$/d" configs/rockchip/01-nanopi
    done
    # Family prefixes: ddns-scripts*, samba4*, ksmbd*, miniupnpd*, aria2*,
    # plus LuCI apps / i18n that 01-nanopi or defconfig may attach.
    sed -i -E '/^#? ?CONFIG_PACKAGE_(aria2|ariang|webui-aria2|ddns-scripts|hd-idle|nlbwmon|watchcat|adblock|minidlna|samba4|ksmbd|kmod-fs-ksmbd|smartdns|miniupnpd|wsdd2)([=[:space:]-]|$)/d' configs/rockchip/01-nanopi
    sed -i -E '/^#? ?CONFIG_PACKAGE_luci-app-(aria2|ariang|ddns|hd-idle|nlbwmon|watchcat|adblock|minidlna|samba4|ksmbd|smartdns|upnp)(=y| is not set)?$/d' configs/rockchip/01-nanopi
    sed -i -E '/^#? ?CONFIG_PACKAGE_luci-i18n-(aria2|ariang|ddns|hd-idle|nlbwmon|watchcat|adblock|minidlna|samba4|ksmbd|smartdns|upnp)-/d' configs/rockchip/01-nanopi
    # Orphaned libraries that 01-nanopi selects only for the disabled services.
    sed -i -E '/^#? ?CONFIG_PACKAGE_(libexif|libffmpeg|libffmpeg-audio-dec|libffmpeg-mini|libflac|libid3tag|libjpeg-turbo|libogg|libvorbis|luci-lib-chartjs)(=y| is not set)?$/d' configs/rockchip/01-nanopi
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

# --- third-party packages: prebuilt injection, not compiled ---------------
# Tier 1/2 userspace (OpenClash panel, AdGuard Home, Lucky, themes,
# rtp2httpd, vlmcsd, WireGuard/OpenVPN userland, ttyd, git, vim, ...)
# is installed from prebuilt .apk packages in the build_img job by
# scripts/inject-prebuilt.sh. Nothing is cloned into package/ anymore;
# only the OpenClash core + Geo data files are dropped into files/.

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

# Network defaults from AutoBuildImmortalWrt friendly branch
# (its 99-custom.sh): R3S WAN=eth1, LAN=eth0 on br-lan, LAN address
# 192.168.2.254 (FriendlyWrt stock is 192.168.2.1). Hardware layer
# (kernel, DTS, drivers) stays FriendlyArm official.
mkdir -p friendlywrt/files/etc/uci-defaults
cat > friendlywrt/files/etc/uci-defaults/99-r3swrt-network <<'EOF'
#!/bin/sh
# WAN / LAN mapping for NanoPi R3S, as friendly branch
uci set network.wan=interface
uci set network.wan.device='eth1'
uci set network.wan.proto='dhcp'
uci set network.wan6=interface
uci set network.wan6.device='eth1'
uci set network.wan6.proto='dhcpv6'
section=$(uci show network | awk -F '[.=]' '/\.@?device\[[0-9]+\]\.name=.br-lan.$/ {print $2; exit}')
if [ -n "$section" ]; then
    uci -q delete "network.$section.ports"
    uci add_list "network.$section.ports"='eth0'
fi
uci set network.lan.proto='static'
uci set network.lan.netmask='255.255.255.0'
uci set network.lan.ipaddr='192.168.2.254'
uci commit network
# ttyd / SSH reachable on all interfaces, as friendly branch
uci -q delete ttyd.@ttyd[0].interface
uci -q set dropbear.@dropbear[0].Interface=''
uci commit
exit 0
EOF
chmod 755 friendlywrt/files/etc/uci-defaults/99-r3swrt-network
echo "r3swrt: friendly-branch network defaults (WAN eth1, LAN eth0, 192.168.2.254)"

# Prebuilt apk (Lucky, Aurora, later updates) are unsigned. Match the
# friendly branch 25.x default: allow the LuCI package page to install them.
cat > friendlywrt/files/etc/uci-defaults/98-apk-untrusted <<'EOF'
#!/bin/sh
TARGET="/usr/libexec/package-manager-call"
[ -f "$TARGET" ] || exit 0
grep -q 'add --allow-untrusted' "$TARGET" || \
	sed -i 's/^[[:space:]]*action="add"$/                action="add --allow-untrusted"/' "$TARGET"
exit 0
EOF
chmod 755 friendlywrt/files/etc/uci-defaults/98-apk-untrusted
echo "r3swrt: LuCI will allow unsigned apk installs"

# First-boot cleanup of any leftover UCI/config from the disabled services,
# and a safety net that keeps WireGuard under LuCI Services.
cat > friendlywrt/files/etc/uci-defaults/96-r3swrt-wireguard-menu <<'EOF'
#!/bin/sh
MENU="/usr/share/luci/menu.d/luci-proto-wireguard.json"
[ -f "$MENU" ] || exit 0
sed -i 's|"admin/status/wireguard"|"admin/services/wireguard"|' "$MENU"
exit 0
EOF
chmod 755 friendlywrt/files/etc/uci-defaults/96-r3swrt-wireguard-menu

cat > friendlywrt/files/etc/uci-defaults/97-r3swrt-cleanup-disabled <<'EOF'
#!/bin/sh
# Drop leftover UCI configs from services that are not packaged.
for cfg in aria2 ddns hd-idle nlbwmon watchcat adblock minidlna \
           samba samba4 ksmbd smartdns upnpd; do
	[ -f "/etc/config/$cfg" ] && rm -f "/etc/config/$cfg"
	uci -q delete "$cfg" 2>/dev/null || true
done
uci commit >/dev/null 2>&1 || true
exit 0
EOF
chmod 755 friendlywrt/files/etc/uci-defaults/97-r3swrt-cleanup-disabled
echo "r3swrt: first-boot WireGuard Services menu + disabled-service cleanup"

# --- package selection ------------------------------------------------------
# $R3SWRT_ROOT is the r3swrt repository checkout (set by the workflow).
cp "$R3SWRT_ROOT/configs/07-r3swrt" configs/rockchip/07-r3swrt
echo "r3swrt: installed configs/rockchip/07-r3swrt"
