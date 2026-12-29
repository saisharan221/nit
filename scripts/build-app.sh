#!/bin/bash
# Builds dist/Renn.app. Set DEVELOPER_ID="Developer ID Application: …" for a hardened-runtime build that can be
# notarized. Otherwise signs with a "Renn Local Dev" certificate, or a "Nit Local Dev" or "Pinpoint Local Dev" one from
# before the renames, if the Keychain has it, so macOS keeps the app's permissions across rebuilds, and ad hoc if not. LOCAL_SIGN_IDENTITY picks
# another certificate.
# Optional: VERSION, BUILD_NUMBER, RENN_SCRATCH_PATH (SwiftPM build directory), CODESIGN_KEYCHAIN (keychain file that holds
# DEVELOPER_ID, so CI never prompts or picks a certificate from another one).
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="${VERSION:-0.1.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
SCRATCH="${RENN_SCRATCH_PATH:-.build}"
APP="dist/Renn.app"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# codesign refuses a name that several certificates share, so sign by fingerprint. Checked before the slow build.
LOCAL_SIGN_HASH=""
if [[ -z "${DEVELOPER_ID:-}" ]]; then
    if [[ -n "${LOCAL_SIGN_IDENTITY:-}" ]]; then
        CANDIDATES=("$LOCAL_SIGN_IDENTITY")
    else
        CANDIDATES=("Renn Local Dev" "Nit Local Dev" "Pinpoint Local Dev")
    fi
    for LOCAL_SIGN_IDENTITY in "${CANDIDATES[@]}"; do
        LOCAL_SIGN_HASH="$(security find-identity -v -p codesigning | IDENTITY="$LOCAL_SIGN_IDENTITY" awk '
            length($2) == 40 && $2 ~ /^[0-9A-Fa-f]+$/ &&
                (tolower($2) == tolower(ENVIRON["IDENTITY"]) || index(tolower($0), "\"" tolower(ENVIRON["IDENTITY"]) "\"")) { print $2 }
        ' | sort -u)"
        if [[ -n "$LOCAL_SIGN_HASH" ]]; then break; fi
    done
    if [[ "$LOCAL_SIGN_HASH" == *$'\n'* ]]; then
        echo "Several code-signing certificates are called \"$LOCAL_SIGN_IDENTITY\":" >&2
        echo "$LOCAL_SIGN_HASH" >&2
        echo "Delete the extra ones in Keychain Access, or set LOCAL_SIGN_IDENTITY to one of these fingerprints." >&2
        exit 1
    fi
fi

echo "==> Building release binary (arm64)"
# This build system looks for package resources in Contents/Resources, where they can be signed. The default one looks
# only beside Contents, which codesign rejects, and otherwise in the build directory of the Mac that built the app.
BUILD=(swift build -c release --arch arm64 --build-system swiftbuild --scratch-path "$SCRATCH")
"${BUILD[@]}" --product Renn
BIN_DIR="$("${BUILD[@]}" --show-bin-path)"
ARCHS="$(lipo -archs "$BIN_DIR/Renn")"
if [[ "$ARCHS" != "arm64" ]]; then
    echo "Expected an arm64-only binary, got: $ARCHS" >&2
    exit 1
