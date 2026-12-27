import Foundation
import Testing
@testable import PinpointKit

/// Names sessions when the test says so, and remembers what it was asked.
@MainActor
private final class FakeTitler: TicketPolishing {
    nonisolated let availability = OnDeviceAvailability.available
    private(set) var asked: [SessionTitleInput] = []
    private(set) var cancelled = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private let title: String?
    private let holds: Bool

    /// - Parameter holds: Waits for `finish`, deaf to cancellation, like a model that answers too late.
    init(_ title: String?, holds: Bool = false) {
        self.title = title
        self.holds = holds
    }

    func polish(_ ticket: TicketInput) async throws -> StructuredTicketResult { throw CancellationError() }

    func summarizeSessionTitle(for input: SessionTitleInput) async throws -> String? {
        asked.append(input)
        if holds { await withCheckedContinuation { waiting.append($0) } }
        if Task.isCancelled { cancelled += 1 }
        return title
    }

    func finish() {
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

private let name = "Vidcode inbox cleanup & replies"

@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<2000 where !condition() { try? await Task.sleep(for: .milliseconds(2)) }
}

/// Lets work that should have no effect run its course.
private func settle() async { try? await Task.sleep(for: .milliseconds(60)) }

/// A finished session on disk, and its review.
@MainActor
private func withReview(
    said: [String] = ["Not sure why.", "The inbox needs a cleanup."],
    pins: [PinItem] = [],
    titler: FakeTitler,
    isOn: Bool = true,
    _ body: @MainActor (SessionReviewModel, SessionController, SessionStore) async throws -> Void
) async throws {
    try await withController(
        SessionEnvironment(polisher: titler), configure: { $0.structureTicketsOnDevice = isOn }
    ) { controller, store, _ in
        let id = try await store.createSession().id
        for (offset, text) in said.enumerated() {
            try await store.addTranscriptSegment(.init(offsetSeconds: Double(offset), text: text), sessionID: id)
        }
        for pin in pins { try await store.addPin(pin, annotatedPNG: nil, croppedPNG: nil, sessionID: id) }
        let session = try await store.finalizeSession(id: id) { MarkdownExporter.renderSession($0, sessionDirectory: $1) }
        let model = SessionReviewModel(
            session: session, directory: store.directory(for: id), totalBytes: 0, groupIssues: false,
            actions: controller.reviewActions(for: id), polisher: titler
        )
        controller.review.model = model
        try await body(model, controller, store)
    }
}

private func latestJSON(_ store: SessionStore) throws -> String {
    try String(contentsOf: store.baseURL.appending(path: "latest.json"), encoding: .utf8)
}

private func listedByMCP(_ store: SessionStore) async throws -> String {
    let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pinpoint_list_sessions"}}"#
    return try #require(await MCPServer.handleRequestLine(request, store: store))
}

private func summary(_ session: QASession) -> SessionSummary {
    SessionSummary(session: session, directory: URL(fileURLWithPath: "/tmp/s"), totalBytes: 0)
}

// MARK: - Noise

@Suite struct TranscriptNoiseTests {
    @Test(arguments: ["[", "]", "[BLANK_AUDIO", "[BLANK_AUDIO]", "BLANK_AUDIO]", "[ Silence", "[Music", "[Music playing...", "...", "…", "- ?!", "♪ ["])
    func noiseNeverBecomesASegmentOrATitle(noise: String) {
        #expect(WhisperTextFilter.clean(noise, hadSpeech: true).isEmpty)
        // A session saved before noise was filtered.
        var session = QASession(id: "s", transcriptSegments: [.init(offsetSeconds: 0, text: noise)])
        #expect(summary(session).narrationPreview == nil && summary(session).displayTitle == "Session")
        #expect(LinearClient.walkthroughTitle(of: session) == "QA walkthrough")
        session.keyframes = [.init(relativePath: "keyframes/kf-001.jpg", appName: "Linear", byteSize: 1)]
        #expect(summary(session).displayTitle == "Walkthrough in Linear")
        session.title = noise.filter { !$0.isLetter }
        #expect(session.exportedTitle == nil)
        session.transcriptSegments.append(.init(offsetSeconds: 1, text: "Export is dead."))
        #expect(summary(session).displayTitle == "Export is dead.")
    }

