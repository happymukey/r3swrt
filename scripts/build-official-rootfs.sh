#!/bin/bash
# Pack r3swrt by injecting userspace into the official FriendlyWrt image.
# Kernel, U-Boot, rkbin and DTB stay the bytes FriendlyElec published.
# Nothing here compiles the 6.1 kernel or the OpenWrt base.
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    exec sudo -E bash "$0" "$@"
fi

REPO="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${R3SWRT_WORK:-$REPO/.official-work}"
ART="$REPO/artifact"
OFFICIAL_URL="https://github.com/friendlyarm/Actions-FriendlyWrt/releases/download/FriendlyWrt-2026-10-13/images-R3S-Series-FriendlyWrt-25.12.tgz"
OFFICIAL_SHA256="1c4b9b31fbef500765687a33115e2fd5df6e53a1cfbefce965e9534f3e9f5a96"
APK_STATIC_URL="https://dl-cdn.alpinelinux.org/alpine/edge/main/x86_64/apk-tools-static-3.0.15-r1.apk"
APK_STATIC_SHA256="36928484b59f36b321ab5bddc7332f6351c72fab841b53e777e52f9fa1e8a680"
# Root filesystem is the writable overlay. Official size is 1280 MiB;
# expand it to 5 GiB. userdata stays 1536 MiB, opt stays the grow tail.
ROOTFS_BLOCKS=1310720

rm -rf "$WORK"
mkdir -p "$WORK" "$ART"
cd "$WORK"

echo "r3swrt: download official R3S 25.12 image package"
curl -fL --retry 5 --retry-delay 2 -o images.tgz "$OFFICIAL_URL"
echo "$OFFICIAL_SHA256  images.tgz" | sha256sum -c -

tar --no-same-owner -xzf images.tgz
IMGDIR="$WORK/friendlywrt25-rk3566"
[ -f "$IMGDIR/rootfs.img" ] && [ -f "$IMGDIR/kernel.img" ] && [ -f "$IMGDIR/uboot.img" ]

echo "r3swrt: expand rootfs overlay to 5 GiB"
PARAM="$IMGDIR/parameter.txt"
python3 - "$PARAM" << 'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
text = p.read_text()
old = "0x00280000@0x00046000(rootfs),0x00300000@0x002c6000(userdata:grow),-@0x005c6000(opt:grow)"
new = "0x00A00000@0x00046000(rootfs),0x00300000@0x00A46000(userdata:grow),-@0x00D46000(opt:grow)"
if old not in text:
    raise SystemExit("parameter.txt rootfs layout not the expected official map")
p.write_text(text.replace(old, new, 1))
print(p.read_text())
PY
simg2img "$IMGDIR/rootfs.img" "$WORK/rootfs.raw"
mkdir -p "$WORK/mnt" "$WORK/rootfs"
mount -o loop "$WORK/rootfs.raw" "$WORK/mnt"
tar -C "$WORK/mnt" -cf - . | tar -C "$WORK/rootfs" -xf -
umount "$WORK/mnt"
rm -f "$WORK/rootfs.raw"

# Drop unused FriendlyWrt extras before injection. Doing this first
# keeps inject-prebuilt.sh's installed-name snapshot and official
# no-pin path from seeing Aria2/DDNS/Samba/... as base packages.
echo "r3swrt: remove unused official services"
export R3SWRT_QEMU_ROOT="$WORK/rootfs"
bash "$REPO/scripts/remove-official-services.sh" \
    "$WORK/rootfs" "$WORK/rootfs/usr/bin/apk"

# Network defaults from the friendly branch, same as main.
mkdir -p "$WORK/rootfs/etc/uci-defaults"
cat > "$WORK/rootfs/etc/uci-defaults/99-r3swrt-network" << 'EOF'
#!/bin/sh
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
uci -q delete ttyd.@ttyd[0].interface
uci -q set dropbear.@dropbear[0].Interface=''
uci commit
exit 0
EOF
cat > "$WORK/rootfs/etc/uci-defaults/98-apk-untrusted" << 'EOF'
#!/bin/sh
TARGET="/usr/libexec/package-manager-call"
[ -f "$TARGET" ] || exit 0
grep -q 'add --allow-untrusted' "$TARGET" || \
	sed -i 's/^[[:space:]]*action="add"$/                action="add --allow-untrusted"/' "$TARGET"
exit 0
EOF
chmod 755 "$WORK/rootfs/etc/uci-defaults/99-r3swrt-network" \
    "$WORK/rootfs/etc/uci-defaults/98-apk-untrusted"

mkdir -p "$WORK/rootfs/etc/openclash/core"
if [ ! -f "$WORK/rootfs/etc/openclash/core/clash_meta" ]; then
    curl -fsSL --retry 5 --retry-delay 3 \
        https://raw.githubusercontent.com/vernesong/OpenClash/core/master/smart/clash-linux-arm64.tar.gz \
        | tar xOz > "$WORK/rootfs/etc/openclash/core/clash_meta"
    chmod +x "$WORK/rootfs/etc/openclash/core/clash_meta"
    curl -fsSL --retry 5 --retry-delay 3 \
        https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat \
        -o "$WORK/rootfs/etc/openclash/GeoIP.dat"
    curl -fsSL --retry 5 --retry-delay 3 \
        https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat \
        -o "$WORK/rootfs/etc/openclash/GeoSite.dat"
fi

