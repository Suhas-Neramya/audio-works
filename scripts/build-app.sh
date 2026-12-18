#!/bin/bash
# Builds "Audio Works.app" (app + sbctl + 9.1.6 driver) into ./build without Xcode.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
APP="$ROOT/build/Audio Works.app"
CONFIG="${CONFIG:-release}"

UNIVERSAL="${UNIVERSAL:-0}"   # UNIVERSAL=1 → Apple Silicon + Intel (used for the DMG)

echo "==> Building Swift products ($CONFIG)"
swift build -c "$CONFIG" --arch arm64 --product SpatialBridge
swift build -c "$CONFIG" --arch arm64 --product sbctl
BIN="$(swift build -c "$CONFIG" --arch arm64 --show-bin-path)"
if [ "$UNIVERSAL" = "1" ]; then
    echo "==> Building Intel slice"
    X86="x86_64-apple-macosx14.0"
    swift build -c "$CONFIG" --triple "$X86" --product SpatialBridge
    swift build -c "$CONFIG" --triple "$X86" --product sbctl
    XBIN="$(swift build -c "$CONFIG" --triple "$X86" --show-bin-path)"
    UBIN="$ROOT/build/universal"
    mkdir -p "$UBIN"
    for p in SpatialBridge sbctl; do lipo -create "$BIN/$p" "$XBIN/$p" -output "$UBIN/$p"; done
    BIN="$UBIN"
fi

echo "==> Building driver"
"$ROOT/Driver/build.sh" >/dev/null

echo "==> Assembling bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Driver"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN/SpatialBridge" "$APP/Contents/MacOS/SpatialBridge"
cp "$BIN/sbctl" "$APP/Contents/MacOS/sbctl"
ditto "$ROOT/Driver/build/SpatialBridge.driver" "$APP/Contents/Resources/Driver/SpatialBridge.driver"
[ -f "$ROOT/Resources/AppIcon.icns" ] && cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> Signing (ad-hoc)"
codesign --force --sign - --timestamp=none "$APP/Contents/Resources/Driver/SpatialBridge.driver"
codesign --force --sign - --timestamp=none "$APP/Contents/MacOS/sbctl"
codesign --force --sign - --timestamp=none --identifier dev.spatialbridge.app "$APP"
codesign --verify --deep --strict "$APP"
echo "==> Built: $APP"
