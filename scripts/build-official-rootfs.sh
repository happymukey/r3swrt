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
# (327680 4K blocks / 0x00280000 sectors). userdata is mounted as
# /overlay; expand that partition to USERDATA_GIB (default 5 GiB = 5120 MiB).
# opt:grow remains the tail and fills leftover eMMC.
USERDATA_GIB="${USERDATA_GIB:-5}"
ROOTFS_BLOCKS=327680
RAW_SIZE_MB=""
KERNEL_VER=""
OPENWRT_SERIES="25.12"
REQUIRED_KERNEL_SERIES="6.1"
REQUIRED_OPENWRT_SERIES="25.12"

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

if ! python3 - "$WORK/friendlywrt-releases.json" "$OFFICIAL_URL" \
    > "$WORK/official-resolved.txt" << 'PY'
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
then
    echo "ERROR: failed to resolve the official FriendlyWrt R3S image" >&2
    exit 1
fi
mapfile -t official_resolved < "$WORK/official-resolved.txt"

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

if ! [[ "$USERDATA_GIB" =~ ^[0-9]+$ ]]; then
    echo "ERROR: USERDATA_GIB must be an integer number of GiB, got '$USERDATA_GIB'" >&2
    exit 1
fi
if [ "$USERDATA_GIB" -lt 1 ] || [ "$USERDATA_GIB" -gt 32 ]; then
    echo "ERROR: USERDATA_GIB must be between 1 and 32 GiB, got $USERDATA_GIB" >&2
    exit 1
fi
echo "r3swrt: keep official 1280 MiB rootfs; expand userdata overlay to ${USERDATA_GIB} GiB ($((USERDATA_GIB * 1024)) MiB)"
PARAM="$IMGDIR/parameter.txt"
if ! python3 - "$PARAM" "$USERDATA_GIB" > "$WORK/layout-resolved.txt" << 'PY'
import math
import re
import sys
from pathlib import Path

p = Path(sys.argv[1])
userdata_gib = int(sys.argv[2])
if userdata_gib < 1 or userdata_gib > 32:
    raise SystemExit(f"USERDATA_GIB must be between 1 and 32, got {userdata_gib}")

EXPECTED_ROOTFS_SECTORS = 0x00280000  # 1280 MiB
text = p.read_text()
pattern = re.compile(
    r"(0x[0-9a-fA-F]+)@(0x[0-9a-fA-F]+)\(rootfs\),"
    r"(0x[0-9a-fA-F]+)@(0x[0-9a-fA-F]+)\((userdata:grow)\),"
    r"-@(0x[0-9a-fA-F]+)\((opt:grow)\)"
)
match = pattern.search(text)
if not match:
    raise SystemExit(
        "parameter.txt must contain official "
        "rootfs + userdata:grow + opt:grow; "
        "plain (userdata) or (opt) is rejected"
    )

rootfs_sz = int(match.group(1), 16)
rootfs_off = int(match.group(2), 16)
userdata_off = int(match.group(4), 16)
userdata_label = match.group(5)
opt_label = match.group(7)

if rootfs_sz != EXPECTED_ROOTFS_SECTORS:
    raise SystemExit(
        f"rootfs must stay 1280 MiB (0x{EXPECTED_ROOTFS_SECTORS:08x} sectors), "
        f"got 0x{rootfs_sz:08x}"
    )
if userdata_label != "userdata:grow" or opt_label != "opt:grow":
    raise SystemExit("parameter.txt must keep userdata:grow and final opt:grow")
if rootfs_sz % 8 != 0:
    raise SystemExit(f"rootfs sector count {rootfs_sz} is not 4K-block aligned")
if userdata_off != rootfs_off + rootfs_sz:
    raise SystemExit(
        f"userdata offset {userdata_off:#x} != rootfs end {rootfs_off + rootfs_sz:#x}"
    )

rootfs_blocks = rootfs_sz // 8
if rootfs_blocks != 327680:
    raise SystemExit(f"ROOTFS_BLOCKS must be 327680, got {rootfs_blocks}")
