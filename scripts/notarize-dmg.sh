#!/bin/bash
# Builds a signed, notarized dist/Pinpoint-<version>.dmg for the team.
#   DEVELOPER_ID    e.g. "Developer ID Application: Example Inc (TEAMID1234)"
#   NOTARY_PROFILE  created with `xcrun notarytool store-credentials <profile>`
set -euo pipefail

cd "$(dirname "$0")/.."
: "${DEVELOPER_ID:?Set DEVELOPER_ID to your Developer ID Application identity}"
: "${NOTARY_PROFILE:?Set NOTARY_PROFILE to a notarytool keychain profile}"
export DEVELOPER_ID
export VERSION="${VERSION:-0.1.0}"
DMG="dist/Pinpoint-$VERSION.dmg"

# Signs the app with scripts/Pinpoint.entitlements. The DMG itself can't carry entitlements, so check the app instead of
# finding out from users that dictation and browser URLs are blocked.
./scripts/build-app.sh
SIGNED="$(codesign -d --entitlements - --xml dist/Pinpoint.app 2>/dev/null)"
for key in com.apple.security.automation.apple-events com.apple.security.device.audio-input; do
    [[ "$SIGNED" == *"$key"* ]] || { echo "dist/Pinpoint.app is missing the $key entitlement." >&2; exit 1; }
done

echo "==> Creating $DMG"
STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
ditto dist/Pinpoint.app "$STAGING/Pinpoint.app"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname Pinpoint -srcfolder "$STAGING" -format UDZO -ov "$DMG"
codesign --force --timestamp --sign "$DEVELOPER_ID" "$DMG"

echo "==> Notarizing (usually a few minutes)"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

echo "==> Ready to share: $DMG"
