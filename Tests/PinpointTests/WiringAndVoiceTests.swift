import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import PinpointKit

// MARK: - Helpers

private func structure(_ transcript: String) -> VoiceFeedback {
    VoiceFeedbackStructurer.structure(transcript)
}

private func makeImage(width: Int, height: Int) throws -> CGImage {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(context.makeImage())
}

private func decode(_ data: Data?) throws -> CGImage {
    let data = try #require(data)
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
}

private func countPixels(in image: CGImage, area: CGRect, where matches: ([UInt8]) -> Bool) throws -> Int {
    let part = try #require(image.cropping(to: area))
    var bytes = [UInt8](repeating: 0, count: part.width * part.height * 4)
    bytes.withUnsafeMutableBytes { raw in
        CGContext(
            data: raw.baseAddress, width: part.width, height: part.height, bitsPerComponent: 8,
            bytesPerRow: part.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!.draw(part, in: CGRect(x: 0, y: 0, width: part.width, height: part.height))
    }
    return stride(from: 0, to: bytes.count, by: 4).count { matches(Array(bytes[$0..<$0 + 3])) }
}

private func isEmber(_ pixel: [UInt8]) -> Bool { pixel[0] > 245 && (75..<105).contains(pixel[1]) && (56..<86).contains(pixel[2]) }
private func isWhite(_ pixel: [UInt8]) -> Bool { pixel.allSatisfy { $0 > 235 } }
private func isUntouched(_ pixel: [UInt8]) -> Bool { pixel == [0, 0, 255] }

private func normalized(_ rect: CGRect, in size: CGSize) throws -> NormalizedRect {
    try #require(NormalizedRect(rect, in: size))
}

private func makePin(_ title: String, issue: String? = nil, selected: Bool = true) -> PinItem {
    PinItem(title: title, appName: "Chrome", linearIssueIdentifier: issue, isSelectedForExport: selected)
}

private func makePin(from draft: PinDraft) -> PinItem {
    SessionController.makePin(
        from: draft, createdAt: Date(timeIntervalSince1970: 1_798_000_000), appName: "Chrome",
        windowTitle: "Overview", url: "https://a.com", reproSteps: []
    )
}

private func area(_ rects: [CGRect]) -> CGFloat { rects.reduce(0) { $0 + $1.width * $1.height } }

private func anyOverlap(_ rects: [CGRect]) -> Bool {
    rects.indices.contains { i in rects.indices.contains { j in i < j && rects[i].intersects(rects[j]) } }
}

// MARK: - Voice structuring

@Suite struct VoiceFeedbackStructurerTests {
    @Test func turnsRamblingIntoATitleAndANote() {
        let raw = "Um, so basically the save button, like, does nothing when I click it, but it should uh show a toast."
        let feedback = structure(raw)
        #expect(feedback.note == "The save button does nothing when I click it, but it should show a toast.")
        #expect(feedback.title == "The save button does nothing when I click it, but it should show…")
        #expect(feedback.rawVoiceTranscript == raw)
    }

    @Test(arguments: [
        ("All right. The loading here is always quite buggy. It jumps.", "The loading here is always quite buggy"),
        ("Alright. Okay. So. The menu flickers", "The menu flickers"),
        ("Okay. The chart is empty.", "The chart is empty"),
        ("OK, um. Hey. I think the badge is wrong.", "The badge is wrong"),
        ("Well... the footer overlaps", "The footer overlaps"),
        ("All right, just testing this page", "Just testing this page"),
        ("Uh. The errors pile up.", "The errors pile up"),
        ("Well spaced rows would help.", "Well spaced rows would help"),
        ("Hey-there banner is cut off", "Hey-there banner is cut off"),
        ("All right.", "All right"),
    ])
    func skipsThroatClearingInTitles(raw: String, title: String) {
        #expect(structure(raw).title == title)
    }

    @Test(arguments: [
        "OK/Cancel buttons overlap", "OK button is cut off", "Okay/Cancel order is wrong", "So/And toggle is stuck",
        "And/Or toggle is stuck", "Well/Poor labels overlap", "Hey/Hello greeting flickers", "Uh/Um captions overlap",
        "All right/left arrows are swapped", "Alright-aligned text is cut off",
    ])
    func labelsThatStartLikeSpeechStayWhole(raw: String) {
        let feedback = structure(raw)
        #expect(feedback.note == raw)
        #expect(feedback.title == raw)
        #expect(VoiceFeedbackStructurer.saysTheSame(raw, as: feedback.note))
        // Losing the label loses meaning, so the raw words would be exported.
        let cut = raw.split(separator: " ").dropFirst().joined(separator: " ")
        #expect(!VoiceFeedbackStructurer.saysTheSame(raw, as: cut))
    }

    @Test(arguments: ["OK, the menu flickers", "Okay! The menu flickers", "OK — the menu flickers", "So, the menu flickers",
                      "Um, the menu flickers", "Well, the menu flickers", "Okay so, the menu flickers", "But well, the menu flickers"])
    func openersBeforePunctuationAreDroppedTheSameWayEverywhere(raw: String) {
        let feedback = structure(raw)
        #expect(feedback.title == "The menu flickers")
        #expect(VoiceFeedbackStructurer.saysTheSame(raw, as: feedback.note))
        #expect(VoiceFeedbackStructurer.saysTheSame(raw, as: feedback.title))
    }

    @Test func keepsTheWholeNoteInOnePiece() {
        let feedback = structure("Okay. All right. The chart is empty. It should load last week.")
        #expect(feedback.note == "All right. The chart is empty. It should load last week.")
    }

    @Test(arguments: [
        "It looks like a bug", "Looks like, on mobile, the menu is cut off", "I'd like this umbrella icon removed",
        "We need to click twice. Hum of errors in version 1.2.3",
    ])
    func keepsWordsThatOnlyLookLikeFillers(text: String) {
        #expect(structure(text).note == text)
    }

    @Test func keepsTitlesShort() {
        let long = "I think that the visibility chart on the overview page keeps flickering every time I switch between projects"
        let title = structure(long).title
        #expect(title == "The visibility chart on the overview page keeps flickering every…")
        #expect(title.count <= VoiceFeedbackStructurer.maxTitleLength)
        #expect(structure("The button should be blue").title == "The button should be blue")
        #expect(structure(String(repeating: "x", count: 200)).title.count <= VoiceFeedbackStructurer.maxTitleLength)
    }

    @Test(arguments: ["", "   ", "um", "Uh, um.", "but"])
    func survivesSpeechWithNothingInIt(raw: String) {
        let feedback = structure(raw)
        #expect(feedback.note.isEmpty)
        #expect(feedback.title.isEmpty)
        #expect(feedback.rawVoiceTranscript == raw)
    }
}

// MARK: - Live narration

@Suite struct LiveNarrationTests {
    let start = Date(timeIntervalSince1970: 1_798_000_000)

    @Test func returnsOnlyWhatWasJustSaid() {
        var buffer = DictationBuffer()
        buffer.update("Old chatter", at: start)
        buffer.update("Old chatter the button", at: start + 30)
        buffer.update("Old chatter. The button broke", at: start + 32)
        #expect(buffer.text(from: start + 17) == "The button broke")
        #expect(buffer.text(from: start + 40) == "")
        #expect(buffer.text == "Old chatter. The button broke")
    }

    /// A recognizer that restarts its running text after a pause hands over the finished passage exactly once.
    @Test func handsOverEachPassageWithWhenItBegan() {
        var buffer = DictationBuffer()
        #expect(buffer.update("This page", at: start) == nil)
        #expect(buffer.update("This page is slow", endsUtterance: true, at: start + 1) == nil)
        #expect(buffer.update("Next", at: start + 5) == SpokenPassage(
            startedAt: start, text: "This page is slow", heard: [start, start, start + 1, start + 1]
        ))
        buffer.update("Next thought", at: start + 6)
        #expect(buffer.endUtterance() == SpokenPassage(startedAt: start + 5, text: "Next thought", heard: [start + 5, start + 6]))
        #expect(buffer.endUtterance() == nil)
        #expect(buffer.text == "This page is slow Next thought")
    }

    /// H1: Whisper can commit only the first part of what it had open. The rest keeps the times it was first heard at,
    /// so it stays with the pin it was said for.
    @Test func wordsLeftOpenByACommitKeepTheirTimes() {
        var buffer = DictationBuffer()
        buffer.replaceUtterance("The header is off and", at: start + 1)
        buffer.replaceUtterance("The header is off and the footer too", at: start + 9)
        #expect(buffer.commitUtterance("The header is off", at: start + 10) == Array(repeating: start + 1, count: 4))
        buffer.replaceUtterance("and the footer too now", at: start + 10)
        #expect(buffer.text(from: start, to: start + 1) == "The header is off and")
        #expect(buffer.text(from: start + 1, to: start + 9) == "the footer too")
        #expect(buffer.text(from: start + 9) == "now")
    }

    /// H7: a secret is only recognizable as it was said, so it goes before a capital letter disguises it.
    @Test(arguments: ["sk-proj-abc123DEF456ghi789", "ghp_abc123DEF456ghi789JKL012"])
    func aSecretOpeningASentenceIsRedactedBeforeItIsCapitalized(secret: String) {
        for spoken in [secret + " is printed in the header", "um, \(secret) is printed. \(secret) again"] {
            let feedback = structure(spoken)
            for text in [feedback.note, feedback.title, feedback.rawVoiceTranscript] {
                #expect(!text.lowercased().contains(secret.dropFirst(4).lowercased()))
            }
            #expect(feedback.note.contains(SecretRedactor.placeholder))
        }
    }

    @Test func startsOverAfterAPauseEvenWithTheSameFirstWord() {
        var buffer = DictationBuffer()
        buffer.update("The save button is broken.", endsUtterance: true, at: start)
        buffer.update("The", at: start + 2)
        buffer.update("The menu too", at: start + 3)
        #expect(buffer.text == "The save button is broken. The menu too")
    }

    @Test func dropsTheOldestWordsBeyondTheLimit() {
        var buffer = DictationBuffer(wordLimit: 5)
        for number in 1...50 {
            buffer.update("word \(number)", at: start)
            buffer.endUtterance()
        }
        #expect(buffer.text == "48 word 49 word 50")
    }
}

