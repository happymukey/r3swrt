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
OFFICIAL_RELEASES_API="https://api.github.com/repos/friendlyarm/Actions-FriendlyWrt/releases?per_page=20"
# OFFICIAL_URL may be set by the caller to pin a specific package.
OFFICIAL_URL="${OFFICIAL_URL:-}"
OFFICIAL_SHA256=""
OFFICIAL_BASE_TAG=""
OFFICIAL_ASSET_NAME=""
APK_STATIC_URL="https://dl-cdn.alpinelinux.org/alpine/edge/main/x86_64/apk-tools-static-3.0.15-r1.apk"
APK_STATIC_SHA256="36928484b59f36b321ab5bddc7332f6351c72fab841b53e777e52f9fa1e8a680"
# rootfs is the overlay lower layer and stays the official 1280 MiB
# (327680 4K blocks). userdata is mounted as /overlay; expand that
# partition to 5 GiB. opt:grow remains the tail and fills leftover eMMC.
ROOTFS_BLOCKS=327680

rm -rf "$WORK"
mkdir -p "$WORK" "$ART"
cd "$WORK"

github_api_get() {
    local url="$1" dest="$2"
    local -a hdr=(
        -H "Accept: application/vnd.github+json"
        -H "X-GitHub-Api-Version: 2022-11-28"
        -H "User-Agent: r3swrt-official-rootfs"
    )
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        hdr+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
    fi
    curl -fsSL --retry 5 --retry-delay 2 "${hdr[@]}" -o "$dest" "$url"
}

echo "r3swrt: resolve latest FriendlyWrt R3S release asset"
if github_api_get "$OFFICIAL_RELEASES_API" "$WORK/friendlywrt-releases.json"; then
    :
elif [ -z "$OFFICIAL_URL" ]; then
    echo "ERROR: failed to query $OFFICIAL_RELEASES_API" >&2
    exit 1
else
    echo "r3swrt: GitHub Releases API unavailable; using OFFICIAL_URL override"
    rm -f "$WORK/friendlywrt-releases.json"
fi

mapfile -t official_resolved < <(
    python3 - "$WORK/friendlywrt-releases.json" "$OFFICIAL_URL" << 'PY'
import json
import re
import sys
from pathlib import Path
from urllib.parse import unquote, urlparse

releases_path, override_url = Path(sys.argv[1]), sys.argv[2]
ASSET_RE = re.compile(r"^images-R3S-Series-FriendlyWrt-.*\.tgz$")
VERSION_RE = re.compile(r"^images-R3S-Series-FriendlyWrt-(.+)\.tgz$")
PURE_VERSION_RE = re.compile(r"^\d+(?:\.\d+)*$")

def sha_from_digest(digest):
    if isinstance(digest, str) and digest.startswith("sha256:"):
        value = digest.split(":", 1)[1].strip().lower()
        if len(value) == 64 and all(c in "0123456789abcdef" for c in value):
            return value
    return ""

def tag_from_url(url):
    parts = urlparse(url).path.strip("/").split("/")
    if "download" in parts:
        idx = parts.index("download")
        if idx + 1 < len(parts) and parts[idx + 1]:
            return parts[idx + 1]
    return "custom"

def asset_name_from_url(url):
    name = unquote(urlparse(url).path.rstrip("/").split("/")[-1])
    return name

def version_key(name):
    match = VERSION_RE.fullmatch(name)
    version = match.group(1) if match else name
    numbers = tuple(int(part) for part in re.findall(r"\d+", version))
    # Same numeric version: prefer the unsuffixed image over variants such as -docker.
    pure = 1 if PURE_VERSION_RE.fullmatch(version) else 0
    return (numbers, pure, version)

releases = []
if releases_path.is_file() and releases_path.stat().st_size:
    try:
        data = json.loads(releases_path.read_text())
    except json.JSONDecodeError as exc:
        if not override_url:
            raise SystemExit(f"GitHub Releases API returned invalid JSON: {exc}") from exc
        data = None
    if isinstance(data, list):
        releases = data
    elif not override_url:
        raise SystemExit("GitHub Releases API did not return a release list")

def matching_assets(rel):
    found = []
    for asset in rel.get("assets") or []:
        name = asset.get("name") or ""
        if ASSET_RE.fullmatch(name) and asset.get("browser_download_url"):
            found.append(asset)
    return found

def newest_release_asset():
    ranked = []
    for rel in releases:
        if rel.get("draft"):
            continue
        assets = matching_assets(rel)
        if not assets:
            continue
        stamp = rel.get("published_at") or rel.get("created_at") or ""
        ranked.append((stamp, rel, assets))
    if not ranked:
        return None
    ranked.sort(key=lambda item: item[0], reverse=True)
    rel, assets = ranked[0][1], ranked[0][2]
    asset = max(assets, key=lambda item: version_key(item.get("name") or ""))
    return rel, asset

if override_url:
    tag = tag_from_url(override_url)
    name = asset_name_from_url(override_url)
    sha = ""
    matched = False
    for rel in releases:
        if rel.get("draft"):
            continue
        for asset in rel.get("assets") or []:
            url = asset.get("browser_download_url") or ""
            if url == override_url or (asset.get("name") == name and tag_from_url(url) == tag):
                tag = rel.get("tag_name") or tag
                name = asset.get("name") or name
                sha = sha_from_digest(asset.get("digest"))
                matched = True
                break
        if matched:
            break
    if not name:
        raise SystemExit("OFFICIAL_URL is missing an asset filename")
    print(tag)
    print(name)
    print(override_url)
    print(sha)
    raise SystemExit(0)

picked = newest_release_asset()
if not picked:
    raise SystemExit(
        "no non-draft FriendlyWrt release contains an asset matching "
        "^images-R3S-Series-FriendlyWrt-.*\\.tgz$"
    )
rel, asset = picked
tag = rel.get("tag_name") or ""
name = asset.get("name") or ""
url = asset.get("browser_download_url") or ""
if not tag or not name or not url:
    raise SystemExit("resolved FriendlyWrt release is missing tag, asset name, or download URL")
print(tag)
print(name)
print(url)
print(sha_from_digest(asset.get("digest")))
PY
)

