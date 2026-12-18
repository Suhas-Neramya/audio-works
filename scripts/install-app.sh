#!/bin/bash
# Installs the built app into /Applications (replacing an older copy) and launches it.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="$PWD/build/Audio Works.app"
DST="/Applications/Audio Works.app"
[ -d "$SRC" ] || { echo "Run scripts/build-app.sh first"; exit 1; }
pkill -x SpatialBridge 2>/dev/null || true
sleep 1
rm -rf "$DST"
# The app used to be called "Spatial Bridge": remove that copy so only one remains.
rm -rf "/Applications/Spatial Bridge.app"
ditto "$SRC" "$DST"
xattr -dr com.apple.quarantine "$DST" 2>/dev/null || true
echo "Installed $DST"
open "$DST"
