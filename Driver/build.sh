#!/bin/bash
# Builds Driver/build/SpatialBridge.driver (universal arm64 + x86_64, ad-hoc signed).
set -euo pipefail

DRIVER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="$DRIVER_DIR/build"
BUNDLE="$BUILD_DIR/SpatialBridge.driver"
SDK="$(xcrun --show-sdk-path)"

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

clang -arch arm64 -arch x86_64 \
    -isysroot "$SDK" \
    -mmacosx-version-min=14.0 \
    -bundle \
    -std=c11 -O2 -Wall -Wextra -Wno-unused-parameter -Werror \
    -fvisibility=hidden \
    -framework CoreAudio -framework CoreFoundation \
    -o "$BUNDLE/Contents/MacOS/SpatialBridge" \
    "$DRIVER_DIR/src/SpatialBridgeDriver.c"

cp "$DRIVER_DIR/Info.plist" "$BUNDLE/Contents/Info.plist"
printf 'BNDL????' > "$BUNDLE/Contents/PkgInfo"

plutil -lint "$BUNDLE/Contents/Info.plist" >/dev/null
codesign --force --sign - --timestamp=none "$BUNDLE"

echo "Built $BUNDLE"