// MARK: - Multiple boxes

@Suite struct MultiBoxTests {
    let size = CGSize(width: 800, height: 600)
    let first = CGRect(x: 100, y: 100, width: 120, height: 80)
    let second = CGRect(x: 400, y: 300, width: 160, height: 100)

    private func render(_ rects: [CGRect]) throws -> (annotated: CGImage, crop: CGImage) {
        let image = try makeImage(width: 800, height: 600)
        let selections = try rects.map { try normalized($0, in: size) }
        let assets = try ScreenCapturer().renderPinAssets(from: image, selectionRects: selections)
        return (try decode(assets.annotatedPNG), try decode(assets.croppedPNG))
    }

    @Test func drawsEveryBoxWithItsNumber() throws {
        let annotated = try render([first, second]).annotated
        #expect(annotated.width == 800 && annotated.height == 600)
        for box in [first, second] {
            let inside = box.insetBy(dx: 3, dy: 3)
            #expect(try countPixels(in: annotated, area: inside, where: isUntouched) == Int(inside.width * inside.height))
            // The badge above the box's top-left corner: mostly ember, with white digits.
            let badge = CGRect(x: box.minX, y: box.minY - 22, width: 26, height: 16)
            #expect(try countPixels(in: annotated, area: badge, where: isEmber) > 150)
            #expect(try countPixels(in: annotated, area: badge, where: isWhite) > 15)
        }
        let between = CGRect(x: 280, y: 220, width: 60, height: 40)
        #expect(try countPixels(in: annotated, area: between, where: isUntouched) == 0)
    }

