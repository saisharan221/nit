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
        guard CGPreflightScreenCaptureAccess() else { throw NitError.permissionDenied(.screenRecording) }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let display = try await Self.display(in: content, preferring: preferredDisplay)
            let filter = Self.filter(for: display, excluding: Self.ownApplications(in: content))
            let native = Self.nativeSize(of: filter)
            let size = Self.scaledSize(native, maxWidth: maxWidth)

            let configuration = SCStreamConfiguration()
            configuration.width = Int(size.width)
            configuration.height = Int(size.height)
            configuration.captureResolution = .best
            configuration.colorSpaceName = CGColorSpace.sRGB
            configuration.showsCursor = showsCursor
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            return FreezeFrame(image: image, displayID: display.displayID)
        } catch let error as NitError {
            throw error
        } catch let error as SCStreamError where error.code == .userDeclined {
            throw NitError.permissionDenied(.screenRecording)
        } catch {
            throw NitError.captureFailed(error.localizedDescription)
        }
    }

    /// The active display for a whole session, and its size in pixels. Renn must already have a window, since only
    /// then can everything it shows later be left out.
    static func recordingFilter() async throws -> (filter: SCContentFilter, native: CGSize) {
        guard CGPreflightScreenCaptureAccess() else { throw NitError.permissionDenied(.screenRecording) }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let own = ownApplications(in: content)
        guard !own.isEmpty else { throw NitError.captureFailed("Renn couldn't leave itself out of the recording.") }
        let filter = filter(for: try await display(in: content, preferring: nil), excluding: own)
        return (filter, nativeSize(of: filter))
    }

    /// The preferred display, else the one under the pointer, else the main one.
    private static func display(
        in content: SCShareableContent,
        preferring preferredDisplay: CGDirectDisplayID?
    ) async throws -> SCDisplay {
        let pointerID = await MainActor.run { activeScreen()?.displayID }
        for id in [preferredDisplay, pointerID, CGMainDisplayID()].compactMap(\.self) {
            if let display = content.displays.first(where: { $0.displayID == id }) { return display }
        }
        guard let display = content.displays.first else { throw NitError.captureFailed("No display is available.") }
        return display
    }

    private static func ownApplications(in content: SCShareableContent) -> [SCRunningApplication] {
        let ownPID = NSRunningApplication.current.processIdentifier
        return content.applications.filter { $0.processID == ownPID }
    }

    private static func filter(for display: SCDisplay, excluding applications: [SCRunningApplication]) -> SCContentFilter {
        SCContentFilter(display: display, excludingApplications: applications, exceptingWindows: [])
    }

    private static func nativeSize(of filter: SCContentFilter) -> CGSize {
        let scale = CGFloat(filter.pointPixelScale)
        return CGSize(width: filter.contentRect.width * scale, height: filter.contentRect.height * scale)
    }

    // MARK: Rendering

    public func renderPinAssets(
        from image: CGImage,
        selectionRects: [NormalizedRect],
        sketchStrokes: [SketchStroke],
        arrows: [ArrowAnnotation],
        noteAnchor: NormalizedPoint?
    ) throws -> (annotatedJPEG: Data, croppedJPEG: Data?) {
        let size = CGSize(width: image.width, height: image.height)
        let usable = selectionRects.filter { Self.pixelRect(for: $0, in: size) != nil }
        let strokes = sketchStrokes.filter { !$0.points.isEmpty }
        // Each bitmap is encoded and released before the next is made.
        let annotated = try autoreleasepool {
            try Self.pinJPEG(
                from: Self.annotatedImage(
                    from: image, selectionRects: usable, sketchStrokes: strokes, arrows: arrows, noteAnchor: noteAnchor
                ),
                quality: 0.85
            )
        }
        let cropped = try autoreleasepool {
            let drawn = Self.drawnAreas(strokes: strokes, arrows: arrows, in: size)
                + [noteAnchor.flatMap { Self.area(around: $0, in: size) }].compactMap(\.self)
            return try Self.cropSelection(for: usable + drawn)
                .flatMap { Self.croppedImage(from: image, selectionRect: $0) }
                // Sharper, for the small text in it.
                .map { try Self.pinJPEG(from: $0, quality: 0.88) }
        }
        return (annotated, cropped)
    }

    /// Every mark's colour, `#FF5A47`.
    private static let ember = CGColor(srgbRed: 1, green: 90 / 255, blue: 71 / 255, alpha: 1)
    private static let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

    /// Dims everything outside the selections and outlines each in ember with its number, then draws the sketch and the
    /// arrows on top. Same pixel size as `image`, which is returned untouched when there is nothing to draw.
    static func annotatedImage(
        from image: CGImage,
        selectionRects: [NormalizedRect],
        sketchStrokes: [SketchStroke] = [],
        arrows: [ArrowAnnotation] = [],
        noteAnchor: NormalizedPoint? = nil
    ) throws -> CGImage {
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
        guard !borders.isEmpty || !sketchStrokes.isEmpty || !arrows.isEmpty || noteAnchor != nil else { return image }
        guard let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { throw NitError.captureFailed("Not enough memory to annotate the screenshot.") }
        context.draw(image, in: bounds)
        if !borders.isEmpty { drawBoxes(borders, lineWidth: lineWidth, in: context, bounds: bounds) }
        let pen = penWidth(forImageWidth: image.width)
        draw(sketchStrokes, arrows, lineWidth: pen, in: context, size: size)
        var numbered = borders.map { $0.insetBy(dx: -lineWidth / 2, dy: -lineWidth / 2) }
        if let noteAnchor {
            let marker = AnnotationPath.noteMarker(at: noteAnchor.point(in: size), lineWidth: pen)
            draw(marker, in: context, size: size)
            numbered.append(marker.ring.insetBy(dx: -lineWidth, dy: -lineWidth))
        }
        drawCallouts(for: numbered, in: context, size: size)

        guard let result = context.makeImage() else {
            throw NitError.captureFailed("Couldn't render the annotated screenshot.")
        }
        return result
    }

    private static func drawBoxes(_ borders: [CGRect], lineWidth: CGFloat, in context: CGContext, bounds: CGRect) {
        let outlines = borders.map { roundedPath(flipped($0, imageHeight: bounds.height), radius: lineWidth * 1.5) }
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
        context.setLineWidth(lineWidth * 1.5)
        context.strokePath()
        context.restoreGState()

        context.setStrokeColor(ember)
        context.setLineWidth(lineWidth)
        for outline in outlines {
            context.addPath(outline)
            context.strokePath()
        }
    }

    /// Ember on a soft dark halo, so a line reads on light and dark screens alike.
    private static func draw(
        _ strokes: [SketchStroke],
        _ arrows: [ArrowAnnotation],
        lineWidth: CGFloat,
        in context: CGContext,
        size: CGSize
    ) {
        // Drawn upside down in top-left coordinates, the ones annotations use.
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.setShadow(offset: .zero, blur: lineWidth * 1.5, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.5))
        context.setStrokeColor(ember)
        context.setFillColor(ember)
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for stroke in strokes {
            context.addPath(AnnotationPath.sketch(through: stroke.points.map { $0.point(in: size) }))
            context.strokePath()
        }
        for arrow in arrows {
            // One layer, so the head's halo doesn't darken the end of its own line.
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            let (shaft, head) = AnnotationPath.arrow(
                from: arrow.start.point(in: size),
                to: arrow.end.point(in: size),
                lineWidth: lineWidth
            )
            context.addPath(shaft)
            context.strokePath()
            context.addPath(head)
            context.fillPath()
            context.endTransparencyLayer()
        }
    }

    /// An ember dot in a white ring.
    private static func draw(_ marker: (ring: CGRect, dot: CGRect), in context: CGContext, size: CGSize) {
        context.saveGState()
        context.setShadow(
            offset: .zero, blur: marker.ring.width / 3, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.5)
        )
        context.setFillColor(white)
        context.fillEllipse(in: flipped(marker.ring, imageHeight: size.height))
        context.restoreGState()
        context.setFillColor(ember)
        context.fillEllipse(in: flipped(marker.dot, imageHeight: size.height))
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
            context.setFillColor(ember)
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

    /// What each stroke and arrow covers, with room around it: a line is thin, and what an arrow points at lies just
    /// past its head.
    private static func drawnAreas(strokes: [SketchStroke], arrows: [ArrowAnnotation], in size: CGSize) -> [NormalizedRect] {
        let room = penWidth(forImageWidth: Int(size.width)) * 4
        let target = max(room, size.width * 0.03)
        let sketched = strokes.map { stroke in
            AnnotationPath.bounds(of: stroke.points.map { $0.point(in: size) }).insetBy(dx: -room, dy: -room)
        }
        let pointed = arrows.map { arrow in
            let (start, end) = (arrow.start.point(in: size), arrow.end.point(in: size))
            return AnnotationPath.bounds(of: [start, end]).insetBy(dx: -room, dy: -room)
                .union(AnnotationPath.bounds(of: [end]).insetBy(dx: -target, dy: -target))
        }
        return (sketched + pointed).compactMap { NormalizedRect($0, in: size) }
    }

    /// Enough of the screen around a note to recognize the place, whole even next to an edge.
    private static func area(around anchor: NormalizedPoint, in size: CGSize) -> NormalizedRect? {
        let point = anchor.point(in: size)
        let (width, height) = (size.width * 0.24, min(size.width * 0.16, size.height))
        return NormalizedRect(CGRect(
            x: max(0, min(point.x - width / 2, size.width - width)),
            y: max(0, min(point.y - height / 2, size.height - height)),
            width: width,
            height: height
        ), in: size)
    }

    /// What to crop to: the area around every annotation, or the first one when they are spread over most of the screen.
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

    /// 3pt on a 2x Retina display.
    static func penWidth(forImageWidth width: Int) -> CGFloat { borderWidth(forImageWidth: width) * 1.5 }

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
        let maxPixelSize = target == size ? nil : Int(max(target.width, target.height))
        return try autoreleasepool { try encodeJPEG(image, quality: quality, maxPixelSize: maxPixelSize) }
    }

    /// The longest side of a pin's screenshots. Plenty to read them by, at a fraction of an ultrawide's size on disk.
    static let maxPinPixelSize = 2560

    static func pinJPEG(from image: CGImage, quality: Double) throws -> Data {
        let isTooLarge = max(image.width, image.height) > maxPinPixelSize
        return try encodeJPEG(image, quality: quality, maxPixelSize: isTooLarge ? maxPinPixelSize : nil)
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double, maxPixelSize: Int?) throws -> Data {
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: min(max(quality, 0), 1)]
        if let maxPixelSize { options[kCGImageDestinationImageMaxPixelSize] = maxPixelSize }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NitError.captureFailed("Couldn't create an image encoder.")
        }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw NitError.captureFailed("Couldn't encode the screenshot.")
        }
        return data as Data
    }
}

