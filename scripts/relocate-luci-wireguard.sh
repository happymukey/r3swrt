#!/bin/bash
# Move the injected luci-proto-wireguard UI from Status to Services.
# Official/ImmortalWrt luci-proto-wireguard registers
# admin/status/wireguard. r3swrt wants it under Services next to the
# other user-facing apps. The view path and rpcd ACL stay unchanged.
#
# Usage: relocate-luci-wireguard.sh <rootfs-dir>
set -euo pipefail

ROOTFS="${1:?usage: relocate-luci-wireguard.sh <rootfs-dir>}"
ROOTFS="$(cd "$ROOTFS" && pwd)"
MENU="$ROOTFS/usr/share/luci/menu.d/luci-proto-wireguard.json"
ACL="$ROOTFS/usr/share/rpcd/acl.d/luci-wireguard.json"

if [ ! -f "$MENU" ]; then
    echo "r3swrt: luci-proto-wireguard menu not present, skip relocate"
    exit 0
fi

python3 - "$MENU" << 'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
data = json.loads(path.read_text())
old = "admin/status/wireguard"
new = "admin/services/wireguard"
if new in data and old not in data:
    print(f"r3swrt: WireGuard menu already at {new}")
    raise SystemExit(0)
if old not in data:
    raise SystemExit(f"ERROR: {path} has neither {old} nor {new}")
entry = data.pop(old)
data[new] = entry
path.write_text(json.dumps(data, indent="\t") + "\n")
print(f"r3swrt: moved WireGuard LuCI menu {old} -> {new}")
PY

python3 - "$MENU" "$ACL" << 'PY'
import json
import sys
from pathlib import Path

menu = json.loads(Path(sys.argv[1]).read_text())
if "admin/services/wireguard" not in menu:
    raise SystemExit("ERROR: WireGuard menu is not under admin/services/wireguard")
if "admin/status/wireguard" in menu:
    raise SystemExit("ERROR: WireGuard menu is still under admin/status/wireguard")
action = menu["admin/services/wireguard"].get("action", {})
if action.get("path") != "wireguard/status":
    raise SystemExit(f"ERROR: unexpected WireGuard view path: {action}")
acl_path = Path(sys.argv[2])
if acl_path.is_file():
    acl = json.loads(acl_path.read_text())
    if "luci-proto-wireguard" not in acl:
        raise SystemExit("ERROR: luci-wireguard ACL lost luci-proto-wireguard group")
    print("r3swrt: WireGuard rpcd ACL luci-proto-wireguard kept")
print("r3swrt: WireGuard LuCI entry is admin/services/wireguard")
PY