if [ "${#official_resolved[@]}" -lt 3 ] || [ -z "${official_resolved[0]}" ] || [ -z "${official_resolved[1]}" ] || [ -z "${official_resolved[2]}" ]; then
    echo "ERROR: could not resolve the official FriendlyWrt R3S image" >&2
    exit 1
fi
OFFICIAL_BASE_TAG="${official_resolved[0]}"
OFFICIAL_ASSET_NAME="${official_resolved[1]}"
OFFICIAL_URL="${official_resolved[2]}"
OFFICIAL_SHA256="${official_resolved[3]:-}"
export OFFICIAL_BASE_TAG OFFICIAL_ASSET_NAME OFFICIAL_URL
printf '%s\n' "$OFFICIAL_BASE_TAG" > "$WORK/official-base-tag.txt"
printf '%s\n' "$OFFICIAL_ASSET_NAME" > "$WORK/official-asset-name.txt"
if [ -n "${GITHUB_ENV:-}" ]; then
    {
        echo "OFFICIAL_BASE_TAG=$OFFICIAL_BASE_TAG"
        echo "OFFICIAL_ASSET_NAME=$OFFICIAL_ASSET_NAME"
    } >> "$GITHUB_ENV"
fi
echo "r3swrt: official base $OFFICIAL_BASE_TAG"
echo "r3swrt: official asset $OFFICIAL_ASSET_NAME"
echo "r3swrt: official url $OFFICIAL_URL"

echo "r3swrt: download official R3S image package $OFFICIAL_ASSET_NAME"
curl -fL --retry 5 --retry-delay 2 -o images.tgz "$OFFICIAL_URL"
if [ ! -s images.tgz ]; then
    echo "ERROR: downloaded images.tgz is empty" >&2
    exit 1
fi
if [ -n "$OFFICIAL_SHA256" ]; then
    echo "$OFFICIAL_SHA256  images.tgz" | sha256sum -c -
else
    gzip -t images.tgz
    tar -tzf images.tgz >/dev/null
    echo "r3swrt: images.tgz is a valid gzip tarball"
fi

tar --no-same-owner -xzf images.tgz
IMGDIR=""
while IFS= read -r -d '' rootfs_img; do
    candidate="$(dirname "$rootfs_img")"
    if [ -f "$candidate/kernel.img" ] && [ -f "$candidate/uboot.img" ]; then
        if [ -n "$IMGDIR" ] && [ "$IMGDIR" != "$candidate" ]; then
            echo "ERROR: multiple unpacked image directories contain rootfs.img, kernel.img, and uboot.img" >&2
            exit 1
        fi
        IMGDIR="$candidate"
    fi
done < <(find "$WORK" -type f -name rootfs.img -print0)
if [ -z "$IMGDIR" ]; then
    echo "ERROR: unpacked tarball is missing a directory with rootfs.img, kernel.img, and uboot.img" >&2
    exit 1
fi
IMGNAME="$(basename "$IMGDIR")"
echo "r3swrt: unpacked official image directory $IMGNAME"

echo "r3swrt: keep official 1280 MiB rootfs; expand userdata overlay to 5 GiB"
PARAM="$IMGDIR/parameter.txt"
python3 - "$PARAM" << 'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
text = p.read_text()
old = "0x00280000@0x00046000(rootfs),0x00300000@0x002c6000(userdata:grow),-@0x005c6000(opt:grow)"
new = "0x00280000@0x00046000(rootfs),0x00A00000@0x002c6000(userdata:grow),-@0x00cc6000(opt:grow)"
if old not in text:
    raise SystemExit("parameter.txt rootfs layout not the expected official map")
