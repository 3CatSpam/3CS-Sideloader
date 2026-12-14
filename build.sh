#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
# APP=path: build there without opening. ARCHS="arm64 x86_64": universal build.
RUN=""
if [ -z "${APP:-}" ]; then APP="$HOME/Applications/3CS Sideloader.app"; RUN=1; pkill -x "3CS Sideloader" || true; fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
for arch in ${ARCHS:-$(uname -m)}; do
  xcrun -sdk macosx swiftc -swift-version 5 -parse-as-library -O -target "$arch-apple-macos14" App.swift -o "$TMP/bin-$arch"
done
xcrun lipo -create "$TMP"/bin-* -output "$APP/Contents/MacOS/3CS Sideloader"
cp sign.sh check.sh uninstall.sh AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.resigner</string>
<key>CFBundleName</key><string>3CS Sideloader</string>
<key>CFBundleExecutable</key><string>3CS Sideloader</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>CFBundleDocumentTypes</key><array><dict>
  <key>CFBundleTypeName</key><string>iOS App</string>
  <key>CFBundleTypeRole</key><string>Viewer</string>
  <key>LSHandlerRank</key><string>Default</string>
  <key>LSItemContentTypes</key><array><string>com.apple.itunes.ipa</string></array>
</dict></array>
<key>UTImportedTypeDeclarations</key><array><dict>
  <key>UTTypeIdentifier</key><string>com.apple.itunes.ipa</string>
  <key>UTTypeDescription</key><string>iOS App</string>
  <key>UTTypeConformsTo</key><array><string>public.data</string></array>
  <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>ipa</string></array></dict>
</dict></array>
</dict></plist>
PLIST
codesign -f -s - "$APP"
if [ -n "$RUN" ]; then open "$APP"; echo "3CS Sideloader is in your menu bar."; fi
