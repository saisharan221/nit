#!/bin/bash
# Packs dist/Renn.app into a disk image that opens as a styled drag-to-Applications window. Neither signs nor notarizes,
# so it needs no Apple credentials: notarize-dmg.sh does both to what this builds. Never talks to Finder, which can hang
# on a CI runner; dmg-layout.swift writes the file Finder reads the window's look from.
#   ./scripts/build-dmg.sh [output.dmg]   dist/Renn-preview.dmg unless given; builds dist/Renn.app first if it is missing
set -euo pipefail

CALLER="$PWD"
cd "$(dirname "$0")/.."
DMG="${1:-$PWD/dist/Renn-preview.dmg}"
if [[ "$DMG" != /* ]]; then DMG="$CALLER/$DMG"; fi
APP="dist/Renn.app"
VOLUME="Renn"

if [[ ! -d "$APP" ]]; then ./scripts/build-app.sh; fi

WORK="$(mktemp -d)"
WORK="$(cd "$WORK" && pwd -P)"
STAGING="$WORK/staging"
MOUNT="$WORK/volume"

# macOS sometimes still holds a file it is scanning, most often on a busy CI runner.
retry() {
    for attempt in 1 2 3; do
        if "$@"; then return 0; fi
        if [[ "$attempt" != 3 ]]; then sleep $((attempt * 3)); fi
    done
    return 1
}

# Stops a command that takes longer than this many seconds.
within() { /usr/bin/perl -e 'alarm shift; exec @ARGV or exit 127' "$@"; }

# Also when there is no telling.
is_mounted() {
    local mounts
    mounts="$(mount)" || return 0
    [[ "$mounts" == *" on $MOUNT "* ]]
}

cleanup() {
    if is_mounted; then within 30 hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true; fi
    # Deleting would reach into the volume.
    if is_mounted; then
        echo "$MOUNT is still mounted, so $WORK was left there." >&2
    else
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT

pack() {
    within 300 hdiutil create -volname "$VOLUME" -srcfolder "$STAGING" -fs HFS+ -format "$1" -ov "$2" >/dev/null
}

# Finder shows .VolumeIcon.icns only once the volume itself is flagged, which takes mounting it for a moment, out of sight.
pack_with_icon() {
    command -v SetFile >/dev/null || return 1
    pack UDRW "$WORK/writable.dmg" || return 1
    within 60 hdiutil attach "$WORK/writable.dmg" -nobrowse -noautoopen -noverify -mountpoint "$MOUNT" >/dev/null || return 1
    SetFile -a C "$MOUNT" || return 1
    retry within 60 hdiutil detach "$MOUNT" >/dev/null || return 1
    retry within 300 hdiutil convert "$WORK/writable.dmg" -format UDZO -ov -o "$DMG" >/dev/null
}

echo "==> Creating $DMG"
mkdir "$STAGING" "$MOUNT"
ditto "$APP" "$STAGING/Renn.app"
ln -s /Applications "$STAGING/Applications"
cp "$APP/Contents/Resources/Renn.icns" "$STAGING/.VolumeIcon.icns"
swift scripts/dmg-layout.swift "$STAGING" "$VOLUME"

if ! pack_with_icon; then
    echo "Couldn't give the volume its own icon; it keeps the standard one." >&2
    retry pack UDZO "$DMG" || { echo "hdiutil couldn't create $DMG." >&2; exit 1; }
fi
