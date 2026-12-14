#!/bin/bash
# Usage: sign.sh app.ipa  -> re-sign with your free Apple ID and install on the iPhone.
set -euo pipefail
IPA="$1"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
die() { echo "ERROR: $*"; exit 1; }
[ -f "$IPA" ] || die "IPA not found"

TEAM="$(defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier 2>/dev/null | sed -nE 's/.*teamID = "?([A-Z0-9]{10})"?;.*/\1/p' | head -1 || true)"
[ -n "$TEAM" ] || die "Add your Apple ID in Xcode > Settings > Accounts."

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
rm -rf "$APP/PlugIns" "$APP/Extensions" "$APP/Watch"
plutil -replace CFBundleIdentifier -string "$BUNDLE" "$APP/Info.plist"
cp "$SIGNER/embedded.mobileprovision" "$APP/embedded.mobileprovision"
find "$APP" -depth \( -name '*.framework' -o -name '*.dylib' \) -print0 |
  while IFS= read -r -d '' f; do codesign -f -s "$ID" "$f"; done
codesign -f -s "$ID" --entitlements "$WORK/ent.plist" "$APP"

xcrun devicectl device install app --device "$UDID" "$APP" > "$WORK/install.log" 2>&1 \
  || { tail -5 "$WORK/install.log"; die "Install failed."; }
echo "RESULT|$NAME|$EXPIRES"
