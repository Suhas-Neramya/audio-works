#!/bin/bash
# Rewrites the SB* identity keys in a SpatialBridge.driver bundle's Info.plist
# and re-signs it ad-hoc. The driver reads these keys once, at load time.
#
# Usage:
#   configure-identity.sh <bundle> <preset> [<output-bundle>]
#
#   <bundle>         a SpatialBridge.driver bundle
#   <preset>         default | airpods | builtin | headphones714 | atmos916 | atmos714 | atmos_max
#   <output-bundle>  if given, <bundle> is copied there first and only the copy
#                    is modified. Without it, <bundle> is modified in place, so
#                    pass a COPY (never the build output you want to keep as-is).
#
# Keys (all optional; absent = built-in default):
#   SBDeviceName, SBManufacturer, SBModelUID, SBDeviceUID       (strings)
#   SBTransportType  4-char code, e.g. blue bltn virt "usb "
#   SBOutputChannels 2 | 6 | 8 | 12 | 16 (both streams; 12 = 7.1.4, 16 = Atmos 9.1.6;
#                    absent = 16)
#   SBDataSource     4-char code, e.g. ispk hdpn (enables data-source properties)
#   SBDataSourceName string
#   SBTerminalType   4-char code for the output stream, e.g. hdph spkr
#   SBIsHidden       bool
#   SBChannelLabels  array of 1-32 integers (AudioChannelLabel values); sets the channel
#                    count and explicit layout of both streams, overrides SBOutputChannels.
#                    Invalid (empty, >32 entries, non-integers) = ignored.

set -euo pipefail

# ============================ PRESETS (edit here) ============================
# Each preset is a list of "Key|type|value" lines; type = string|integer|bool|intarray
# (intarray: space-separated integers).
# Keys not listed are removed (driver default applies).

preset_default() {
    :
}

preset_airpods() {
    cat <<'EOF'
SBDeviceName|string|AirPods Pro
SBManufacturer|string|Apple Inc.
SBTransportType|string|blue
SBModelUID|string|200E 4C
SBOutputChannels|integer|2
SBTerminalType|string|hdph
EOF
}

preset_builtin() {
    cat <<'EOF'
SBDeviceName|string|MacBook Pro Speakers
SBManufacturer|string|Apple Inc.
SBTransportType|string|bltn
SBModelUID|string|Speaker
SBOutputChannels|integer|2
SBDataSource|string|ispk
SBDataSourceName|string|MacBook Pro Speakers
SBTerminalType|string|spkr
EOF
}

preset_headphones714() {
    cat <<'EOF'
SBDeviceName|string|Audio Works Headphones
SBTerminalType|string|hdph
SBOutputChannels|integer|12
EOF
}

# Dolby Atmos 9.1.6 (16 ch: L R C LFE Ls Rs Rls Rrs Lw Rw Vhl Vhr Ltm Rtm Ltr Rtr).
# Same as the driver default; kept so the channel count can be pinned explicitly.
preset_atmos916() {
    cat <<'EOF'
SBOutputChannels|integer|16
EOF
}

# Dolby Atmos 7.1.4 (12 ch: L R C LFE Ls Rs Rls Rrs Vhl Vhr Ltr Rtr), the pre-9.1.6 default.
preset_atmos714() {
    cat <<'EOF'
SBOutputChannels|integer|12
EOF
}

# 22 ch: 9.1.6 (L R C LFE Ls Rs Rls Rrs Lw Rw Vhl Vhr Ltm Rtm Ltr Rtr) plus
# LeftCenter(7) RightCenter(8) CenterSurround(9) VerticalHeightCenter(14)
# TopCenterSurround(12) TopBackCenter(17), to see which positions Apple's decoder fills.
preset_atmos_max() {
    cat <<'EOF'
SBChannelLabels|intarray|1 2 3 4 5 6 33 34 35 36 13 15 49 51 52 54 7 8 9 14 12 17
EOF
}
# ============================================================================

ALL_KEYS="SBDeviceName SBManufacturer SBModelUID SBDeviceUID SBTransportType SBOutputChannels SBDataSource SBDataSourceName SBTerminalType SBIsHidden SBChannelLabels"
PLISTBUDDY=/usr/libexec/PlistBuddy

usage() { sed -n '5,13p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

[[ $# -ge 2 && $# -le 3 ]] || usage
SRC="${1%/}"
PRESET="$2"
DEST="${3:-}"

case "$PRESET" in
    default|airpods|builtin|headphones714|atmos916|atmos714|atmos_max) ;;
    *) echo "configure-identity.sh: unknown preset '$PRESET'" >&2; usage ;;
esac

if [[ ! -f "$SRC/Contents/Info.plist" ]]; then
    echo "configure-identity.sh: not a driver bundle: $SRC" >&2
    exit 1
fi

if [[ -n "$DEST" ]]; then
    DEST="${DEST%/}"
    rm -rf "$DEST"
    mkdir -p "$(dirname "$DEST")"
    /usr/bin/ditto "$SRC" "$DEST"
    BUNDLE="$DEST"
else
    BUNDLE="$SRC"
fi
PLIST="$BUNDLE/Contents/Info.plist"

for key in $ALL_KEYS; do
    "$PLISTBUDDY" -c "Delete :$key" "$PLIST" >/dev/null 2>&1 || true
done

while IFS='|' read -r key type value; do
    [[ -z "$key" ]] && continue
    if [[ "$type" == "intarray" ]]; then
        "$PLISTBUDDY" -c "Add :$key array" "$PLIST"
        for n in $value; do "$PLISTBUDDY" -c "Add :$key: integer $n" "$PLIST"; done
    elif [[ "$type" == "string" ]]; then
        value="${value//\\/\\\\}"; value="${value//\"/\\\"}"   # escape for PlistBuddy
        "$PLISTBUDDY" -c "Add :$key string \"$value\"" "$PLIST"
    else
        "$PLISTBUDDY" -c "Add :$key $type $value" "$PLIST"
    fi
done < <("preset_$PRESET")

plutil -lint "$PLIST" >/dev/null
codesign --force --sign - --timestamp=none "$BUNDLE" 2>/dev/null

echo "Configured $BUNDLE with preset '$PRESET'"