fi

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Renn" "$APP/Contents/MacOS/Renn"
cp -R "$BIN_DIR"/*.bundle "$APP/Contents/Resources/"
# For Settings → Copy Snippet.
cp web/renn-bridge.js "$APP/Contents/Resources/"
# For Settings → Browser Extension.
cp -R web/extension "$APP/Contents/Resources/RennExtension"
cp web/renn-bridge.js "$APP/Contents/Resources/RennExtension/"
# Local Whisper crashes without it.
if [[ ! -d "$APP/Contents/Resources/swift-transformers_Hub.bundle" ]]; then
    echo "swift-transformers_Hub.bundle not found in $BIN_DIR" >&2
    exit 1
fi

# Swift 6.2+ back-deploys Span to macOS 14 and 15 through this library; later macOS ships it in /usr/lib/swift,
# which stays first in the search path. Bundled so the app runs on Macs without the Command Line Tools.
if otool -L "$APP/Contents/MacOS/Renn" | grep -q "@rpath/libswiftCompatibilitySpan.dylib"; then
    SPAN_LIB="$(find "$(xcode-select -p)" -path '*/swift-*/macosx/libswiftCompatibilitySpan.dylib' -print -quit)"
    if [[ -z "$SPAN_LIB" ]]; then
        echo "libswiftCompatibilitySpan.dylib not found in $(xcode-select -p)" >&2
        exit 1
    fi
    mkdir -p "$APP/Contents/Frameworks"
    lipo "$SPAN_LIB" -thin arm64 -output "$APP/Contents/Frameworks/libswiftCompatibilitySpan.dylib"
    install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Renn"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>Renn</string>
    <key>CFBundleIconFile</key><string>Renn</string>
    <key>CFBundleIdentifier</key><string>com.videntic.renn</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>Renn</string>
    <key>CFBundleDisplayName</key><string>Renn</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSScreenCaptureUsageDescription</key><string>During a session, Renn records a small video of the screen, a small screenshot after clicks and app switches, and a full screenshot whenever you add a pin. They stay in that session's folder on this Mac until you export or delete them.</string>
    <key>NSMicrophoneUsageDescription</key><string>During a session, Renn records what you say and turns it into a transcript when the session ends. The recording is then deleted. It leaves this Mac only if you choose a cloud speech engine in Settings.</string>
    <key>NSSpeechRecognitionUsageDescription</key><string>Renn turns what you say during a session into its transcript, on this Mac.</string>
    <key>NSAppleEventsUsageDescription</key><string>Renn reads the current page address from your browser to add it to your pins.</string>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null

echo "==> Packaging icon"
mkdir "$WORK/Renn.iconset"
ICON_SRC="docs/images/icon.png"
if [[ ! -f "$ICON_SRC" ]]; then
    echo "Missing master icon at $ICON_SRC" >&2
    exit 1
fi
for points in 16 32 128 256 512; do
    sips -z "$points" "$points" "$ICON_SRC" --out "$WORK/Renn.iconset/icon_${points}x${points}.png" >/dev/null
    double=$((points * 2))
    sips -z "$double" "$double" "$ICON_SRC" --out "$WORK/Renn.iconset/icon_${points}x${points}@2x.png" >/dev/null
done
iconutil -c icns "$WORK/Renn.iconset" -o "$APP/Contents/Resources/Renn.icns"

if [[ -n "${DEVELOPER_ID:-}" ]]; then
    echo "==> Signing as $DEVELOPER_ID"
    SIGN=(codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID")
    if [[ -n "${CODESIGN_KEYCHAIN:-}" ]]; then SIGN+=(--keychain "$CODESIGN_KEYCHAIN"); fi
    for library in "$APP"/Contents/Frameworks/*.dylib; do
        if [[ -e "$library" ]]; then
            "${SIGN[@]}" "$library"
        fi
    done
    # Without these, the hardened runtime blocks dictation and reading the browser URL.
    "${SIGN[@]}" --entitlements scripts/Renn.entitlements "$APP"
elif [[ -n "$LOCAL_SIGN_HASH" ]]; then
    echo "==> Signing as $LOCAL_SIGN_IDENTITY ($LOCAL_SIGN_HASH)"
    codesign --force --deep --sign "$LOCAL_SIGN_HASH" "$APP"
else
    echo "==> Signing ad hoc (add a \"${CANDIDATES[0]}\" code-signing certificate to keep permissions across rebuilds)"
    codesign --force --deep --sign - "$APP"
fi
codesign --verify --deep --strict "$APP"

echo "==> Built $APP ($(du -sh "$APP" | cut -f1 | xargs))"
