#!/bin/bash
# Builds dist/Nit.app. Set DEVELOPER_ID="Developer ID Application: …" for a hardened-runtime build that can be
# notarized. Otherwise signs with a "Nit Local Dev" certificate, or a "Pinpoint Local Dev" one from before the rename, if
# the Keychain has it, so macOS keeps the app's permissions across rebuilds, and ad hoc if not. LOCAL_SIGN_IDENTITY picks
# another certificate.
# Optional: VERSION, BUILD_NUMBER, NIT_SCRATCH_PATH (SwiftPM build directory).
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="${VERSION:-0.1.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
SCRATCH="${NIT_SCRATCH_PATH:-.build}"
APP="dist/Nit.app"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# codesign refuses a name that several certificates share, so sign by fingerprint. Checked before the slow build.
LOCAL_SIGN_HASH=""
if [[ -z "${DEVELOPER_ID:-}" ]]; then
    if [[ -n "${LOCAL_SIGN_IDENTITY:-}" ]]; then
        CANDIDATES=("$LOCAL_SIGN_IDENTITY")
    else
        CANDIDATES=("Nit Local Dev" "Pinpoint Local Dev")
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
"${BUILD[@]}" --product Nit
BIN_DIR="$("${BUILD[@]}" --show-bin-path)"
ARCHS="$(lipo -archs "$BIN_DIR/Nit")"
if [[ "$ARCHS" != "arm64" ]]; then
    echo "Expected an arm64-only binary, got: $ARCHS" >&2
    exit 1
fi

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Nit" "$APP/Contents/MacOS/Nit"
cp -R "$BIN_DIR"/*.bundle "$APP/Contents/Resources/"
# For Settings → Copy Snippet.
cp web/nit-bridge.js "$APP/Contents/Resources/"
# Local Whisper crashes without it.
if [[ ! -d "$APP/Contents/Resources/swift-transformers_Hub.bundle" ]]; then
    echo "swift-transformers_Hub.bundle not found in $BIN_DIR" >&2
    exit 1
fi

# Swift 6.2+ back-deploys Span to macOS 14 and 15 through this library; later macOS ships it in /usr/lib/swift,
# which stays first in the search path. Bundled so the app runs on Macs without the Command Line Tools.
if otool -L "$APP/Contents/MacOS/Nit" | grep -q "@rpath/libswiftCompatibilitySpan.dylib"; then
    SPAN_LIB="$(find "$(xcode-select -p)" -path '*/swift-*/macosx/libswiftCompatibilitySpan.dylib' -print -quit)"
    if [[ -z "$SPAN_LIB" ]]; then
        echo "libswiftCompatibilitySpan.dylib not found in $(xcode-select -p)" >&2
        exit 1
    fi
    mkdir -p "$APP/Contents/Frameworks"
    lipo "$SPAN_LIB" -thin arm64 -output "$APP/Contents/Frameworks/libswiftCompatibilitySpan.dylib"
    install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Nit"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>Nit</string>
    <key>CFBundleIconFile</key><string>Nit</string>
    <key>CFBundleIdentifier</key><string>com.videntic.nit</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>Nit</string>
    <key>CFBundleDisplayName</key><string>Nit</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSScreenCaptureUsageDescription</key><string>During a QA session, Nit records a small video of the screen, a small screenshot after clicks and app switches, and a full screenshot whenever you pin an issue. They stay in that session's folder on this Mac until you export or delete them.</string>
    <key>NSMicrophoneUsageDescription</key><string>During a QA session, Nit records what you say and turns it into a transcript when the session ends. The recording is then deleted. It leaves this Mac only if you choose a cloud speech engine in Settings.</string>
    <key>NSSpeechRecognitionUsageDescription</key><string>Nit turns what you say during a QA session into its transcript, on this Mac.</string>
    <key>NSAppleEventsUsageDescription</key><string>Nit reads the current page address from your browser to add it to your pins.</string>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null

echo "==> Drawing icon"
cat > "$WORK/icon.swift" <<'SWIFT'
import AppKit
import SwiftUI

