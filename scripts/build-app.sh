#!/bin/bash
# Builds dist/Pinpoint.app. Set DEVELOPER_ID="Developer ID Application: …" for a hardened-runtime build that can be
# notarized. Otherwise signs with the LOCAL_SIGN_IDENTITY certificate ("Pinpoint Local Dev") if the Keychain has it, so
# macOS keeps the app's permissions across rebuilds, and ad hoc if not.
# Optional: VERSION, BUILD_NUMBER, PINPOINT_SCRATCH_PATH (SwiftPM build directory).
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="${VERSION:-0.1.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
LOCAL_SIGN_IDENTITY="${LOCAL_SIGN_IDENTITY:-Pinpoint Local Dev}"
SCRATCH="${PINPOINT_SCRATCH_PATH:-.build}"
APP="dist/Pinpoint.app"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# codesign refuses a name that several certificates share, so sign by fingerprint. Checked before the slow build.
LOCAL_SIGN_HASH=""
if [[ -z "${DEVELOPER_ID:-}" ]]; then
    LOCAL_SIGN_HASH="$(security find-identity -v -p codesigning | IDENTITY="$LOCAL_SIGN_IDENTITY" awk '
        length($2) == 40 && $2 ~ /^[0-9A-Fa-f]+$/ &&
            (tolower($2) == tolower(ENVIRON["IDENTITY"]) || index(tolower($0), "\"" tolower(ENVIRON["IDENTITY"]) "\"")) { print $2 }
    ' | sort -u)"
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
"${BUILD[@]}" --product Pinpoint
BIN_DIR="$("${BUILD[@]}" --show-bin-path)"
ARCHS="$(lipo -archs "$BIN_DIR/Pinpoint")"
if [[ "$ARCHS" != "arm64" ]]; then
    echo "Expected an arm64-only binary, got: $ARCHS" >&2
    exit 1
fi

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Pinpoint" "$APP/Contents/MacOS/Pinpoint"
cp -R "$BIN_DIR"/*.bundle "$APP/Contents/Resources/"
# For Settings → Copy Snippet.
cp web/pinpoint-bridge.js "$APP/Contents/Resources/"
# Local Whisper crashes without it.
if [[ ! -d "$APP/Contents/Resources/swift-transformers_Hub.bundle" ]]; then
    echo "swift-transformers_Hub.bundle not found in $BIN_DIR" >&2
    exit 1
fi

# Swift 6.2+ back-deploys Span to macOS 14 and 15 through this library; later macOS ships it in /usr/lib/swift,
# which stays first in the search path. Bundled so the app runs on Macs without the Command Line Tools.
if otool -L "$APP/Contents/MacOS/Pinpoint" | grep -q "@rpath/libswiftCompatibilitySpan.dylib"; then
    SPAN_LIB="$(find "$(xcode-select -p)" -path '*/swift-*/macosx/libswiftCompatibilitySpan.dylib' -print -quit)"
    if [[ -z "$SPAN_LIB" ]]; then
        echo "libswiftCompatibilitySpan.dylib not found in $(xcode-select -p)" >&2
        exit 1
    fi
    mkdir -p "$APP/Contents/Frameworks"
    lipo "$SPAN_LIB" -thin arm64 -output "$APP/Contents/Frameworks/libswiftCompatibilitySpan.dylib"
    install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Pinpoint"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>Pinpoint</string>
    <key>CFBundleIconFile</key><string>Pinpoint</string>
    <key>CFBundleIdentifier</key><string>com.videntic.pinpoint</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>Pinpoint</string>
    <key>CFBundleDisplayName</key><string>Pinpoint</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSScreenCaptureUsageDescription</key><string>During a QA session, Pinpoint records a small video of the screen, a small screenshot after clicks and app switches, and a full screenshot whenever you pin an issue. They stay in that session's folder on this Mac until you export or delete them.</string>
    <key>NSMicrophoneUsageDescription</key><string>During a QA session, Pinpoint records what you say and turns it into a transcript when the session ends. The recording is then deleted. It leaves this Mac only if you choose a cloud speech engine in Settings.</string>
    <key>NSSpeechRecognitionUsageDescription</key><string>Pinpoint turns what you say during a QA session into its transcript, on this Mac.</string>
    <key>NSAppleEventsUsageDescription</key><string>Pinpoint reads the current page address from your browser to add it to your pins.</string>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null

