#!/bin/bash
# Builds a universal (Apple Silicon + Intel) "Audio Works.app" and packages it as a shareable DMG:
#   dist/Audio-Works-<version>.dmg  (app, Applications shortcut, install guide)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

UNIVERSAL=1 CONFIG=release "$ROOT/scripts/build-app.sh"

APP="$ROOT/build/Audio Works.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DIST="$ROOT/dist"
STAGE="$ROOT/build/dmg-stage"
DMG="$DIST/Audio-Works-$VERSION.dmg"

echo "==> Staging"
rm -rf "$STAGE"; mkdir -p "$STAGE" "$DIST"
ditto "$APP" "$STAGE/Audio Works.app"
ln -s /Applications "$STAGE/Applications"
cp "$ROOT/Resources/DMG-ReadMe.txt" "$STAGE/How to Install.txt"

echo "==> Creating $DMG"
rm -f "$DMG"
hdiutil create -volname "Audio Works" -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$DMG" >/dev/null
hdiutil verify "$DMG" >/dev/null
rm -rf "$STAGE"

echo "==> Done: $DMG ($(du -h "$DMG" | cut -f1))"
shasum -a 256 "$DMG"