p.write_text(text.replace(old, new, 1))
print(p.read_text())
PY
# Official userdata.img is a 200 MiB filesystem. sd-fuse writes it into
# the 5 GiB userdata partition; FriendlyWrt first boot then resize2fs
# the overlay to fill that partition. opt stays after userdata, so
# userdata:grow does not consume the rest of the disk.
simg2img "$IMGDIR/rootfs.img" "$WORK/rootfs.raw"
mkdir -p "$WORK/mnt" "$WORK/rootfs"
mount -o loop "$WORK/rootfs.raw" "$WORK/mnt"
tar -C "$WORK/mnt" -cf - . | tar -C "$WORK/rootfs" -xf -
umount "$WORK/mnt"
rm -f "$WORK/rootfs.raw"

# Drop unused FriendlyWrt extras before injection. Doing this first
# keeps inject-prebuilt.sh's installed-name snapshot from seeing
# Aria2/DDNS/Samba/... as base packages.
echo "r3swrt: remove unused official services"
export R3SWRT_QEMU_ROOT="$WORK/rootfs"
bash "$REPO/scripts/remove-official-services.sh" \
    "$WORK/rootfs" "$WORK/rootfs/usr/bin/apk"

# First-boot network defaults: br-lan eth0 at 192.168.2.254, WAN eth1.
# Official FriendlyWrt board.d maps the opposite way; this script runs
# after board detection and bridge migration so it can override them.
mkdir -p "$WORK/rootfs/etc/uci-defaults"
cat > "$WORK/rootfs/etc/uci-defaults/99-r3swrt-network" << 'EOF'
#!/bin/sh
uci set network.wan=interface
uci set network.wan.device='eth1'
uci set network.wan.proto='dhcp'
uci set network.wan6=interface
uci set network.wan6.device='eth1'
uci set network.wan6.proto='dhcpv6'

# LAN must sit on br-lan even if board.d left lan bound to a raw ethernet
# device or the br-lan device section is missing.
uci set network.lan=interface
uci set network.lan.device='br-lan'
uci set network.lan.proto='static'
uci set network.lan.netmask='255.255.255.0'
uci set network.lan.ipaddr='192.168.2.254'
uci -q delete network.lan.ifname
uci -q delete network.lan.type

section=""
idx=0
while uci -q get "network.@device[$idx]" >/dev/null; do
    name=$(uci -q get "network.@device[$idx].name")
    if [ "$name" = "br-lan" ]; then
        section="@device[$idx]"
        break
    fi
    idx=$((idx + 1))
done
if [ -z "$section" ] && [ "$(uci -q get network.br_lan.name)" = "br-lan" ]; then
    section="br_lan"
fi
if [ -z "$section" ]; then
    section=$(uci add network device)
    uci set "network.$section.name"='br-lan'
fi
uci set "network.$section.type"='bridge'
uci -q delete "network.$section.ports"
uci add_list "network.$section.ports"='eth0'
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
# Keep the official 1280 MiB rootfs. Extra inodes cover injected packages.
MKE2FS_CONFIG="$WORK/sd-fuse/tools/mke2fs.conf" \
    "$MKE2FS" -0 -E android_sparse -t ext4 -L rootfs -M /root -b 4096 \
    -N "$INODES" -d "$WORK/rootfs" "$IMGDIR/rootfs.img" "$ROOTFS_BLOCKS"

echo "r3swrt: check repacked rootfs is the official 1280 MiB and still sparse"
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
ln -sfn "$IMGDIR" "$WORK/sd-fuse/$IMGNAME"
mkdir -p "$WORK/sd-fuse/out"
# opt starts at 0xcc6000 sectors (6540 MiB). FriendlyWrt's default
# RAW_SIZE_MB=4000 is too small for that layout; 8192 decimal MB leaves
# about 1.2 GiB for opt in the packed image. First boot then grows opt.
(
    cd "$WORK/sd-fuse"
    RAW_SIZE_MB=8192 SDFUSE_NONINTERACTIVE=y \
        ./mk-sd-image.sh "$IMGNAME" R3S-Series-r3swrt-official-25.12.img
)
mv "$WORK/sd-fuse/out/R3S-Series-r3swrt-official-25.12.img" \
    "$ART/R3S-Series-r3swrt-official-25.12.img"
gzip -f "$ART/R3S-Series-r3swrt-official-25.12.img"

tar -C "$WORK" -czf "$ART/images-R3S-Series-r3swrt-official-25.12.tgz" "$IMGNAME"
(
    cd "$ART"
    sha256sum R3S-Series-r3swrt-official-25.12.img.gz \
        images-R3S-Series-r3swrt-official-25.12.tgz > SHA256SUMS.txt
    cat SHA256SUMS.txt
)
echo "r3swrt: official-rootfs image ready"
