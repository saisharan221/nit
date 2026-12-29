#!/bin/bash
# Builds a signed, notarized dist/Nit-<version>.dmg, a copy called dist/Nit.dmg for the permanent download link, and
# dist/SHA256SUMS.txt. See docs/RELEASING.md.
#   DEVELOPER_ID    e.g. "Developer ID Application: Example Inc (TEAMID1234)", or the certificate's SHA-1 fingerprint
# Notarization, one of:
#   APPLE_API_KEY_PATH, APPLE_API_KEY_ID, APPLE_API_ISSUER_ID   App Store Connect team API key; wins if both are set
#   NOTARY_PROFILE  created with `xcrun notarytool store-credentials <profile>`
# Optional: VERSION, BUILD_NUMBER, CODESIGN_KEYCHAIN (keychain file that holds DEVELOPER_ID).
set -euo pipefail

cd "$(dirname "$0")/.."
export VERSION="${VERSION:-0.1.0}"
# It ends up in file names and Info.plist.
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.]+)?$ ]]; then
    echo "VERSION must look like 0.1.0 or 0.1.0-beta.1, without a leading v. Got: $VERSION" >&2
    exit 1
fi
: "${DEVELOPER_ID:?Set DEVELOPER_ID to your Developer ID Application identity}"
export DEVELOPER_ID

if [[ -n "${APPLE_API_KEY_PATH:-}${APPLE_API_KEY_ID:-}${APPLE_API_ISSUER_ID:-}" ]]; then
    for name in APPLE_API_KEY_PATH APPLE_API_KEY_ID APPLE_API_ISSUER_ID; do
        [[ -n "${!name:-}" ]] || { echo "An App Store Connect API key also needs $name." >&2; exit 1; }
    done
    [[ -f "$APPLE_API_KEY_PATH" ]] || { echo "No API key file at APPLE_API_KEY_PATH: $APPLE_API_KEY_PATH" >&2; exit 1; }
    NOTARY_AUTH=(--key "$APPLE_API_KEY_PATH" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER_ID")
elif [[ -n "${NOTARY_PROFILE:-}" ]]; then
    NOTARY_AUTH=(--keychain-profile "$NOTARY_PROFILE")
else
    echo "Notarization needs credentials. Set one of:" >&2
    echo "  APPLE_API_KEY_PATH, APPLE_API_KEY_ID and APPLE_API_ISSUER_ID (App Store Connect API key)" >&2
    echo "  NOTARY_PROFILE (created with \`xcrun notarytool store-credentials <profile>\`)" >&2
    exit 1
fi
DMG="dist/Nit-$VERSION.dmg"

# Signs the app with scripts/Nit.entitlements. The DMG itself can't carry entitlements, so check the app instead of
# finding out from users that dictation and browser URLs are blocked.
./scripts/build-app.sh
SIGNED="$(codesign -d --entitlements - --xml dist/Nit.app 2>/dev/null)"
for key in com.apple.security.automation.apple-events com.apple.security.device.audio-input; do
    [[ "$SIGNED" == *"$key"* ]] || { echo "dist/Nit.app is missing the $key entitlement." >&2; exit 1; }
done

echo "==> Creating $DMG"
STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
ditto dist/Nit.app "$STAGING/Nit.app"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname Nit -srcfolder "$STAGING" -format UDZO -ov "$DMG"
SIGN=(codesign --force --timestamp --sign "$DEVELOPER_ID")
if [[ -n "${CODESIGN_KEYCHAIN:-}" ]]; then SIGN+=(--keychain "$CODESIGN_KEYCHAIN"); fi
"${SIGN[@]}" "$DMG"

echo "==> Notarizing (usually a few minutes)"
xcrun notarytool submit "$DMG" "${NOTARY_AUTH[@]}" --wait
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

echo "==> Checking that Gatekeeper accepts it"
spctl -a -vvv -t open --context context:primary-signature "$DMG"

cp "$DMG" dist/Nit.dmg
(cd dist && shasum -a 256 "Nit-$VERSION.dmg" Nit.dmg > SHA256SUMS.txt)

echo "==> Ready to share: $DMG, dist/Nit.dmg and dist/SHA256SUMS.txt"