    @Test func keepsOverlappingBoxesFullyBright() throws {
        let overlapping = first.offsetBy(dx: 60, dy: 40)
        let annotated = try render([first, overlapping]).annotated
        let shared = first.intersection(overlapping).insetBy(dx: 8, dy: 8)
        #expect(try countPixels(in: annotated, area: shared, where: isUntouched) == Int(shared.width * shared.height))
    }

    @Test func cropsAroundEveryBox() throws {
        let crop = try render([first, second]).crop
        let union = first.union(second)
        #expect(crop.width == Int(union.width) + 48 && crop.height == Int(union.height) + 48)
    }

    @Test func cropsToTheFirstBoxWhenBoxesSpanTheScreen() throws {
        let farCorner = CGRect(x: 700, y: 540, width: 90, height: 50)
        let crop = try render([CGRect(x: 10, y: 10, width: 100, height: 50), farCorner]).crop
        #expect(crop.width == 100 + 34 && crop.height == 50 + 34)
    }

    @Test func placesBadgesWithoutCollisions() {
        let badge = CGSize(width: 30, height: 20)
        let boxes = [first, first.offsetBy(dx: 5, dy: 5), CGRect(origin: .zero, size: size), CGRect(x: 0, y: 0, width: 50, height: 50)]
        let frames = CalloutLayout.frames(for: boxes, badgeSizes: Array(repeating: badge, count: 4), in: size)
        #expect(frames[0] == CGRect(x: 100, y: 80, width: 30, height: 20))
        #expect(!anyOverlap(frames))
        #expect(frames.allSatisfy { CGRect(origin: .zero, size: size).contains($0) })
    }

