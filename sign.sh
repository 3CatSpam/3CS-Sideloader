#!/bin/bash
# Usage: sign.sh app.ipa  -> re-sign with your free Apple ID and install on the iPhone.
set -euo pipefail
IPA="$1"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
die() { echo "ERROR: $*"; exit 1; }
[ -f "$IPA" ] || die "IPA not found"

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

unzip -q "$IPA" -d "$WORK/ipa"
APP="$(find "$WORK/ipa/Payload" -maxdepth 1 -name '*.app' | head -1)"
[ -n "$APP" ] || die "Not a valid IPA."
NAME="$(basename "$APP" .app)"
SLUG="$(echo "$NAME" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9')"
BUNDLE="com.sideload$(echo "$TEAM" | tr 'A-Z' 'a-z').${SLUG:-app}"

# Drop cached profiles for this app, otherwise Xcode reuses the old one and its old expiry date.
for p in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"/*.mobileprovision \
         "$HOME/Library/MobileDevice/Provisioning Profiles"/*.mobileprovision; do
  [ -f "$p" ] || continue
  security cms -D -i "$p" > "$WORK/old.plist" 2>/dev/null || continue
  id="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' "$WORK/old.plist" 2>/dev/null || true)"
  if [ "$id" = "$TEAM.$BUNDLE" ]; then rm -f "$p"; fi
done

# Throwaway app so Xcode creates the certificate and provisioning profile.
mkdir -p "$WORK/S/S.xcodeproj" "$WORK/S/Src"
cat > "$WORK/S/Src/App.swift" <<'SWIFT'
import SwiftUI
@main struct S: App { var body: some Scene { WindowGroup { Text("signer") } } }
SWIFT
cat > "$WORK/S/S.xcodeproj/project.pbxproj" <<PBX
// !\$*UTF8*\$!
{ archiveVersion = 1; objectVersion = 56; classes = {}; rootObject = A00000000000000000000001;
objects = {
 A00000000000000000000001 = {isa = PBXProject; buildConfigurationList = A00000000000000000000008; mainGroup = A00000000000000000000002; targets = (A00000000000000000000005); };
 A00000000000000000000002 = {isa = PBXGroup; children = (A00000000000000000000003); sourceTree = "<group>"; };
 A00000000000000000000003 = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = Src/App.swift; sourceTree = "<group>"; };
 A00000000000000000000004 = {isa = PBXBuildFile; fileRef = A00000000000000000000003; };
 A00000000000000000000005 = {isa = PBXNativeTarget; name = Signer; productName = Signer; productType = "com.apple.product-type.application"; productReference = A00000000000000000000007; buildConfigurationList = A00000000000000000000009; buildPhases = (A00000000000000000000006); buildRules = (); dependencies = (); };
 A00000000000000000000006 = {isa = PBXSourcesBuildPhase; files = (A00000000000000000000004); };
 A00000000000000000000007 = {isa = PBXFileReference; explicitFileType = wrapper.application; path = Signer.app; sourceTree = BUILT_PRODUCTS_DIR; };
 A00000000000000000000008 = {isa = XCConfigurationList; buildConfigurations = (A0000000000000000000000A); defaultConfigurationName = Debug; };
 A00000000000000000000009 = {isa = XCConfigurationList; buildConfigurations = (A0000000000000000000000B); defaultConfigurationName = Debug; };
 A0000000000000000000000A = {isa = XCBuildConfiguration; name = Debug; buildSettings = { SDKROOT = iphoneos; }; };
 A0000000000000000000000B = {isa = XCBuildConfiguration; name = Debug; buildSettings = {
   CODE_SIGN_STYLE = Automatic; DEVELOPMENT_TEAM = $TEAM; PRODUCT_BUNDLE_IDENTIFIER = "$BUNDLE"; PRODUCT_NAME = "\$(TARGET_NAME)";
   GENERATE_INFOPLIST_FILE = YES; IPHONEOS_DEPLOYMENT_TARGET = 17.0; SWIFT_VERSION = 5.0; TARGETED_DEVICE_FAMILY = "1,2"; }; };
}; }
PBX
xcodebuild -project "$WORK/S/S.xcodeproj" -scheme Signer -destination "id=$UDID" -derivedDataPath "$WORK/dd" \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration build > "$WORK/build.log" 2>&1 \
  || { grep -E "error:" "$WORK/build.log" | sed -E 's/^.*error: //' | head -3; die "Xcode signing failed."; }
