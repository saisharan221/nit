import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import PinpointKit

/// Apple's model, standing in when the cloud fails.
private struct FakePolisher: TicketPolishing {
    var availability = OnDeviceAvailability.available
    /// Holds back every answer until opened.
    var gate: Gate?

    func polish(_ ticket: TicketInput) async throws -> StructuredTicketResult {
        await gate?.wait()
        guard availability.isAvailable else { throw CancellationError() }
        return StructuredTicketResult(title: "By Apple", note: "Apple’s note.")
    }

    func summarizeSessionTitle(for input: SessionTitleInput) async throws -> String? { "Named by Apple’s model" }
}

private final class Gate: Sendable {
    private let opened = Log<Bool>()
    private let arrivals = Log<Bool>()
    var isReached: Bool { !arrivals.values.isEmpty }
    func open() { opened.append(true) }
    func wait() async {
        arrivals.append(true)
        for _ in 0..<2000 where opened.values.isEmpty { try? await Task.sleep(for: .milliseconds(2)) }
    }
}

private let nowhere = URL(filePath: "/nonexistent/pinpoint-session")

private let unavailable = FakePolisher(availability: .unavailable(reason: "No"))

private final class Log<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []
    var values: [Value] { lock.withLock { stored } }
    func append(_ value: Value) { lock.withLock { stored.append(value) } }
}

/// Holds back the Keychain, and with it the request, until the test says so.
private final class HeldKey: @unchecked Sendable {
    private let released = DispatchSemaphore(value: 0)
    private let asks = Log<String>()
    private let answers = Log<String>()
    var isAsked: Bool { !asks.values.isEmpty }
    var hasAnswered: Bool { !answers.values.isEmpty }

    func read(_ key: String) -> KeychainRead {
        asks.append(key)
        _ = released.wait(timeout: .now() + 5)
        answers.append(key)
        return .found(key)
    }

    func release() { released.signal() }
}

private func json(_ value: Any) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self)
}

private func written(
    title: String = "Vidcode export and replies", summary: String = "Export does nothing. It should download a CSV.",
    highlights: [[String: Any]] = [
        ["index": 1, "title": "Export does nothing", "observed": "Clicking Export has no effect.",
         "expectedBehavior": "It downloads a CSV.", "kind": "ux_polish"],
        ["index": 2, "title": "Replies are slow", "observed": "Replies take long to open.", "expectedBehavior": "", "kind": "bug"],
    ]
) -> String { json(["sessionTitle": title, "summary": summary, "highlights": highlights]) }

private func anthropic(_ text: String, stop: String = "end_turn") -> String {
    json(["type": "message", "content": [["type": "text", "text": text]], "stop_reason": stop])
}

private func chat(_ text: String, finish: String = "stop", refusal: String? = nil) -> String {
    let message: [String: Any] = ["role": "assistant", "content": text, "refusal": refusal ?? NSNull()]
    return json(["choices": [["message": message, "finish_reason": finish]]])
}

private func newKey() -> String { "sk-ant-\(UUID().uuidString)" }

private func spoken(_ sentences: [String], pins: [PinItem] = []) -> QASession {
    var session = QASession(id: "s", pins: pins)
    session.transcriptSegments = sentences.enumerated().map { TranscriptSegment(offsetSeconds: Double($0 * 60), text: $1) }
    return session
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<2000 where !condition() { try? await Task.sleep(for: .milliseconds(2)) }
}

private func settle() async { try? await Task.sleep(for: .milliseconds(60)) }

// MARK: - Request and answer

@Suite struct CloudTicketSynthesizerTests {
    private let input = WholeSessionSynthesisInput(spoken(["Export does nothing."], pins: [
        PinItem(index: 1, appName: "Notes"), PinItem(index: 2, appName: "Notes"),
    ]))

    private func synthesis(from text: String, speech: String = "Export", highlights: Set<Int> = [1, 2]) -> SessionSynthesis? {
        CloudTicketSynthesizer.synthesis(from: text, speech: speech, highlightIndexes: highlights)
    }

    private func synthesizer(_ provider: WritingProvider, key: String?) throws -> CloudTicketSynthesizer {
        let service = CloudTicketSynthesizer(
            provider, sendsScreenshots: true, readKey: { _ in key.map(KeychainRead.found) ?? .missing }, session: StubbedServer.session
        )
        return try #require(service)
    }

    @Test(arguments: [
        (WritingProvider.anthropic, "https://api.anthropic.com/v1/messages", "claude-haiku-4-5", "anthropic-api-key"),
        (.openai, "https://api.openai.com/v1/chat/completions", "gpt-6-luna", "openai-api-key"),
        (.groq, "https://api.groq.com/openai/v1/chat/completions", "openai/gpt-oss-120b", "groq-api-key"),
    ])
    func sendsWhatEachServiceExpects(provider: WritingProvider, endpoint: String, model: String, account: String) async throws {
        let key = newKey()
        let requests = Log<StubbedServer.Request>()
        StubbedServer.answer(key) {
            requests.append($0)
            return (200, provider == .anthropic ? anthropic(written()) : chat(written()))
        }
        let service = try synthesizer(provider, key: key)
        #expect(service.api.keyAccount == account)
        let result = try await service.synthesize(input, in: nowhere)
        #expect(result.title == "Vidcode export and replies" && result.highlights[1]?.type == .uxPolish)

        let request = try #require(requests.values.first)
        let body = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: String]])
        #expect(request.url == endpoint && request.contentType == "application/json")
        #expect(body["model"] as? String == model && messages.last?["content"] == input.prompt)
        #expect(!request.text.contains(key) && !request.url.contains(key))
        if provider == .anthropic {
            #expect(request.headers["x-api-key"] == key && request.headers["anthropic-version"] == "2023-06-01")
            #expect(request.headers["Authorization"] == nil)
            #expect(body["system"] as? String == CloudTicketSynthesizer.instructions && body["max_tokens"] is Int)
        } else {
            #expect(request.headers["Authorization"] == "Bearer \(key)" && request.headers["x-api-key"] == nil)
            #expect(body["response_format"] as? [String: String] == ["type": "json_object"])
            #expect(messages.first?["content"] == CloudTicketSynthesizer.instructions)
        }
    }

    @Test func appleHasNoCloudService() {
        #expect(CloudTicketSynthesizer(.appleOnDevice, sendsScreenshots: true, readKey: { _ in .missing }) == nil)
    }

    @Test(arguments: [
        (401, #"{"error":{"message":"bad key"}}"#), (429, "{}"), (500, "oops"), (200, #"{"type":"error","error":{"message":"overloaded"}}"#),
        (200, "{}"), (200, anthropic("{}")), (200, anthropic("I can’t help with that.")), (200, anthropic(#"{"sessionTitle":"#)),
        (200, anthropic(written(), stop: "max_tokens")), (200, anthropic(written(), stop: "refusal")),
        (200, chat(written(), finish: "length")), (200, chat(written(), refusal: "I can’t help with that.")),
        (200, anthropic("[\(written())]")), (200, anthropic(written() + "\nI hope this helps!")),
        (200, anthropic(written(title: "", summary: " ", highlights: [["index": 9, "title": "Ghost", "observed": "Not there."]]))),
    ])
    func refusesAnythingElseWithoutQuotingIt(status: Int, answer: String) async throws {
        let key = newKey()
        StubbedServer.answer(key) { _ in (status, answer.replacingOccurrences(of: "bad key", with: "bad key \(key)")) }
        let service = try synthesizer(.anthropic, key: key)
        do {
            _ = try await service.synthesize(input, in: nowhere)
            Issue.record("Accepted \(answer)")
        } catch {
            #expect(error is PinpointError && error.localizedDescription.contains("Anthropic"))
            #expect(!error.localizedDescription.contains(key) && !error.localizedDescription.contains("overloaded"))
        }
    }

    @Test func explainsAMissingKeyAndAnUnreachableService() async throws {
        let missing = try synthesizer(.anthropic, key: nil)
        await #expect(throws: PinpointError.writingFailed("Anthropic needs an API key. Add it in Settings.")) {
            try await missing.synthesize(input, in: nowhere)
        }
        let key = newKey()
        StubbedServer.answer(key) { _ in throw URLError(.notConnectedToInternet) }
        let offline = try synthesizer(.anthropic, key: key)
        await #expect(throws: PinpointError.writingFailed("Anthropic couldn’t be reached.")) { try await offline.synthesize(input, in: nowhere) }
    }

    @Test(arguments: ["```json\n%@\n```", "```\n%@\n```", " %@\n"])
    func stripsCodeFences(wrapper: String) {
        let text = wrapper.replacingOccurrences(of: "%@", with: written())
        #expect(synthesis(from: text)?.highlights.count == 2)
    }

    @Test(arguments: [
        "%@\nI hope this helps!", "Here you go: %@", "[%@]", "```json\n[%@]\n```", "```json\n%@\n```\nAnything else?",
        "```json\n%@", "%@ %@",
    ])
    func refusesAnythingAroundTheJSON(wrapper: String) {
        #expect(synthesis(from: wrapper.replacingOccurrences(of: "%@", with: written())) == nil)
    }

    @Test func refusesARefusalThatStillHasContent() async throws {
        let key = newKey()
        StubbedServer.answer(key) { _ in (200, chat(written(), refusal: "I can’t help with that.")) }
        let service = try synthesizer(.openai, key: key)
        await #expect(throws: PinpointError.self) { try await service.synthesize(input, in: nowhere) }
        StubbedServer.answer(key) { _ in (200, chat(written())) }
        #expect(try await service.synthesize(input, in: nowhere).highlights.count == 2)
    }

    @Test func leavesOutUnknownAndRepeatedHighlights() throws {
        func entry(_ index: Int, _ observed: String) -> [String: Any] { ["index": index, "title": "T", "observed": observed] }
        let text = written(highlights: [entry(1, "One."), entry(2, "Two."), entry(2, "Two again."), entry(7, "Ghost.")])
        #expect(synthesis(from: text)?.highlights.keys.sorted() == [1])
        #expect(synthesis(from: written(title: "", summary: "", highlights: [entry(7, "Ghost.")])) == nil)
        #expect(synthesis(from: written(title: "", summary: "", highlights: [entry(2, "Two."), entry(2, "Again.")])) == nil)
    }

    @Test func scrubsAddressesFromTheAnswer() throws {
        let secret = "sample-code-123"
        let result = try #require(synthesis(from: written(
            title: "Login at /cb?code=\(secret) fails", summary: "Opening https://example.com/cb?code=\n\(secret) fails.",
            highlights: [[
                "index": 1, "title": "Opens https://example.com/cb?code=", "observed": "\(secret) is shown at /cb?code=\(secret).",
                "expectedBehavior": "/cb?code=\(secret) is hidden.",
            ]]
        )))
        #expect(!String(describing: result).contains("sample") && !String(describing: result).contains("code="))
        #expect(result.title == "Login at /cb fails" && result.highlights[1]?.expectedBehavior == "/cb is hidden.")
    }

    @Test func scrubsSecretsAndUnspokenBrowsersFromTheAnswer() throws {
        let secret = "sk-ant-abcdefghijklmnopqrst"
        let text = written(title: "Strawberry inbox cleanup", summary: "The key \(secret) leaks.", highlights: [
            ["index": 1, "title": "Broken in Chrome", "observed": "The key \(secret) shows.", "expectedBehavior": "Works in Strawberry."],
            ["index": 2, "title": "Slow", "observed": "Slow in Strawberry."],
        ])
        let result = try #require(synthesis(from: text, speech: "The key shows."))
        #expect(result.title == nil && result.summary == nil && result.highlights[2] == nil)
        let first = try #require(result.highlights[1])
        #expect(first.note == "The key [REDACTED] shows." && !first.title.contains("Chrome") && !first.title.contains(secret))
        #expect(first.expectedBehavior.isEmpty)

        #expect(synthesis(from: written(summary: "Broken in Strawberry."))?.summary == nil)
        let named = synthesis(from: written(summary: "Broken in Safari."), speech: "It breaks in Safari.")
        #expect(named?.summary == "Broken in Safari.")
    }
}