new_userdata_sz = userdata_gib * 1024 * 1024 * 2
new_opt_off = userdata_off + new_userdata_sz
# Leave ~1.25 GiB for opt in the packed raw image; first boot grows opt.
raw_size_mb = max(
    8192,
    int(math.ceil((new_opt_off * 512 / 1_000_000 + 1280) / 512) * 512),
)
opt_start_mb = new_opt_off * 512 / 1_000_000
if opt_start_mb + 256 > raw_size_mb:
    raise SystemExit(
        f"USERDATA_GIB={userdata_gib} leaves no room for opt inside RAW_SIZE_MB={raw_size_mb}"
    )

replacement = (
    f"0x{rootfs_sz:08x}@0x{rootfs_off:08x}(rootfs),"
    f"0x{new_userdata_sz:08x}@0x{userdata_off:08x}(userdata:grow),"
    f"-@0x{new_opt_off:08x}(opt:grow)"
)
new_text = text[:match.start()] + replacement + text[match.end():]
p.write_text(new_text)
print(rootfs_blocks)
print(raw_size_mb)
print(replacement)
PY
then
    echo "ERROR: failed to validate or rewrite parameter.txt" >&2
    exit 1
fi
mapfile -t layout_resolved < "$WORK/layout-resolved.txt"
if [ "${#layout_resolved[@]}" -lt 3 ] || [ "${layout_resolved[0]}" != "327680" ] || [ -z "${layout_resolved[1]}" ]; then
    echo "ERROR: parameter.txt layout parser returned unexpected output" >&2
    exit 1
fi
ROOTFS_BLOCKS="${layout_resolved[0]}"
RAW_SIZE_MB="${layout_resolved[1]}"
echo "r3swrt: layout ${layout_resolved[2]}"
echo "r3swrt: layout ROOTFS_BLOCKS=$ROOTFS_BLOCKS RAW_SIZE_MB=$RAW_SIZE_MB USERDATA_GIB=$USERDATA_GIB"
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

# Detect official kernel version and OpenWrt release series dynamically.
mapfile -t kmods_dirs < <(find "$WORK/rootfs/lib/modules" -mindepth 1 -maxdepth 1 -type d | sort)
if [ "${#kmods_dirs[@]}" -ne 1 ]; then
    echo "ERROR: expected exactly 1 kernel module dir in rootfs/lib/modules, found ${#kmods_dirs[@]}: ${kmods_dirs[*]}" >&2
    exit 1
fi
KERNEL_VER="$(basename "${kmods_dirs[0]}")"
kernel_series="${KERNEL_VER%.*}"
if [ "$kernel_series" != "$REQUIRED_KERNEL_SERIES" ]; then
    echo "ERROR: official kernel $KERNEL_VER is not ${REQUIRED_KERNEL_SERIES}.x; FriendlyElec jumped to a new major kernel series" >&2
    exit 1
fi
export OFFICIAL_KERNEL_VER="$KERNEL_VER"
printf '%s\n' "$KERNEL_VER" > "$WORK/official-kernel-ver.txt"
printf '%s\n' "$USERDATA_GIB" > "$WORK/userdata-gib.txt"
if [ -n "${GITHUB_ENV:-}" ]; then
    echo "OFFICIAL_KERNEL_VER=$KERNEL_VER" >> "$GITHUB_ENV"
    echo "USERDATA_GIB=$USERDATA_GIB" >> "$GITHUB_ENV"
fi
if [ ! -f "$WORK/rootfs/etc/openwrt_release" ]; then
    echo "ERROR: official rootfs is missing /etc/openwrt_release" >&2
    exit 1
fi
rel="$(grep '^DISTRIB_RELEASE=' "$WORK/rootfs/etc/openwrt_release" | head -n1 | cut -d= -f2 | tr -d "\"'" || true)"
if [[ "$rel" =~ ^([0-9]+\.[0-9]+) ]]; then
    OPENWRT_SERIES="${BASH_REMATCH[1]}"