    /// M2: which browser it was says nothing about what was tested.
    @Test(arguments: ["Google Chrome", "Strawberry", "Safari"])
    func aBrowserNeverNamesASession(browser: String) {
        let session = QASession(id: "s", keyframes: [.init(relativePath: "keyframes/kf-001.jpg", appName: browser, byteSize: 1)])
        #expect(summary(session).appName == browser || summary(session).appName == nil)
        #expect(!summary(session).displayTitle.contains(browser))
        var stored = summary(session)
        if stored.appName == nil { return }
        #expect(stored.displayTitle == "Walkthrough")
        stored = summary(QASession(id: "s"))
        #expect(stored.displayTitle == "Session")
    }

    @Test func speechAroundNoiseSurvives() {
        #expect(WhisperTextFilter.clean("The modal is broken. [BLANK_AUDIO", hadSpeech: true) == "The modal is broken.")
        #expect(WhisperTextFilter.clean("AUDIO] The modal is broken.", hadSpeech: true) == "The modal is broken.")
        #expect(WhisperTextFilter.clean("So [ the modal is broken on mobile", hadSpeech: true) == "So the modal is broken on mobile")
        #expect(WhisperTextFilter.removingBrackets(from: "The key [REDACTED] leaks [Music]") == "The key [REDACTED] leaks")
        #expect(WhisperTextFilter.removingBrackets(from: "It leaks [REDACTED]") == "It leaks [REDACTED]")
    }
}

// MARK: - Engine

@Suite struct SessionTitleEngineTests {
    private func titler(
        timeout: Duration = .seconds(5), _ generate: @escaping @Sendable (String) async throws -> String
    ) -> OnDeviceTicketStructurer {
        OnDeviceTicketStructurer(titleTimeout: timeout, availability: { .available }, generateTitle: generate)
    }

    @Test func redactsBeforeAndAfterTheModel() async throws {
        let (prompts, continuation) = AsyncStream.makeStream(of: String.self)
        let input = SessionTitleInput(
            speech: "The login rejects Password: hunter2 and sk-spoken12345678.", appNames: ["Key ghp_window123456"]
        )
        let title = try await titler {
            continuation.yield($0)
            return "Login rejects sk-title12345678"
        }.summarizeSessionTitle(for: input)
        let prompt = try #require(await prompts.first { _ in true })
        for secret in ["hunter2", "sk-spoken", "ghp_window"] { #expect(!prompt.contains(secret)) }
        #expect(prompt.contains("Password: \(SecretRedactor.placeholder)"))
        // A name with a hole in it is no name.
        #expect(title == nil)
        #expect(try await titler { _ in "Login rejects Password: hunter2" }.summarizeSessionTitle(for: input) == nil)
    }

    @Test(arguments: [
        ("“Vidcode inbox needs cleanup.”", "Vidcode inbox needs cleanup"),
        ("Vidcode inbox\ncleanup & replies", name),
        ("Strawberry inbox issue", nil),
        ("Inbox cleanup", nil),
        ("The inbox needs a cleanup and replies to clients", nil),
        ("Not sure why inbox", nil),
        ("Inbox needs 42 replies", nil),
        ("Inbox needs three replies", "Inbox needs three replies"),
        ("Vidcode login page error", nil),
        ("Vidcode app issue", nil),
        ("", nil),
    ] as [(String, String?)])
    func keepsOnlyShortNamesMadeFromWhatWasSaid(draft: String, title: String?) async throws {
        let input = SessionTitleInput(speech: "Not sure why. The inbox needs a cleanup and three replies.", appNames: ["Vidcode"])
        #expect(try await titler { _ in draft }.summarizeSessionTitle(for: input) == title)
    }

    @Test func capsWhatItReadsAndNeverNamesSilence() async throws {
        let long = SessionTitleInput(speech: String(repeating: "The chart jumps. ", count: 500), appNames: [String(repeating: "x", count: 5_000)])
        let capped = titler { prompt in
            #expect(prompt.count < 1_400)
            return "The chart jumps"
        }
        #expect(try await capped.summarizeSessionTitle(for: long) == "The chart jumps")
        let silent = titler { _ in
            Issue.record("Asked")
            return name
        }
        #expect(try await silent.summarizeSessionTitle(for: SessionTitleInput(speech: "...")) == nil)
    }

    @Test func givesUpOnASlowModel() async {
        let slow = titler(timeout: .milliseconds(30)) { _ in
            try await Task.sleep(for: .seconds(30))
            return name
        }
        await #expect(throws: OnDeviceTicketStructurer.Failure.timedOut) {
            try await slow.summarizeSessionTitle(for: SessionTitleInput(speech: "The inbox"))
        }
    }
}

// MARK: - Session

/// One at a time, so they don't crowd the main thread while other tests measure time on it.
@MainActor
@Suite(.serialized) struct SessionTitleTests {
    @Test(arguments: [0, 2])
    func namesTheSessionEverywhere(highlights: Int) async throws {
        let titler = FakeTitler(name)
        let pins = (0..<highlights).map { PinItem(title: "Not sure why \($0)", appName: "Vidcode") }
        try await withReview(said: ["[", "Not sure why.", "The inbox needs a cleanup."], pins: pins, titler: titler) { model, controller, store in
            controller.polishReview(of: model.session.id)
            await waitUntil { controller.recentSessions.first?.title == name }
            #expect(controller.recentSessions.first?.displayTitle == name)
            #expect(titler.asked.map(\.speech) == ["Not sure why. The inbox needs a cleanup."])
            #expect(await model.finishEditing())

            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.title == name && stored.isAutoGeneratedTitle && model.session.title == name)
            let latest = try latestJSON(store)
            #expect(latest.contains(name))
            let listed = try await listedByMCP(store)
            #expect(listed.contains(name))
            #expect(await store.latestMarkdown()?.contains("- **Title:** \(name)") == true)
            #expect(LinearClient.walkthroughTitle(of: stored) == name)
        }
    }

