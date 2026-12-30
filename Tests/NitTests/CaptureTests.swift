import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import NitKit

// MARK: - Helpers

private typealias RGB = [Int]
private let gray: RGB = [200, 200, 200]
private let blue: RGB = [0, 0, 255]

/// Gray image with one blue block at `block`, in top-left pixel coordinates.
private func makeImage(width: Int, height: Int, block: CGRect) -> CGImage {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.setFillColor(CGColor(srgbRed: 200 / 255, green: 200 / 255, blue: 200 / 255, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
    context.fill(CGRect(x: block.minX, y: CGFloat(height) - block.maxY, width: block.width, height: block.height))
    return context.makeImage()!
}

private func decode(_ data: Data) throws -> CGImage {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
}

/// Top-left-origin pixel reader; bitmap memory is always top row first.
private struct Pixels {
    let width: Int
    let bytes: [UInt8]

    init(_ image: CGImage) {
        width = image.width
        var buffer = [UInt8](repeating: 0, count: image.width * image.height * 4)
        buffer.withUnsafeMutableBytes { raw in
            let context = CGContext(
                data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        bytes = buffer
    }

    subscript(x: Int, y: Int) -> RGB {
        let offset = (y * width + x) * 4
        return bytes[offset..<offset + 3].map(Int.init)
    }
}

private func close(_ a: RGB, _ b: RGB, tolerance: Int = 3) -> Bool {
    zip(a, b).allSatisfy { abs($0 - $1) <= tolerance }
}

// MARK: - ScreenCapturer

@Suite struct ScreenCapturerTests {
    // Off-center on both axes, so a flipped or mirrored rect can't pass.
    let block = CGRect(x: 100, y: 40, width: 80, height: 60)
    var image: CGImage { makeImage(width: 400, height: 300, block: block) }
    var selection: NormalizedRect { NormalizedRect(block, in: CGSize(width: 400, height: 300))! }

    @Test func convertsTopLeftSelectionToBottomLeft() throws {
        let rect = try #require(ScreenCapturer.pixelRect(for: selection, in: CGSize(width: 400, height: 300)))
        #expect(rect == block)
        #expect(ScreenCapturer.flipped(rect, imageHeight: 300) == CGRect(x: 100, y: 200, width: 80, height: 60))
    }

    @Test func annotatesAroundTheSelection() throws {
        let assets = try ScreenCapturer().renderPinAssets(from: image, selectionRect: selection)
        let annotated = try decode(assets.annotatedJPEG)
        #expect(annotated.width == 400 && annotated.height == 300)

        let pixels = Pixels(annotated)
        let ember = [255, 90, 71]
        // The whole selection stays untouched, corners aside.
        for point in [(140, 70), (101, 70), (178, 70), (140, 41), (140, 98)] {
            #expect(close(pixels[point.0, point.1], blue), "selection at \(point)")
        }
        // The 4px border sits just outside each edge.
        for point in [(98, 70), (181, 70), (140, 38), (140, 101)] {
            #expect(close(pixels[point.0, point.1], ember), "border at \(point)")
        }
        // Far away: dimmed by 18%, including where a vertically flipped box would be.
        for point in [(5, 5), (395, 295), (140, 230)] {
            #expect(close(pixels[point.0, point.1], [164, 164, 164]), "scrim at \(point)")
        }
    }

    @Test func keepsBorderVisibleAtTheScreenEdge() throws {
        let full = NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let pixels = Pixels(try ScreenCapturer.annotatedImage(from: image, selectionRects: [full]))
        for point in [(3, 150), (396, 150), (200, 3), (200, 296)] {
            #expect(close(pixels[point.0, point.1], [255, 90, 71]), "border at \(point)")
        }
    }

    @Test func cropsSelectionWithPadding() throws {
        let crop = try #require(ScreenCapturer.croppedImage(from: image, selectionRect: selection))
        #expect(crop.width == 80 + 48 && crop.height == 60 + 48)

        let pixels = Pixels(crop)
        #expect(close(pixels[24, 24], blue) && close(pixels[103, 83], blue))
        #expect(close(pixels[23, 24], gray) && close(pixels[24, 23], gray))
        #expect(close(pixels[104, 83], gray) && close(pixels[103, 84], gray))
    }

    @Test func clampsCropToTheImage() throws {
        let corner = NormalizedRect(x: 0.9, y: 0.9, width: 0.1, height: 0.1)
        let crop = try #require(ScreenCapturer.croppedImage(from: image, selectionRect: corner))
        #expect(crop.width == 40 + 24 && crop.height == 30 + 24)
    }

    @Test(arguments: [nil, NormalizedRect(x: 0.5, y: 0.5, width: 0, height: 0)])
    func skipsAnnotationWithoutASelection(selection: NormalizedRect?) throws {
        let assets = try ScreenCapturer().renderPinAssets(from: image, selectionRect: selection)
        #expect(assets.croppedJPEG == nil)
        #expect(close(Pixels(try decode(assets.annotatedJPEG))[5, 5], gray))
    }

    /// Grain over a gradient, which PNG can't compress, like a photo or a video on screen.
    private func makeBusyImage(width: Int, height: Int) throws -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!, info = CGImageAlphaInfo.noneSkipLast.rawValue
        var grain = Data(count: width * height * 4)
        grain.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        let provider = try #require(CGDataProvider(data: grain as CFData))
        let noise = try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info
        ))
        let colors = [CGColor(srgbRed: 0.1, green: 0.2, blue: 0.5, alpha: 1), CGColor(srgbRed: 0.9, green: 0.7, blue: 0.4, alpha: 1)]
        let gradient = try #require(CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil))
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        context.setAlpha(0.05)
        context.draw(noise, in: CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    @Test func pinScreenshotsAreCompactJPEGs() throws {
        let wide = try makeBusyImage(width: 4000, height: 2000)
        let box = try #require(NormalizedRect(CGRect(x: 1000, y: 500, width: 600, height: 300), in: CGSize(width: 4000, height: 2000)))
        let assets = try ScreenCapturer().renderPinAssets(from: wide, selectionRect: box)
        let cropped = try #require(assets.croppedJPEG)
        for data in [assets.annotatedJPEG, cropped] { #expect(data.starts(with: [0xFF, 0xD8, 0xFF])) }
        let annotated = try decode(assets.annotatedJPEG), crop = try decode(cropped)
        #expect(annotated.width == 2560 && annotated.height == 1280)
        // Every pixel of the screen, so small text stays sharp.
        #expect(crop.width == 600 + 48 && crop.height == 300 + 48)

        let png = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try ScreenCapturer.annotatedImage(from: wide, selectionRects: [box]), nil)
        #expect(CGImageDestinationFinalize(destination))
        #expect(assets.annotatedJPEG.count * 10 < png.length)
    }

    @Test func onlyScreenshotsOverTheLimitAreScaledDown() throws {
        let full = NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        for (width, height, expected) in [(2000, 4000, (1280, 2560)), (2560, 1440, (2560, 1440)), (300, 200, (300, 200))] {
            let assets = try ScreenCapturer().renderPinAssets(from: makeImage(width: width, height: height, block: .zero), selectionRect: full)
            for data in [assets.annotatedJPEG, try #require(assets.croppedJPEG)] {
                let image = try decode(data)
                #expect((image.width, image.height) == expected)
            }
        }
    }

    @Test func downscalesKeyframes() throws {
        let large = makeImage(width: 2880, height: 1800, block: CGRect(x: 600, y: 300, width: 900, height: 700))
        let data = try ScreenCapturer.jpegData(from: large, maxWidth: 1440, quality: 0.65)
        let decoded = try decode(data)
        #expect(decoded.width == 1440 && decoded.height == 900)
        #expect(data.starts(with: [0xFF, 0xD8, 0xFF]))
        #expect(data.count < 150_000)
    }

    @Test func respectsMaxWidthOnPortraitDisplaysAndNeverUpscales() throws {
        let portrait = makeImage(width: 1000, height: 2000, block: .zero)
        let scaled = try decode(ScreenCapturer.jpegData(from: portrait, maxWidth: 500, quality: 0.65))
        #expect(scaled.width == 500 && scaled.height == 1000)
        let native = try decode(ScreenCapturer.jpegData(from: portrait, maxWidth: 1440, quality: 0.65))
        #expect(native.width == 1000 && native.height == 2000)
    }

    @Test func lowerQualityIsSmaller() throws {
        let image = makeImage(width: 800, height: 600, block: block)
        let low = try ScreenCapturer.jpegData(from: image, maxWidth: 800, quality: 0.2)
        let high = try ScreenCapturer.jpegData(from: image, maxWidth: 800, quality: 1)
        #expect(low.count < high.count)
    }
}

// MARK: - EventTracker

@MainActor
@Suite struct EventTrackerTests {
    @Test func keepsOnlyTheNewestSixtyEvents() {
        let tracker = EventTracker()
        for index in 1...75 { tracker.record(.click, appName: "Safari", elementTitle: "Item \(index)") }

        let all = tracker.snapshotRecentEvents(limit: 1000)
        #expect(all.count == 60)
        #expect(all.first?.elementTitle == "Item 16")
        #expect(all.last?.elementTitle == "Item 75")
        #expect(tracker.snapshotRecentEvents(limit: 2).map(\.elementTitle) == ["Item 74", "Item 75"])
        #expect(tracker.snapshotRecentEvents(limit: -1).isEmpty)
    }

    private static func window(pid: pid_t, layer: Int = 0, alpha: Double = 1) -> [CFString: Any] {
        [kCGWindowOwnerPID: pid, kCGWindowLayer: layer, kCGWindowAlpha: alpha]
    }

    @Test func findsTheAppBehindNitAndSystemDialogs() {
        let own = ProcessInfo.processInfo.processIdentifier
        let bundleIDs: [pid_t: String] = [
            own: "com.videntic.renn", -2: "com.apple.SecurityAgent", -3: "com.example.menubar",
            -4: "com.example.overlay", -5: "com.mirror-browser", -6: "com.apple.finder",
        ]
        func resolve(_ pid: pid_t) -> EventTracker.TrackedApp? {
            guard let id = bundleIDs[pid], EventTracker.TrackedApp.isTracked(pid: pid, bundleID: id) else { return nil }
            return EventTracker.TrackedApp(pid: pid, name: id, bundleID: id)
        }
        let covering = [
            Self.window(pid: -3, layer: 25), Self.window(pid: own), Self.window(pid: -2), Self.window(pid: -4, alpha: 0),
        ]
        let windows = covering + [Self.window(pid: -5), Self.window(pid: -6)]
        #expect(EventTracker.topVisibleApp(in: windows, resolve: resolve)?.pid == -5)
        #expect(EventTracker.topVisibleApp(in: covering, resolve: resolve) == nil)

        // Resolved once, because the app may be gone the second time.
        var asked: [pid_t] = []
        let app = EventTracker.topVisibleApp(in: windows) { pid in
            defer { asked.append(pid) }
            return asked.contains(pid) ? nil : resolve(pid)
        }
        #expect(app?.pid == -5 && asked == [own, -2, -5])
    }

    /// The session was started from the menubar popover, so Renn is the active app.
    @Test func aPinRightAfterStartingFromTheMenubarKnowsItsApp() async {
        let browser = EventTracker.TrackedApp(pid: -5, name: "Strawberry", bundleID: "com.mirror-browser")
        let editor = EventTracker.TrackedApp(pid: -6, name: "Editor", bundleID: "com.example.editor")
        var visible: EventTracker.TrackedApp? = browser
        var active: EventTracker.TrackedApp?
        let tracker = EventTracker(
            lookUpURL: { _, _ in "https://app.test/chat" }, frontmostApp: { active }, topVisibleApp: { visible },
            isOnScreen: { _ in true }
        )
        var context = await tracker.currentContext()
        #expect(context.appName == "Strawberry" && context.url == "https://app.test/chat")

        // From the start on it is the app under test, whatever comes to the front while Renn is active.
        tracker.start()
        visible = editor
        context = await tracker.currentContext()
        #expect(context.appName == "Strawberry")
        active = editor
        context = await tracker.currentContext()
        #expect(context.appName == "Editor" && context.url == nil)
        tracker.stop()

        let lost = EventTracker(lookUpURL: { _, _ in nil }, frontmostApp: { nil }, topVisibleApp: { nil })
        #expect(await lost.currentContext().appName == "Unknown")
    }

    @MainActor private final class Screen {
        var visible: EventTracker.TrackedApp?
        var isLastActiveThere = true
        init(visible: EventTracker.TrackedApp?) { self.visible = visible }
    }

    /// L2: the app under test quit, or its last window was closed, while Renn was in front.
    @Test func anAppThatIsGoneIsNoLongerNamed() async {
        let gone = EventTracker.TrackedApp(pid: -5, name: "Gone", bundleID: "com.example.gone")
        let editor = EventTracker.TrackedApp(pid: -6, name: "Editor", bundleID: "com.example.editor")
        let screen = Screen(visible: gone)
        let tracker = EventTracker(
            lookUpURL: { _, _ in nil }, frontmostApp: { nil }, topVisibleApp: { screen.visible }, isOnScreen: { _ in screen.isLastActiveThere }
        )
        tracker.start()
        screen.visible = editor
        #expect(await tracker.currentContext().appName == "Gone")
        screen.isLastActiveThere = false
        #expect(await tracker.currentContext().appName == "Editor")
        tracker.stop()

        // No such process.
        let real = EventTracker(lookUpURL: { _, _ in nil }, frontmostApp: { nil }, topVisibleApp: { screen.visible })
        screen.visible = gone
        real.start()
        screen.visible = editor
        #expect(await real.currentContext().appName == "Editor")
        real.stop()

        #expect(EventTracker.hasWindow(-5, in: [Self.window(pid: -6), Self.window(pid: -5)]))
        #expect(!EventTracker.hasWindow(-5, in: [Self.window(pid: -6), Self.window(pid: -5, layer: 25), Self.window(pid: -5, alpha: 0)]))
    }

    @Test func scrubsEverythingItStoresAndReports() async throws {
        let secret = "sk-proj-abc123DEF456ghi789"
        let tracker = EventTracker()
        let (reported, continuation) = AsyncStream.makeStream(of: ActionEvent.self)
        tracker.onSignificantAction = { continuation.yield($0) }

        tracker.record(
            .click,
            appName: "Google Chrome",
            windowTitle: "Key \(secret)",
            url: "https://app.example.com/a?tab=1&token=hunter2",
            elementRole: "AXButton",
            elementTitle: "Copy \(secret)"
        )
        let stored = try #require(tracker.snapshotRecentEvents(limit: 1).first)
        #expect(stored.url == "https://app.example.com/a?tab=1")
        #expect(stored.windowTitle == "Key [REDACTED]")
        #expect(stored.elementTitle == "Copy [REDACTED]")
        #expect(stored.summary == "Clicked “Copy [REDACTED]” button in Google Chrome")

        var iterator = reported.makeAsyncIterator()
        #expect(await iterator.next() == stored)
    }

    @Test func hidesSensitiveFieldLabels() {
        let tracker = EventTracker()
        let event = tracker.record(.click, appName: "Safari", elementRole: "AXTextField", elementTitle: "API key for Bob")
        #expect(event.elementTitle == "Sensitive field")
        #expect(event.summary == "Clicked a sensitive field in Safari")
    }

    @Test func labelsElementsSafely() {
        #expect(ElementInspector.safeLabel(role: "AXTextField", subrole: "AXSecureTextField", labels: ["Bob"])
            == "Sensitive field")
        // Any label can give a field away, not only the first.
        #expect(ElementInspector.safeLabel(role: "AXTextField", subrole: nil, labels: ["Login", "Enter password"])
            == "Sensitive field")
        #expect(ElementInspector.safeLabel(role: "AXButton", subrole: nil, labels: ["", " Forgot\n password? "])
            == "Forgot password?")
        #expect(ElementInspector.safeLabel(role: "AXGroup", subrole: nil, labels: []) == nil)
    }

    @Test func redactsBeforeTruncating() {
        let text = String(repeating: "x", count: 110) + " lin_api_AbC123dEf456"
        let cleaned = EventTracker.cleaned(text)
        #expect(cleaned.count <= 120)
        #expect(!cleaned.contains("lin_api"))
    }

    @Test func startAndStopAreRepeatable() {
        let tracker = EventTracker()
        tracker.start()
        tracker.start()
        tracker.record(.pin, appName: "Safari")
        tracker.stop()
        tracker.stop()
        #expect(tracker.snapshotRecentEvents(limit: 10).last?.summary == "Pinned an issue in Safari")
        tracker.start()
        #expect(tracker.snapshotRecentEvents(limit: 10).isEmpty)
        tracker.stop()
    }
}