SIGNER="$WORK/dd/Build/Products/Debug-iphoneos/Signer.app"

security cms -D -i "$SIGNER/embedded.mobileprovision" > "$WORK/profile.plist"
plutil -extract Entitlements xml1 -o "$WORK/ent.plist" "$WORK/profile.plist"
EXPIRES="$(plutil -extract ExpirationDate raw -o - "$WORK/profile.plist")"
(cd "$WORK" && codesign -d --extract-certificates=cert "$SIGNER" 2>/dev/null)
ID="$(openssl x509 -inform DER -in "$WORK/cert0" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')"

# App extensions and watch apps would each need their own profile, so they are removed.
# Watch apps are always removed. Extensions are removed unless STRIP_EXTENSIONS=0.
rm -rf "$APP/Watch"
if [ "${STRIP_EXTENSIONS:-1}" = "1" ]; then
  rm -rf "$APP/PlugIns" "$APP/Extensions"
elif [ -d "$APP/PlugIns" ]; then
  # Experimental: each extension needs its own profile, which a free Apple ID rarely allows.
  for x in "$APP"/PlugIns/*.appex; do
    [ -d "$x" ] || continue
    XID="$(basename "$x" .appex | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9')"
    plutil -replace CFBundleIdentifier -string "$BUNDLE.$XID" "$x/Info.plist"
    rm -rf "$x/_CodeSignature"
  done
fi
# Some repacked IPAs lose the executable bit; iOS then rejects the install at verification.
EXE="$(plutil -extract CFBundleExecutable raw -o - "$APP/Info.plist" 2>/dev/null || true)"
if [ -n "$EXE" ] && [ -f "$APP/$EXE" ]; then chmod +x "$APP/$EXE"; fi
find "$APP" -type f \( -name '*.dylib' -o -path '*.framework/*' \) ! -name '*.plist' ! -name 'CodeResources' -exec sh -c 'for f; do file -b "$f" | grep -q "Mach-O" && chmod +x "$f"; true; done' sh {} + || true
plutil -replace CFBundleIdentifier -string "$BUNDLE" "$APP/Info.plist"
cp "$SIGNER/embedded.mobileprovision" "$APP/embedded.mobileprovision"
find "$APP" -depth \( -name '*.framework' -o -name '*.dylib' \) -print0 |
  while IFS= read -r -d '' f; do codesign -f -s "$ID" "$f"; done
if [ "${STRIP_EXTENSIONS:-1}" != "1" ] && [ -d "$APP/PlugIns" ]; then
  for x in "$APP"/PlugIns/*.appex; do [ -d "$x" ] && codesign -f -s "$ID" "$x"; done
fi
codesign -f -s "$ID" --entitlements "$WORK/ent.plist" "$APP"

# Debug log with the local signature check, so a failed install can be diagnosed.
LOG="$HOME/Library/Logs/3CS-Sideloader-last.log"
mkdir -p "$(dirname "$LOG")"
{
  echo "== app: $NAME  bundle: $BUNDLE  team: $TEAM"
  echo "== codesign verify (deep, strict)"; codesign --verify --deep --strict --verbose=2 "$APP" 2>&1
  echo "== signed entitlements"; codesign -d --entitlements - "$APP" 2>&1
  echo "== executable"; ls -l "$APP/$EXE" 2>&1
} > "$LOG" 2>&1 || true

xcrun devicectl device install app --device "$UDID" "$APP" > "$WORK/install.log" 2>&1 \
  || { { echo "== install log"; cat "$WORK/install.log"; } >> "$LOG"; if grep -q "maximum number of installed apps" "$WORK/install.log"; then
      echo "Free Apple ID limit reached. Delete one of these from the iPhone: $(grep -oE '"[A-Z0-9]{10}\.[^"]+"' "$WORK/install.log" | tr -d '"' | sort -u | paste -sd, - | sed 's/,/, /g')"
    else
      tail -3 "$WORK/install.log"
    fi
    echo "Full log: $LOG"; die "Install failed."; }
echo "RESULT|$NAME|$EXPIRES"