    @Test(arguments: ["delete", "edit", "delete highlight"])
    func removingWhatItWasMadeFromClearsIt(how: String) async throws {
        try await withReview(pins: [PinItem(title: "Inbox", appName: "Vidcode")], titler: FakeTitler(name)) { model, controller, store in
            controller.polishReview(of: model.session.id)
            await waitUntil { controller.recentSessions.first?.title == name }
            let segment = model.session.transcriptSegments[1].id
            switch how {
            case "delete": model.removeTranscriptSegment(segment)
            case "edit": model.transcriptBinding(segment).wrappedValue = "Something else."
            default: model.delete(model.session.pins[0].id)
            }
            #expect(model.session.title == nil)
            #expect(await model.finishEditing())
            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.title == nil && !stored.isAutoGeneratedTitle)
            #expect(controller.recentSessions.first.map { $0.title == nil && $0.displayTitle != name } == true)
            let latest = try latestJSON(store)
            #expect(!latest.contains(name))
            let listed = try await listedByMCP(store)
            #expect(!listed.contains(name))
            #expect(await store.latestMarkdown()?.contains(name) == false)
        }
    }

    /// The store on its own, for whoever changes a session without the review window.
    @Test func theStoreClearsItToo() async throws {
        try await withReview(pins: [PinItem(title: "Inbox", appName: "Vidcode")], titler: FakeTitler(nil)) { model, _, store in
            let id = model.session.id
            for isGenerated in [true, false] {
                let named: @Sendable (inout QASession) -> Void = { $0.title = name; $0.isAutoGeneratedTitle = isGenerated }
                try await store.updateSession(id, named)
                let last = try await store.loadSession(id: id).transcriptSegments.last?.id
                let changed = try await store.updateSession(id) { session in
                    session.setTranscript(session.transcriptSegments.filter { $0.id != last })
                }
                #expect(changed.title == (isGenerated ? nil : name))
            }
            try await store.updateSession(id) { $0.isAutoGeneratedTitle = true }
            #expect(try await store.removePin(id: model.session.pins[0].id, sessionID: id).title == nil)
        }
    }

    @Test(arguments: ["delete", "edit", "delete highlight", "close", "switch", "quit"])
    func aTitleOnItsWayIsDropped(by change: String) async throws {
        let titler = FakeTitler(name, holds: true)
        try await withReview(pins: [PinItem(title: "Inbox", appName: "Vidcode")], titler: titler) { model, controller, store in
            controller.polishReview(of: model.session.id)
            await waitUntil { titler.asked.count == 1 }
            let segment = model.session.transcriptSegments[1].id
            switch change {
            case "delete": model.removeTranscriptSegment(segment)
            case "edit": model.transcriptBinding(segment).wrappedValue = "Something else."
            case "delete highlight": model.delete(model.session.pins[0].id)
            case "close": #expect(await controller.review.finishEditing())
            case "switch": controller.review.model = nil
            default: #expect(await controller.prepareToQuit())
            }
            titler.finish()
            await waitUntil { titler.cancelled == 1 }
            await settle()
            #expect(titler.cancelled == 1 && model.session.title == nil)
            #expect(await model.finishEditing())
            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.title == nil)
            let latest = try latestJSON(store)
            #expect(!latest.contains(name))
        }
    }

    /// Without speech the title comes from the notes, so rewriting one of those counts the same.
    @Test func editingATypedNoteClearsATitleMadeFromIt() async throws {
        try await withReview(said: [], pins: [PinItem(note: "Inbox needs a cleanup", appName: "Vidcode")], titler: FakeTitler(name)) { model, controller, store in
            controller.polishReview(of: model.session.id)
            await waitUntil { model.session.title == name }
            let id = model.session.pins[0].id
            model.chooseType(.idea, for: id)
            #expect(model.session.title == name)
            model.binding(id, \.note, default: "").wrappedValue = "Mine"
            #expect(await model.finishEditing())
            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.title == nil)
        }
    }

    @Test func exportsUseTheTitleTheUserSaw() async throws {
        let titler = FakeTitler(name, holds: true)
        try await withReview(titler: titler) { model, controller, store in
            controller.polishReview(of: model.session.id)
            await waitUntil { titler.asked.count == 1 }
            let reviewed = model.session
            titler.finish()
            await waitUntil { controller.recentSessions.first?.title == name }
            let stored = try await store.loadSession(id: reviewed.id)
            #expect(stored.title == name && stored.asReviewed(reviewed).title == nil)
        }
    }

    @Test func staysAwayWhenTurnedOffOrAlreadyNamed() async throws {
        let titler = FakeTitler(name)
        try await withReview(titler: titler, isOn: false) { model, controller, _ in
            controller.polishReview(of: model.session.id)
            await settle()
            #expect(titler.asked.isEmpty)
        }
        try await withReview(titler: titler) { model, controller, store in
            var named = model.session
            named.title = "Mine"
            let review = SessionReviewModel(
                session: named, directory: model.directory, totalBytes: 0, groupIssues: false,
                actions: controller.reviewActions(for: named.id), polisher: titler
            )
            review.polishSpokenHighlights()
            await settle()
            #expect(titler.asked.isEmpty && review.session.title == "Mine")
        }
    }

    @Test func savedTitlesAreRedactedAndOldSessionsStillLoad() async throws {
        try await withReview(titler: FakeTitler(nil)) { model, _, store in
            let stored = try await store.updateSession(model.session.id) { $0.title = "Password: hunter2 and sk-title12345678 leak" }
            #expect(stored.title == "Password: [REDACTED] and [REDACTED] leak")
            let file = try String(contentsOf: model.directory.appending(path: "session.json"), encoding: .utf8)
            #expect(!file.contains("hunter2") && !file.contains("12345678"))
        }
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder.pinpoint.encode(QASession(id: "s"))) as? [String: Any])
        json["title"] = nil
        json["isAutoGeneratedTitle"] = nil
        let session = try JSONDecoder.pinpoint.decode(QASession.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(session.title == nil && !session.isAutoGeneratedTitle)
    }

    /// It sums up everything, so it would give away a highlight that was left out.
    @Test func aGeneratedTitleStaysOutOfAPartialExport() {
        var session = QASession(
            id: "s", title: name, isAutoGeneratedTitle: true,
            pins: [PinItem(title: "Shown", appName: "Arc"), PinItem(title: "Hidden", appName: "Arc", isSelectedForExport: false)]
        )
        #expect(summary(session).title == nil && summary(session).displayTitle == "Shown" && summary(session).appName == nil)
        #expect(!MarkdownExporter.renderSession(session, sessionDirectory: URL(fileURLWithPath: "/tmp/s")).contains(name))
        #expect(session.withoutWalkthrough().title == nil && session.asReviewed(session).title == nil)
        session.isAutoGeneratedTitle = false
        #expect(summary(session).title == name && session.asReviewed(session).title == name)
    }
}
