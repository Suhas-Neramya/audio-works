#!/bin/bash
# Builds the driver (if needed), builds the harness, and runs it against the bundle.
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRIVER_DIR="$(dirname "$TESTS_DIR")"
BUNDLE="$DRIVER_DIR/build/SpatialBridge.driver"
OUT="$DRIVER_DIR/build/tests"

"$DRIVER_DIR/build.sh"

mkdir -p "$OUT"
clang -isysroot "$(xcrun --show-sdk-path)" -mmacosx-version-min=14.0 \
    -std=c11 -O1 -g -Wall -Wextra -Werror \
    -framework CoreAudio -framework CoreFoundation \
    -o "$OUT/harness" "$TESTS_DIR/harness.c"

echo
echo "== plutil -lint =="
plutil -lint "$BUNDLE/Contents/Info.plist"
echo
echo "== codesign -dv =="
codesign -dv "$BUNDLE" 2>&1
codesign --verify --strict --verbose=1 "$BUNDLE" 2>&1
echo

status=0
echo "######## default build ########"
"$OUT/harness" "$BUNDLE" default || status=1

# Identity presets: configure temporary COPIES (the build output is never modified).
TMP="$(mktemp -d "${TMPDIR:-/tmp}/sb-identity.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
for preset in airpods builtin headphones714 atmos916 atmos714 atmos_max; do
    echo
    echo "######## preset: $preset ########"
    COPY="$TMP/$preset/SpatialBridge.driver"
    "$DRIVER_DIR/configure-identity.sh" "$BUNDLE" "$preset" "$COPY"
    codesign --verify --strict "$COPY"
    "$OUT/harness" "$COPY" "$preset" || status=1
done

# Invalid SBChannelLabels must be ignored entirely (default 16-channel 9.1.6 identity).
PB=/usr/libexec/PlistBuddy
for bad in empty too-many string float negative not-array; do
    echo
    echo "######## invalid SBChannelLabels: $bad -> default ########"
    COPY="$TMP/bad-$bad/SpatialBridge.driver"
    "$DRIVER_DIR/configure-identity.sh" "$BUNDLE" default "$COPY" >/dev/null
    PL="$COPY/Contents/Info.plist"
    case "$bad" in
        not-array) "$PB" -c "Add :SBChannelLabels integer 3" "$PL" ;;
        *)
            "$PB" -c "Add :SBChannelLabels array" "$PL"
            case "$bad" in
                empty) ;;
                too-many) for i in $(seq 1 33); do "$PB" -c "Add :SBChannelLabels: integer 1" "$PL"; done ;;
                string) "$PB" -c "Add :SBChannelLabels: integer 1" -c "Add :SBChannelLabels: string 2" "$PL" ;;
                float) "$PB" -c "Add :SBChannelLabels: integer 1" -c "Add :SBChannelLabels: real 2.5" "$PL" ;;
                negative) "$PB" -c "Add :SBChannelLabels: integer 1" -c "Add :SBChannelLabels: integer -3" "$PL" ;;
            esac ;;
    esac
    codesign --force --sign - --timestamp=none "$COPY" 2>/dev/null
    "$OUT/harness" "$COPY" default || status=1
done

# Re-applying 'default' to a configured copy must restore the default identity.
echo
echo "######## preset: airpods -> default (keys removed) ########"
"$DRIVER_DIR/configure-identity.sh" "$TMP/airpods/SpatialBridge.driver" default
"$OUT/harness" "$TMP/airpods/SpatialBridge.driver" default || status=1

echo
if [[ $status -eq 0 ]]; then echo "ALL HARNESS RUNS PASSED"; else echo "SOME HARNESS RUNS FAILED"; fi
exit $status