# inet_diag.ko is already in the official kernel tree. The package
# kmod-inet-diag is not installed, and OpenClash depends on that name.
echo "r3swrt: dummy kmod-inet-diag (module already on disk)"
curl -fL --retry 5 --retry-delay 2 -o "$WORK/apk-tools-static.apk" "$APK_STATIC_URL"
echo "$APK_STATIC_SHA256  $WORK/apk-tools-static.apk" | sha256sum -c -
mkdir -p "$WORK/apkstatic"
tar -xOf "$WORK/apk-tools-static.apk" sbin/apk.static > "$WORK/apk.static" 2>/dev/null || true
if [ ! -s "$WORK/apk.static" ]; then
    # apk v3 container: let the official apk extract it
    qemu-aarch64-static -L "$WORK/rootfs" "$WORK/rootfs/usr/bin/apk" \
        extract --allow-untrusted --destination "$WORK/apkstatic" \
        "$WORK/apk-tools-static.apk"
    cp "$WORK/apkstatic/sbin/apk.static" "$WORK/apk.static"
fi
chmod +x "$WORK/apk.static"
"$WORK/apk.static" mkpkg --output "$WORK/kmod-inet-diag.apk" \
    --info name:kmod-inet-diag \
    --info version:6.1.141-r1 \
    --info arch:aarch64_generic \
    --info description:"inet_diag.ko shipped in the official FriendlyWrt kernel" \
    --info license:GPL-2.0 \
    --info origin:kernel

export R3SWRT_OFFICIAL=1
export R3SWRT_QEMU_ROOT="$WORK/rootfs"
export R3SWRT_EXTRA_APKS="$WORK/kmod-inet-diag.apk"
bash "$REPO/scripts/inject-prebuilt.sh" "$WORK/rootfs" "$WORK/rootfs/usr/bin/apk"

# After injection so dnsmasq-full (OpenClash) is the installed variant.
# Only uhttpd / dnsmasq / odhcpd move; libc, kernel, base-files stay.
echo "r3swrt: upgrade userspace packages for OpenWrt 25.12.7 advisories"
bash "$REPO/scripts/upgrade-security-packages.sh" \
    "$WORK/rootfs" "$WORK/rootfs/usr/bin/apk"

echo "r3swrt: move WireGuard LuCI menu to Services"
bash "$REPO/scripts/relocate-luci-wireguard.sh" "$WORK/rootfs"

echo "r3swrt: repack rootfs with enough inodes"
git clone --depth 1 -b kernel-6.1.y https://github.com/friendlyarm/sd-fuse_rk3566 "$WORK/sd-fuse"
INODES=$(( $(find "$WORK/rootfs" | wc -l) + 8192 ))
MKE2FS="$WORK/sd-fuse/tools/mke2fs"
[ -x "$MKE2FS" ] || MKE2FS="$WORK/sd-fuse/tools/$(uname -m)/mke2fs"
# FriendlyElec's mke2fs 1.45.4 segfaults while copying into a 5 GiB image.
# Make the official 1280 MiB filesystem, then grow it. Features stay intact.
MKE2FS_CONFIG="$WORK/sd-fuse/tools/mke2fs.conf" \
    "$MKE2FS" -0 -E android_sparse -t ext4 -L rootfs -M /root -b 4096 \
    -N "$INODES" -d "$WORK/rootfs" "$IMGDIR/rootfs.img" 327680

echo "r3swrt: grow rootfs filesystem to 5 GiB"
simg2img "$IMGDIR/rootfs.img" "$WORK/rootfs.raw"
truncate -s $((ROOTFS_BLOCKS * 4096)) "$WORK/rootfs.raw"
resize2fs "$WORK/rootfs.raw"
img2simg "$WORK/rootfs.raw" "$IMGDIR/rootfs.img"
rm -f "$WORK/rootfs.raw"

echo "r3swrt: check repacked rootfs is 5 GiB and still sparse"
python3 - "$IMGDIR/rootfs.img" "$ROOTFS_BLOCKS" << 'PY'
import struct, sys
data = open(sys.argv[1], "rb").read(28)
magic, major, minor, fhs, chs, blk, total_blks, chunks, csum = struct.unpack("<IHHHHIIII", data)
if magic != 0xED26FF3A or total_blks != int(sys.argv[2]):
    raise SystemExit(f"bad rootfs image magic={magic:#x} blocks={total_blks}")
print(f"rootfs {total_blks * blk / 1024 / 1024:.0f} MiB")
PY

echo "r3swrt: pack SD image from official kernel and U-Boot"
# mk-sd-image.sh reads ./tools and <script>/<osname>/parameter.txt,
# so the image dir has to sit inside the sd-fuse tree and we must run
# from there. Output lands in sd-fuse/out/.
ln -sfn "$IMGDIR" "$WORK/sd-fuse/friendlywrt25-rk3566"
mkdir -p "$WORK/sd-fuse/out"
# opt starts at 0xD46000 sectors. 8192 decimal MB leaves it about 1 GiB.
(
    cd "$WORK/sd-fuse"
    RAW_SIZE_MB=8192 SDFUSE_NONINTERACTIVE=y \
        ./mk-sd-image.sh friendlywrt25-rk3566 R3S-Series-r3swrt-official-25.12.img
)
mv "$WORK/sd-fuse/out/R3S-Series-r3swrt-official-25.12.img" \
    "$ART/R3S-Series-r3swrt-official-25.12.img"
gzip -f "$ART/R3S-Series-r3swrt-official-25.12.img"

tar -C "$WORK" -czf "$ART/images-R3S-Series-r3swrt-official-25.12.tgz" friendlywrt25-rk3566
(
    cd "$ART"
    sha256sum R3S-Series-r3swrt-official-25.12.img.gz \
        images-R3S-Series-r3swrt-official-25.12.tgz > SHA256SUMS.txt
    cat SHA256SUMS.txt
)
echo "r3swrt: official-rootfs image ready"
