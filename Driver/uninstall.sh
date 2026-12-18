#!/bin/bash
# Removes SpatialBridge.driver from the system HAL plug-in folder and restarts coreaudiod.
# Must be run with administrator rights.
set -euo pipefail

DEST="/Library/Audio/Plug-Ins/HAL/SpatialBridge.driver"

if [[ "$(id -u)" -ne 0 ]]; then
    echo "uninstall.sh: must be run as root" >&2
    exit 1
fi

if [[ -e "$DEST" ]]; then
    rm -rf "$DEST"
    echo "Removed $DEST"
else
    echo "Nothing to remove at $DEST"
fi

if ! /bin/launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null; then
    /usr/bin/killall coreaudiod 2>/dev/null || true
fi
