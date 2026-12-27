import AppKit
import AVFoundation
import Carbon.HIToolbox
import Foundation
import Testing
@testable import PinpointKit

private let start = Date(timeIntervalSince1970: 1_798_000_000)

private func withStore<T>(_ body: (SessionStore) async throws -> T) async throws -> T {
    let base = FileManager.default.temporaryDirectory.appending(path: "pinpoint-walkthrough-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: base) }
    return try await body(SessionStore(baseURL: base))
}

@MainActor
private func waitUntil(_ condition: @MainActor () async -> Bool) async {
    for _ in 0..<1500 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

// MARK: - Fakes

/// Hears the next line of a script every time it is asked.
private final class ScriptedDecoder: WhisperTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String]

    init(_ lines: [String]) { self.lines = lines }

    func transcribe(_ samples: [Float], isCurrent: @escaping @Sendable () -> Bool) async -> WhisperDecode? {
        let line = lock.withLock { lines.isEmpty ? "" : lines.removeFirst() }
        return WhisperDecode(segments: [.init(start: 0, text: line)])
    }
}

private let speech = (0..<AudioBufferStore.sampleRate).map { 0.2 * sin(Float($0) * 0.09) }
private let pause = [Float](repeating: 0, count: AudioBufferStore.sampleRate * 3 / 2)

/// Writes something to the file, like a recorder would, and counts its stops.
private final class FakeRecording: SessionVideoRecording, @unchecked Sendable {
    private let lock = NSLock()
    private var stops = 0
    let isPlayable: Bool

    init(isPlayable: Bool = true) { self.isPlayable = isPlayable }

    var stopCount: Int { lock.withLock { stops } }

    func stop() async -> Bool {
        lock.withLock { stops += 1 }
        return isPlayable
    }
}

