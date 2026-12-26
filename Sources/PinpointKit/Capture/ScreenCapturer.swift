import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// A native-resolution frame plus the display it came from, so the overlay opens on the right screen.
/// Holds a full bitmap: drop it as soon as the overlay closes.
public struct FreezeFrame: Sendable {
    public let image: CGImage
    public let displayID: CGDirectDisplayID

    /// Nil if the display was unplugged since the capture.
    @MainActor public var screen: NSScreen? {
        NSScreen.screens.first { $0.displayID == displayID }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// Stateless: no frame outlives the call that produced it.
public struct ScreenCapturer: ScreenCapturing {
    public init() {}

    /// The screen under the mouse cursor, else the main display.
    @MainActor public static func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.screens.first
    }

    /// The display showing the frontmost window of `pid`, for pins started from the HUD, where the pointer is on the
    /// pill's screen rather than the app under test's.
    public static func display(ofFrontWindowOf pid: pid_t) -> CGDirectDisplayID? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[CFString: Any]] ?? []
        let front = windows.first { $0[kCGWindowOwnerPID] as? pid_t == pid && $0[kCGWindowLayer] as? Int == 0 }
        guard let info = front,
              let bounds = (info[kCGWindowBounds] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) })
        else { return nil }
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(CGPoint(x: bounds.midX, y: bounds.midY), 1, &display, &count) == .success,
              count > 0
        else { return nil }
        return display
    }

    // MARK: Capturing

    public func captureFreezeFrame() async throws -> CGImage {
        try await captureActiveDisplay().image
    }

    /// Like `captureFreezeFrame()`, but also says which display was captured.
    /// - Parameter preferredDisplay: Captured instead of the display under the pointer when it is connected.
    public func captureActiveDisplay(preferring preferredDisplay: CGDirectDisplayID? = nil) async throws -> FreezeFrame {
        // No cursor: the real one is still on screen above the frozen frame.
        try await capture(maxWidth: nil, showsCursor: false, preferredDisplay: preferredDisplay)
    }

    public func captureKeyframeData(maxWidth: Int, quality: Double) async throws -> Data {
        let frame = try await capture(maxWidth: maxWidth, showsCursor: true)
        return try Self.jpegData(from: frame.image, maxWidth: maxWidth, quality: quality)
    }

    private func capture(
        maxWidth: Int?,
        showsCursor: Bool,
        preferredDisplay: CGDirectDisplayID? = nil
    ) async throws -> FreezeFrame {
        guard CGPreflightScreenCaptureAccess() else { throw PinpointError.permissionDenied(.screenRecording) }
        let pointerID = await MainActor.run { Self.activeScreen()?.displayID }
        let activeID = preferredDisplay ?? pointerID ?? CGMainDisplayID()
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == activeID })
                ?? content.displays.first(where: { $0.displayID == pointerID })
                ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                ?? content.displays.first
            else { throw PinpointError.captureFailed("No display is available.") }

            let ownPID = NSRunningApplication.current.processIdentifier
            let filter = SCContentFilter(
                display: display,
                excludingApplications: content.applications.filter { $0.processID == ownPID },
                exceptingWindows: []
            )
            let scale = CGFloat(filter.pointPixelScale)
            let native = CGSize(width: filter.contentRect.width * scale, height: filter.contentRect.height * scale)
            let size = Self.scaledSize(native, maxWidth: maxWidth)

            let configuration = SCStreamConfiguration()
            configuration.width = Int(size.width)
            configuration.height = Int(size.height)
            configuration.captureResolution = .best
            configuration.colorSpaceName = CGColorSpace.sRGB
            configuration.showsCursor = showsCursor
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            return FreezeFrame(image: image, displayID: display.displayID)
        } catch let error as PinpointError {
            throw error
        } catch let error as SCStreamError where error.code == .userDeclined {
            throw PinpointError.permissionDenied(.screenRecording)
        } catch {
            throw PinpointError.captureFailed(error.localizedDescription)
        }
    }

    // MARK: Rendering

    public func renderPinAssets(
        from image: CGImage,
        selectionRects: [NormalizedRect]
    ) throws -> (annotatedPNG: Data, croppedPNG: Data?) {
        let size = CGSize(width: image.width, height: image.height)
        let usable = selectionRects.filter { Self.pixelRect(for: $0, in: size) != nil }
        // Each bitmap is encoded and released before the next is made.
        let annotated = try autoreleasepool {
            try Self.encode(Self.annotatedImage(from: image, selectionRects: usable), as: .png)
        }
        let cropped = try autoreleasepool {
            try Self.cropSelection(for: usable)
                .flatMap { Self.croppedImage(from: image, selectionRect: $0) }
                .map { try Self.encode($0, as: .png) }
        }
        return (annotated, cropped)
    }

    private static let coral = CGColor(srgbRed: 1, green: 59 / 255, blue: 48 / 255, alpha: 1)
    private static let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

    /// Dims everything outside the selections and outlines each in coral with its number. Same pixel size as `image`,
    /// which is returned untouched when there is no usable selection.
    static func annotatedImage(from image: CGImage, selectionRects: [NormalizedRect]) throws -> CGImage {
        let size = CGSize(width: image.width, height: image.height)
        let bounds = CGRect(origin: .zero, size: size)
        let lineWidth = borderWidth(forImageWidth: image.width)
        let hairline = lineWidth / 4
        // A border hugs its selection from outside so it covers none of it, except at the screen edge, where it moves
        // inwards to stay visible.
        let inset = lineWidth / 2 + hairline
        let borders = selectionRects.compactMap { pixelRect(for: $0, in: size) }.map {
            $0.insetBy(dx: -lineWidth / 2, dy: -lineWidth / 2).intersection(bounds.insetBy(dx: inset, dy: inset))
        }.filter { !$0.isEmpty }
        guard !borders.isEmpty else { return image }
        guard let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { throw PinpointError.captureFailed("Not enough memory to annotate the screenshot.") }
        context.draw(image, in: bounds)

        let outlines = borders.map { roundedPath(flipped($0, imageHeight: size.height), radius: lineWidth * 1.5) }
        // Merged first, because overlapping boxes would cancel out under the even-odd rule.
        let highlighted = outlines.dropFirst().reduce(outlines[0]) { $0.union($1) }

        context.addRect(bounds)
        context.addPath(highlighted)
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.18))
        context.fillPath(using: .evenOdd)

        context.saveGState()
        // Clipped to the outside so the ambient shadow never tints the highlighted content.
        context.addRect(bounds)
        context.addPath(highlighted)
        context.clip(using: .evenOdd)
        context.setShadow(offset: .zero, blur: lineWidth * 1.5, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.24))
        context.addPath(highlighted)
        context.setStrokeColor(white.copy(alpha: 0.78)!)
        context.setLineWidth(lineWidth + hairline * 2)
        context.strokePath()
        context.restoreGState()

        context.setStrokeColor(coral)
        context.setLineWidth(lineWidth)
        for outline in outlines {
            context.addPath(outline)
            context.strokePath()
        }
        drawCallouts(for: borders.map { $0.insetBy(dx: -lineWidth / 2, dy: -lineWidth / 2) }, in: context, size: size)

        guard let result = context.makeImage() else {
            throw PinpointError.captureFailed("Couldn't render the annotated screenshot.")
        }
        return result
    }

    /// `#1`, `#2`, … Sized to stay legible after agents get the image downscaled to 1280px.
    private static func drawCallouts(for boxes: [CGRect], in context: CGContext, size: CGSize) {
        let height = max(20, (size.width / 78).rounded())
        let font = NSFont.monospacedSystemFont(ofSize: height * 0.62, weight: .semibold) as CTFont
        let labels = boxes.indices.map { index in
            CTLineCreateWithAttributedString(NSAttributedString(
                string: "#\(index + 1)",
                attributes: [.init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): white]
            ))
        }
        let sizes = labels.map { label in
            CGSize(width: (CTLineGetTypographicBounds(label, nil, nil, nil) + height * 0.65).rounded(), height: height)
        }
        for (label, frame) in zip(labels, CalloutLayout.frames(for: boxes, badgeSizes: sizes, in: size)) {
            let badge = flipped(frame, imageHeight: size.height)
            let path = roundedPath(badge, radius: height * 0.28)
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.28))
            context.addPath(path)
            context.setFillColor(coral)
            context.fillPath()
            context.restoreGState()

            context.addPath(path)
            context.setStrokeColor(white.copy(alpha: 0.26)!)
            context.setLineWidth(1)
            context.strokePath()

            let glyphs = CTLineGetBoundsWithOptions(label, .useGlyphPathBounds)
            context.textPosition = CGPoint(x: badge.midX - glyphs.midX, y: badge.midY - glyphs.midY)
            CTLineDraw(label, context)
        }
    }

    /// What to crop to: the area around every box, or the first box when they are spread over most of the screen.
    static func cropSelection(for selections: [NormalizedRect]) -> NormalizedRect? {
        guard let first = selections.first else { return nil }
        let unit = CGSize(width: 1, height: 1)
        let union = selections.dropFirst().reduce(first.rect(in: unit)) { $0.union($1.rect(in: unit)) }
        return union.width * union.height > 0.75 ? first : NormalizedRect(union, in: unit)
    }

    /// The unannotated selection plus `padding` pixels, clamped to the image. Nil for an empty selection.
    static func croppedImage(from image: CGImage, selectionRect: NormalizedRect, padding: CGFloat = 24) -> CGImage? {
        let size = CGSize(width: image.width, height: image.height)
        guard let rect = pixelRect(for: selectionRect, in: size) else { return nil }
        // `cropping(to:)` uses top-left pixel coordinates, unlike drawing.
        return image.cropping(
            to: rect.insetBy(dx: -padding, dy: -padding).intersection(CGRect(origin: .zero, size: size))
        )
    }

    /// Whole-pixel, top-left-origin selection. Nil if it is smaller than a pixel or outside the image.
    static func pixelRect(for selection: NormalizedRect, in size: CGSize) -> CGRect? {
        let rect = selection.rect(in: size)
        guard rect.width >= 1, rect.height >= 1 else { return nil }
        // Rounding edges (not `.integral`) keeps floating-point noise from growing the box by a pixel.
        let (minX, minY) = (rect.minX.rounded(), rect.minY.rounded())
        let pixels = CGRect(x: minX, y: minY, width: rect.maxX.rounded() - minX, height: rect.maxY.rounded() - minY)
            .intersection(CGRect(origin: .zero, size: size))
        return pixels.isEmpty ? nil : pixels
    }

    /// Converts between top-left and CoreGraphics' bottom-left origin.
    static func flipped(_ rect: CGRect, imageHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: imageHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Crisp 4px stroke (2pt on 2x Retina displays) — whisper-thin yet legible when downscaled for agents.
    static func borderWidth(forImageWidth width: Int) -> CGFloat {
        width >= 4800 ? 5 : 4
    }

    private static func roundedPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
        let radius = min(radius, rect.width / 2, rect.height / 2)
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    // MARK: Encoding

    /// Whole pixels, never upscaled. A nil or non-positive `maxWidth` means native size.
    static func scaledSize(_ size: CGSize, maxWidth: Int?) -> CGSize {
        var scale: CGFloat = 1
        if let maxWidth, maxWidth > 0, size.width > 0 { scale = min(1, CGFloat(maxWidth) / size.width) }
        return CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }

    static func jpegData(from image: CGImage, maxWidth: Int, quality: Double) throws -> Data {
        let size = CGSize(width: image.width, height: image.height)
        let target = scaledSize(size, maxWidth: maxWidth)
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: min(max(quality, 0), 1)]
        if target != size {
            options[kCGImageDestinationImageMaxPixelSize] = Int(max(target.width, target.height))
        }
        return try autoreleasepool { try encode(image, as: .jpeg, options: options) }
    }

    private static func encode(_ image: CGImage, as type: UTType, options: [CFString: Any] = [:]) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw PinpointError.captureFailed("Couldn't create an image encoder.")
        }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw PinpointError.captureFailed("Couldn't encode the screenshot.")
        }
        return data as Data
    }
}