else
    echo "ERROR: could not parse DISTRIB_RELEASE from official rootfs: '$rel'" >&2
    exit 1
fi
if [ "$OPENWRT_SERIES" != "$REQUIRED_OPENWRT_SERIES" ]; then
    echo "ERROR: official OpenWrt series $OPENWRT_SERIES is not ${REQUIRED_OPENWRT_SERIES}; FriendlyElec jumped to a new OpenWrt series" >&2
    exit 1
fi
echo "r3swrt: detected kernel=$KERNEL_VER openwrt_series=$OPENWRT_SERIES"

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

# inet_diag.ko is usually built into the official kernel tree without a
# separate kmod-inet-diag apk entry, which OpenClash depends on.
EXTRA_APKS=""
if awk '/^P:kmod-inet-diag$/{found=1} END{exit !found}' "$WORK/rootfs/lib/apk/db/installed"; then
    echo "r3swrt: kmod-inet-diag already installed in official rootfs"
else
    INET_DIAG_KO="$(find "$WORK/rootfs/lib/modules/$KERNEL_VER" -name 'inet_diag.ko*' -print -quit 2>/dev/null || true)"
    if [ -z "$INET_DIAG_KO" ]; then
        echo "ERROR: kmod-inet-diag is not installed and inet_diag.ko* was not found under lib/modules/$KERNEL_VER" >&2
        exit 1
    fi
    echo "r3swrt: dummy kmod-inet-diag (${KERNEL_VER}-r1 for $INET_DIAG_KO)"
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
        --info "version:${KERNEL_VER}-r1" \
        --info arch:aarch64_generic \
        --info description:"inet_diag.ko shipped in the official FriendlyWrt kernel" \
        --info license:GPL-2.0 \
        --info origin:kernel
    EXTRA_APKS="$WORK/kmod-inet-diag.apk"
fi

export R3SWRT_QEMU_ROOT="$WORK/rootfs"
if [ -n "$EXTRA_APKS" ]; then
    export R3SWRT_EXTRA_APKS="$EXTRA_APKS"
else
    unset R3SWRT_EXTRA_APKS || true
fi
bash "$REPO/scripts/inject-prebuilt.sh" "$WORK/rootfs" "$WORK/rootfs/usr/bin/apk"

# After injection so dnsmasq-full (OpenClash) is the installed variant.
# Only uhttpd / dnsmasq / odhcpd move; libc, kernel, base-files stay.
echo "r3swrt: upgrade userspace packages for OpenWrt 25.12.7 advisories"
bash "$REPO/scripts/upgrade-security-packages.sh" \
    "$WORK/rootfs" "$WORK/rootfs/usr/bin/apk"

echo "r3swrt: upgrade non-protected userspace packages from base/packages/luci/routing"
bash "$REPO/scripts/upgrade-safe-userspace.sh" \
    "$WORK/rootfs" "$WORK/rootfs/usr/bin/apk"

# luci-proto-ppp / luci-compat upgrades restore PPP LuCI frontends.
# Keep those packages installed so luci / luci-light stay unbroken, but
# drop the protocol UI files again after the userspace upgrade.
echo "r3swrt: remove PPP LuCI frontend files restored by the userspace upgrade"
PPP_LUCI_FILES=(
    www/luci-static/resources/protocol/ppp.js
    www/luci-static/resources/protocol/pppoe.js
    www/luci-static/resources/protocol/pppoa.js
    www/luci-static/resources/protocol/pptp.js
    www/luci-static/resources/protocol/l2tp.js
    usr/lib/lua/luci/model/network/proto_ppp.lua
    usr/lib/lua/luci/model/network/proto_pppossh.lua
)
for rel in "${PPP_LUCI_FILES[@]}"; do
    if [ -e "$WORK/rootfs/$rel" ] || [ -L "$WORK/rootfs/$rel" ]; then
        rm -f "$WORK/rootfs/$rel"
        echo "r3swrt: removed restored PPP frontend $rel"
    fi