/// Pen and arrow geometry, shared by the live overlay and the exported screenshot.
enum AnnotationPath {
    /// A smooth curve through a freehand stroke: each point bends a quadratic Bézier that joins the next one halfway.
    static func sketch(through points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first, let last = points.last else { return path }
        path.move(to: first)
        for (point, next) in zip(points, points.dropFirst()).dropFirst() {
            path.addQuadCurve(to: CGPoint(x: (point.x + next.x) / 2, y: (point.y + next.y) / 2), control: point)
        }
        // Also what makes a single tap a dot.
        path.addLine(to: last)
        return path
    }

    /// A line to stroke and a sharp head to fill, whose tip is exactly at `end`.
    static func arrow(from start: CGPoint, to end: CGPoint, lineWidth: CGFloat) -> (shaft: CGPath, head: CGPath) {
        let (dx, dy) = (end.x - start.x, end.y - start.y)
        let length = max(hypot(dx, dy), 0.001)
        let (ux, uy) = (dx / length, dy / length)
        let headLength = min(lineWidth * 5, length)
        let halfWidth = headLength * 0.48
        let base = CGPoint(x: end.x - ux * headLength, y: end.y - uy * headLength)

        let shaft = CGMutablePath()
        shaft.move(to: start)
        // Slightly into the head, so no gap shows between them.
        shaft.addLine(to: CGPoint(x: base.x + ux * headLength * 0.2, y: base.y + uy * headLength * 0.2))
        let head = CGMutablePath()
        head.move(to: end)
        head.addLine(to: CGPoint(x: base.x - uy * halfWidth, y: base.y + ux * halfWidth))
        head.addLine(to: CGPoint(x: base.x + uy * halfWidth, y: base.y - ux * halfWidth))
        head.closeSubpath()
        return (shaft, head)
    }

    /// The dot that marks where a note belongs, and the ring around it.
    static func noteMarker(at point: CGPoint, lineWidth: CGFloat) -> (ring: CGRect, dot: CGRect) {
        let center = CGRect(origin: point, size: .zero)
        let (ring, dot) = (lineWidth * 2.5, lineWidth * 1.75)
        return (center.insetBy(dx: -ring, dy: -ring), center.insetBy(dx: -dot, dy: -dot))
    }

    static func bounds(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .null }
        return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { rect, point in
            rect.union(CGRect(origin: point, size: .zero))
        }
    }
}

/// Where the numbered badges go, shared by the live overlay and the exported screenshot. Top-left origin.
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