/// Where the numbered badges go, shared by the live overlay and the exported PNG. Top-left origin.
enum CalloutLayout {
    /// Each badge sits outside its box at the top-left, or the next free corner that covers no other box. A box that
    /// fills the screen gets its badge inside.
    static func frames(for boxes: [CGRect], badgeSizes: [CGSize], in bounds: CGSize) -> [CGRect] {
        var placed: [CGRect] = []
        for (box, size) in zip(boxes, badgeSizes) {
            let right = max(box.minX, box.maxX - size.width)
            let candidates = [
                CGPoint(x: box.minX, y: box.minY - size.height),
                CGPoint(x: right, y: box.minY - size.height),
                CGPoint(x: box.minX, y: box.maxY),
                CGPoint(x: right, y: box.maxY),
            ].map { CGRect(origin: $0, size: size) }.filter { frame in
                CGRect(origin: .zero, size: bounds).contains(frame) && !placed.contains { $0.intersects(frame) }
            }
            // The last resort sits inside the box, kept wholly on screen.
            let inside = CGPoint(
                x: max(0, min(box.minX, bounds.width - size.width)),
                y: max(0, min(box.minY, bounds.height - size.height))
            )
            placed.append(
                candidates.first { frame in !boxes.contains { $0.intersects(frame) } }
                    ?? candidates.first
                    ?? CGRect(origin: inside, size: size)
            )
        }
        return placed
    }
}