done
ppp_leftover=0
for rel in "${PPP_LUCI_FILES[@]}"; do
    if [ -e "$WORK/rootfs/$rel" ] || [ -L "$WORK/rootfs/$rel" ]; then
        echo "ERROR: PPP frontend file still present after cleanup: $rel" >&2
        ppp_leftover=1
    fi
done
if [ "$ppp_leftover" -ne 0 ]; then
    exit 1
fi
for pkg in luci-proto-ppp luci-compat luci luci-light luci-mod-system; do
    if ! awk -v n="$pkg" '
        /^P:/ { p=$0; sub(/^P:[[:space:]]*/, "", p); next }
        /^V:/ && p == n { found=1; exit }
        /^V:/ { p="" }
        END { exit found ? 0 : 1 }
    ' "$WORK/rootfs/lib/apk/db/installed"; then
        echo "ERROR: required package missing after PPP cleanup: $pkg" >&2
        exit 1
    fi
done
if [ ! -f "$WORK/rootfs/www/luci-static/resources/view/system/flash.js" ] \
    || ! grep -q 'emmc-tools' "$WORK/rootfs/www/luci-static/resources/view/system/flash.js"; then
    echo "ERROR: luci-mod-system flash.js eMMC Tools redirect missing after upgrade" >&2
    exit 1
fi
if find "$WORK/rootfs" -name '*.apk-new' | grep -q .; then
    echo "ERROR: leftover *.apk-new files remain after userspace upgrade" >&2
    find "$WORK/rootfs" -name '*.apk-new' >&2
    exit 1
fi
echo "r3swrt: PPP LuCI frontend files absent; luci-proto-ppp/luci-compat/luci-mod-system kept"

echo "r3swrt: move WireGuard LuCI menu to Services"
bash "$REPO/scripts/relocate-luci-wireguard.sh" "$WORK/rootfs"

echo "r3swrt: pin core vendor packages and luci-mod-system in /etc/apk/world and disable upstream target feed"
python3 - "$WORK/rootfs/lib/apk/db/installed" "$WORK/rootfs/etc/apk/world" << 'PY'
import sys
from pathlib import Path

installed_path, world_path = Path(sys.argv[1]), Path(sys.argv[2])
# luci-mod-system stays on the FriendlyElec flash.js eMMC Tools redirect.
# The build protect-list already holds it back, but without a world pin a
# later apk upgrade on the live router would pull upstream OpenWrt and
# overwrite that file.
pin_names = ("busybox", "procd", "procd-seccomp", "procd-ujail", "netifd", "luci-mod-system")
versions = {}
pkg = None
for line in installed_path.read_text().splitlines():
    if line.startswith("P:"):
        pkg = line[2:].strip()
    elif line.startswith("V:") and pkg in pin_names:
        versions[pkg] = line[2:].strip()
        pkg = None
    elif not line:
        pkg = None

missing = [name for name in pin_names if name not in versions]
if missing:
    raise SystemExit("ERROR: cannot pin missing core packages: " + ", ".join(missing))
if not world_path.is_file():
    raise SystemExit(f"ERROR: missing apk world file: {world_path}")

lines = world_path.read_text().splitlines()
out = []
seen = set()
for line in lines:
    stripped = line.strip()
    base = stripped.split("=", 1)[0].split("~", 1)[0].split("<", 1)[0].split(">", 1)[0]
    if base in versions:
        if base not in seen:
            out.append(f"{base}={versions[base]}")
            seen.add(base)
        continue
    out.append(line)
for name in pin_names:
    if name not in seen:
        out.append(f"{name}={versions[name]}")
world_path.write_text("\n".join(out) + "\n")
for name in pin_names:
    print(f"  pinned {name}={versions[name]}")
PY

