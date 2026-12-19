#!/bin/bash
# Prints one word per setup step that is complete.
xcodebuild -version >/dev/null 2>&1 || exit 0
echo xcode
if defaults read com.apple.dt.Xcode DVTDeveloperAccountManagerAppleIDLists 2>/dev/null | grep -q 'identifier'; then
  echo account
fi
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
xcrun devicectl list devices --json-output "$WORK/d.json" >/dev/null 2>&1 || exit 0
python3 -c '
import json,sys
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    h=d.get("hardwareProperties",{})
    if h.get("deviceType")=="iPhone" and h.get("reality")=="physical":
        print("phone"); break
' "$WORK/d.json"
