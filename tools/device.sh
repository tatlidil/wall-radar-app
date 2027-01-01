#!/bin/bash
# Builds Release and installs it on a connected iPhone.
# Signing is automatic and uses only the Apple account signed in to Xcode (Settings > Accounts). No API keys.
#
#   tools/device.sh              the only connected iPhone
#   tools/device.sh <name|udid>  a certain one
#   LAUNCH=1 tools/device.sh     also open the app
set -euo pipefail
cd "$(dirname "$0")/.."

BUNDLE=com.example.wallradar
OUT="$HOME/Library/Caches/WallRadar/device"
want="${1:-}"

command -v xcodegen >/dev/null || { echo "xcodegen yok: brew install xcodegen" >&2; exit 1; }

list=$(mktemp); trap 'rm -f "$list"' EXIT
xcrun devicectl list devices --json-output "$list" >/dev/null
device=$(/usr/bin/python3 -I - "$list" "$want" <<'PY'
import json, sys
want = sys.argv[2]
found = []
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    hw, props, link = d.get("hardwareProperties", {}), d.get("deviceProperties", {}), d.get("connectionProperties", {})
    if hw.get("deviceType") != "iPhone" or link.get("pairingState") != "paired": continue
    ids = [hw.get("udid", ""), d.get("identifier", ""), props.get("name", "")]
    if want:
        if want in ids: found.append(ids)
    elif link.get("tunnelState") != "unavailable": found.append(ids)
if len(found) != 1:
    for i in found: print("  %s  %s" % (i[2], i[0]), file=sys.stderr)
    sys.exit("Tek bir iPhone bulunamadı (%d). Telefonu bağla, kilidini aç ya da adını ver." % len(found))
print(found[0][0])
PY
)
echo "iPhone: $device"

xcodegen -q
log="$OUT/build.log"; mkdir -p "$OUT"
if ! xcodebuild -project WallRadar.xcodeproj -scheme WallRadar -configuration Release \
  -destination "id=$device" -derivedDataPath "$OUT" \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  CODE_SIGN_STYLE=Automatic build >"$log" 2>&1; then
  grep -E "error:" "$log" | sort -u >&2 || true
  echo "Derleme başarısız. Tam kayıt: $log" >&2
  exit 1
fi

app="$OUT/Build/Products/Release-iphoneos/WallRadar.app"
xcrun devicectl device install app --device "$device" "$app"
if [ "${LAUNCH:-0}" = 1 ]; then xcrun devicectl device process launch --terminate-existing --device "$device" "$BUNDLE"; fi
