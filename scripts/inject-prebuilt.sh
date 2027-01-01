#!/bin/bash
# r3swrt prebuilt package injection (layered scheme, approved 2026-12-31).
#
# Injects userspace packages into an unpacked official FriendlyWrt
# rootfs. Tier 1 (extra LuCI/Go packages) and tier 2 (non-essential
# default userspace) are installed from prebuilt .apk feeds:
#   - official OpenWrt packages-<series> feed (adguardhome, ruby,
#     wireguard-tools, git, vim, ...)
#   - latest GitHub Releases .apk/.zip assets (verified via SHA-256 digest)
#     for Lucky 3.x (FloatingDream528/luci-app-lucky, override LUCKY_TAG),
#     Alpha theme + config (derisamedia/luci-theme-alpha, override ALPHA_TAG),
#     Aurora theme (eamonxg/luci-theme-aurora, override AURORA_TAG),
#     OpenClash (vernesong/OpenClash, override OPENCLASH_TAG),
#     and rtp2httpd (stackia/rtp2httpd, override RTP2HTTPD_TAG).
#   - vlmcsd / luci-app-vlmcsd / luci-i18n-vlmcsd-zh-cn are not in
#     official OpenWrt feeds; those three APKs only are fetched by
#     exact filename from ImmortalWrt packages-<series> and verified
#     against that feed's sha256sums. ImmortalWrt is never added to
#     the router runtime feeds.
# Argon theme/config is intentionally excluded (removed in remove-official-services.sh).
# Kernel, U-Boot, rkbin and kmods stay on the vendor 6.1 image and
# are never pulled from upstream feeds (those are built for kernel 6.12).
#
# Usage: inject-prebuilt.sh <rootfs-dir> <host-apk-binary>
set -euo pipefail

ROOTFS="${1:?usage: inject-prebuilt.sh <rootfs-dir> <host-apk-binary>}"
APK_BIN="${2:?usage: inject-prebuilt.sh <rootfs-dir> <host-apk-binary>}"
ROOTFS="$(cd "$ROOTFS" && pwd)"
APK_BIN="$(cd "$(dirname "$APK_BIN")" && pwd)/$(basename "$APK_BIN")"
[ -d "$ROOTFS/etc/apk" ] || { echo "ERROR: $ROOTFS is not an apk rootfs" >&2; exit 1; }
[ -x "$APK_BIN" ] || { echo "ERROR: host apk not executable: $APK_BIN" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

apk_root() {
    # R3SWRT_QEMU_ROOT is set when APK_BIN is the aarch64 apk from an
    # official rootfs. qemu sees host paths, so --root and repositories
    # stay on the runner filesystem.
    if [ -n "${R3SWRT_QEMU_ROOT:-}" ]; then
        IPKG_INSTROOT="$ROOTFS" qemu-aarch64-static -L "$R3SWRT_QEMU_ROOT" \
            "$APK_BIN" --root "$ROOTFS" \
            --no-cache --no-logfile --preserve-env "$@"
    else
        IPKG_INSTROOT="$ROOTFS" "$APK_BIN" --root "$ROOTFS" \
            --no-cache --no-logfile --preserve-env "$@"
    fi
}

# Unused FriendlyWrt services are removed first
# (scripts/remove-official-services.sh). Snapshot after that removal so
# the audit below treats those deletions as already done, and so
# INSTALLED_NAMES never re-requests Aria2, Samba, UPnP, ...
# --- snapshot before -------------------------------------------------------
apk_root list --installed 2>/dev/null | awk '{print $1}' | sort > "$WORK/before.txt"
ls "$ROOTFS/etc/init.d" 2>/dev/null | sort > "$WORK/init-before.txt" || true
if [ -f "$ROOTFS/lib/apk/db/scripts.tar" ]; then
    tar -tf "$ROOTFS/lib/apk/db/scripts.tar" | sort > "$WORK/scripts-before.txt" || true
else
    : > "$WORK/scripts-before.txt"
fi
echo "r3swrt: $(wc -l < "$WORK/before.txt") packages in official rootfs"

# Record installed names so feed packages already in the official
# rootfs are skipped. `apk add` without --upgrade leaves the base in
# place, and the audit below still rejects any replacement.
INSTALLED_NAMES="$WORK/installed-names.txt"
INSTALLED_DB="$ROOTFS/lib/apk/db/installed"
[ -f "$INSTALLED_DB" ] || { echo "ERROR: no $INSTALLED_DB" >&2; exit 1; }
awk '/^P:/ { p=$0; sub(/^P:[[:space:]]*/, "", p); print p }' "$INSTALLED_DB" \
    > "$INSTALLED_NAMES"
echo "r3swrt: official rootfs, installing without version pins"

# --- repositories ----------------------------------------------------------
# Detect OpenWrt release series from rootfs (fallback 25.12).
OPENWRT_SERIES="25.12"
if [ -f "$ROOTFS/etc/openwrt_release" ]; then
    rel="$(grep '^DISTRIB_RELEASE=' "$ROOTFS/etc/openwrt_release" | head -n1 | cut -d= -f2 | tr -d "\"'" || true)"
    if [[ "$rel" =~ ^([0-9]+\.[0-9]+) ]]; then
        OPENWRT_SERIES="${BASH_REMATCH[1]}"
    fi
