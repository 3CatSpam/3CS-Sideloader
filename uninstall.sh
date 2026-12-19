#!/bin/bash
# Usage: uninstall.sh AppName  -> removes the sideloaded app from the iPhone.
set -euo pipefail
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
die() { echo "ERROR: $*"; exit 1; }

TEAM="$(defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier 2>/dev/null | sed -nE 's/.*teamID = "?([A-Z0-9]{10})"?;.*/\1/p' | head -1 || true)"
[ -n "$TEAM" ] || die "No signing team is available in Xcode. Open Xcode > Settings > Accounts, select your Apple ID, and wait for its team to load."
xcrun devicectl list devices --json-output "$WORK/devices.json" >/dev/null
UDID="$(python3 -c '
import json,sys
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    h=d.get("hardwareProperties",{})
    if h.get("deviceType")=="iPhone" and h.get("reality")=="physical":
        print(h["udid"]); break
' "$WORK/devices.json")"
[ -n "$UDID" ] || die "No iPhone found."

# Same bundle ID that sign.sh builds.
SLUG="$(echo "$1" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9')"
BUNDLE="com.sideload$(echo "$TEAM" | tr 'A-Z' 'a-z').${SLUG:-app}"
xcrun devicectl device uninstall app --device "$UDID" "$BUNDLE" > "$WORK/log" 2>&1 \
  || { tail -5 "$WORK/log"; die "Could not remove the app."; }
echo "REMOVED"
