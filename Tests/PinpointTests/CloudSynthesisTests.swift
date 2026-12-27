import Foundation
import Testing
@testable import PinpointKit

/// Apple's model, standing in when the cloud fails.
private struct FakePolisher: TicketPolishing {
    var availability = OnDeviceAvailability.available

    func polish(_ ticket: TicketInput) async throws -> StructuredTicketResult {
        guard availability.isAvailable else { throw CancellationError() }
        return StructuredTicketResult(title: "By Apple", note: "Apple’s note.")
    }

    func summarizeSessionTitle(for input: SessionTitleInput) async throws -> String? { "Named by Apple’s model" }
}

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
    var isAsked: Bool { !asks.values.isEmpty }

    func read(_ key: String) -> KeychainRead {
        asks.append(key)
        _ = released.wait(timeout: .now() + 5)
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

private func chat(_ text: String, finish: String = "stop") -> String {
    json(["choices": [["message": ["role": "assistant", "content": text], "finish_reason": finish]]])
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
    private let input = WholeSessionSynthesisInput(spoken(["Export does nothing."]))

    private func synthesizer(_ provider: WritingProvider, key: String?) throws -> CloudTicketSynthesizer {
        let service = CloudTicketSynthesizer(
            provider, readKey: { _ in key.map(KeychainRead.found) ?? .missing }, session: StubbedServer.session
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
        let result = try await service.synthesize(input)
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
        #expect(CloudTicketSynthesizer(.appleOnDevice, readKey: { _ in .missing }) == nil)
    }

    @Test(arguments: [
        (401, #"{"error":{"message":"bad key"}}"#), (429, "{}"), (500, "oops"), (200, #"{"type":"error","error":{"message":"overloaded"}}"#),
        (200, "{}"), (200, anthropic("{}")), (200, anthropic("I can’t help with that.")), (200, anthropic(#"{"sessionTitle":"#)),
        (200, anthropic(written(), stop: "max_tokens")), (200, anthropic(written(), stop: "refusal")),
        (200, chat(written(), finish: "length")),
    ])
    func refusesAnythingElseWithoutQuotingIt(status: Int, answer: String) async throws {
        let key = newKey()
        StubbedServer.answer(key) { _ in (status, answer.replacingOccurrences(of: "bad key", with: "bad key \(key)")) }
        let service = try synthesizer(.anthropic, key: key)
        do {
            _ = try await service.synthesize(input)
            Issue.record("Accepted \(answer)")
        } catch {
            #expect(error is PinpointError && error.localizedDescription.contains("Anthropic"))
            #expect(!error.localizedDescription.contains(key) && !error.localizedDescription.contains("overloaded"))
        }
    }

    @Test func explainsAMissingKeyAndAnUnreachableService() async throws {
        let missing = try synthesizer(.anthropic, key: nil)
        await #expect(throws: PinpointError.writingFailed("Anthropic needs an API key. Add it in Settings.")) {
            try await missing.synthesize(input)
        }
        let key = newKey()
        StubbedServer.answer(key) { _ in throw URLError(.notConnectedToInternet) }
        let offline = try synthesizer(.anthropic, key: key)
        await #expect(throws: PinpointError.writingFailed("Anthropic couldn’t be reached.")) { try await offline.synthesize(input) }
    }

    @Test(arguments: ["```json\n%@\n```", "```\n%@\n```", "Here you go: %@"])
    func stripsCodeFences(wrapper: String) {
        let text = wrapper.replacingOccurrences(of: "%@", with: written())
        #expect(CloudTicketSynthesizer.synthesis(from: text, speech: "Export")?.highlights.count == 2)
    }

    @Test func scrubsSecretsAndUnspokenBrowsersFromTheAnswer() throws {
        let secret = "sk-ant-abcdefghijklmnopqrst"
        let text = written(title: "Strawberry inbox cleanup", summary: "The key \(secret) leaks.", highlights: [
            ["index": 1, "title": "Broken in Chrome", "observed": "The key \(secret) shows.", "expectedBehavior": "Works in Strawberry."],
            ["index": 2, "title": "Slow", "observed": "Slow in Strawberry."],
        ])
        let result = try #require(CloudTicketSynthesizer.synthesis(from: text, speech: "The key shows."))
        #expect(result.title == nil && result.summary == nil && result.highlights[2] == nil)
        let first = try #require(result.highlights[1])
        #expect(first.note == "The key [REDACTED] shows." && !first.title.contains("Chrome") && !first.title.contains(secret))
        #expect(first.expectedBehavior.isEmpty)

        #expect(CloudTicketSynthesizer.synthesis(from: written(summary: "Broken in Strawberry."), speech: "Export")?.summary == nil)
        let named = CloudTicketSynthesizer.synthesis(from: written(summary: "Broken in Safari."), speech: "It breaks in Safari.")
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

// MARK: - Settings and storage

@Suite struct WritingProviderSettingsTests {
    @Test func isAppleUnlessChosenAndNeverHoldsAKey() throws {
        let old = try JSONDecoder().decode(PinpointSettings.self, from: Data(#"{"linearTeamKey":"VID"}"#.utf8))
        #expect(old.writingProvider == .appleOnDevice)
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
        _ body: @MainActor (SessionReviewModel, SessionController, SessionStore) async throws -> Void
    ) async throws {
        let key = newKey()
        StubbedServer.answer(key) { [requests] in
            requests.append($0)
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
                    try await store.addPin(dictatedPin(text, from: [segment.id]), annotatedPNG: nil, croppedPNG: nil, sessionID: id)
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
                #expect(session.pins.allSatisfy { $0.expectedBehavior.isEmpty && $0.contextSegmentIDs.isEmpty })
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
}
