#!/bin/bash
# Installs SpatialBridge.driver into the system HAL plug-in folder and restarts coreaudiod.
# Must be run with administrator rights (e.g. via an authorization prompt from the app).
# Usage: install.sh [path/to/SpatialBridge.driver]
set -euo pipefail

DRIVER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${1:-$DRIVER_DIR/build/SpatialBridge.driver}"
DEST_DIR="/Library/Audio/Plug-Ins/HAL"
DEST="$DEST_DIR/SpatialBridge.driver"

if [[ "$(id -u)" -ne 0 ]]; then
    echo "install.sh: must be run as root" >&2
    exit 1
fi
if [[ ! -d "$SRC" || ! -f "$SRC/Contents/MacOS/SpatialBridge" ]]; then
    echo "install.sh: driver bundle not found at $SRC" >&2
    exit 1
fi

mkdir -p "$DEST_DIR"
rm -rf "$DEST"
/usr/bin/ditto "$SRC" "$DEST"
/usr/sbin/chown -R root:wheel "$DEST"
/bin/chmod -R go-w "$DEST"
/bin/chmod -R a+rX "$DEST"
# Drop any quarantine flag so coreaudiod will load it.
/usr/bin/xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

if ! /bin/launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null; then
    /usr/bin/killall coreaudiod 2>/dev/null || true
fi

echo "Installed $DEST"