# The official distfeeds.list already points at downloads.openwrt.org.
# Keep those official OpenWrt userspace feeds, but comment out the
# targets/rockchip/armv8/packages line. That feed ships kmods and
# base-files built for the upstream 6.12 kernel, which does not match
# FriendlyElec's 6.1 image. Commenting it out is safe because the
# networking tools that feed would otherwise provide (ip-full,
# iptables-nft, xtables-nft, tc-tiny) stay preinstalled on this rootfs.
# Other distfeeds lines stay enabled for architecture-independent
# userspace packages.
DISTFEEDS="$WORK/rootfs/etc/apk/repositories.d/distfeeds.list"
if [ ! -f "$DISTFEEDS" ]; then
    echo "ERROR: expected apk feed file missing: $DISTFEEDS" >&2
    exit 1
fi
if ! grep -Eq '^https?://[^ ]*/targets/rockchip/armv8/packages/' "$DISTFEEDS"; then
    echo "ERROR: expected upstream target feed line missing from $DISTFEEDS" >&2
    cat "$DISTFEEDS" >&2
    exit 1
fi
sed -i 's|^\(https\?://[^ ]*/targets/rockchip/armv8/packages/.*\)|# disabled by r3swrt (incompatible upstream kernel/base-files feed): \1|' "$DISTFEEDS"
if grep -Eq '^https?://[^ ]*/targets/rockchip/armv8/packages/' "$DISTFEEDS"; then
    echo "ERROR: upstream target feed is still enabled in $DISTFEEDS" >&2
    cat "$DISTFEEDS" >&2
    exit 1
fi
if grep -qi 'immortalwrt' "$DISTFEEDS"; then
    echo "ERROR: ImmortalWrt feed is still present in $DISTFEEDS" >&2
    cat "$DISTFEEDS" >&2
    exit 1
fi
if ! grep -Eq '^https://downloads\.openwrt\.org/releases/.+/packages/aarch64_generic/base/packages\.adb$' "$DISTFEEDS"; then
    echo "ERROR: official OpenWrt base feed missing from $DISTFEEDS" >&2
    cat "$DISTFEEDS" >&2
    exit 1
fi
echo "r3swrt: disabled upstream rockchip/armv8 target feed; kept preinstalled ip-full/iptables-nft/xtables-nft/tc-tiny"
echo "r3swrt: remaining distfeeds:"
sed 's/^/  /' "$DISTFEEDS"

echo "r3swrt: repack rootfs with enough inodes"
SDFUSE_REPO="https://github.com/friendlyarm/sd-fuse_rk3566"
SDFUSE_BRANCH="kernel-${REQUIRED_KERNEL_SERIES}.y"
if ! SDFUSE_HEADS="$(git ls-remote --heads "$SDFUSE_REPO" "$SDFUSE_BRANCH")"; then
    echo "ERROR: git ls-remote failed for $SDFUSE_REPO $SDFUSE_BRANCH" >&2
    exit 1
fi
if [ -z "$SDFUSE_HEADS" ]; then
    echo "ERROR: sd-fuse branch $SDFUSE_BRANCH not found on $SDFUSE_REPO" >&2
    exit 1
fi
echo "r3swrt: cloning sd-fuse branch $SDFUSE_BRANCH"
git clone --depth 1 -b "$SDFUSE_BRANCH" "$SDFUSE_REPO" "$WORK/sd-fuse"
INODES=$(( $(find "$WORK/rootfs" | wc -l) + 8192 ))
MKE2FS="$WORK/sd-fuse/tools/mke2fs"
[ -x "$MKE2FS" ] || MKE2FS="$WORK/sd-fuse/tools/$(uname -m)/mke2fs"
# Keep the official rootfs size. Extra inodes cover injected packages.
MKE2FS_CONFIG="$WORK/sd-fuse/tools/mke2fs.conf" \
    "$MKE2FS" -0 -E android_sparse -t ext4 -L rootfs -M /root -b 4096 \
    -N "$INODES" -d "$WORK/rootfs" "$IMGDIR/rootfs.img" "$ROOTFS_BLOCKS"