@Suite struct WholeSessionSynthesisInputTests {
    @Test func tellsWhatWasTestedWithoutTheBrowser() {
        var pin = PinItem(
            index: 1, appName: "Strawberry", windowTitle: "Inbox | Vidcode - Strawberry", url: "https://app.vidcode.dev/inbox?token=abc123",
            sessionOffsetSeconds: 61, rawVoiceTranscript: "Export does nothing.",
            reproSteps: [ActionEvent(kind: .click, appName: "Strawberry", summary: "Clicked “Export” in Strawberry")]
        )
        pin.componentHint = "ExportButton"
        let prompt = WholeSessionSynthesisInput(spoken(["Hello.", "Export does nothing."], pins: [pin])).prompt
        #expect(!prompt.contains("Strawberry") && !prompt.contains("abc123"))
        for part in ["Vidcode", "Highlight #1 at 01:01", "https://app.vidcode.dev/inbox", "Component: ExportButton",
                     "Said: Export does nothing.", "Did: Clicked “Export”", "[00:00] Hello.", "[01:00] Export does nothing."] {
            #expect(prompt.contains(part), "\(part)")
        }
    }

    @Test func aSecretIsHiddenEvenWhenItsLabelWasSaidEarlier() {
        var session = spoken(["The password:", "hunter2 is what I use.", "And sk-ant-abcdefghijklmnop too."])
        var pin = dictatedPin("hunter2 is what I use.", from: [session.transcriptSegments[1].id])
        pin.index = 1
        session.pins = [pin]
        let input = WholeSessionSynthesisInput(session)
        for secret in ["hunter2", "sk-ant"] { #expect(!input.prompt.contains(secret) && !input.speech.contains(secret)) }
    }

    @Test(arguments: ["sk-ant-abc", "gsk_abc"])
    func hidesAKeyCutInTwoAfterAnOrdinaryLine(start: String) throws {
        let input = WholeSessionSynthesisInput(spoken(["The key", start, "def123456789 here"]))
        let answer = written(highlights: [["index": 1, "title": "The key", "observed": "Leaks \(start)", "expectedBehavior": "def123456789 here"]])
        let result = try #require(CloudTicketSynthesizer.synthesis(from: answer, speech: "The key", highlightIndexes: [1])?.highlights[1])
        for text in [input.prompt, input.speech, result.note, result.expectedBehavior] {
            #expect(!text.contains(start) && !text.contains("def123456789") && text.contains("[REDACTED]"), "\(text)")
        }
    }

    @Test(arguments: [
        ["Opened /cb?code=sample-code-123 there."], ["It is https://example.com/cb?code=", "sample-code-123 and it fails."],
        ["It is /cb?code=sample-", "code-123 and it fails."], ["It is /cb?co", "de=sample-code-123 there."],
    ])
    func hidesWhatAnAddressCarries(sentences: [String]) {
        var session = spoken(sentences)
        var pin = dictatedPin(sentences.joined(separator: " "), from: session.transcriptSegments.map(\.id))
        pin.index = 1
        // Speech whose segments are gone is only known as a whole.
        var loose = dictatedPin(sentences.joined(separator: " "))
        loose.index = 2
        session.pins = sentences.contains { $0.hasSuffix("-") || $0.hasSuffix("?co") } ? [pin] : [pin, loose]
        let input = WholeSessionSynthesisInput(session)
        for text in [input.prompt, input.speech] {
            #expect(!text.contains("sample") && !text.contains("code-123") && text.contains("/cb"), "\(text)")
        }
    }

    @Test func alwaysHoldsTheHighlightAskedAbout() {
        let pins = (1...25).map { PinItem(index: $0, note: "Typed \($0). " + String(repeating: "word ", count: 190), appName: "Notes") }
        var session = spoken([String(repeating: "speech ", count: 3_000)], pins: pins)
        for index in 0..<24 { session.pins[index].rawVoiceTranscript = pins[index].note }
        #expect(!WholeSessionSynthesisInput(session).prompt.contains("Typed 25."))
        let input = WholeSessionSynthesisInput(session, includingNoteOf: pins[24].id)
        #expect(input.prompt.contains("Highlight #25 at") && input.prompt.contains("Said: Typed 25."))
        #expect(input.prompt.contains("Highlight #1 at") && input.prompt.contains("Transcript:\n[00:00] speech"))
        #expect(input.prompt.count <= WholeSessionSynthesisInput.characterLimit)
        #expect(input.highlightIndexes.contains(25) && !input.highlightIndexes.contains(24))
    }

    @Test func isCutOnlyAfterRedacting() {
        let secret = "sk-ant-" + String(repeating: "a", count: 40)
        for length in stride(from: 15_900, through: 16_000, by: 7) {
            let prompt = WholeSessionSynthesisInput(spoken([String(repeating: "x", count: length) + " " + secret])).prompt
            #expect(prompt.count <= WholeSessionSynthesisInput.characterLimit && !prompt.contains("sk-ant"))
        }
    }

    /// Text the user typed isn't something they said, so it only goes along when they ask about that highlight.
    @Test func typedNotesStayHereUnlessAskedAbout() {
        let pin = PinItem(index: 1, note: "Typed by hand", appName: "Notes")
        let session = spoken(["Hello."], pins: [pin])
        #expect(!WholeSessionSynthesisInput(session).prompt.contains("Typed by hand"))
        #expect(WholeSessionSynthesisInput(session, includingNoteOf: pin.id).prompt.contains("Typed by hand"))
    }
}

// MARK: - Screenshots

/// A plain picture in one shade, to tell whose it is once it was sent.
private func png(width: Int = 60, height: Int = 40, gray: Int) -> Data {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    let shade = CGFloat(gray) / 255
    context.setFillColor(CGColor(srgbRed: shade, green: shade, blue: shade, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

private struct ShownImage: Equatable {
    let width, height, gray: Int

    init(jpeg: Data) throws {
        try #require(jpeg.starts(with: [0xFF, 0xD8]))
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixel: [UInt8] = [0, 0, 0, 0]
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        // JPEG is off by a shade or two.
        (width, height, gray) = (image.width, image.height, Int((Double(pixel[0]) / 10).rounded()) * 10)
    }
}

/// For each request, the images sent, by the label right before each.
private func shownImages(_ requests: [StubbedServer.Request]) throws -> [[String: ShownImage]] {
    try requests.map { request in
        let body = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        let message = try #require((body["messages"] as? [[String: Any]])?.last)
        guard let parts = message["content"] as? [[String: Any]] else { return [:] }
        var images: [String: ShownImage] = [:]
        for (label, part) in zip(parts, parts.dropFirst()) {
            var base64: String?
            if part["type"] as? String == "image", let source = part["source"] as? [String: String] {
                #expect(source["type"] == "base64" && source["media_type"] == "image/jpeg")
                base64 = source["data"]
            } else if part["type"] as? String == "image_url", let image = part["image_url"] as? [String: String] {
                #expect(image["detail"] == "auto")
                let url = try #require(image["url"])
                try #require(url.hasPrefix("data:image/jpeg;base64,"))
                base64 = String(url.dropFirst("data:image/jpeg;base64,".count))
            }
            guard let base64 else { continue }
            images[try #require(label["text"] as? String)] = try ShownImage(jpeg: try #require(Data(base64Encoded: base64)))
        }
        return images
    }
}

/// One at a time, since other tests measure time.
@Suite(.serialized) struct ScreenshotTests {
    /// A session folder with a screenshot of its own shade, ten times its number, for each highlight.
    private func withScreenshots(
        _ count: Int, width: Int = 60, height: Int = 40, _ body: (inout QASession, URL) async throws -> Void
    ) async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: "pinpoint.tests.\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = parent.appending(path: "s")
        try FileManager.default.createDirectory(at: directory.appending(path: "pins"), withIntermediateDirectories: true)
        var session = spoken(["Export does nothing."], pins: try (1...count).map { index in
            let path = "pins/\(index).png"
            try png(width: width, height: height, gray: index * 10).write(to: directory.appending(path: path))
            return PinItem(index: index, appName: "Notes", annotatedImagePath: path)
        })
        try await body(&session, directory)
    }

    /// The numbers and shades of the highlights shown, and the whole request.
    private func send(
        _ session: QASession, in directory: URL, about pinID: PinItem.ID? = nil, to provider: WritingProvider = .openai,
        sendsScreenshots: Bool = true
    ) async throws -> (images: [String: ShownImage], request: StubbedServer.Request) {
        let key = newKey()
        let requests = Log<StubbedServer.Request>()
        StubbedServer.answer(key) {
            requests.append($0)
            return (200, provider == .anthropic ? anthropic(written()) : chat(written()))
        }
        let writer = CloudTicketSynthesizer(
            provider, sendsScreenshots: sendsScreenshots, readKey: { _ in .found(key) }, session: StubbedServer.session
        )
        let service = try #require(writer)
        _ = try await service.synthesize(session, in: directory, includingNoteOf: pinID)
        #expect(requests.values.count == 1)
        return (try #require(try shownImages(requests.values).first), try #require(requests.values.first))
    }

    private func label(_ index: Int) -> String { "Annotated screenshot for Highlight #\(index):" }

    @Test(arguments: [WritingProvider.anthropic, .openai, .groq])
    func onlyServicesThatSeeGetSmallCopies(provider: WritingProvider) async throws {
        try await withScreenshots(2, width: 1600, height: 800) { session, directory in
            let (images, request) = try await send(session, in: directory, to: provider)
            let body = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
            let content = try #require((body["messages"] as? [[String: Any]])?.last?["content"])
            let prompt = WholeSessionSynthesisInput(session).prompt
            if provider == .groq {
                #expect(images.isEmpty && content as? String == prompt && !request.text.contains("base64"))
                #expect(provider.privacyCaption(includingScreenshots: true).hasSuffix("never audio or screenshots."))
            } else {
                let parts = try #require(content as? [[String: Any]])
                #expect(parts.first as? [String: String] == ["type": "text", "text": prompt] && parts.count == 5)
                #expect(images.keys.sorted() == [label(1), label(2)] && images[label(2)]?.gray == 20)
                #expect(images.values.allSatisfy { $0.width == 1024 && $0.height == 512 })
                #expect(provider.privacyCaption(includingScreenshots: true).contains("annotated screenshots — never audio."))
                let (none, textOnly) = try await send(session, in: directory, to: provider, sendsScreenshots: false)
                #expect(none.isEmpty && !textOnly.text.contains("base64"))
                #expect(provider.privacyCaption(includingScreenshots: false).hasSuffix("never audio or screenshots."))
            }
        }
    }

    @Test func tallOnesShrinkAndSmallOnesStay() async throws {
        try await withScreenshots(1, width: 500, height: 1280) { session, directory in
            let image = try await send(session, in: directory).images[label(1)]
            #expect(image?.width == 400 && image?.height == 1024)
        }
        try await withScreenshots(1) { session, directory in
            let image = try await send(session, in: directory).images[label(1)]
            #expect(image?.width == 60 && image?.height == 40)
        }
    }

    @Test func showsTheFirstSixCheckedHighlights() async throws {
        try await withScreenshots(9) { session, directory in
            session.pins[1].isSelectedForExport = false
            let images = try await send(session, in: directory).images
            #expect(images.mapValues(\.gray) == Dictionary(uniqueKeysWithValues: [1, 3, 4, 5, 6, 7].map { (label($0), $0 * 10) }))
        }
    }

    @Test(arguments: [0, 8])
    func aHighlightAskedAboutIsShownAlone(position: Int) async throws {
        try await withScreenshots(9) { session, directory in
            session.pins[1].isSelectedForExport = false
            let images = try await send(session, in: directory, about: session.pins[position].id, to: .anthropic).images
            #expect(images.mapValues(\.gray) == [label(position + 1): (position + 1) * 10])
            let unchecked = try await send(session, in: directory, about: session.pins[1].id, to: .anthropic)
            #expect(unchecked.images.isEmpty && unchecked.request.text.contains("Highlight #2 at"))
            // Without one of its own, no other stands in.
            session.pins[position].annotatedImagePath = nil
            let none = try await send(session, in: directory, about: session.pins[position].id).images
            #expect(none.isEmpty)
        }
    }

    @Test(arguments: ["missing", "broken", "outside", "another highlight’s", "folder", "traversal", "absolute", "pipe"])
    func skipsWhatIsNotAPlainScreenshot(how: String) async throws {
        try await withScreenshots(2) { session, directory in
            let files = FileManager.default
            let file = directory.appending(path: "pins/1.png")
            let outside = directory.deletingLastPathComponent().appending(path: "outside.png")
            try png(gray: 200).write(to: outside)
            if how != "traversal", how != "absolute", how != "folder" { try files.removeItem(at: file) }
            switch how {
            case "broken": try Data("not an image".utf8).write(to: file)
            case "outside": try files.createSymbolicLink(at: file, withDestinationURL: outside)
            case "another highlight’s": try files.createSymbolicLink(atPath: file.path, withDestinationPath: "2.png")
            case "folder":
                try files.createSymbolicLink(atPath: directory.appending(path: "linked").path, withDestinationPath: "pins")
                session.pins[0].annotatedImagePath = "linked/1.png"
            case "traversal": session.pins[0].annotatedImagePath = "../outside.png"
            case "absolute": session.pins[0].annotatedImagePath = outside.path
            case "pipe": try #require(mkfifo(file.path, 0o600) == 0)
            default: break
            }
            let images = try await send(session, in: directory).images
            #expect(images.mapValues(\.gray) == [label(2): 20])
        }
    }

    @Test(arguments: [true, false])
    func onceCancelledNoScreenshotIsEvenRead(isCancelled: Bool) async throws {
        try await withScreenshots(2) { session, directory in
            let (key, held) = (newKey(), HeldKey())
            let (requests, loads) = (Log<Bool>(), Log<Bool>())
            StubbedServer.answer(key) { _ in
                requests.append(true)
                return (200, chat(written()))
            }
            let writer = CloudTicketSynthesizer(.openai, sendsScreenshots: true, readKey: { _ in held.read(key) }, session: StubbedServer.session)
            let service = try #require(writer)
            let work = WholeSessionSynthesisInput.Screenshot.$onLoad.withValue({ loads.append(Thread.isMainThread) }) {
                Task { @MainActor [session] in try await service.synthesize(session, in: directory) }
            }
            await waitUntil { held.isAsked }
            if isCancelled { work.cancel() }
            held.release()
            let result = await work.result
            #expect(loads.values == (isCancelled ? [] : [false, false]))
            #expect(requests.values.count == (isCancelled ? 0 : 1))
            if isCancelled { #expect(throws: CancellationError.self) { _ = try result.get() } }
        }
    }
}

extension ScreenshotTests {
    /// Cancelled while a copy is being made, which itself can't be interrupted.
    @Test(arguments: [1, 3])
    func nothingIsSentOnceCancelledWhileAScreenshotIsEncoded(heldIndex: Int) async throws {
        try await withScreenshots(3) { session, directory in
            let (key, held) = (newKey(), HeldKey())
            let (requests, encoded) = (Log<Bool>(), Log<Int>())
            StubbedServer.answer(key) { _ in
                requests.append(true)
                return (200, chat(written()))
            }
            let writer = CloudTicketSynthesizer(
                .openai, sendsScreenshots: true, readKey: { _ in .found(key) }, session: StubbedServer.session
            )
            let service = try #require(writer)
            let hook: @Sendable (Int) -> Void = { index in
                encoded.append(index)
                if index == heldIndex { _ = held.read("") }
            }
            let work = WholeSessionSynthesisInput.Screenshot.$onEncode.withValue(hook) {
                Task { @MainActor [session] in try await service.synthesize(session, in: directory) }
            }
            await waitUntil { held.isAsked }
            #expect(held.isAsked && !held.hasAnswered)
            work.cancel()
            held.release()
            let result = await work.result
            await settle()
            #expect(throws: CancellationError.self) { _ = try result.get() }
            #expect(encoded.values == Array(1...heldIndex) && requests.values.isEmpty)
        }
    }
}

// MARK: - Settings and storage

@Suite struct WritingProviderSettingsTests {
    @Test func suggestsTheSpeechServiceOnlyWhileTicketsAreWrittenOnThisMac() {
        var settings = PinpointSettings()
        #expect(settings.suggestedWritingProvider == nil)
        for (speech, writing) in [(TranscriptionProvider.openai, WritingProvider.openai), (.groq, .groq)] {
            settings.transcriptionProvider = speech
            settings.writingProvider = .appleOnDevice
            #expect(settings.suggestedWritingProvider == writing)
            for chosen in [writing, .anthropic] {
                settings.writingProvider = chosen
                #expect(settings.suggestedWritingProvider == nil)
            }
        }
    }

    @Test(arguments: [(TranscriptionProvider.openai, WritingProvider.openai), (.groq, .groq)])
    func aSpeechKeyAlsoWritesTicketsUntilTheUserPicksApple(speech: TranscriptionProvider, writing: WritingProvider) throws {
        let name = "pinpoint.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = SettingsStore(defaults: defaults)
        let account = try #require(speech.cloudAPI?.keyAccount)

        var settings = PinpointSettings()
        settings.useSpeechServiceForWriting(keyAccount: account)
        #expect(settings.writingProvider == .appleOnDevice)
        settings.transcriptionProvider = speech
        // The key of a service the user has moved on from.
        settings.useSpeechServiceForWriting(keyAccount: "another-api-key")
        #expect(settings.writingProvider == .appleOnDevice && settings.suggestedWritingProvider == writing)
        settings.useSpeechServiceForWriting(keyAccount: account)
        try store.save(settings)
        settings = store.load()
        #expect(settings.writingProvider == writing && settings.suggestedWritingProvider == nil)

        settings.chooseWritingProvider(.appleOnDevice)
        try store.save(settings)
        settings = store.load()
        for provider in [speech, .local, .openai, .groq] {
            settings.transcriptionProvider = provider
            settings.useSpeechServiceForWriting(keyAccount: provider.cloudAPI?.keyAccount ?? "")
            #expect(settings.writingProvider == .appleOnDevice)
        }
        #expect(settings.suggestedWritingProvider == .groq)

        // Anthropic is a choice, too.
        settings.chooseWritingProvider(.anthropic)
        settings.useSpeechServiceForWriting(keyAccount: "groq-api-key")
        #expect(settings.writingProvider == .anthropic && !settings.keepsWritingOnDevice)
    }

    /// Whoever chose the service while it only got text never agreed to more.
    @Test(arguments: [
        ("openai", false), ("anthropic", false), ("groq", true), ("appleOnDevice", true), (nil, true),
    ] as [(String?, Bool)])
    func screenshotsAreOffForThoseWhoAgreedToText(provider: String?, sends: Bool) throws {
        let name = "pinpoint.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = SettingsStore(defaults: defaults)
        #expect(store.load().sendScreenshotsToCloudLLM && PinpointSettings().sendScreenshotsToCloudLLM)

        var old = ["linearTeamKey": "ACME"]
        old["writingProvider"] = provider
        let decoded = try JSONDecoder().decode(PinpointSettings.self, from: JSONEncoder().encode(old))
        // As the app itself reads them.
        defaults.set(old, forKey: "pinpoint.settings")
        var settings = store.load()
        #expect(decoded == settings && settings.linearTeamKey == "ACME" && settings.maxKeyframeWidth == 1280)
        #expect(settings.writingProvider.rawValue == provider ?? "appleOnDevice" && settings.sendScreenshotsToCloudLLM == sends)

        // Saving something else doesn't turn it on, and the user's own choice stays.
        try store.save(settings)
        #expect(store.load().sendScreenshotsToCloudLLM == sends)
        settings.sendScreenshotsToCloudLLM.toggle()
        try store.save(settings)
        #expect(store.load().sendScreenshotsToCloudLLM == !sends)
    }

    @Test func anOpenAISpeechKeySaysThatItAlsoWritesTickets() {
        var settings = PinpointSettings()
        #expect(settings.speechKeyNote == nil)
        settings.transcriptionProvider = .openai
        #expect(settings.speechKeyNote?.hasSuffix("with annotated screenshots.") == true)
        settings.useSpeechServiceForWriting(keyAccount: "openai-api-key")
        settings.sendScreenshotsToCloudLLM = false
        #expect(settings.speechKeyNote?.hasSuffix("without screenshots.") == true)
        settings.chooseWritingProvider(.appleOnDevice)
        #expect(settings.speechKeyNote == nil)
        settings.chooseWritingProvider(.anthropic)
        #expect(settings.speechKeyNote == nil)
    }

    /// Without any window, as when Settings is closed right after clicking Save.
    @MainActor
    @Test(arguments: ["save", "blank", "other service", "chose Apple"])
    func savingASpeechKeyPicksTheServiceWithoutAWindow(how: String) async throws {
        let configure = { (settings: inout PinpointSettings) in
            settings.transcriptionProvider = how == "other service" ? .groq : .openai
            if how == "chose Apple" { settings.chooseWritingProvider(.appleOnDevice) }
        }
        try await withController(SessionEnvironment(), configure: configure) { controller, store, _ in
            let before = controller.settingsStore.load()
            let api = try #require(TranscriptionProvider.openai.cloudAPI)
            try await controller.saveCloudKey(how == "blank" ? " " : "sk-speech", for: api)
            var expected = before
            if how == "save" { expected.writingProvider = .openai }
            #expect(controller.settingsStore.load() == expected && controller.errorMessage == nil)
            let saved = CredentialsStore(baseURL: store.baseURL).read(api.keyAccount)
            #expect(saved == (how == "blank" ? .missing : .found("sk-speech")))
        }
    }

    @Test func isAppleUnlessChosenAndNeverHoldsAKey() throws {
        let old = try JSONDecoder().decode(PinpointSettings.self, from: Data(#"{"linearTeamKey":"ACME"}"#.utf8))
        #expect(old.writingProvider == .appleOnDevice && !old.keepsWritingOnDevice)
        var settings = PinpointSettings()
        settings.writingProvider = .anthropic
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(PinpointSettings.self, from: data).writingProvider == .anthropic)
        #expect(!String(decoding: data, as: UTF8.self).lowercased().contains("api"))
        #expect(APIKeyStatus.mask("sk-ant-abcdefghijklmnop1234") == "sk-ant-••••••••1234")
    }

    @Test func oldSessionsLoadWithoutASummary() throws {
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(spoken(["Hi."]))) as? [String: Any])
        object["isAutoGeneratedSummary"] = nil
        let session = try JSONDecoder().decode(QASession.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(session.summary == nil && !session.isAutoGeneratedSummary)
    }

    @Test func summariesAreScrubbedWhenSavedAndClearedWithAHighlight() async throws {
        try await withController(SessionEnvironment()) { _, store, _ in
            let id = try await store.createSession().id
            try await store.addPin(dictatedPin("Hi."), annotatedPNG: nil, croppedPNG: nil, sessionID: id)
            let saved = try await store.updateSession(id) { $0.summary = "Password: hunter2" }
            #expect(saved.summary == "Password: [REDACTED]")
            let stored = try await store.loadSession(id: id)
            #expect(stored.summary == "Password: [REDACTED]")
            #expect(try await store.removePin(id: stored.pins[0].id, sessionID: id).summary == nil)
        }
    }
}

// MARK: - Exports

@Suite struct SummaryExportTests {
    private let directory = URL(fileURLWithPath: "/tmp/s")

    private func session() -> QASession {
        var session = spoken(["Export does nothing."], pins: [
            PinItem(index: 1, title: "One", note: "First", appName: "Notes"), PinItem(index: 2, title: "Two", note: "Second", appName: "Notes"),
        ])
        session.summary = "Export is broken.\nPassword: hunter2"
        session.isAutoGeneratedSummary = true
        return session
    }

    @Test func leadsTheLinearDescription() {
        let whole = session()
        let text = LinearTicket.description(of: whole, pins: whole.pins, video: .none, assetURLs: [:])
        #expect(text.hasPrefix("## Summary\n\nExport is broken. Password: [REDACTED]\n\n### 1."))
        #expect(!text.contains("## Overview") && !text.contains("hunter2"))
        let comment = LinearTicket.context(of: whole, pins: whole.pins, trails: [[], []], isWhole: true, assetURLs: [:])
        #expect(comment?.hasPrefix("## Full Walkthrough & Technical Context") == true && comment?.contains("Export does nothing.") == true)

        var bare = whole
        bare.pins = []
        let walkthrough = LinearTicket.description(of: bare, pins: [], video: .none, assetURLs: [:])
        #expect(walkthrough == "## Summary\n\nExport is broken. Password: [REDACTED]")
    }

    @Test func isLeftOutAsSoonAsAHighlightIs() {
        var partial = session()
        #expect(MarkdownExporter.renderSession(partial, sessionDirectory: directory).contains("\n\n---\n\n## Summary\n\nExport is broken."))
        partial.pins[1].isSelectedForExport = false
        #expect(partial.exportedSummary == nil && partial.withoutWalkthrough().summary == nil)
        #expect(!MarkdownExporter.renderSession(partial, sessionDirectory: directory).contains("Export is broken"))
        let text = LinearTicket.description(of: partial, pins: [partial.pins[0]], video: .none, assetURLs: [:])
        #expect(!text.contains("## Summary"))
        #expect(session().asReviewed(partial).summary == nil)
    }

    @Test func isLeftOutOnceAHighlightWasShippedAlone() throws {
        var shipped = session()
        shipped.pins[0].linearIssueIdentifier = "ACME-1"
        shipped.title = "Generated"
        shipped.isAutoGeneratedTitle = true
        let rest = LinearClient.unshipped(shipped, pinIDs: shipped.pins.map(\.id))
        #expect(rest.pins.map(\.index) == [2] && rest.summary == nil && rest.transcriptSegments.isEmpty && rest.exportedTitle == nil)
        #expect(!LinearTicket.description(of: rest, pins: rest.pins, video: .none, assetURLs: [:]).contains("Export"))
        #expect(LinearTicket.context(of: rest, pins: rest.pins, trails: [[]], isWhole: true, assetURLs: [:]) == nil)

        let whole = session()
        #expect(LinearClient.unshipped(whole, pinIDs: whole.pins.map(\.id)).summary != nil)
        var bare = whole
        bare.pins = []
        #expect(LinearClient.unshipped(bare, pinIDs: []) == bare)
        shipped.pins[1].linearIssueIdentifier = "ACME-2"
        #expect(LinearClient.unshipped(shipped, pinIDs: []).transcriptSegments.isEmpty)
    }

    @Test func reachesAgentsThroughMCP() async throws {
        try await withController(SessionEnvironment()) { _, store, _ in
            let id = try await store.createSession().id
            try await store.updateSession(id) { [session = session()] in
                $0.transcriptSegments = session.transcriptSegments
                $0.summary = session.summary
            }
            let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pinpoint_get_session","arguments":{"sessionId":"\#(id)"}}}"#
            let answer = try #require(await MCPServer.handleRequestLine(request, store: store))
            #expect(answer.contains("## Summary") && answer.contains("Export is broken.") && !answer.contains("hunter2"))
        }
    }
}

// MARK: - Review

/// One at a time, so they don't crowd the main thread while other tests measure time on it.
@MainActor
@Suite(.serialized) struct CloudRewriteTests {
    private let requests = Log<StubbedServer.Request>()
    private let shipped = Log<QASession>()

    /// A finished session on disk with a highlight for each of the first two sentences, and its review.
    private func withReview(
        answer: String = anthropic(written()), status: Int = 200, polisher: FakePolisher = FakePolisher(), held: HeldKey? = nil,
        heldAnswer: HeldKey? = nil, screenshots: [Data?] = [nil, nil],
        _ body: @MainActor (SessionReviewModel, SessionController, SessionStore) async throws -> Void
    ) async throws {
        let key = newKey()
        StubbedServer.answer(key) { [requests] in
            requests.append($0)
            _ = heldAnswer?.read("")
            return (status, answer)
        }
        var environment = SessionEnvironment(polisher: polisher)
        environment.cloudKey = { _ in held?.read(key) ?? .found(key) }
        environment.cloudSession = StubbedServer.session
        try await withController(environment, configure: { $0.structureTicketsOnDevice = true }) { controller, store, _ in
            let id = try await store.createSession().id
            for (offset, text) in ["Export does nothing.", "Replies are slow.", "That is all."].enumerated() {
                let segment = TranscriptSegment(offsetSeconds: Double(offset), text: text)
                try await store.addTranscriptSegment(segment, sessionID: id)
                if offset < 2 {
                    var pin = dictatedPin(text, from: [segment.id])
                    if offset == 1 { pin.componentHint = "SecretBar" }
                    try await store.addPin(pin, annotatedPNG: screenshots[offset], croppedPNG: nil, sessionID: id)
                }
            }
            let session = try await store.finalizeSession(id: id) { MarkdownExporter.renderSession($0, sessionDirectory: $1) }
            var actions = controller.reviewActions(for: id)
            actions.onShipToLinear = { [shipped] reviewed, _, _ in
                shipped.append(reviewed)
                return reviewed
            }
            let model = SessionReviewModel(
                session: session, directory: store.directory(for: id), totalBytes: 0, groupIssues: false,
                actions: actions, polisher: polisher
            )
            controller.review.model = model
            var settings = PinpointSettings()
            settings.hotKeys = controller.shortcuts
            settings.webBridgeEnabled = false
            settings.writingProvider = .anthropic
            try controller.applySettings(settings)
            try await body(model, controller, store)
            model.cancelPolishing()
        }
    }

    @Test func oneRequestWritesUpTheWholeSession() async throws {
        try await withReview { model, _, store in
            let segments = model.session.transcriptSegments.map(\.id)
            model.polishSpokenHighlights(with: model.writer)
            #expect(model.isRewriting && model.isPolishing(model.session.pins[0].id))
            await waitUntil { !model.isRewriting }
            #expect(await model.finishEditing())
            #expect(requests.values.count == 1)
            for session in [model.session, try await store.loadSession(id: model.session.id)] {
                #expect(session.title == "Vidcode export and replies" && session.isAutoGeneratedTitle)
                #expect(session.summary == "Export does nothing. It should download a CSV." && session.isAutoGeneratedSummary)
                #expect(session.pins.map(\.title) == ["Export does nothing", "Replies are slow"])
                #expect(session.pins[0].type == .uxPolish && session.pins[0].expectedBehavior == "It downloads a CSV.")
                #expect(session.pins[0].sourceSegmentIDs == [segments[0]] && Set(session.pins[0].titleSourceSegmentIDs) == Set(segments))
            }
            let bundle = try String(contentsOf: model.directory.appending(path: "bundle.md"), encoding: .utf8)
            #expect(bundle.contains("## Summary\n\nExport does nothing."))
        }
    }

    /// The service saw everything, so what it wrote about one highlight may repeat what was said about another.
    @Test func editingAnythingSaidBringsBackTheHighlightsOwnWords() async throws {
        try await withReview { model, _, store in
            model.rewriteAll()
            await waitUntil { !model.isRewriting }
            model.removeTranscriptSegment(model.session.transcriptSegments[2].id)
            #expect(await model.finishEditing())
            for session in [model.session, try await store.loadSession(id: model.session.id)] {
                #expect(session.summary == nil && session.title == nil && !session.isAutoGeneratedSummary)
                #expect(session.pins.map(\.note) == ["Export does nothing.", "Replies are slow."])
                #expect(session.pins.allSatisfy { $0.expectedBehavior.isEmpty && !$0.drawsOnWholeSession })
            }
        }
    }

    @Test func editsAndDeletionsDuringTheRequestWin() async throws {
        let held = HeldKey()
        try await withReview(held: held) { model, _, store in
            let ids = model.session.pins.map(\.id)
            model.polishSpokenHighlights(with: model.writer)
            await waitUntil { held.isAsked }
            model.binding(ids[0], \.note, default: "").wrappedValue = "Mine"
            model.delete(ids[1])
            held.release()
            await waitUntil { !model.isRewriting }
            #expect(await model.finishEditing())
            for session in [model.session, try await store.loadSession(id: model.session.id)] {
                #expect(session.pins.map(\.note) == ["Mine"] && session.pins[0].expectedBehavior.isEmpty)
                #expect(session.summary == nil && session.title == nil)
            }
        }
    }

    @Test(arguments: ["transcript", "copy", "ship", "copy one"])
    func aLateAnswerNeverChangesWhatWasEditedOrExported(action: String) async throws {
        let held = HeldKey()
        try await withReview(held: held) { model, _, _ in
            model.polishSpokenHighlights(with: model.writer)
            await waitUntil { held.isAsked }
            switch action {
            case "transcript": model.removeTranscriptSegment(model.session.transcriptSegments[2].id)
            case "copy": model.copyBrief()
            case "ship": model.shipToLinear()
            default: model.copyPin(model.session.pins[0].id)
            }
            let first = model.session.pins[0]
            held.release()
            await waitUntil { !model.isRewriting }
            await settle()
            #expect(model.session.pins[0] == first)
            #expect(shipped.values.map(\.summary) == (action == "ship" ? [nil] : []))
            if action != "copy one" { #expect(model.session.summary == nil && model.session.title == nil) }
        }
    }

    @Test(arguments: [true, false])
    func fallsBackToAppleOrSaysWhy(appleIsHere: Bool) async throws {
        try await withReview(answer: "{}", status: 401, polisher: appleIsHere ? FakePolisher() : unavailable) { model, _, _ in
            model.polishSpokenHighlights(with: model.writer)
            await waitUntil { !model.isRewriting && model.rewriteNotice != nil }
            await settle()
            let notice = try #require(model.rewriteNotice)
            #expect(notice.contains("didn’t accept your API key") && model.errorMessage == nil && model.session.summary == nil)
            #expect(notice.contains("on this Mac") == appleIsHere)
            #expect(model.session.pins.map(\.title) == (appleIsHere ? ["By Apple", "By Apple"] : ["Export does nothing", "Replies are slow"]))
            #expect(model.session.title == (appleIsHere ? "Named by Apple’s model" : nil))
            #expect(requests.values.count == 1)
        }
    }

    @Test func rewritingOneHighlightLeavesTheRestAlone() async throws {
        try await withReview(polisher: unavailable) { model, _, _ in
            let before = model.session
            model.polish(before.pins[0].id)
            await waitUntil { !model.isRewriting }
            #expect(model.session.pins[0].note == "Clicking Export has no effect.")
            #expect(model.session.pins[1] == before.pins[1] && model.session.summary == nil && model.session.title == nil)
        }
    }

    @Test func aRewriteOfAllKeepsWhatTheUserWroteAndTheSummaryCanBeRemoved() async throws {
        try await withReview { model, _, store in
            model.binding(model.session.pins[0].id, \.title, default: "").wrappedValue = "My title"
            model.binding(model.session.pins[1].id, \.note, default: "").wrappedValue = "My note"
            model.rewriteAll()
            await waitUntil { !model.isRewriting }
            #expect(model.session.pins[0].title == "My title" && model.session.pins[0].note == "Clicking Export has no effect.")
            #expect(model.session.pins[1].note == "My note" && model.session.summary != nil)
            model.removeSummary()
            #expect(await model.finishEditing())
            let stored = try await store.loadSession(id: model.session.id)
            #expect(model.session.summary == nil && stored.summary == nil && stored.title != nil)
        }
    }

    /// Fixed when the recording starts, so a later change of settings never uploads it on its own.
    @Test(arguments: [WritingProvider.appleOnDevice, .anthropic])
    func theServiceIsFixedWhenTheRecordingStarts(chosen: WritingProvider) async throws {
        let key = newKey()
        StubbedServer.answer(key) { [requests] in
            requests.append($0)
            return (200, anthropic(written()))
        }
        var environment = SessionEnvironment(hasScreenRecording: true, polisher: FakePolisher())
        environment.cloudKey = { _ in .found(key) }
        environment.cloudSession = StubbedServer.session
        let configure = { (settings: inout PinpointSettings) in
            settings.structureTicketsOnDevice = true
            settings.writingProvider = chosen
        }
        try await withController(environment, configure: configure) { controller, store, _ in
            controller.quitPatience = .milliseconds(50)
            controller.startSession()
            await waitUntil { controller.liveSession != nil }
            let id = try #require(await store.listSessions().first?.id)
            let segment = TranscriptSegment(offsetSeconds: 0, text: "Export does nothing.")
            try await store.addTranscriptSegment(segment, sessionID: id)
            try await store.addPin(dictatedPin(segment.text, from: [segment.id]), annotatedPNG: nil, croppedPNG: nil, sessionID: id)
            controller.cutOffCapture()
            await controller.finishSession()

            var settings = PinpointSettings()
            settings.hotKeys = controller.shortcuts
            settings.webBridgeEnabled = false
            settings.writingProvider = .anthropic
            let model = SessionReviewModel(
                session: try await store.loadSession(id: id), directory: store.directory(for: id), totalBytes: 0, groupIssues: false,
                actions: controller.reviewActions(for: id), polisher: FakePolisher()
            )
            controller.review.model = model
            try controller.applySettings(settings)
            controller.polishReview(of: id)
            #expect(model.isRewriting)
            await waitUntil { !model.isRewriting && model.session.title != nil }
            #expect(requests.values.count == (chosen == .anthropic ? 1 : 0))
            #expect(model.session.pins[0].title == (chosen == .anthropic ? "Export does nothing" : "By Apple"))

            // Asking for it is another matter.
            model.rewriteAll()
            await waitUntil { !model.isRewriting }
            #expect(requests.values.count == (chosen == .anthropic ? 2 : 1) && model.session.summary != nil)
            await controller.prepareToQuit()
        }
    }

    // MARK: Screenshots

    @Test func rewritingOneHighlightShowsOnlyItsOwnScreenshot() async throws {
        try await withReview(screenshots: [png(gray: 40), png(gray: 80)]) { model, _, _ in
            model.polish(model.session.pins[1].id)
            await waitUntil { !model.isRewriting }
            let alone = try shownImages(requests.values)
            #expect(alone.map(\.keys.first) == ["Annotated screenshot for Highlight #2:"])
            model.rewriteAll()
            await waitUntil { !model.isRewriting }
            let all = try shownImages(requests.values)
            #expect(all.map(\.count) == [1, 2])
        }
    }

    /// The highlight was still checked when the rewrite began, but nothing had been sent yet.
    @Test func aHighlightUncheckedMeanwhileIsNotShown() async throws {
        let held = HeldKey()
        try await withReview(held: held, screenshots: [png(gray: 40), png(gray: 80)]) { model, _, _ in
            model.rewriteAll()
            await waitUntil { held.isAsked }
            model.binding(model.session.pins[1].id, \.isSelectedForExport, default: true).wrappedValue = false
            #expect(model.isRewriting)
            held.release()
            held.release()
            await waitUntil { !model.isRewriting }
            await settle()
            let shown = try shownImages(requests.values)
            #expect(shown.flatMap(\.keys) == ["Annotated screenshot for Highlight #1:"])
            #expect(model.session.title == "Vidcode export and replies")
        }
    }

    private func settings(
        for controller: SessionController, _ provider: WritingProvider, sendsScreenshots: Bool = true
    ) -> PinpointSettings {
        var settings = controller.settingsStore.load()
        settings.writingProvider = provider
        settings.sendScreenshotsToCloudLLM = sendsScreenshots
        return settings
    }

    /// Unchecked before asking, or while the rewrite is still waiting for the key.
    @Test(arguments: [true, false])
    func rewritingAnUncheckedHighlightShowsNoScreenshot(isUncheckedBefore: Bool) async throws {
        let held = HeldKey()
        try await withReview(held: held, screenshots: [png(gray: 40), png(gray: 80)]) { model, _, _ in
            let id = model.session.pins[0].id
            @MainActor func uncheck() { model.binding(id, \.isSelectedForExport, default: true).wrappedValue = false }
            if isUncheckedBefore { uncheck() }
            model.polish(id)
            await waitUntil { held.isAsked }
            if !isUncheckedBefore { uncheck() }
            #expect(model.isPolishing(id))
            held.release()
            held.release()
            await waitUntil { !model.isRewriting }
            await settle()
            let counts = try shownImages(requests.values).map(\.count)
            #expect(counts == [0])
            #expect(model.session.pins[0].note == "Clicking Export has no effect." && model.rewriteNotice == nil)
        }
    }

    @Test(arguments: [true, false])
    func turningScreenshotsOffStartsAPendingRewriteOverWithoutThem(isWholeSession: Bool) async throws {
        let held = HeldKey()
        try await withReview(held: held, screenshots: [png(gray: 40), png(gray: 80)]) { model, controller, _ in
            if isWholeSession { model.rewriteAll() } else { model.polish(model.session.pins[0].id) }
            await waitUntil { held.isAsked }
            try controller.applySettings(settings(for: controller, .anthropic, sendsScreenshots: false))
            #expect(model.isRewriting)
            held.release()
            held.release()
            await waitUntil { !model.isRewriting }
            await settle()
            let counts = try shownImages(requests.values).map(\.count)
            #expect(counts == [0])
            #expect(model.session.pins[0].note == "Clicking Export has no effect.")
        }
    }

    /// A service sees them on its own only if the user wanted that when recording and still does.
    @Test(arguments: [(true, true, 1), (false, true, 0), (true, false, 0)])
    func screenshotsNeedConsentThenAndNow(before: Bool, after: Bool, shown: Int) async throws {
        let key = newKey()
        StubbedServer.answer(key) { [requests] in
            requests.append($0)
            return (200, anthropic(written()))
        }
        var environment = SessionEnvironment(hasScreenRecording: true, polisher: FakePolisher())
        environment.cloudKey = { _ in .found(key) }
        environment.cloudSession = StubbedServer.session
        let configure = { (settings: inout PinpointSettings) in
            settings.structureTicketsOnDevice = true
            settings.writingProvider = .anthropic
            settings.sendScreenshotsToCloudLLM = before
        }
        try await withController(environment, configure: configure) { controller, store, _ in
            controller.startSession()
            await waitUntil { controller.liveSession != nil }
            let id = try #require(await store.listSessions().first?.id)
            let segment = TranscriptSegment(offsetSeconds: 0, text: "Export does nothing.")
            try await store.addTranscriptSegment(segment, sessionID: id)
            let pin = dictatedPin(segment.text, from: [segment.id])
            try await store.addPin(pin, annotatedPNG: png(gray: 40), croppedPNG: nil, sessionID: id)
            controller.cutOffCapture()
            try controller.applySettings(settings(for: controller, .anthropic, sendsScreenshots: after))
            await controller.finishSession()
            let model = SessionReviewModel(
                session: try await store.loadSession(id: id), directory: store.directory(for: id), totalBytes: 0, groupIssues: false,
                actions: controller.reviewActions(for: id), polisher: FakePolisher()
            )
            controller.review.model = model
            controller.polishReview(of: id)
            await waitUntil { !model.isRewriting }
            let counts = try shownImages(requests.values).map(\.count)
            #expect(counts == [shown])
            await controller.prepareToQuit()
        }
    }

    // MARK: What never leaves this Mac

    /// What the user asked one service for is never sent once they switched to another.
    @Test(arguments: [WritingProvider.appleOnDevice, .openai], ["all", "one", "queued"])
    func switchingServicesStopsWhatWasAskedForByHand(provider: WritingProvider, how: String) async throws {
        let held = HeldKey()
        try await withReview(held: held) { model, controller, _ in
            let pins = model.session.pins
            if how == "all" { model.rewriteAll() } else { model.polish(pins[0].id) }
            if how == "queued" { model.polish(pins[1].id) }
            await waitUntil { held.isAsked }
            // Any other setting leaves it alone.
            var unrelated = settings(for: controller, .anthropic)
            unrelated.groupLinearIssues.toggle()
            try controller.applySettings(unrelated)
            #expect(model.isRewriting)
            try controller.applySettings(settings(for: controller, provider))
            #expect(!model.isRewriting)
            held.release()
            held.release()
            await waitUntil { held.hasAnswered }
            await settle()
            #expect(held.hasAnswered && requests.values.isEmpty)
            #expect(model.session.pins == pins && model.rewriteNotice == nil)
        }
    }

    @Test(arguments: ["edit", "remove", "copy", "copy one", "ship", "delete highlight", "delete session", "switch", "remove component", "remove voice"], [true, false])
    func nothingIsSentOnceCancelledDuringTheKeychainRead(action: String, isWholeSession: Bool) async throws {
        let held = HeldKey()
        try await withReview(held: held) { model, controller, _ in
            let pins = model.session.pins
            if isWholeSession { model.rewriteAll() } else { model.polish(pins[0].id) }
            await waitUntil { held.isAsked }
            let line = model.session.transcriptSegments[2].id
            switch action {
            case "edit": model.transcriptBinding(line).wrappedValue = "Never mind."
            case "remove": model.removeTranscriptSegment(line)
            case "copy": model.copyBrief()
            // Not even for a highlight other than the one copied.
            case "copy one": model.copyPin(pins[1].id)
            case "ship": model.shipToLinear()
            case "delete highlight": model.delete(pins[1].id)
            case "remove component": model.removeComponentHint(from: pins[1].id)
            case "remove voice": model.removeRawVoice(pins[1].id)
            case "delete session": controller.deleteSession(model.session.id)
            default: controller.openReview("another")
            }
            // Before anything else had a chance to run.
            #expect(!model.isRewriting)
            held.release()
            await waitUntil { held.hasAnswered }
            await settle()
            #expect(held.hasAnswered && requests.values.isEmpty)
            #expect(model.session.pins.first?.note == pins[0].note && model.rewriteNotice == nil)
        }
    }

    @Test func removingALineOutdatesARewriteOfAnotherHighlight() async throws {
        let held = HeldKey()
        let answer = anthropic(written(highlights: [["index": 1, "title": "That is all", "observed": "That is all, they said."]]))
        try await withReview(answer: answer, heldAnswer: held) { model, _, store in
            let first = model.session.pins[0]
            model.polish(first.id)
            await waitUntil { held.isAsked }
            model.removeTranscriptSegment(model.session.transcriptSegments[2].id)
            held.release()
            await waitUntil { held.hasAnswered }
            await settle()
            #expect(await model.finishEditing())
            for session in [model.session, try await store.loadSession(id: model.session.id)] {
                #expect(session.pins[0].note == first.note && session.pins[0].title == first.title)
                #expect(!String(describing: session).contains("That is all"))
            }
        }
    }

    /// Recorded with one setting and ended with another: a service gets the session only if both ask for it.
    @Test(arguments: [
        (true, true, WritingProvider.anthropic, 1), (false, true, .appleOnDevice, 0), (false, true, .anthropic, 0),
        (true, false, .anthropic, 0), (true, true, .appleOnDevice, 0), (true, true, .groq, 0),
    ])
    func uploadsOnlyWithConsentThenAndNow(before: Bool, after: Bool, provider: WritingProvider, uploads: Int) async throws {
        let key = newKey()
        StubbedServer.answer(key) { [requests] in
            requests.append($0)
            return (200, anthropic(written()))
        }
        var environment = SessionEnvironment(hasScreenRecording: true, polisher: FakePolisher())
        environment.cloudKey = { _ in .found(key) }
        environment.cloudSession = StubbedServer.session
        let configure = { (settings: inout PinpointSettings) in
            settings.structureTicketsOnDevice = before
            settings.writingProvider = .anthropic
        }
        try await withController(environment, configure: configure) { controller, store, _ in
            controller.startSession()
            await waitUntil { controller.liveSession != nil }
            let id = try #require(await store.listSessions().first?.id)
            let segment = TranscriptSegment(offsetSeconds: 0, text: "Export does nothing.")
            try await store.addTranscriptSegment(segment, sessionID: id)
            try await store.addPin(dictatedPin(segment.text, from: [segment.id]), annotatedPNG: nil, croppedPNG: nil, sessionID: id)
            controller.cutOffCapture()
            var settings = PinpointSettings()
            settings.hotKeys = controller.shortcuts
            settings.webBridgeEnabled = false
            settings.structureTicketsOnDevice = after
            settings.writingProvider = provider
            try controller.applySettings(settings)
            await controller.finishSession()
            let model = SessionReviewModel(
                session: try await store.loadSession(id: id), directory: store.directory(for: id), totalBytes: 0, groupIssues: false,
                actions: controller.reviewActions(for: id), polisher: FakePolisher()
            )
            controller.review.model = model
            controller.polishReview(of: id)
            #expect(model.isRewriting == after)
            await waitUntil { !model.isRewriting }
            await settle()
            #expect(requests.values.count == uploads)
            await controller.prepareToQuit()
        }
    }

    @Test(arguments: [true, false])
    func optingOutStopsAnAutomaticUploadStillWaitingForTheKey(switchesToApple: Bool) async throws {
        let held = HeldKey()
        try await withReview(held: held) { model, controller, _ in
            model.polishSpokenHighlights(with: model.writer)
            await waitUntil { held.isAsked }
            var settings = PinpointSettings()
            settings.hotKeys = controller.shortcuts
            settings.webBridgeEnabled = false
            settings.structureTicketsOnDevice = switchesToApple
            settings.writingProvider = switchesToApple ? .appleOnDevice : .anthropic
            try controller.applySettings(settings)
            #expect(model.isRewriting == switchesToApple)
            held.release()
            await waitUntil { held.hasAnswered && !model.isRewriting }
            await settle()
            #expect(requests.values.isEmpty)
            #expect(model.session.pins[0].title == (switchesToApple ? "By Apple" : "Export does nothing"))
        }
    }

    // MARK: Whose words they are

    @Test func aManualCorrectionOutlivesTheTranscript() async throws {
        try await withReview { model, _, store in
            model.rewriteAll()
            await waitUntil { !model.isRewriting }
            let id = model.session.pins[0].id
            model.binding(id, \.note, default: "").wrappedValue = "Manual correction"
            #expect(model.session.pins[0].expectedBehavior == "It downloads a CSV.")
            model.removeTranscriptSegment(model.session.transcriptSegments[1].id)
            #expect(await model.finishEditing())
            for session in [model.session, try await store.loadSession(id: model.session.id)] {
                #expect(session.pins[0].note == "Manual correction" && session.pins[0].title == "Manual correction")
                // Still the service's, which may have drawn on the removed line.
                #expect(session.pins[0].expectedBehavior.isEmpty)
            }
        }
    }

    @Test func aRewrittenTypedNoteComesBackWithTheTranscript() async throws {
        try await withReview { model, _, store in
            let id = model.session.pins[0].id
            model.binding(id, \.note, default: "").wrappedValue = "Typed by hand"
            model.binding(id, \.expectedBehavior, default: "").wrappedValue = "Typed wish"
            for _ in 1...2 {
                model.polish(id)
                await waitUntil { !model.isRewriting }
                #expect(model.session.pins[0].note == "Clicking Export has no effect.")
            }
            #expect(requests.values.count == 2 && requests.values.allSatisfy { $0.text.contains("Typed by hand") })
            model.removeTranscriptSegment(model.session.transcriptSegments[2].id)
            #expect(await model.finishEditing())
            for session in [model.session, try await store.loadSession(id: model.session.id)] {
                #expect(session.pins[0].note == "Typed by hand" && session.pins[0].title == "Typed by hand")
                #expect(session.pins[0].expectedBehavior == "Typed wish")
            }
        }
    }

    /// What the service wrote about highlight 1 repeats what was only said about highlight 2.
    @Test(arguments: ["uncheck", "delete"], [true, false])
    func aHighlightLeftOutLeavesNoTraceInTheOthers(how: String, whilePending: Bool) async throws {
        let held = HeldKey()
        let answer = anthropic(written(title: "Replies are slow", summary: "Replies are slow.", highlights: [
            ["index": 1, "title": "Export and slow replies", "observed": "Export fails since replies are slow.",
             "expectedBehavior": "Replies are fast."],
            ["index": 2, "title": "Slow replies", "observed": "Replies are slow."],
        ]))
        try await withReview(answer: answer, heldAnswer: held) { model, _, store in
            let (first, second) = (model.session.pins[0].id, model.session.pins[1].id)
            @MainActor func leaveOut() {
                if how == "delete" { model.delete(second) } else { model.binding(second, \.isSelectedForExport, default: true).wrappedValue = false }
            }
            model.rewriteAll()
            await waitUntil { held.isAsked }
            if whilePending { leaveOut() }
            held.release()
            await waitUntil { held.hasAnswered && !model.isRewriting }
            await settle()
            if !whilePending {
                #expect(model.session.pins[0].note == "Export fails since replies are slow.")
                leaveOut()
            }
            if how == "delete" { #expect(model.session.summary == nil && model.session.title == nil) }
            #expect(await model.finishEditing())

            let stored = try await store.loadSession(id: model.session.id)
            // Without what was said about highlight 2, which the transcript keeps when the highlight is deleted.
            var exports: [String] = []
            for session in [model.session, stored, stored.asReviewed(model.session)] {
                let pending = LinearClient.unshipped(session, pinIDs: [first])
                exports.append(MarkdownExporter.renderSession(session.withoutTranscript, sessionDirectory: model.directory))
                exports.append(MarkdownExporter.renderPin(session.pins[0], sessionDirectory: model.directory))
                exports.append(LinearTicket.description(of: pending, pins: pending.pins, video: .none, assetURLs: [:]))
                exports.append(LinearTicket.context(
                    of: pending.withoutTranscript, pins: pending.pins, trails: [[]], isWhole: true, assetURLs: [:]
                ) ?? "")
                exports.append(LinearClient.groupedTitle(for: pending.pins))
            }
            if how == "delete" { try await store.updateSession(model.session.id) { $0.transcriptSegments = [] } }
            for tool in ["get_session\",\"arguments\":{\"sessionId\":\"\(model.session.id)\"}", "list_sessions\",\"arguments\":{}"] {
                let request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"pinpoint_\(tool)}}"
                exports.append(try #require(await MCPServer.handleRequestLine(request, store: store)))
            }
            for text in exports {
                #expect(!text.lowercased().contains("replies") && !text.contains("slow"), "\(text)")
            }
            #expect(exports[0].contains("Export does nothing.") && exports.suffix(2).allSatisfy { $0.contains("Export does nothing") })
        }
    }

    /// The service is told about highlight 2's component, so it may name it anywhere.
    @Test(arguments: [true, false])
    func aRemovedComponentLeavesNoTrace(whilePending: Bool) async throws {
        let held = HeldKey()
        let answer = anthropic(written(title: "SecretBar is slow", summary: "SecretBar is slow.", highlights: [
            ["index": 1, "title": "SecretBar blocks export", "observed": "SecretBar blocks it.", "expectedBehavior": "SecretBar is fast."],
        ]))
        try await withReview(answer: answer, held: held) { model, _, store in
            let second = model.session.pins[1].id
            model.rewriteAll()
            await waitUntil { held.isAsked }
            if whilePending {
                model.removeComponentHint(from: second)
                #expect(!model.isRewriting)
            }
            held.release()
            await waitUntil { held.hasAnswered && !model.isRewriting }
            await settle()
            if !whilePending {
                #expect(requests.values.first?.text.contains("SecretBar") == true && model.session.summary == "SecretBar is slow.")
                model.removeComponentHint(from: second)
            }
            #expect(requests.values.count == (whilePending ? 0 : 1))
            #expect(await model.finishEditing())
            for session in [model.session, try await store.loadSession(id: model.session.id)] {
                #expect(!String(describing: session).contains("SecretBar"))
                #expect(session.summary == nil && session.pins[0].note == "Export does nothing.")
            }
            let bundle = try String(contentsOf: model.directory.appending(path: "bundle.md"), encoding: .utf8)
            #expect(!bundle.contains("SecretBar"))
        }
    }

    @Test func aCopiedHighlightIsInItsOwnWords() async throws {
        try await withReview { model, _, _ in
            model.rewriteAll()
            await waitUntil { !model.isRewriting }
            let text = MarkdownExporter.renderPin(model.session.pins[0], sessionDirectory: model.directory)
            #expect(text.contains("**Note / Observed:** Export does nothing.") && !text.contains("CSV"))
            #expect(MarkdownExporter.renderSession(model.session, sessionDirectory: model.directory).contains("It downloads a CSV."))
        }
    }

    /// The first version kept no copy of what it rewrote, only what it was made from.
    @Test func textRewrittenByTheFirstVersionStillGoesBack() throws {
        var session = spoken(["Export does nothing.", "Replies are slow."])
        let ids = session.transcriptSegments.map(\.id)
        var pin = dictatedPin("Export does nothing.", from: [ids[0]])
        (pin.title, pin.note, pin.expectedBehavior) = ("Slow", "Replies are slow.", "Fast replies.")
        (pin.titleSourceSegmentIDs, pin.expectedSourceSegmentIDs) = (ids, ids)
        session.pins = [pin]
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        var pins = try #require(object["pins"] as? [[String: Any]])
        pins[0]["ownText"] = nil
        pins[0]["contextSegmentIDs"] = ids.map(\.uuidString)
        object["pins"] = pins
        let own = try JSONDecoder().decode(QASession.self, from: JSONSerialization.data(withJSONObject: object)).pins[0].inOwnText()
        #expect(own.note == "Export does nothing." && own.title == "Export does nothing" && own.expectedBehavior.isEmpty)
    }

    /// Without the speech, the first version left even less to tell what was rewritten.
    @Test(arguments: ["voice removed", "expectation typed", "note typed before", "title typed", "note typed since", "line shared"], [true, false])
    func textRewrittenByTheFirstVersionLeavesNoTraceWithoutItsSpeech(history: String, deletesLine: Bool) throws {
        var session = spoken(["Export does nothing.", "Replies are slow."])
        let ids = session.transcriptSegments.map(\.id)
        var first = PinItem(
            index: 1, title: "Slow replies", isAutoGeneratedTitle: true, note: "Replies are slow.", expectedBehavior: "Fast replies.",
            appName: "Arc", sourceSegmentIDs: [ids[0]], expectedSourceSegmentIDs: ids, titleSourceSegmentIDs: ids
        )
        var second = dictatedPin("Replies are slow.", from: [ids[1]])
        second.index = 2
        second.isSelectedForExport = false
        switch history {
        case "expectation typed": (first.expectedBehavior, first.expectedSourceSegmentIDs, first.titleSourceSegmentIDs) = ("My wish", [], [ids[0]])
        case "note typed before": first.sourceSegmentIDs = []
        case "title typed": (first.title, first.isAutoGeneratedTitle, first.titleSourceSegmentIDs) = ("My title", false, [])
        case "note typed since":
            (first.title, first.note, first.sourceSegmentIDs, first.titleSourceSegmentIDs) = ("My note", "My note", [], [])
        case "line shared": first.sourceSegmentIDs = ids
        default: break
        }
        session.pins = [first, second]
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        var pins = try #require(object["pins"] as? [[String: Any]])
        pins[0]["ownText"] = nil
        pins[0]["contextSegmentIDs"] = ids.map(\.uuidString)
        #expect(pins[0]["rawVoiceTranscript"] == nil)
        object["pins"] = pins
        var old = try JSONDecoder().decode(QASession.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.pins[0].note == first.note && old.pins[0].title == first.title)
        // Saving it in today's format loses nothing.
        old = try JSONDecoder().decode(QASession.self, from: JSONEncoder().encode(old))
        if deletesLine { old.setTranscript([old.transcriptSegments[0]]) }

        let text = MarkdownExporter.renderSession(old, sessionDirectory: URL(filePath: "/tmp/s"))
        #expect(!text.lowercased().contains("replies"), "\(text)")
        if deletesLine { #expect(!String(describing: old.pins[0]).lowercased().contains("replies")) }
        let kept = switch history {
        case "expectation typed": "My wish"
        case "title typed": "My title"
        case "note typed since": "My note"
        case "note typed before": "Bug 1"
        default: "Export does nothing"
        }
        #expect(text.contains(kept), "\(text)")
    }

    // MARK: When the service lets go

    @Test func aFailedRewriteOfOneHighlightSaysWhoDidIt() async throws {
        try await withReview { model, _, _ in
            model.writer = CloudTicketSynthesizer(.openai, sendsScreenshots: true, readKey: { _ in .missing }, session: StubbedServer.session)
            let id = model.session.pins[0].id
            model.polish(id)
            await waitUntil { !model.isRewriting }
            #expect(model.rewriteNotice == "OpenAI needs an API key. Add it in Settings. Rewritten on this Mac instead.")
            #expect(model.noticePinID == id && model.session.pins[0].title == "By Apple" && model.failedPolishID == nil)
        }
    }

    @Test func aFailedRewriteOfAllIsOnlyAnnouncedOnceApplesIsDone() async throws {
        let gate = Gate()
        try await withReview(answer: "{}", status: 500, polisher: FakePolisher(gate: gate)) { model, _, _ in
            model.rewriteAll()
            await waitUntil { gate.isReached }
            await settle()
            #expect(model.isRewriting && model.rewriteNotice == nil)
            gate.open()
            await waitUntil { model.rewriteNotice != nil }
            #expect(!model.isRewriting && model.session.pins.map(\.title) == ["By Apple", "By Apple"])
            #expect(model.rewriteNotice?.hasSuffix("Rewritten on this Mac instead.") == true && model.noticePinID == nil)
        }
    }

    @Test func appleWritesWhatTheServiceLeftOut() async throws {
        let answer = anthropic(written(highlights: [["index": 1, "title": "Export", "observed": "Export fails."]]))
        try await withReview(answer: answer) { model, _, _ in
            model.rewriteAll()
            await waitUntil { model.rewriteNotice != nil }
            #expect(model.session.pins.map(\.title) == ["Export", "By Apple"] && model.session.title == "Vidcode export and replies")
            #expect(model.rewriteNotice == "Anthropic left out a highlight. Rewritten on this Mac instead.")
        }
    }

    @Test func aPromptIsOnlyMadeForAServiceAndOffTheMainThread() async throws {
        let made = Log<Bool>()
        try await withReview { model, _, _ in
            let writer = model.writer
            await WholeSessionSynthesisInput.$onMake.withValue({ made.append(Thread.isMainThread) }) {
                model.writer = nil
                model.polish(model.session.pins[0].id)
                await waitUntil { !model.isRewriting }
                model.rewriteAll()
                await waitUntil { !model.isRewriting }
                #expect(model.session.pins[0].title == "By Apple" && made.values.isEmpty)
                model.writer = writer
                model.polish(model.session.pins[0].id)
                await waitUntil { !model.isRewriting }
                model.rewriteAll()
                await waitUntil { !model.isRewriting }
            }
            #expect(made.values == [false, false])
        }
    }
}

extension QASession {
    fileprivate var withoutTranscript: QASession {
        var session = self
        session.transcriptSegments = []
        return session
    }
}

// MARK: - Keys

@MainActor
@Suite struct KeychainAccountsTests {
    @Test func changesHappenInOrderAndNoStatusIsOutdated() async throws {
        let accounts = KeychainAccounts()
        let (first, gate) = (Gate(), Gate())
        var stored: String?
        var running = 0
        var overlapped = false
        func write(_ key: String?, after gate: Gate? = nil) async {
            running += 1
            overlapped = overlapped || running > 1
            await gate?.wait()
            await Task.yield()
            stored = key
            running -= 1
        }
        func read() async -> APIKeyStatus { APIKeyStatus(source: stored == nil ? .none : .saved, maskedKey: stored) }

        // Finds no key, and is held up until after the changes below were asked for.
        let early = Task {
            await accounts.status(of: "a") {
                let status = await read()
                await first.wait()
                return status
            }
        }
        await waitUntil { first.isReached }
        let save = Task { try await accounts.change("a") { await write("sk-first-key-0123456789", after: gate) } }
        await waitUntil { gate.isReached }
        let clear = Task { try await accounts.change("a") { await write(nil) } }
        await Task.yield()
        let failing = Task { try await accounts.change("a") { throw PinpointError.storageFailed("No") } }
        await Task.yield()
        let last = Task { try await accounts.change("a") { await write("sk-second-key-9876") } }
        await Task.yield()
        #expect(accounts.isChanging("a") && !accounts.isChanging("b"))
        // Another account doesn't wait for this one.
        try await accounts.change("b") {}
        let during = Task { await accounts.status(of: "a", read) }
        first.open()
        await settle()
        #expect(stored == nil)
        gate.open()

        let expected = APIKeyStatus(source: .saved, maskedKey: "sk-second-key-9876")
        #expect(await early.value == expected)
        #expect(await during.value == expected)
        try await save.value
        try await clear.value
        await #expect(throws: PinpointError.self) { try await failing.value }
        try await last.value
        #expect(stored == "sk-second-key-9876" && !overlapped && !accounts.isChanging("a"))
    }
}