fi
# Official OpenWrt packages-<series> only. The rockchip/armv8 target
# feed is never used here: those kmods are built for kernel 6.12.
# `apk add` without --upgrade keeps the FriendlyWrt base in place.
cat <<EOF > "$WORK/repositories"
https://downloads.openwrt.org/releases/packages-${OPENWRT_SERIES}/aarch64_generic/base/packages.adb
https://downloads.openwrt.org/releases/packages-${OPENWRT_SERIES}/aarch64_generic/luci/packages.adb
https://downloads.openwrt.org/releases/packages-${OPENWRT_SERIES}/aarch64_generic/packages/packages.adb
https://downloads.openwrt.org/releases/packages-${OPENWRT_SERIES}/aarch64_generic/routing/packages.adb
https://downloads.openwrt.org/releases/packages-${OPENWRT_SERIES}/aarch64_generic/telephony/packages.adb
EOF
if grep -qi 'immortalwrt' "$WORK/repositories"; then
    echo "ERROR: ImmortalWrt leaked into official inject repositories" >&2
    exit 1
fi
echo "r3swrt: official OpenWrt packages-${OPENWRT_SERIES} feeds (aarch64_generic)"

# Tier 1 + tier 2. Names already in the official rootfs are skipped;
# asking the feed for them as well can conflict with the installed
# version (ca-bundle, firewall i18n, ...). luci-i18n-adguardhome-zh-cn
# is not published on the official OpenWrt feed, so it is not requested.
# OpenClash, rtp2httpd and vlmcsd are staged as local APKs below.
FEED_PACKAGES="
ruby ruby-yaml
adguardhome luci-app-adguardhome
wireguard-tools luci-proto-wireguard
luci-app-ttyd luci-i18n-ttyd-zh-cn
luci-i18n-firewall-zh-cn luci-i18n-package-manager-zh-cn
openssh-sftp-server ca-bundle
git git-http vim-full iperf3 coremark qrencode
"
REQUESTED=()
for pkg in $FEED_PACKAGES; do
    if grep -qx "$pkg" "$INSTALLED_NAMES"; then
        echo "r3swrt: keep installed $pkg"
    else
        REQUESTED+=("$pkg")
    fi
done

github_api_get() {
    local url="$1" dest="$2"
    local -a hdr=(
        -H "Accept: application/vnd.github+json"
        -H "X-GitHub-Api-Version: 2022-11-28"
        -H "User-Agent: r3swrt-inject-prebuilt"
    )
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        hdr+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
    fi
    curl -fsSL --retry 5 --retry-delay 2 "${hdr[@]}" -o "$dest" "$url"
}

