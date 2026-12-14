#!/bin/bash
# Builds a universal app and packages it into dist/3CS-Sideloader.dmg.
set -euo pipefail
cd "$(dirname "$0")"

APP="dist/3CS Sideloader.app"
OUT="dist/3CS-Sideloader.dmg"
rm -rf "$APP" "$OUT"
mkdir -p dist build

APP="$APP" ARCHS="arm64 x86_64" ./build.sh
swift dmg/make_background.swift build/background.png 1
swift dmg/make_background.swift build/background@2x.png 2

[ -x build/venv/bin/dmgbuild ] || { python3 -m venv build/venv; build/venv/bin/pip install --quiet dmgbuild; }
build/venv/bin/dmgbuild -s dmg/settings.py -D app="$APP" "3CS Sideloader" "$OUT"
echo "Built $OUT ($(du -h "$OUT" | cut -f1))"