private func makeImage(width: Int = 800, height: Int = 600, gray: CGFloat = 1) -> CGImage {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.setFillColor(CGColor(srgbRed: gray, green: gray, blue: gray, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

// MARK: - A session, start to end

extension LiveSessionTests {
@MainActor
@Suite struct ContinuousNarrationTests {
    private func onlySession(_ store: SessionStore) async throws -> QASession {
        let summary = try #require(await store.listSessions().first)
        return try await store.loadSession(id: summary.id)
    }

    @Test func everythingSaidIsKeptEvenWithoutASinglePin() async throws {
        let environment = SessionEnvironment(hasScreenRecording: true)
        try await withController(environment) { controller, store, _ in
            controller.startSession()
            await waitUntil { controller.liveSession != nil }
            let audio = AudioBufferStore()
            controller.voice.transcribe(audio, with: ScriptedDecoder([
                "I'm opening project 1844, the key is lin_api_AbC123dEf456.", "And the last thing before I stop",
            ]), continuous: true)

            audio.append(speech + pause)
            await waitUntil { (try? await onlySession(store).transcriptSegments.count) == 1 }
            // Still talking when the session ends, and not read yet.
            try await Task.sleep(for: .milliseconds(1200))
            audio.append(speech)
            let began = Date().addingTimeInterval(-1)
            await controller.prepareToQuit()

            let session = try await onlySession(store)
            #expect(session.pins.isEmpty)
            #expect(session.transcriptSegments.map(\.text) == [
                "I'm opening project 1844, the key is [REDACTED].", "And the last thing before I stop",
            ])
            let offsets = session.transcriptSegments.map(\.offsetSeconds)
            #expect(offsets[0] >= 0 && offsets[0] < offsets[1])
            #expect(abs(offsets[1] - began.timeIntervalSince(session.startedAt)) < 0.2)

            // A complete brief, on disk and over MCP.
            let directory = store.directory(for: session.id)
            let bundle = try String(contentsOf: directory.appending(path: "bundle.md"), encoding: .utf8)
            #expect(bundle.contains("- **Highlights:** 0\n"))
            #expect(bundle.contains("## Walkthrough Timeline\n\n- ["))
            #expect(bundle.contains("“And the last thing before I stop”"))
            #expect(!bundle.contains("## Highlights"))
            let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pinpoint_get_latest_session"}}"#
            let reply = try #require(await MCPServer.handleRequestLine(request, store: store))
            #expect(reply.contains("Walkthrough Timeline") && reply.contains("I'm opening project 1844"))
            for file in ["session.json", "bundle.md"] {
                #expect(try !String(contentsOf: directory.appending(path: file), encoding: .utf8).contains("lin_api_"))
            }
        }
    }

    @Test func aPinTakesWhatWasSaidAroundItAndTheTranscriptKeepsItToo() async throws {
        let display = CGMainDisplayID()
        var environment = SessionEnvironment(
            hasScreenRecording: true,
            captureDisplay: { _ in FreezeFrame(image: makeImage(), displayID: display) }
        )
        environment.annotate = { _ in
            var draft = PinDraft()
            draft.sketchStrokes = [SketchStroke(points: [NormalizedPoint(x: 0.2, y: 0.2), NormalizedPoint(x: 0.4, y: 0.3)])]
            return draft
        }
        try await withController(environment) { controller, store, _ in
            controller.startSession()
            await waitUntil { controller.liveSession != nil }
            let audio = AudioBufferStore()
            controller.voice.transcribe(audio, with: ScriptedDecoder(["The loading transition is choppy."]), continuous: true)
            audio.append(speech + pause)
            await waitUntil { (try? await onlySession(store).transcriptSegments.count) == 1 }

            controller.pinIssue()
            await controller.captureTask?.value
            // Counted at once; written in the background.
            #expect(controller.liveSession?.pinCount == 1)
            controller.pinIssue()
            await controller.captureTask?.value
            #expect(controller.liveSession?.pinCount == 2)
            await controller.prepareToQuit()

            let session = try await onlySession(store)
            #expect(session.pins.map(\.index) == [1, 2])
            let pin = session.pins[0]
            #expect(pin.title == "The loading transition is choppy")
            #expect(pin.sketchStrokes.count == 1)
            #expect(pin.croppedImagePath != nil && pin.annotatedImagePath != nil)
            let offset = try #require(pin.sessionOffsetSeconds)
            #expect(offset > 0 && offset <= session.durationSeconds)
            // The second pin doesn't repeat what the first one already has.
            #expect(session.pins[1].note.isEmpty)
            #expect(session.transcriptSegments.map(\.text) == ["The loading transition is choppy."])
        }
    }

    @Test func aCancelledQuickPinLeavesNothingBehind() async throws {
        let display = CGMainDisplayID()
        let recording = FakeRecording()
        var environment = SessionEnvironment(
            hasScreenRecording: true,
            captureDisplay: { _ in FreezeFrame(image: makeImage(), displayID: display) },
            startVideo: { _, _ in recording }
        )
        environment.annotate = { _ in nil }
        try await withController(environment, recordsVideo: true) { controller, store, _ in
            controller.pinIssue()
            await controller.captureTask?.value
            #expect(controller.liveSession == nil)
            #expect(await store.listSessions().isEmpty)
            #expect(recording.stopCount == 1)
        }
    }

    @Test func theRecordingIsLinkedOnceItIsFinished() async throws {
        let recording = FakeRecording()
        let environment = SessionEnvironment(hasScreenRecording: true, startVideo: { url, _ in
            try Data("video".utf8).write(to: url)
            return recording
        })
        try await withController(environment, recordsVideo: true) { controller, store, _ in
            controller.startSession()
            await waitUntil { controller.liveSession != nil }
            await controller.prepareToQuit()
            let session = try await onlySession(store)
            #expect(session.videoPath == "recording.mp4")
            #expect(recording.stopCount == 1)
            let path = store.directory(for: session.id).appending(path: "recording.mp4").path
            let bundle = try String(contentsOf: store.directory(for: session.id).appending(path: "bundle.md"), encoding: .utf8)
            #expect(bundle.contains("- **Video:** `\(path)`"))
        }
    }

    @Test func aSessionGoesOnWithoutARecording() async throws {
        let environment = SessionEnvironment(hasScreenRecording: true, startVideo: { _, _ in
            throw PinpointError.permissionDenied(.screenRecording)
        })
        try await withController(environment, recordsVideo: true) { controller, store, _ in
            controller.startSession()
            await waitUntil { controller.liveSession != nil }
            await controller.prepareToQuit()
            let session = try await onlySession(store)
            #expect(session.endedAt != nil && session.videoPath == nil)
            #expect(controller.errorMessage == nil)
        }
    }

    @Test func recoversAWalkthroughACrashLeftOpen() async throws {
        try await withController(SessionEnvironment()) { controller, store, _ in
            let narrated = try await store.createSession()
            try await store.addTranscriptSegment(TranscriptSegment(offsetSeconds: 42, text: "Look at this"), sessionID: narrated.id)
            let empty = try await store.createSession()
            await controller.recoverInterruptedSessions()
            let recovered = try await store.loadSession(id: narrated.id)
            #expect(Int(recovered.durationSeconds.rounded()) == 42)
            #expect(recovered.bundleMarkdownPath != nil)
            #expect(try await store.loadSession(id: empty.id).endedAt == nil)
        }
    }
}

}

// MARK: - Storage

@Suite struct WalkthroughStorageTests {
    @Test func transcriptIsRedactedAndKeptInSpokenOrder() async throws {
        try await withStore { store in
            let id = try await store.createSession().id
            for (offset, text) in [(9.0, "Third"), (2, "My token is lin_api_AbC123dEf456"), (5, "Second")] {
                try await store.addTranscriptSegment(TranscriptSegment(offsetSeconds: offset, text: text), sessionID: id)
            }
            #expect(try await store.loadSession(id: id).transcriptSegments.map(\.offsetSeconds) == [2, 5, 9])
            let json = try String(contentsOf: store.directory(for: id).appending(path: "session.json"), encoding: .utf8)
            #expect(!json.contains("lin_api_") && json.contains("[REDACTED]"))
        }
    }

    @Test func aRecordingNeverLeavesItsSessionFolder() async throws {
        try await withStore { store in
            let id = try await store.createSession().id
            let directory = store.directory(for: id)
            #expect(try await store.videoURL(sessionID: id).path == directory.appending(path: "recording.mp4").path)
            // Nothing was recorded, and an empty file is no recording either.
            #expect(try await store.attachVideo(sessionID: id).videoPath == nil)
            try Data().write(to: directory.appending(path: "recording.mp4"))
            #expect(try await store.attachVideo(sessionID: id).videoPath == nil)

            let outside = store.baseURL.appending(path: "outside.mp4")
            try Data("video".utf8).write(to: outside)
            try FileManager.default.removeItem(at: directory.appending(path: "recording.mp4"))
            try FileManager.default.createSymbolicLink(at: directory.appending(path: "recording.mp4"), withDestinationURL: outside)
            await #expect(throws: PinpointError.self) { try await store.videoURL(sessionID: id) }
            await #expect(throws: PinpointError.self) { try await store.attachVideo(sessionID: id) }

            for path in ["../../outside.mp4", outside.path, "recording.mp4"] {
                let tampered = QASession(id: id, videoPath: path)
                #expect(!MarkdownExporter.renderSession(tampered, sessionDirectory: directory).contains("Video"))
            }
        }
    }

    @Test func sessionsAndSettingsFromBeforeWalkthroughsStillLoad() throws {
        let json = """
            {"id":"s","startedAt":"2026-12-26T10:00:00.000Z","keyframes":[],"recentEvents":[],
            "pins":[{"id":"\(UUID().uuidString)","index":1,"createdAt":"2026-12-26T10:00:18.000Z","type":"bug","title":"T",
            "note":"","expectedBehavior":"","appName":"Chrome","reproSteps":[],"consoleErrors":[],"failedRequests":[],"isSelectedForExport":true}]}
            """
        let session = try JSONDecoder.pinpoint.decode(QASession.self, from: Data(json.utf8))
        #expect(session.transcriptSegments.isEmpty && session.videoPath == nil)
        #expect(session.pins[0].sketchStrokes.isEmpty && session.pins[0].arrows.isEmpty)
        #expect(session.pins[0].sessionOffsetSeconds == nil)
        #expect(session.offset(of: session.pins[0]) == 18)

        let settings = try JSONDecoder().decode(PinpointSettings.self, from: Data(#"{"linearTeamKey":"ENG"}"#.utf8))
        #expect(settings.autoNarrateOnStart && settings.recordSessionVideo)
    }

    @Test func pointsStayInsideTheImage() {
        #expect(NormalizedPoint(x: -1, y: 2) == NormalizedPoint(x: 0, y: 1))
        #expect(NormalizedPoint(CGPoint(x: 50, y: 25), in: CGSize(width: 100, height: 100)) == NormalizedPoint(x: 0.5, y: 0.25))
        #expect(NormalizedPoint(.zero, in: .zero) == nil)
    }
}

// MARK: - Timeline

@Suite struct TimelineExportTests {
    private func event(_ kind: ActionKind, _ summary: String, at seconds: Double) -> ActionEvent {
        ActionEvent(timestamp: start + seconds, kind: kind, appName: "Chrome", summary: summary)
    }

    private var session: QASession {
        QASession(
            id: "s", startedAt: start, endedAt: start + 4000,
            pins: [
                PinItem(index: 1, createdAt: start + 18, title: "Loading transition is choppy", appName: "Chrome", sessionOffsetSeconds: 18),
                PinItem(index: 2, createdAt: start + 3723, title: "Wrong total", appName: "Chrome", sessionOffsetSeconds: 3723),
            ],
            recentEvents: [
                event(.appSwitch, "Switched to Chrome", at: 1), event(.click, "Clicked Save", at: 13),
                event(.navigation, "Navigated to https://a.com/1844", at: 15),
                event(.navigation, "Navigated to https://a.com/1844", at: 16),
                event(.pin, "Pinned an issue", at: 18),
            ],
            transcriptSegments: [
                TranscriptSegment(offsetSeconds: 12.4, text: "So I'm opening project 1844,\nnotice how choppy this loader is"),
                TranscriptSegment(offsetSeconds: 20, text: " "),
                TranscriptSegment(offsetSeconds: 25, text: "And now the totals"),
            ]
        )
    }

    @Test func interleavesSpeechNavigationAndHighlights() {
        let markdown = MarkdownExporter.renderSession(session, sessionDirectory: URL(fileURLWithPath: "/tmp/s"))
        let sections = markdown.components(separatedBy: "\n\n---\n\n")
        #expect(sections.count == 4)
        #expect(sections[1] == """
            ## Walkthrough Timeline

            - [00:01] Switched to Chrome
            - [00:12] “So I'm opening project 1844, notice how choppy this loader is”
            - [00:15] Navigated to https://a.com/1844
            - → **Highlight #1** [00:18] — Loading transition is choppy
            - [00:25] “And now the totals”
            - → **Highlight #2** [1:02:03] — Wrong total
            """)
        #expect(sections[2].hasPrefix("## Highlights\n\n### Highlight #1 [00:18] [Bug] — Loading transition is choppy"))
        #expect(sections[3].hasPrefix("### Highlight #2 [1:02:03] [Bug] — Wrong total"))
    }

    /// Unchecking a highlight takes the words spoken over it out of the brief too.
    @Test func aPartialSelectionLeavesTheStoryOut() {
        var partial = session
        partial.pins[1].isSelectedForExport = false
        let markdown = MarkdownExporter.renderSession(partial, sessionDirectory: URL(fileURLWithPath: "/tmp/s"))
        #expect(markdown.contains("1 selected of 2") && markdown.contains("Loading transition is choppy"))
        for absent in ["Walkthrough Timeline", "And now the totals", "Wrong total"] { #expect(!markdown.contains(absent)) }
        #expect(SessionSummary(session: partial, directory: URL(fileURLWithPath: "/tmp/s"), totalBytes: 0).narrationPreview == nil)

        partial.pins[0].isSelectedForExport = false
        let story = MarkdownExporter.renderSession(partial, sessionDirectory: URL(fileURLWithPath: "/tmp/s"))
        #expect(story.contains("And now the totals") && !story.contains("Highlight #"))
    }

    @Test func thereIsNoTimelineWhenOnlyHighlightsHappened() {
        let quiet = QASession(id: "s", startedAt: start, endedAt: start + 60, pins: [PinItem(createdAt: start + 5, appName: "Chrome")])
        #expect(!MarkdownExporter.renderSession(quiet, sessionDirectory: URL(fileURLWithPath: "/tmp/s")).contains("Timeline"))
    }
}

// MARK: - Titles

@Suite struct PinNarrationTests {
    @Test(arguments: [
        // Pointed at after the sentence was finished: that sentence is the issue.
        ("the old page. The loader is choppy.", "", "The loader is choppy.", "The loader is choppy."),
        // Said while drawing.
        ("Nice page.", "This button is cut off", "Nice page. This button is cut off", "This button is cut off"),
        // The screen froze mid-sentence.
        ("Nice page. This button", "is cut off", "Nice page. This button is cut off", "This button is cut off"),
        // Better half a sentence than nothing.
        ("and it never loads", "", "and it never loads", "and it never loads"),
        ("", "", "", ""),
    ])
    func takesTheSentenceThatNamesTheIssue(before: String, during: String, text: String, title: String) {
        let narration = PinNarration(before: before, during: during)
        #expect(narration.text == text)
        #expect(narration.titleSource == title)
    }
}

// MARK: - Drawing

@MainActor
@Suite struct AnnotationCanvasTests {
    private let canvas = AnnotationCanvas(bounds: CGSize(width: 1000, height: 500))

    private func drag(_ points: CGPoint...) {
        canvas.began(at: points[0])
        points.dropFirst().dropLast().forEach(canvas.moved)
        canvas.ended(at: points[points.count - 1])
    }

    @Test func drawsWithEachTool() {
        #expect(canvas.tool == .sketch)
        drag(CGPoint(x: 100, y: 100), CGPoint(x: 150, y: 120), CGPoint(x: 200, y: 100))
        canvas.tool = .box
        drag(CGPoint(x: 300, y: 200), CGPoint(x: 250, y: 100))
        canvas.tool = .arrow
        drag(CGPoint(x: 0, y: 0), CGPoint(x: 500, y: 250))
        let draft = canvas.finishedDraft()
        #expect(draft.sketchStrokes == [SketchStroke(points: [
            NormalizedPoint(x: 0.1, y: 0.2), NormalizedPoint(x: 0.15, y: 0.24), NormalizedPoint(x: 0.2, y: 0.2),
        ])])
        #expect(draft.selectionRects == [NormalizedRect(CGRect(x: 250, y: 100, width: 50, height: 100), in: canvas.bounds)!])
        #expect(draft.arrows == [ArrowAnnotation(start: NormalizedPoint(x: 0, y: 0), end: NormalizedPoint(x: 0.5, y: 0.5))])
    }

    @Test func undoTakesBackOneMarkAtATime() {
        for x in [100.0, 300] { drag(CGPoint(x: x, y: 100), CGPoint(x: x + 50, y: 100)) }
        canvas.undo()
        #expect(canvas.marks.count == 1)
        // Mid-drag it drops only what is under the pen.
        canvas.began(at: .zero)
        canvas.moved(to: CGPoint(x: 80, y: 80))
        canvas.undo()
        #expect(canvas.draft == nil && canvas.marks.count == 1)
        canvas.undo()
        canvas.undo()
        #expect(canvas.marks.isEmpty)
    }

    @Test func ignoresStrayClicksButKeepsAMarkStillBeingDrawn() {
        drag(CGPoint(x: 10, y: 10), CGPoint(x: 12, y: 11))
        canvas.tool = .box
        drag(CGPoint(x: 10, y: 10), CGPoint(x: 90, y: 12))
        #expect(canvas.finishedDraft() == PinDraft())
        canvas.began(at: CGPoint(x: 10, y: 10))
        canvas.moved(to: CGPoint(x: 90, y: 90))
        #expect(canvas.finishedDraft().selectionRects.count == 1)
    }

    @Test(arguments: [
        (kVK_Escape, "\u{1B}", OverlayKey.cancel), (kVK_Return, "\r", .done), (kVK_Space, " ", .done),
        (kVK_ANSI_KeypadEnter, "\u{3}", .done), (kVK_ANSI_1, "1", .tool(.sketch)), (kVK_ANSI_P, "P", .tool(.sketch)),
        (kVK_ANSI_2, "2", .tool(.box)), (kVK_ANSI_B, "b", .tool(.box)), (kVK_ANSI_3, "3", .tool(.arrow)),
        (kVK_ANSI_A, "a", .tool(.arrow)), (kVK_ANSI_Z, "z", nil),
    ])
    func keysMatchTheDock(code: Int, characters: String, key: OverlayKey?) {
        #expect(OverlayKey(keyCode: UInt16(code), characters: characters, modifiers: []) == key)
    }

    @Test func commandZUndoesAndOtherCommandsDoNothing() {
        #expect(OverlayKey(keyCode: UInt16(kVK_ANSI_Z), characters: "z", modifiers: .command) == .undo)
        #expect(OverlayKey(keyCode: UInt16(kVK_ANSI_A), characters: "a", modifiers: .command) == nil)
    }
}

// MARK: - Rendering

@Suite struct AnnotationRenderingTests {
    /// A 2x capture of a 1440-point-wide screen.
    private let size = CGSize(width: 2880, height: 1800)

    private func point(_ x: Double, _ y: Double) -> NormalizedPoint { NormalizedPoint(CGPoint(x: x, y: y), in: size)! }

    private func decode(_ data: Data?) throws -> CGImage {
        let data = try #require(data)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> [UInt8] {
        let part = try #require(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var bytes = [UInt8](repeating: 0, count: 4)
        CGContext(
            data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Array(bytes[0..<3])
    }

    /// `#FF5A47`, give or take a rounding step.
    private func isEmber(_ pixel: [UInt8]) -> Bool {
        zip(pixel, [255, 90, 71]).allSatisfy { abs(Int($0) - $1) <= 3 }
    }

    @Test(arguments: [0.0, 1.0])
    func strokesAndArrowsAreEmberOnLightAndDark(gray: Double) throws {
        let image = makeImage(width: 2880, height: 1800, gray: gray)
        let assets = try ScreenCapturer().renderPinAssets(
            from: image,
            selectionRects: [NormalizedRect(CGRect(x: 2000, y: 1200, width: 300, height: 200), in: size)!],
            sketchStrokes: [SketchStroke(points: [point(400, 300), point(600, 300), point(800, 300)])],
            arrows: [ArrowAnnotation(start: point(1000, 600), end: point(1000, 900))]
        )
        let annotated = try decode(assets.annotatedPNG)
        #expect(annotated.width == 2880 && annotated.height == 1800)
        for (x, y) in [(402, 300), (600, 300), (798, 300)] { #expect(isEmber(try pixel(annotated, x, y))) }
        // The shaft, the head's full width near its base, and its tip.
        for (x, y) in [(1000, 650), (1000, 890), (990, 875), (1010, 875)] { #expect(isEmber(try pixel(annotated, x, y))) }
        // Sharp: nothing past the tip.
        #expect(!isEmber(try pixel(annotated, 1000, 904)))
        // The halo darkens a light screen just beside the line; the box still dims what is around it.
        if gray == 1 { #expect(try pixel(annotated, 600, 308)[0] < pixel(annotated, 600, 380)[0]) }
        #expect(try pixel(annotated, 2150, 1300) == [UInt8](repeating: UInt8(gray * 255), count: 3))
    }

    @Test func aSketchAloneLeavesTheScreenBright() throws {
        let assets = try ScreenCapturer().renderPinAssets(
            from: makeImage(width: 2880, height: 1800), selectionRects: [],
            sketchStrokes: [SketchStroke(points: [point(400, 300), point(500, 300)])], arrows: []
        )
        #expect(try pixel(try decode(assets.annotatedPNG), 1500, 1500) == [255, 255, 255])
    }

    @Test func theCropCoversEveryAnnotation() throws {
        let assets = try ScreenCapturer().renderPinAssets(
            from: makeImage(width: 2880, height: 1800),
            selectionRects: [NormalizedRect(CGRect(x: 800, y: 700, width: 100, height: 100), in: size)!],
            sketchStrokes: [SketchStroke(points: [point(400, 500), point(500, 400)])],
            arrows: [ArrowAnnotation(start: point(1000, 600), end: point(1300, 900))]
        )
        let crop = try decode(assets.croppedPNG)
        // From the sketch's left and top to the arrow's tip, with room on every side.
        #expect(crop.width > 900 && crop.width < 1200)
        #expect(crop.height > 500 && crop.height < 800)

        // A single short stroke is still shown with something around it.
        let small = try ScreenCapturer().renderPinAssets(
            from: makeImage(width: 2880, height: 1800), selectionRects: [],
            sketchStrokes: [SketchStroke(points: [point(400, 500), point(440, 500)])], arrows: []
        )
        let smallCrop = try decode(small.croppedPNG)
        #expect(smallCrop.width > 80 && smallCrop.height > 40)
        #expect(try ScreenCapturer().renderPinAssets(from: makeImage(), selectionRects: []).croppedPNG == nil)
    }
}

// MARK: - Video

@Suite struct VideoFormatTests {
    @Test(arguments: [
        (CGSize(width: 3456, height: 2234), 1440, 930), (CGSize(width: 5120, height: 2880), 1440, 810),
        (CGSize(width: 1280, height: 801), 1280, 800), (CGSize(width: 1081, height: 1921), 1080, 1920),
    ])
    func sizesAreEvenAndNeverTooWide(native: CGSize, width: Int, height: Int) {
        let size = VideoFormat.size(for: native)
        #expect((size.width, size.height) == (width, height))
        #expect(size.width % 2 == 0 && size.height % 2 == 0 && size.width <= VideoFormat.maxWidth)
    }

    @Test func isFeatherweightHEVCWithoutSound() throws {
        let settings = VideoFormat.outputSettings(width: 1440, height: 900)
        #expect(settings[AVVideoCodecKey] as? AVVideoCodecType == .hevc)
        let compression = try #require(settings[AVVideoCompressionPropertiesKey] as? [String: Any])
        #expect(compression[AVVideoAverageBitRateKey] as? Int == 500_000)
        let stream = VideoFormat.streamConfiguration(width: 1440, height: 900)
        #expect(stream.minimumFrameInterval == CMTime(value: 1, timescale: 15))
        #expect((stream.width, stream.height) == (1440, 900))
        #expect(!stream.capturesAudio)
    }
}

@Suite struct VideoFileWriterTests {
    private final class SecureInput: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        var isOn: Bool {
            get { lock.withLock { on } }
            set { lock.withLock { on = newValue } }
        }
    }

    private static func time(_ seconds: Double) -> CMTime { CMTime(seconds: 100 + seconds, preferredTimescale: 600) }

    private func makeFrame() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, 640, 400, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer
        )
        return try #require(buffer)
    }

    private func withWriter(_ body: (VideoFileWriter, SecureInput, URL) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "pinpoint-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let secure = SecureInput()
        let writer = try VideoFileWriter(url: url, width: 640, height: 400, start: Self.time(0)) { secure.isOn }
        try await body(writer, secure, url)
    }

    /// Appends like the stream does, waiting for the encoder instead of dropping.
    private func append(_ writer: VideoFileWriter, at seconds: Double) async throws -> Bool {
        let frame = try makeFrame()
        for _ in 0..<100 {
            if writer.queue.sync(execute: { writer.append(frame, at: Self.time(seconds)) }) { return true }
            try await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    @Test func writesAPlayableFileAsLongAsTheSession() async throws {
        try await withWriter { writer, _, url in
            // The first frame arrives late, and the screen doesn't change at the end.
            for seconds in [0.4, 0.6, 1, 1.4] { #expect(try await append(writer, at: seconds)) }
            #expect(await writer.finish(at: Self.time(3)))
            let asset = AVURLAsset(url: url)
            #expect(try await asset.load(.isPlayable))
            #expect(abs(try await asset.load(.duration).seconds - 3) < 0.1)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            #expect(try await track.load(.naturalSize) == CGSize(width: 640, height: 400))
            let format = try #require(try await track.load(.formatDescriptions).first)
            #expect(format.mediaSubType == .hevc)
            #expect(try await asset.loadTracks(withMediaType: .audio).isEmpty)
        }
    }

    @Test func skipsFramesWhileAPasswordIsTyped() async throws {
        try await withWriter { writer, secure, url in
            #expect(try await append(writer, at: 0))
            secure.isOn = true
            let hidden = try makeFrame()
            #expect(!writer.queue.sync { writer.append(hidden, at: Self.time(1)) })
            secure.isOn = false
            #expect(try await append(writer, at: 2))
            #expect(await writer.finish(at: Self.time(3)))
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test func aRecordingWithoutFramesLeavesNoFile() async throws {
        try await withWriter { writer, _, url in
            #expect(await writer.finish(at: Self.time(1)) == false)
            #expect(!FileManager.default.fileExists(atPath: url.path))
            // Too late, and harmless.
            let frame = try makeFrame()
            #expect(!writer.queue.sync { writer.append(frame, at: Self.time(2)) })
            writer.cancel()
        }
    }

    @Test func framesAfterTheEndAreIgnored() async throws {
        try await withWriter { writer, _, url in
            #expect(try await append(writer, at: 0))
            writer.end(at: Self.time(1))
            let late = try makeFrame()
            #expect(!writer.queue.sync { writer.append(late, at: Self.time(1.5)) })
            #expect(await writer.finish(at: Self.time(9)))
            #expect(abs(try await AVURLAsset(url: url).load(.duration).seconds - 1) < 0.1)
        }
    }
}

@Suite struct DeadlineTests {
    @Test func givesUpWithoutStoppingTheWork() async {
        let slow = Task<Int, Never> {
            try? await Task.sleep(for: .milliseconds(150))
            return Task.isCancelled ? -1 : 7
        }
        #expect(await slow.value(within: .milliseconds(10)) == nil)
        #expect(await slow.value(within: .seconds(5)) == 7)
    }
}

// MARK: - Review

@MainActor
@Suite struct WalkthroughReviewTests {
    private func model(pins: [PinItem] = [], narrated: Bool = true) -> SessionReviewModel {
        SessionReviewModel(
            session: QASession(
                id: "s", pins: pins, transcriptSegments: narrated ? [TranscriptSegment(offsetSeconds: 1, text: "Hi")] : []
            ),
            directory: URL(fileURLWithPath: "/tmp/s"), totalBytes: 0, groupIssues: false,
            actions: SessionReviewActions(
                onUpdatePin: { _ in }, onDeletePin: { _ in }, onBeginCopy: { 0 }, onCopyBrief: { _ in true },
                onCopyPin: { _, _ in true },
                onShipToLinear: { pinIDs, _ in
                    #expect(pinIDs.isEmpty)
                    var session = QASession(id: "s")
                    session.walkthroughIssueIdentifier = "VID-9"
                    session.walkthroughIssueURL = "https://linear.app/x/issue/VID-9"
                    return session
                },
                onOpenFolder: {}, onReexportBundle: {}
            )
        )
    }

    @Test func opensOnTheWalkthroughAndMovesThroughTheHighlights() {
        let pins = [PinItem(index: 1, appName: "A"), PinItem(index: 2, appName: "A")]
        let model = model(pins: pins)
        #expect(model.selectedPinID == nil)
        model.moveSelection(by: -1)
        #expect(model.selectedPinID == nil)
        model.moveSelection(by: 1)
        model.moveSelection(by: 1)
        model.moveSelection(by: 1)
        #expect(model.selectedPinID == pins[1].id)
        // Without a walkthrough worth reading, the first highlight is what matters.
        #expect(self.model(pins: pins, narrated: false).selectedPinID == pins[0].id)
    }

    @Test func aWalkthroughWithoutHighlightsCopiesAndShipsOnce() async {
        let model = model()
        #expect(model.canCopy && model.canShip && model.copySubject == "Walkthrough")
        await model.shipToLinear()
        #expect(model.linearIssues.map(\.identifier) == ["VID-9"])
        #expect(!model.canShip)
        #expect(!self.model(narrated: false).canShip)
    }
}