    @Test func tilesCoverEverythingButTheBoxes() {
        let overlapping = first.offsetBy(dx: 60, dy: 40)
        let tiles = ScreenRegion.tiles(around: [first, overlapping, second], in: size)
        let holes = area([first, overlapping, second]) - area([first.intersection(overlapping)])
        #expect(area(tiles) == size.width * size.height - holes)
        #expect(!anyOverlap(tiles))
        #expect(ScreenRegion.tiles(around: [], in: size) == [CGRect(origin: .zero, size: size)])
    }
}

// MARK: - Pins

@Suite struct PinWiringTests {
    let boxes = [NormalizedRect(x: 0, y: 0, width: 0.5, height: 0.5), NormalizedRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2)]

    @Test func structuresDictatedPins() {
        let raw = "um the chart is empty. It should load last week"
        let pin = makePin(from: PinDraft(note: raw, selectionRects: boxes, rawVoiceTranscript: raw))
        #expect(pin.title == "The chart is empty")
        #expect(pin.note == "The chart is empty. It should load last week")
        #expect(pin.expectedBehavior.isEmpty)
        #expect(pin.rawVoiceTranscript == raw)
        #expect(pin.selectionRects == boxes && pin.selectionRect == boxes[0])
    }

    @Test func leavesTypedPinsAlone() {
        let pin = makePin(from: PinDraft(note: "um, it should work"))
        #expect(pin.note == "um, it should work")
        #expect(pin.expectedBehavior.isEmpty && pin.title.isEmpty && pin.rawVoiceTranscript == nil)
    }

    @Test func readsPinsSavedWithASingleBox() throws {
        let old = PinItem(title: "Old", appName: "Chrome", selectionRect: boxes[0])
        let saved = try JSONSerialization.jsonObject(with: JSONEncoder.pinpoint.encode(old))
        var json = try #require(saved as? [String: Any])
        #expect(json["selectionRect"] != nil)
        json["selectionRects"] = nil
        let decoded = try JSONDecoder.pinpoint.decode(PinItem.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.selectionRects == [boxes[0]])
        #expect(decoded.rawVoiceTranscript == nil)
    }

    @Test func keepsTheFirstBoxInSync() {
        var pin = PinItem(appName: "Chrome", selectionRects: boxes)
        pin.selectionRects.removeFirst()
        #expect(pin.selectionRect == boxes[1])
        pin.selectionRects = []
        #expect(pin.selectionRect == nil)
    }

    @Test func exportsRawVoiceOnlyWhenItAddsSomething() {
        let directory = URL(fileURLWithPath: "/tmp/s")
        var pin = PinItem(note: "The chart is empty.", appName: "Chrome", rawVoiceTranscript: "um the chart\nis empty lin_api_AbC123dEf456")
        let markdown = MarkdownExporter.renderPin(pin, sessionDirectory: directory)
        #expect(markdown.contains("\n\n> **Raw voice:** um the chart is empty [REDACTED]\n\n"))
        pin.rawVoiceTranscript = "The chart is empty."
        #expect(!MarkdownExporter.renderPin(pin, sessionDirectory: directory).contains("Raw voice"))
    }

    @Test(arguments: [
        ("I mean, as you can see here, Sira is like just-- Saying things.", "As you can see here, Sira is like just-- Saying things.", false),
        ("And so the scope stuff doesn’t make sense", "The scope stuff doesn't make sense.", false),
        ("She just... explaining, um, that it is zero", "She just.. Explaining that it is zero", false),
        ("um uh like the total is wrong", "The total is wrong", false),
        ("The total is wrong on the invoice", "The total is wrong", true),
        ("The total is right", "The total is wrong", true),
        ("The total is wrong", "", true),
        ("um", "", false),
    ])
    func hidesRawVoiceThatOnlyRepeatsTheNote(raw: String, note: String, isShown: Bool) {
        let pin = PinItem(note: note, appName: "Chrome", rawVoiceTranscript: raw)
        let markdown = MarkdownExporter.renderPin(pin, sessionDirectory: URL(fileURLWithPath: "/tmp/s"))
        #expect(markdown.contains("> **Raw voice:**") == isShown)
    }
}