echo "==> Drawing icon"
cat > "$WORK/icon.swift" <<'SWIFT'
import AppKit

// A white map pin inside selection-corner brackets on a coral tile, on Apple's 1024pt icon grid.
func draw(in context: CGContext, pixels: CGFloat) {
    context.scaleBy(x: pixels / 1024, y: pixels / 1024)
    let tile = CGPath(
        roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
        cornerWidth: 186, cornerHeight: 186, transform: nil
    )
    context.saveGState()
    context.addPath(tile)
    context.clip()
    let colors = [
        CGColor(srgbRed: 1, green: 0.42, blue: 0.36, alpha: 1),
        CGColor(srgbRed: 0.91, green: 0.22, blue: 0.20, alpha: 1),
    ]
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)!
    context.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    context.restoreGState()

    let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    context.setStrokeColor(white)
    context.setLineWidth(44)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    let (low, high, arm) = (CGFloat(262), CGFloat(762), CGFloat(108))
    for (x, y, dx, dy) in [(low, low, arm, arm), (low, high, arm, -arm), (high, low, -arm, arm), (high, high, -arm, -arm)] {
        context.move(to: CGPoint(x: x + dx, y: y))
        context.addLine(to: CGPoint(x: x, y: y))
        context.addLine(to: CGPoint(x: x, y: y + dy))
    }
    context.strokePath()

    // Head plus the two tangents to the tip; the even-odd rule punches out the hole.
    let (center, radius, tip) = (CGPoint(x: 512, y: 566), CGFloat(128), CGPoint(x: 512, y: 336))
    let angle = asin(radius / (center.y - tip.y))
    let pin = CGMutablePath()
    pin.move(to: tip)
    pin.addArc(center: center, radius: radius, startAngle: -angle, endAngle: .pi + angle, clockwise: false)
    pin.closeSubpath()
    pin.addEllipse(in: CGRect(x: center.x - 50, y: center.y - 50, width: 100, height: 100))
    context.setFillColor(white)
    context.addPath(pin)
    context.fillPath(using: .evenOdd)
}

let iconset = URL(fileURLWithPath: CommandLine.arguments[1])
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        draw(in: context, pixels: CGFloat(pixels))
        let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try png.write(to: iconset.appendingPathComponent(name))
    }
}
SWIFT
mkdir "$WORK/Pinpoint.iconset"
swift "$WORK/icon.swift" "$WORK/Pinpoint.iconset"
iconutil -c icns "$WORK/Pinpoint.iconset" -o "$APP/Contents/Resources/Pinpoint.icns"

if [[ -n "${DEVELOPER_ID:-}" ]]; then
    echo "==> Signing as $DEVELOPER_ID"
    for library in "$APP"/Contents/Frameworks/*.dylib; do
        if [[ -e "$library" ]]; then
            codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID" "$library"
        fi
    done
    # Without these, the hardened runtime blocks dictation and reading the browser URL.
    codesign --force --options runtime --timestamp --entitlements scripts/Pinpoint.entitlements \
        --sign "$DEVELOPER_ID" "$APP"
elif [[ -n "$LOCAL_SIGN_HASH" ]]; then
    echo "==> Signing as $LOCAL_SIGN_IDENTITY ($LOCAL_SIGN_HASH)"
    codesign --force --deep --sign "$LOCAL_SIGN_HASH" "$APP"
else
    echo "==> Signing ad hoc (add a \"$LOCAL_SIGN_IDENTITY\" code-signing certificate to keep permissions across rebuilds)"
    codesign --force --deep --sign - "$APP"
fi
codesign --verify --deep --strict "$APP"

echo "==> Built $APP ($(du -sh "$APP" | cut -f1 | xargs))"