# Resolve a GitHub release matching all asset regexes.
# Writes tag_name on line 1, then "name<TAB>sha256<TAB>url" per regex.
resolve_gh_release() {
    local repo="$1" tag_override="$2" allow_pre="$3" out_file="$4"
    shift 4
    local json_file="$WORK/rel-$(echo "$repo" | tr '/' '_').json"
    github_api_get "https://api.github.com/repos/${repo}/releases?per_page=20" "$json_file"
    if ! python3 - "$json_file" "$tag_override" "$allow_pre" "$@" > "$out_file" << 'PY'
import json
import re
import sys
from pathlib import Path

json_path, tag_override, allow_pre = Path(sys.argv[1]), sys.argv[2], sys.argv[3] == "1"
patterns = [re.compile(p) for p in sys.argv[4:]]

data = json.loads(json_path.read_text())
if not isinstance(data, list):
    raise SystemExit("GitHub Releases API did not return a list")

def sha_from_digest(digest):
    if isinstance(digest, str) and digest.startswith("sha256:"):
        val = digest.split(":", 1)[1].strip().lower()
        if len(val) == 64 and all(c in "0123456789abcdef" for c in val):
            return val
    return ""

candidates = []
for rel in data:
    if rel.get("draft"):
        continue
    tag = rel.get("tag_name") or ""
    if tag_override and tag != tag_override:
        continue
    if not tag_override and rel.get("prerelease") and not allow_pre:
        continue
    assets = rel.get("assets") or []
    matched = []
    ok = True
    for pat in patterns:
        hit = next(
            (a for a in assets if pat.fullmatch(a.get("name") or "") and a.get("browser_download_url")),
            None,
        )
        if hit is None:
            ok = False
            break
        matched.append(hit)
    if not ok:
        continue
    stamp = rel.get("published_at") or rel.get("created_at") or ""
    candidates.append((0 if rel.get("prerelease") else 1, stamp, tag, matched))

if not candidates:
    raise SystemExit(
        f"no matching release found (tag_override={tag_override!r}, allow_pre={allow_pre})"
    )

candidates.sort(key=lambda item: (item[0], item[1]), reverse=True)
_, _, tag, matched = candidates[0]
print(tag)
for asset in matched:
    print(f"{asset['name']}\t{sha_from_digest(asset.get('digest'))}\t{asset['browser_download_url']}")
PY
    then
        echo "ERROR: failed to resolve release for $repo" >&2
        exit 1
    fi
}

download_and_verify() {
    local url="$1" dest="$2" sha="$3"
    curl -fsSL --retry 5 --retry-delay 3 -o "$dest" "$url"
    [ -s "$dest" ] || { echo "ERROR: empty download from $url" >&2; exit 1; }
    if [ -n "$sha" ]; then
        echo "$sha  $dest" | sha256sum -c - >/dev/null \
            || { echo "ERROR: sha256 mismatch for $dest" >&2; exit 1; }
    else
        echo "WARN: no sha256 digest published for $(basename "$dest")" >&2
    fi
}

mkdir -p "$WORK/pkgs" "$WORK/pkgs/lucky"
LOCAL_FILES=()

# 1. Latest stable Lucky 3.x (FloatingDream528/luci-app-lucky) — matches 3.x config format.
LUCKY_TAG="${LUCKY_TAG:-}"
resolve_gh_release "FloatingDream528/luci-app-lucky" "$LUCKY_TAG" 0 "$WORK/lucky.resolved" \
    '^lucky-([3-9]|[1-9][0-9]+)\..*-aarch64_generic\.zip$'
mapfile -t lucky_res < "$WORK/lucky.resolved"
LUCKY_RESOLVED_TAG="${lucky_res[0]}"
IFS=$'\t' read -r LUCKY_ZIP_NAME LUCKY_ZIP_SHA LUCKY_ZIP_URL <<< "${lucky_res[1]}"
echo "r3swrt: Lucky resolved $LUCKY_RESOLVED_TAG ($LUCKY_ZIP_NAME)"
download_and_verify "$LUCKY_ZIP_URL" "$WORK/pkgs/$LUCKY_ZIP_NAME" "$LUCKY_ZIP_SHA"
python3 -m zipfile -t "$WORK/pkgs/$LUCKY_ZIP_NAME" >/dev/null
python3 -m zipfile -e "$WORK/pkgs/$LUCKY_ZIP_NAME" "$WORK/pkgs/lucky"
LUCKY_CORE_APKS=( $(find "$WORK/pkgs/lucky" -type f -name 'lucky-*.apk' | sort) )
LUCKY_APP_APKS=( $(find "$WORK/pkgs/lucky" -type f -name 'luci-app-lucky-*.apk' | sort) )
LUCKY_I18N_APKS=( $(find "$WORK/pkgs/lucky" -type f -name 'luci-i18n-lucky-zh-cn-*.apk' | sort) )
if [ "${#LUCKY_CORE_APKS[@]}" -ne 1 ] || [ "${#LUCKY_APP_APKS[@]}" -ne 1 ] || [ "${#LUCKY_I18N_APKS[@]}" -ne 1 ]; then
    echo "ERROR: expected exactly 1 each of lucky/luci-app-lucky/luci-i18n-lucky-zh-cn APKs in $LUCKY_ZIP_NAME" >&2
    find "$WORK/pkgs/lucky" -maxdepth 3 >&2
    exit 1