echo "r3swrt: check repacked rootfs matches official size and is still sparse"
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
IMG_OUT="R3S-Series-r3swrt-official-${OPENWRT_SERIES}.img"
TGZ_OUT="images-R3S-Series-r3swrt-official-${OPENWRT_SERIES}.tgz"
(
    cd "$WORK/sd-fuse"
    RAW_SIZE_MB="$RAW_SIZE_MB" SDFUSE_NONINTERACTIVE=y \
        ./mk-sd-image.sh "$IMGNAME" "$IMG_OUT"
)
mv "$WORK/sd-fuse/out/$IMG_OUT" "$ART/$IMG_OUT"
echo "r3swrt: verify GPT layout rootfs=1280 MiB userdata=${USERDATA_GIB} GiB opt:grow"
python3 - "$ART/$IMG_OUT" "$USERDATA_GIB" << 'PY'
import struct
import sys
from pathlib import Path

img = Path(sys.argv[1])
userdata_gib = int(sys.argv[2])
with img.open("rb") as fh:
    mbr = fh.read(512)
    hdr = fh.read(512)
    # Protective MBR then GPT header at LBA 1.
    if mbr[510:512] != b"\x55\xaa":
        raise SystemExit("packed image is missing a protective MBR")
    if hdr[0:8] != b"EFI PART":
        raise SystemExit("packed image is missing a GPT header")
    part_lba = struct.unpack_from("<Q", hdr, 72)[0]
    part_count = struct.unpack_from("<I", hdr, 80)[0]
    part_size = struct.unpack_from("<I", hdr, 84)[0]
    fh.seek(part_lba * 512)
    table = fh.read(part_count * part_size)
parts = []
for i in range(part_count):
    entry = table[i * part_size:(i + 1) * part_size]
    if entry[0:16] == b"\x00" * 16:
        continue
    first, last = struct.unpack_from("<QQ", entry, 32)
    name = entry[56:128].decode("utf-16le").split("\x00", 1)[0]
    size_mib = (last - first + 1) * 512 / 1024 / 1024
    parts.append((name, first, last, size_mib))

by_name = {name: (first, last, size) for name, first, last, size in parts}
if "rootfs" not in by_name or "userdata" not in by_name or "opt" not in by_name:
    raise SystemExit(f"GPT is missing rootfs/userdata/opt: {[p[0] for p in parts]}")
rootfs_mib = by_name["rootfs"][2]
userdata_mib = by_name["userdata"][2]
if abs(rootfs_mib - 1280) > 0.1:
    raise SystemExit(f"rootfs GPT size is {rootfs_mib} MiB, expected 1280 MiB")
expected_userdata = userdata_gib * 1024
if abs(userdata_mib - expected_userdata) > 0.1:
    raise SystemExit(
        f"userdata GPT size is {userdata_mib} MiB, expected {expected_userdata} MiB"
    )
if by_name["opt"][0] <= by_name["userdata"][1]:
    raise SystemExit("opt does not start after userdata")
opt_mib = by_name["opt"][2]
if opt_mib < 256:
    raise SystemExit(
        f"opt GPT size is {opt_mib:.1f} MiB, expected >= 256 MiB"
    )
print(f"GPT rootfs {rootfs_mib:.0f} MiB, userdata {userdata_mib:.0f} MiB, opt {opt_mib:.0f} MiB")
for name, first, last, size in parts:
    print(f"  {name}: LBA {first}-{last} ({size:.1f} MiB)")
PY
gzip -f "$ART/$IMG_OUT"

tar -C "$WORK" -czf "$ART/$TGZ_OUT" "$IMGNAME"
(
    cd "$ART"
    sha256sum "${IMG_OUT}.gz" "$TGZ_OUT" > SHA256SUMS.txt
    cat SHA256SUMS.txt
)
echo "r3swrt: official-rootfs image ready"