// MARK: - Linear

@Suite struct LinearDeduplicationTests {
    @Test func shipsOnlyRequestedPinsWithoutAnIssue() {
        let pins = [makePin("Shipped", issue: "VID-1"), makePin("New", selected: false), makePin("Not requested")]
        let session = QASession(id: "s", pins: pins)
        let pending = LinearClient.unshipped(session, pinIDs: [pins[0].id, pins[1].id])
        #expect(pending.pins.map(\.title) == ["New"])
        // The window asked for it by ID, so a stale checkbox on disk must not drop it.
        #expect(pending.pins.map(\.isSelectedForExport) == [true])
    }

    @Test func shippingTwiceShipsNothing() {
        var session = QASession(id: "s", pins: [makePin("A"), makePin("B")])
        let ids = session.pins.map(\.id)
        #expect(LinearClient.unshipped(session, pinIDs: ids).pins.count == 2)
        for index in session.pins.indices { session.pins[index].linearIssueIdentifier = "VID-\(index)" }
        #expect(LinearClient.unshipped(session, pinIDs: ids).pins.isEmpty)
    }
}

// MARK: - Command line

@Suite struct CommandLineTests {
    @Test func launchesTheAppOnlyWithoutFlags() {
        #expect(!MCPServer.handles(["Pinpoint"]))
        #expect(!MCPServer.handles(["Pinpoint", "-NSDocumentRevisionsDebugMode", "YES"]))
        for flag in ["--mcp", "--latest", "--list", "--show"] { #expect(MCPServer.handles(["Pinpoint", flag])) }
    }
}