fi
if ! [[ "$(basename "${LUCKY_CORE_APKS[0]}")" =~ ^lucky-([3-9]|[1-9][0-9]+)\. ]]; then
    echo "ERROR: Lucky APK is not 3.x+: $(basename "${LUCKY_CORE_APKS[0]}")" >&2
    exit 1
fi
LOCAL_FILES+=("${LUCKY_CORE_APKS[0]}" "${LUCKY_APP_APKS[0]}" "${LUCKY_I18N_APKS[0]}")
echo "r3swrt: Lucky APKs staged ($(basename "${LUCKY_CORE_APKS[0]}"), $(basename "${LUCKY_APP_APKS[0]}"), $(basename "${LUCKY_I18N_APKS[0]}"))"

# 2. Latest Alpha theme + config APK (derisamedia/luci-theme-alpha; fallback to prerelease if stable lacks .apk).
ALPHA_TAG="${ALPHA_TAG:-}"
resolve_gh_release "derisamedia/luci-theme-alpha" "$ALPHA_TAG" 1 "$WORK/alpha.resolved" \
    '^luci-theme-alpha-.*\.apk$' '^luci-app-alpha-config-.*\.apk$'
mapfile -t alpha_res < "$WORK/alpha.resolved"
ALPHA_RESOLVED_TAG="${alpha_res[0]}"
echo "r3swrt: Alpha resolved $ALPHA_RESOLVED_TAG"
for line in "${alpha_res[@]:1}"; do
    IFS=$'\t' read -r fname sha url <<< "$line"
    download_and_verify "$url" "$WORK/pkgs/$fname" "$sha"
    LOCAL_FILES+=("$WORK/pkgs/$fname")
    echo "r3swrt: verified $fname"
done

# 3. Latest stable Aurora theme APK (eamonxg/luci-theme-aurora; Aurora config plugin excluded).
AURORA_TAG="${AURORA_TAG:-}"
resolve_gh_release "eamonxg/luci-theme-aurora" "$AURORA_TAG" 0 "$WORK/aurora.resolved" \
    '^luci-theme-aurora-.*\.apk$'
mapfile -t aurora_res < "$WORK/aurora.resolved"
AURORA_RESOLVED_TAG="${aurora_res[0]}"
IFS=$'\t' read -r fname sha url <<< "${aurora_res[1]}"
echo "r3swrt: Aurora resolved $AURORA_RESOLVED_TAG ($fname)"
download_and_verify "$url" "$WORK/pkgs/$fname" "$sha"
LOCAL_FILES+=("$WORK/pkgs/$fname")
echo "r3swrt: verified $fname"

# 4. Latest stable OpenClash APK (vernesong/OpenClash). Not published
# on official OpenWrt feeds.
if grep -qx "luci-app-openclash" "$INSTALLED_NAMES"; then
    echo "r3swrt: keep installed luci-app-openclash"
else
    OPENCLASH_TAG="${OPENCLASH_TAG:-}"
    resolve_gh_release "vernesong/OpenClash" "$OPENCLASH_TAG" 0 "$WORK/openclash.resolved" \
        '^luci-app-openclash-.*\.apk$'
    mapfile -t openclash_res < "$WORK/openclash.resolved"
    OPENCLASH_RESOLVED_TAG="${openclash_res[0]}"
    IFS=$'\t' read -r fname sha url <<< "${openclash_res[1]}"
    echo "r3swrt: OpenClash resolved $OPENCLASH_RESOLVED_TAG ($fname)"
    download_and_verify "$url" "$WORK/pkgs/$fname" "$sha"
    LOCAL_FILES+=("$WORK/pkgs/$fname")
    echo "r3swrt: verified $fname"