// MARK: - BrowserURLReader

@Suite struct BrowserURLReaderTests {
    @Test func runsEachScriptOnceAndNoneAfterTheBrowserQuit() {
        var ran: [String] = [], isRunning = true
        func read(quittingAfter last: String? = nil, answers: [String: String]) -> String? {
            (ran, isRunning) = ([], true)
            return BrowserURLReader.firstResult(of: ["first", "second"], isRunning: { isRunning }) { script in
                // A second run would find the browser gone.
                defer { ran.append(script); isRunning = script != last }
                return ran.contains(script) ? nil : answers[script]
            }
        }
        #expect(read(quittingAfter: "first", answers: ["first": "https://a.com"]) == "https://a.com" && ran == ["first"])
        #expect(read(answers: ["second": "https://b.com"]) == "https://b.com" && ran == ["first", "second"])
        #expect(read(quittingAfter: "first", answers: ["second": "https://b.com"]) == nil && ran == ["first"])
        #expect(BrowserURLReader.firstResult(of: ["first"], isRunning: { false }, evaluate: { $0 }) == nil)
    }

    @Test func sanitizesURLs() {
        #expect(BrowserURLReader.sanitized("https://a.com/p?token=x&id=2") == "https://a.com/p?id=2")
        #expect(BrowserURLReader.sanitized("data:text/html,secret") == nil)
        #expect(BrowserURLReader.sanitized("") == nil)
    }

    @Test func ignoresUnknownApps() async {
        #expect(BrowserURLReader.isSupported(bundleID: "com.google.Chrome"))
        #expect(!BrowserURLReader.isSupported(bundleID: "com.apple.finder"))
        #expect(!BrowserURLReader.isSupported(bundleID: nil))
        #expect(await BrowserURLReader().url(forBundleID: "com.apple.finder") == nil)
    }
}