// A hand-drawn loop inside selection brackets, in ember on smoked glass, on Apple's 1024pt icon grid.
func draw(in context: CGContext, pixels: CGFloat) {
    context.scaleBy(x: pixels / 1024, y: pixels / 1024)
    let isSmall = pixels <= 32
    func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
    func fill(from top: CGColor, to bottom: CGColor, between high: CGFloat = 924, and low: CGFloat = 100) {
        let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [top, bottom] as CFArray, locations: nil)!
        context.drawLinearGradient(gradient, start: CGPoint(x: 512, y: high), end: CGPoint(x: 512, y: low), options: [])
    }

    // The smallest sizes get their own, sturdier shapes on whole pixels.
    let (inset, stroke, low, arm): (CGFloat, CGFloat, CGFloat, CGFloat) = switch pixels {
    case ...16: (64, 64, 224, 96)
    case ...32: (96, 64, 256, 112)
    case ...64: (96, 48, 248, 112)
    default: (100, 40, 246, 118)
    }
    let bounds = CGRect(x: inset, y: inset, width: 1024 - 2 * inset, height: 1024 - 2 * inset)
    let tile = Path(roundedRect: bounds, cornerRadius: 186, style: .continuous).cgPath
    context.saveGState()
    context.addPath(tile)
    context.clip()
    fill(from: color(0x1E2026), to: color(0x141518))
    // A hairline of light along the rim, brightest at the top.
    context.addPath(tile)
    context.setLineWidth(pixels <= 16 ? 0 : isSmall ? 40 : 12)
    context.replacePathWithStrokedPath()
    context.clip()
    fill(from: color(0xFFFFFF, 0.30), to: color(0xFFFFFF, 0.04), between: 924, and: 300)
    context.restoreGState()

    let ember = color(0xFF5A47)
    context.setStrokeColor(ember)
    context.setLineWidth(stroke)
    context.setLineCap(isSmall ? .butt : .round)
    context.setLineJoin(.round)
    let (high, bend) = (1024 - low, CGFloat(isSmall ? 1 : 40))
    for (x, y, dx, dy) in [(low, low, arm, arm), (low, high, arm, -arm), (high, low, -arm, arm), (high, high, -arm, -arm)] {
        context.move(to: CGPoint(x: x + dx, y: y))
        context.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: CGPoint(x: x, y: y + dy), radius: bend)
        context.addLine(to: CGPoint(x: x, y: y + dy))
    }
    context.strokePath()

    // A bit more than one lap that starts inside and drifts out over its own beginning, as when circling something by
    // hand. Thinner where the pen lands and lifts.
    context.setLineCap(.round)
    let steps = 300, tilt = CGFloat.pi / 11
    let middle = isSmall ? CGPoint(x: 512, y: 512) : CGPoint(x: 506, y: 502)
    let lap = 2 * CGFloat.pi + (isSmall ? 0 : 0.9)
    let points = (0...steps).map { step -> (center: CGPoint, width: CGFloat) in
        let t = CGFloat(step) / CGFloat(steps)
        let angle = 1.45 * CGFloat.pi - lap / 2 + t * lap
        let radius = isSmall ? 1 : 0.9 + 0.57 * pow(t, 3.5)
        let (x, y) = ((isSmall ? 152 : 184) * radius * cos(angle), (isSmall ? 132 : 138) * radius * sin(angle))
        let pressure = sin(min(1, min(t, 1 - t) / 0.2) * .pi / 2)
        return (
            CGPoint(x: middle.x + x * cos(tilt) - y * sin(tilt), y: middle.y + x * sin(tilt) + y * cos(tilt)),
            isSmall ? 80 : (pixels <= 64 ? 60 : 48) * (0.55 + 0.45 * pressure)
        )
    }
    for (from, to) in zip(points, points.dropFirst()) {
        context.setLineWidth(to.width)
        context.move(to: from.center)
        context.addLine(to: to.center)
        context.strokePath()
    }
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
mkdir "$WORK/Nit.iconset"
swift "$WORK/icon.swift" "$WORK/Nit.iconset"
iconutil -c icns "$WORK/Nit.iconset" -o "$APP/Contents/Resources/Nit.icns"

if [[ -n "${DEVELOPER_ID:-}" ]]; then
    echo "==> Signing as $DEVELOPER_ID"
    for library in "$APP"/Contents/Frameworks/*.dylib; do
        if [[ -e "$library" ]]; then
            codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID" "$library"
        fi
    done
    # Without these, the hardened runtime blocks dictation and reading the browser URL.
    codesign --force --options runtime --timestamp --entitlements scripts/Nit.entitlements \
        --sign "$DEVELOPER_ID" "$APP"
elif [[ -n "$LOCAL_SIGN_HASH" ]]; then
    echo "==> Signing as $LOCAL_SIGN_IDENTITY ($LOCAL_SIGN_HASH)"
    codesign --force --deep --sign "$LOCAL_SIGN_HASH" "$APP"
else
    echo "==> Signing ad hoc (add a \"${CANDIDATES[0]}\" code-signing certificate to keep permissions across rebuilds)"
    codesign --force --deep --sign - "$APP"
fi
codesign --verify --deep --strict "$APP"

echo "==> Built $APP ($(du -sh "$APP" | cut -f1 | xargs))"