fi

# 5. Latest stable rtp2httpd APKs (stackia/rtp2httpd). Not published
# on official OpenWrt feeds. Need the aarch64_generic daemon plus LuCI.
if grep -qx "luci-app-rtp2httpd" "$INSTALLED_NAMES" \
    && grep -qx "rtp2httpd" "$INSTALLED_NAMES"; then
    echo "r3swrt: keep installed rtp2httpd / luci-app-rtp2httpd"
else
    RTP2HTTPD_TAG="${RTP2HTTPD_TAG:-}"
    resolve_gh_release "stackia/rtp2httpd" "$RTP2HTTPD_TAG" 0 "$WORK/rtp2httpd.resolved" \
        '^rtp2httpd-.*_aarch64_generic\.apk$' \
        '^luci-app-rtp2httpd-.*\.apk$' \
        '^luci-i18n-rtp2httpd-zh-cn-.*\.apk$'
    mapfile -t rtp_res < "$WORK/rtp2httpd.resolved"
    RTP2HTTPD_RESOLVED_TAG="${rtp_res[0]}"
    echo "r3swrt: rtp2httpd resolved $RTP2HTTPD_RESOLVED_TAG"
    for line in "${rtp_res[@]:1}"; do
        IFS=$'\t' read -r fname sha url <<< "$line"
        download_and_verify "$url" "$WORK/pkgs/$fname" "$sha"
        LOCAL_FILES+=("$WORK/pkgs/$fname")
        echo "r3swrt: verified $fname"
    done
fi

# 6. vlmcsd is absent from official OpenWrt 25.12 feeds. Fetch only
# these three APKs from ImmortalWrt packages-<series>, verified by
# that feed's sha256sums. Do not add ImmortalWrt to repositories.
if grep -qx "luci-app-vlmcsd" "$INSTALLED_NAMES" \
    && grep -qx "vlmcsd" "$INSTALLED_NAMES"; then
    echo "r3swrt: keep installed vlmcsd / luci-app-vlmcsd"
else
    IMMORTAL_BASE="https://downloads.immortalwrt.org/releases/packages-${OPENWRT_SERIES}/aarch64_generic"
    curl -fsSL --retry 5 --retry-delay 3 -o "$WORK/immortal-sha256sums" \
        "$IMMORTAL_BASE/sha256sums"
    [ -s "$WORK/immortal-sha256sums" ] || {
        echo "ERROR: empty ImmortalWrt sha256sums for vlmcsd fetch" >&2
        exit 1
    }
    python3 - "$WORK/immortal-sha256sums" "$WORK/vlmcsd.resolved" << 'PY'
import re
import sys
from pathlib import Path

sums_path, dest = Path(sys.argv[1]), Path(sys.argv[2])
wanted = (
    ("packages", "vlmcsd", re.compile(r"^vlmcsd-[0-9].*\.apk$")),
    ("luci", "luci-app-vlmcsd", re.compile(r"^luci-app-vlmcsd-.*\.apk$")),
    ("luci", "luci-i18n-vlmcsd-zh-cn", re.compile(r"^luci-i18n-vlmcsd-zh-cn-.*\.apk$")),
)
found = {name: [] for _, name, _ in wanted}
for raw in sums_path.read_text().splitlines():
    if "*" not in raw:
        continue
    digest, rel = raw.split("*", 1)
    digest = digest.strip().lower()
    rel = rel.strip()
    if "/" not in rel or not rel.endswith(".apk"):
        continue
    feed, fname = rel.split("/", 1)
    for want_feed, name, pattern in wanted:
        if feed == want_feed and pattern.fullmatch(fname):
            found[name].append((digest, rel, fname))
lines = []
for _, name, _ in wanted:
    hits = found[name]
    if len(hits) != 1:
        raise SystemExit(
            f"ERROR: expected exactly 1 ImmortalWrt apk for {name}, found {len(hits)}: "
            + ", ".join(item[2] for item in hits)
        )
    digest, rel, fname = hits[0]
    if len(digest) != 64 or any(c not in "0123456789abcdef" for c in digest):
        raise SystemExit(f"ERROR: bad sha256 for {rel}")
    lines.append(f"{fname}\t{digest}\t{rel}")
dest.write_text("\n".join(lines) + "\n")
PY
    echo "r3swrt: vlmcsd APKs resolved from ImmortalWrt packages-${OPENWRT_SERIES} (single-package fetch only)"
    while IFS=$'\t' read -r fname sha rel; do
        [ -n "$fname" ] || continue
        download_and_verify "$IMMORTAL_BASE/$rel" "$WORK/pkgs/$fname" "$sha"
        LOCAL_FILES+=("$WORK/pkgs/$fname")
        echo "r3swrt: verified $fname"
    done < "$WORK/vlmcsd.resolved"
fi

if [ -n "${R3SWRT_EXTRA_APKS:-}" ]; then
    for extra in $R3SWRT_EXTRA_APKS; do
        [ -f "$extra" ] || { echo "ERROR: extra apk missing: $extra" >&2; exit 1; }
        LOCAL_FILES+=("$extra")
        echo "r3swrt: extra apk $extra"
    done
fi

# --- install ---------------------------------------------------------------
# --allow-untrusted: feed indexes are signed but we do not ship the
# OpenWrt keys in the build job; integrity for GitHub/vlmcsd files
# is via sha256 above, feed packages via TLS. --no-scripts: postinst
# scripts must not run on the build host; we run the new ones below
# with IPKG_INSTROOT set, exactly like ImageBuilder's prepare_rootfs.
apk_root --repositories-file "$WORK/repositories" \
    add --arch aarch64_generic --allow-untrusted --no-scripts \
    ${REQUESTED[@]+"${REQUESTED[@]}"} "${LOCAL_FILES[@]}"

# --- postinst for newly added packages only --------------------------------
if [ -f "$ROOTFS/lib/apk/db/scripts.tar" ]; then
    tar -tf "$ROOTFS/lib/apk/db/scripts.tar" | sort > "$WORK/scripts-after.txt" || true
    comm -13 "$WORK/scripts-before.txt" "$WORK/scripts-after.txt" \
        | grep '\.post-install$' > "$WORK/scripts-new.txt" || true
    if [ -s "$WORK/scripts-new.txt" ]; then
        mkdir -p "$WORK/scripts"
        tar -xf "$ROOTFS/lib/apk/db/scripts.tar" -C "$WORK/scripts" \
            -T "$WORK/scripts-new.txt" 2>/dev/null || true
        while read -r s; do
            [ -f "$WORK/scripts/$s" ] || continue
            echo "r3swrt: post-install $s"
            IPKG_INSTROOT="$ROOTFS" bash "$WORK/scripts/$s" || true
        done < "$WORK/scripts-new.txt"
    fi
fi

# --- enable newly added services -------------------------------------------
ls "$ROOTFS/etc/init.d" 2>/dev/null | sort > "$WORK/init-after.txt" || true
comm -13 "$WORK/init-before.txt" "$WORK/init-after.txt" > "$WORK/init-new.txt" || true
while read -r svc; do
    [ -n "$svc" ] || continue
    if grep -q "rc.common" "$ROOTFS/etc/init.d/$svc" 2>/dev/null; then
        echo "r3swrt: enable service $svc"
        IPKG_INSTROOT="$ROOTFS" bash "$ROOTFS/etc/rc.common" \
            "$ROOTFS/etc/init.d/$svc" enable || true
    fi
done < "$WORK/init-new.txt"

# --- audit: only additions, no swaps/removals ------------------------------
apk_root list --installed 2>/dev/null | awk '{print $1}' | sort > "$WORK/after.txt"
removed="$(comm -23 "$WORK/before.txt" "$WORK/after.txt")"
if [ -n "$removed" ]; then
    echo "ERROR: injection removed/replaced official packages:" >&2
    echo "$removed" >&2
    exit 1
fi
echo "r3swrt: injected packages:"
comm -13 "$WORK/before.txt" "$WORK/after.txt" | sed 's/^/  + /'
echo "r3swrt: prebuilt injection done, $(wc -l < "$WORK/after.txt") packages total"
