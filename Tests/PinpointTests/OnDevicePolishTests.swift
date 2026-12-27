import Foundation
import Testing
@testable import PinpointKit
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Answers when the test says so, and remembers what it was asked.
@MainActor
private final class FakePolisher: TicketPolishing {
    nonisolated let availability: OnDeviceAvailability
    private(set) var asked: [TicketInput] = []
    private(set) var cancelled = 0
    private var waiting: [CheckedContinuation<StructuredTicketResult?, Never>] = []
    private let answer: StructuredTicketResult?
    private let holds: Bool

    /// - Parameter holds: Waits for `finish`, deaf to cancellation, like a model that answers too late.
    init(_ answer: StructuredTicketResult?, holds: Bool = false, availability: OnDeviceAvailability = .available) {
        self.answer = answer
        self.holds = holds
        self.availability = availability
    }

    func polish(_ ticket: TicketInput) async throws -> StructuredTicketResult {
        asked.append(ticket)
        let result = holds ? await withCheckedContinuation { waiting.append($0) } : answer
        if Task.isCancelled { cancelled += 1 }
        guard let result else { throw PinpointError.captureFailed("No answer.") }
        return result
    }

    func finish() {
        waiting.forEach { $0.resume(returning: answer) }
        waiting = []
    }
}

private let polished = StructuredTicketResult(
    title: "Export does nothing", note: "Clicking Export has no effect.",
    expectedBehavior: "It downloads a CSV.", type: .uxPolish
)

@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<2000 where !condition() { try? await Task.sleep(for: .milliseconds(2)) }
}

/// Lets work that should have no effect run its course.
private func settle() async { try? await Task.sleep(for: .milliseconds(60)) }

/// A finished session on disk with one dictated highlight per sentence, each linked to its own transcript segment, and
/// its review.
@MainActor
private func withReview(
    of sentences: [String] = ["So Export does nothing. My code is hunter."],
    polisher: FakePolisher,
    configure: (inout PinpointSettings) -> Void = { $0.structureTicketsOnDevice = true },
    _ body: @MainActor (SessionReviewModel, SessionController, SessionStore) async throws -> Void
) async throws {
    try await withController(SessionEnvironment(polisher: polisher), configure: configure) { controller, store, _ in
        let id = try await store.createSession().id
        for (offset, text) in sentences.enumerated() {
            let segment = TranscriptSegment(offsetSeconds: Double(offset), text: text)
            try await store.addTranscriptSegment(segment, sessionID: id)
            let pin = dictatedPin(text, from: [segment.id])
            try await store.addPin(pin, annotatedPNG: nil, croppedPNG: nil, sessionID: id)
        }
        let session = try await store.finalizeSession(id: id) { MarkdownExporter.renderSession($0, sessionDirectory: $1) }
        let model = SessionReviewModel(
            session: session, directory: store.directory(for: id), totalBytes: 0, groupIssues: false,
            actions: controller.reviewActions(for: id), polisher: polisher
        )
        controller.review.model = model
        try await body(model, controller, store)
    }
}

// MARK: - Engine

@Suite struct OnDeviceTicketStructurerTests {
    private typealias Draft = OnDeviceTicketStructurer.Draft

    private func structurer(
        timeout: Duration = .seconds(5),
        availability: OnDeviceAvailability = .available,
        _ generate: @escaping @Sendable (String) async throws -> Draft
    ) -> OnDeviceTicketStructurer {
        OnDeviceTicketStructurer(timeout: timeout, availability: { availability }, generate: generate)
    }

    @Test func redactsEverythingBeforeAndAfterTheModel() async throws {
        let (prompts, continuation) = AsyncStream.makeStream(of: String.self)
        let result = try await structurer {
            continuation.yield($0)
            return Draft(
                title: "Login fails with sk-title12345678", observed: "It leaks sk-note12345678.",
                expectedBehavior: "It should hide sk-expected12345678.", kind: "bug"
            )
        }.polish(TicketInput(
            note: "It should hide sk-spoken12345678",
            windowTitle: "Keys ghp_window123456",
            url: "https://app.test/cb?token=urlsecret&tab=keys",
            componentHint: "Key password=component1",
            reproSteps: ["Typed lin_api_step123456"]
        ))
        let prompt = try #require(await prompts.first { _ in true })
        for secret in ["sk-spoken", "ghp_window", "urlsecret", "component1", "lin_api_step"] {
            #expect(!prompt.contains(secret))
        }
        #expect(prompt.contains("app.test/cb?tab=keys") && prompt.contains(SecretRedactor.placeholder))
        for text in [result.title, result.note, result.expectedBehavior] {
            #expect(text.contains(SecretRedactor.placeholder) && !text.contains("12345678"))
        }
    }

    @Test func dropsWhatWasNeverSaid() async throws {
        let speech = "The Save button is cut off and I can't click it."
        let invented = structurer { _ in
            Draft(title: "Save button cut off", observed: speech, expectedBehavior: "Save should be fully visible.", kind: "bug")
        }
        #expect(try await invented.polish(TicketInput(note: speech)).expectedBehavior.isEmpty)
        // Voiced a wish, but not this one.
        #expect(try await invented.polish(TicketInput(note: speech + " It should be blue.")).expectedBehavior.isEmpty)

        let stated = structurer { _ in
            Draft(title: "Export", observed: "Nothing happens.", expectedBehavior: "Export downloads a CSV", kind: "nonsense")
        }
        let result = try await stated.polish(TicketInput(note: "Export does nothing. It should download a CSV."))
        #expect(result.expectedBehavior == "Export downloads a CSV" && result.type == nil)

        let code = structurer { _ in Draft(title: "Save fails", observed: "Error 503.", expectedBehavior: "", kind: "bug") }
        await #expect(throws: (any Error).self) { try await code.polish(TicketInput(note: "Save shows an error")) }
        #expect(try await code.polish(TicketInput(note: "Save shows a 503")).note == "Error 503.")
    }

    @Test(arguments: ["Password", "passcode", "SECRET", "Client secret", "API key", "api_key", "Access token", "Token"])
    func scrubsLabelledSecretsBeforeAndAfterTheModel(label: String) async throws {
        let (prompts, continuation) = AsyncStream.makeStream(of: String.self)
        let secret = "\(label): exampleOnly"
        let result = try await structurer {
            continuation.yield($0)
            return Draft(title: "\(secret) fails", observed: "Fails with \(secret)", expectedBehavior: "It should accept \(secret)", kind: "bug")
        }.polish(TicketInput(
            note: "It fails with \(secret) and should accept \(secret)", windowTitle: secret, componentHint: secret, reproSteps: [secret]
        ))
        let prompt = try #require(await prompts.first { _ in true })
        for text in [prompt, result.title, result.note, result.expectedBehavior] {
            #expect(!text.contains("exampleOnly"))
            // A title or note starts with a capital.
            #expect(text.localizedCaseInsensitiveContains("\(label): \(SecretRedactor.placeholder)"))
        }
    }

    @Test(arguments: [
        ("The server at localhost:15033 is down", "It returns 503.", false),
        ("It shows a 503", "It returns 503.", true),
        ("The list is too long", "The list has 42 rows.", false),
        ("The list has 42 rows", "The list has 42 rows.", true),
        ("The list has 142 rows", "The list has 42 rows.", false),
        // Written as a word, or as a digit.
        ("There are three buttons", "There are 3 buttons.", true),
        ("There are some buttons", "There are 3 buttons.", false),
        // The page address is context, not something the tester said.
        ("The order is wrong", "Order 7781 is wrong.", false),
        ("It should go down", "It should go up.", false),
        ("It should go up", "It should go down.", false),
        ("It should go up", "It should go up.", true),
        ("It goes up and then down", "It goes down.", true),
        ("The menu stays hidden", "The menu is shown.", false),
        ("It should show the menu", "It should hide the menu.", false),
        ("The panel never closes", "The panel never opens.", false),
        ("Save is disabled", "Save is enabled.", false),
        ("Save is disabled", "Save stays disabled.", true),
        ("Save is stuck", "Save can't be enabled.", true),
    ])
    func neverChangesNumbersOrDirections(speech: String, observed: String, isUsable: Bool) async throws {
        let ticket = TicketInput(note: speech, url: "https://app.test/orders/7781")
        for draft in [
            Draft(title: "It is wrong", observed: observed, expectedBehavior: "", kind: "bug"),
            Draft(title: observed, observed: "It is wrong", expectedBehavior: "", kind: "bug"),
        ] {
            let result = try? await structurer { _ in draft }.polish(ticket)
            #expect((result != nil) == isUsable)
        }
    }

    @Test(arguments: [
        ("We can take.", false),
        ("We should take primitives from", false),
        ("We should take primitives from other providers and.", false),
        ("Take the primitives of the", false),
        ("We should take primitives from other providers.", true),
        ("Take primitives from providers", true),
    ])
    func dropsAnExpectationThatStopsShort(expected: String, isKept: Bool) async throws {
        let result = try await structurer { _ in
            Draft(title: "Hard coded", observed: "It is hard coded.", expectedBehavior: expected, kind: "idea")
        }.polish(TicketInput(note: "It is hard coded. We should take primitives from other providers and the like."))
        #expect(result.expectedBehavior == (isKept ? expected : ""))
        #expect(result.note == "It is hard coded.")
    }

    /// L3: short, but whole.
    @Test(arguments: [
        ("It should work.", true), ("Should work.", true), ("It should scroll.", true),
        ("From other.", false), ("To.", false), ("And.", false), ("Work.", false), ("It should.", false), ("Work and.", false),
    ])
    func aShortExpectationIsKeptWhenItIsWhole(expected: String, isKept: Bool) async throws {
        let result = try await structurer { _ in
            Draft(title: "Search broken", observed: "Search is broken.", expectedBehavior: expected, kind: "bug")
        }.polish(TicketInput(note: "Search is broken. It should work and it should scroll to the one from other places."))
        #expect(result.expectedBehavior == (isKept ? expected : ""))
    }

    /// M2: a browser nobody mentioned isn't what the issue is about.
    @Test func aTitleNamingAnUnspokenBrowserIsRefused() async throws {
        func title(_ title: String, note: String) async -> String? {
            try? await structurer { _ in
                Draft(title: title, observed: "Search is broken.", expectedBehavior: "", kind: "bug")
            }.polish(TicketInput(note: note)).title
        }
        #expect(await title("Search broken in Strawberry", note: "Search is broken.") == nil)
        #expect(await title("Search broken in Chrome", note: "Search is broken in Chrome.") == "Search broken in Chrome")
        #expect(await title("Search broken", note: "Search is broken.") == "Search broken")
    }

    /// M2: nor does it belong in the note, or in what should happen instead.
    @Test func aNoteNamingAnUnspokenBrowserIsRefused() async throws {
        func polish(_ observed: String, expected: String = "", note: String) async throws -> StructuredTicketResult {
            try await structurer { _ in
                Draft(title: "Search broken", observed: observed, expectedBehavior: expected, kind: "bug")
            }.polish(TicketInput(note: note))
        }
        await #expect(throws: OnDeviceTicketStructurer.Failure.self) {
            try await polish("Search is broken in Strawberry.", note: "Search is broken.")
        }
        #expect(try await polish("Search is broken in Chrome.", note: "Search is broken in Chrome.").note == "Search is broken in Chrome.")
        let result = try await polish(
            "Search is broken.", expected: "Search should show matching results in Safari.",
            note: "Search is broken. Search should show matching results."
        )
        #expect(result.note == "Search is broken." && result.expectedBehavior.isEmpty)
    }

    @Test func dropsAnExpectationThatWasTurnedAround() async throws {
        func expectation(_ expected: String) async throws -> String {
            try await structurer { _ in
                Draft(title: "Wrong way", observed: "The arrow is wrong.", expectedBehavior: expected, kind: "bug")
            }.polish(TicketInput(note: "The arrow is wrong. It should go down")).expectedBehavior
        }
        #expect(try await expectation("It should go up").isEmpty)
        #expect(try await expectation("It should go down") == "It should go down")
    }

    @Test func keepsThePromptSmallWithoutLosingWhatWasSaid() async throws {
        let speech = String(repeating: "The chart jumps. ", count: 500) + "The end."
        let long = String(repeating: "x", count: 5_000)
        let result = try await structurer { prompt in
            #expect(prompt.count < 1_600)
            return Draft(title: String(repeating: "chart ", count: 30), observed: "The chart jumps.", expectedBehavior: "", kind: "bug")
        }.polish(TicketInput(note: speech, windowTitle: long, url: long, componentHint: long, reproSteps: [long, long]))
        #expect(result.note.hasSuffix("The end."))
        #expect(result.title.count <= 65)
    }

    @Test func givesUpOnASlowModelAndStopsIt() async throws {
        let (stopped, continuation) = AsyncStream.makeStream(of: Bool.self)
        let slow = structurer(timeout: .milliseconds(30)) { _ in
            try? await Task.sleep(for: .seconds(30))
            continuation.yield(Task.isCancelled)
            throw CancellationError()
        }
        await #expect(throws: OnDeviceTicketStructurer.Failure.timedOut) { try await slow.polish(TicketInput(note: "Slow")) }
        #expect(await stopped.first { _ in true } == true)
    }

    @Test func cancellingStopsTheModel() async throws {
        let (events, continuation) = AsyncStream.makeStream(of: Bool.self)
        let slow = structurer { _ in
            continuation.yield(false)
            try? await Task.sleep(for: .seconds(30))
            continuation.yield(Task.isCancelled)
            throw CancellationError()
        }
        let task = Task { try await slow.polish(TicketInput(note: "Slow")) }
        var iterator = events.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()
        #expect(await iterator.next() == true)
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func neverAsksAMissingModelOrPolishesSilence() async {
        let missing = structurer(availability: .unavailable(reason: "No")) { _ in
            Issue.record("Asked")
            throw CancellationError()
        }
        await #expect(throws: OnDeviceTicketStructurer.Failure.unavailable) { try await missing.polish(TicketInput(note: "Hi")) }
        let silent = structurer { _ in
            Issue.record("Asked")
            throw CancellationError()
        }
        await #expect(throws: OnDeviceTicketStructurer.Failure.nothingSaid) { try await silent.polish(TicketInput(note: " ")) }
    }

    #if canImport(FoundationModels)
    @Test func explainsWhyItIsUnavailable() {
        guard #available(macOS 26.0, *) else {
            #expect(OnDeviceTicketStructurer().availability == .unavailable(reason: "Requires macOS 26 or later."))
            return
        }
        #expect(OnDeviceAvailability(SystemLanguageModel.Availability.available) == .available)
        for (reason, words) in [
            (SystemLanguageModel.Availability.UnavailableReason.deviceNotEligible, "doesn’t support"),
            (.appleIntelligenceNotEnabled, "System Settings"),
            (.modelNotReady, "getting ready"),
        ] {
            guard case .unavailable(let message) = OnDeviceAvailability(.unavailable(reason)) else {
                Issue.record("\(reason) counts as available")
                continue
            }
            #expect(message.contains(words))
        }
    }
    #endif
}

// MARK: - Review

/// One at a time, so they don't crowd the main thread while other tests measure time on it.
@MainActor
@Suite(.serialized) struct ReviewPolishTests {
    @Test func fillsInUntouchedHighlightsAndSavesThem() async throws {
        let polisher = FakePolisher(polished, holds: true)
        try await withReview(polisher: polisher) { model, controller, store in
            let before = model.session.pins[0]
            controller.polishReview(of: model.session.id)
            await waitUntil { polisher.asked.count == 1 }
            #expect(model.isPolishing(before.id))
            #expect(polisher.asked[0].note == before.rawVoiceTranscript)
            // Neither filing it nor unchecking it is an edit of its text.
            var shipped = model.session
            shipped.pins[0].linearIssueIdentifier = "ACME-1"
            shipped.pins[0].linearIssueURL = "https://linear.app/x/issue/ACME-1"
            try await store.updateSession(shipped.id) { [shipped] in $0 = shipped }
            model.applyLinearLinks(from: shipped)
            model.binding(before.id, \.isSelectedForExport, default: true).wrappedValue = false
            model.binding(before.id, \.isSelectedForExport, default: true).wrappedValue = true

            polisher.finish()
            await waitUntil { model.polishQueue.isEmpty }
            #expect(await model.finishEditing())
            let stored = try await store.loadSession(id: model.session.id)
            for pin in [model.session.pins[0], stored.pins[0]] {
                #expect(pin.title == polished.title && pin.note == polished.note && pin.type == .uxPolish)
                #expect(pin.expectedBehavior == polished.expectedBehavior)
                #expect(pin.isAutoGeneratedTitle && pin.linearIssueIdentifier == "ACME-1" && pin.linearIssueURL != nil)
                #expect(pin.sourceSegmentIDs == before.sourceSegmentIDs && !pin.sourceSegmentIDs.isEmpty)
                #expect(pin.rawVoiceTranscript == before.rawVoiceTranscript)
            }
            let bundle = try String(contentsOf: model.directory.appending(path: "bundle.md"), encoding: .utf8)
            #expect(bundle.contains(polished.title))
            #expect(await store.latestMarkdown()?.contains(polished.title) == true)
        }
    }

    @Test(arguments: ["title", "note", "expected", "type", "undone"])
    func aLateResultNeverReplacesAnEdit(of field: String) async throws {
        let polisher = FakePolisher(polished, holds: true)
        try await withReview(of: ["First is broken.", "Second is broken."], polisher: polisher) { model, controller, store in
            controller.polishReview(of: model.session.id)
            await waitUntil { polisher.asked.count == 1 }
            let id = model.session.pins[0].id
            let title = model.session.pins[0].title
            switch field {
            case "title": model.binding(id, \.title, default: "").wrappedValue = "Mine"
            case "note": model.binding(id, \.note, default: "").wrappedValue = "Mine"
            case "expected": model.binding(id, \.expectedBehavior, default: "").wrappedValue = "Mine"
            case "type": model.binding(id, \.type, default: .bug).wrappedValue = .idea
            default:
                // Back to where it was still counts as touched.
                model.binding(id, \.title, default: "").wrappedValue = "Mine"
                model.binding(id, \.title, default: "").wrappedValue = title
            }
            let edited = model.session.pins[0]
            // The one still waiting its turn is edited too.
            model.binding(model.session.pins[1].id, \.title, default: "").wrappedValue = "Also mine"
            polisher.finish()
            await settle()
            #expect(model.session.pins[0] == edited)
            #expect(polisher.asked.count == 1 && model.polishQueue.isEmpty)
            #expect(await model.finishEditing())
            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.pins.map(\.title) == [edited.title, "Also mine"])
            #expect(stored.pins[0].note == edited.note && stored.pins[0].type == edited.type)
        }
    }

    @Test func deletedSpeechIsNotBroughtBackByALateResult() async throws {
        let polisher = FakePolisher(polished, holds: true)
        try await withReview(polisher: polisher) { model, controller, store in
            controller.polishReview(of: model.session.id)
            await waitUntil { polisher.asked.count == 1 }
            model.removeTranscriptSegment(model.session.transcriptSegments[0].id)
            polisher.finish()
            await settle()
            #expect(await model.finishEditing())
            for pin in [model.session.pins[0], try await store.loadSession(id: model.session.id).pins[0]] {
                #expect(pin.title.isEmpty && pin.note.isEmpty && pin.expectedBehavior.isEmpty && pin.rawVoiceTranscript == nil)
            }
        }
    }

    @Test(arguments: [false, true])
    func deletingSpeechAfterwardsClearsWhatWasMadeFromIt(noteRewritten: Bool) async throws {
        try await withReview(polisher: FakePolisher(polished)) { model, controller, store in
            controller.polishReview(of: model.session.id)
            await waitUntil { model.session.pins[0].note == polished.note && model.polishQueue.isEmpty }
            if noteRewritten { model.binding(model.session.pins[0].id, \.note, default: "").wrappedValue = "Mine" }
            #expect(await model.finishEditing())

            model.removeTranscriptSegment(model.session.transcriptSegments[0].id)
            #expect(await model.finishEditing())
            for pin in [model.session.pins[0], try await store.loadSession(id: model.session.id).pins[0]] {
                #expect(pin.expectedBehavior.isEmpty && pin.rawVoiceTranscript == nil)
                #expect(pin.note == (noteRewritten ? "Mine" : "") && pin.title == pin.note)
            }
        }
    }

    @Test func polishingRightAfterCorrectingTheTranscriptIsNotUndoneOnDisk() async throws {
        try await withReview(polisher: FakePolisher(polished)) { model, _, store in
            model.transcriptBinding(model.session.transcriptSegments[0].id).wrappedValue = "Export is dead."
            model.polish(model.session.pins[0].id)
            await waitUntil { model.polishQueue.isEmpty }
            #expect(await model.finishEditing())
            #expect(model.session.pins[0].note == polished.note)
            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.pins[0] == model.session.pins[0])
        }
    }

    @Test(arguments: ["close", "switch", "quit"])
    func leavingTheReviewStopsPolishing(by way: String) async throws {
        let polisher = FakePolisher(polished, holds: true)
        try await withReview(of: ["First is broken.", "Second is broken."], polisher: polisher) { model, controller, store in
            let before = model.session.pins
            controller.polishReview(of: model.session.id)
            await waitUntil { polisher.asked.count == 1 }
            switch way {
            case "close": #expect(await controller.review.finishEditing())
            case "switch": controller.review.model = nil
            default: #expect(await controller.prepareToQuit())
            }
            #expect(model.polishQueue.isEmpty)
            polisher.finish()
            await waitUntil { polisher.cancelled == 1 }
            await settle()
            #expect(polisher.asked.count == 1 && model.session.pins == before)
            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.pins == before)
        }
    }

    @Test func withoutAnAnswerTheTextStaysAsItWas() async throws {
        let failing = FakePolisher(nil)
        try await withReview(polisher: failing) { model, controller, _ in
            let before = model.session.pins
            controller.polishReview(of: model.session.id)
            await waitUntil { failing.asked.count == 1 && model.polishQueue.isEmpty }
            #expect(model.session.pins == before && model.errorMessage == nil && !model.hasUnsavedEdits)
            // Only someone who asked is told.
            #expect(model.failedPolishID == nil)
            model.polish(before[0].id)
            await waitUntil { model.failedPolishID == before[0].id }
            #expect(model.session.pins == before && model.failedPolishID == before[0].id)
        }
        let missing = FakePolisher(polished, availability: .unavailable(reason: "No"))
        try await withReview(polisher: missing) { model, controller, _ in
            controller.polishReview(of: model.session.id)
            model.polish(model.session.pins[0].id)
            await settle()
            #expect(!model.canPolish && missing.asked.isEmpty && model.polishQueue.isEmpty)
        }
    }

    @Test func turnedOffItOnlyPolishesOnDemand() async throws {
        let polisher = FakePolisher(polished)
        try await withReview(polisher: polisher, configure: { _ in }) { model, controller, _ in
            controller.polishReview(of: model.session.id)
            await settle()
            #expect(polisher.asked.isEmpty)
            model.polish(model.session.pins[0].id)
            await waitUntil { model.polishQueue.isEmpty }
            #expect(model.session.pins[0].title == polished.title)
        }
    }

    @Test func polishingOnDemandKeepsTheTitleAndExpectationTheUserWrote() async throws {
        let polisher = FakePolisher(polished)
        try await withReview(polisher: polisher) { model, controller, store in
            let id = model.session.pins[0].id
            model.binding(id, \.title, default: "").wrappedValue = "My title"
            model.binding(id, \.expectedBehavior, default: "").wrappedValue = "My expectation"
            controller.polishReview(of: model.session.id)
            await settle()
            #expect(polisher.asked.isEmpty)
            model.polish(id)
            await waitUntil { model.polishQueue.isEmpty }
            #expect(await model.finishEditing())
            let pin = try await store.loadSession(id: model.session.id).pins[0]
            #expect(pin.title == "My title" && pin.expectedBehavior == "My expectation" && pin.note == polished.note)
        }
    }

    @Test func addingAnExpectationKeepsThePolishedTitle() async throws {
        let answer = StructuredTicketResult(title: "Export is dead", note: "Clicking Export has no effect.")
        try await withReview(polisher: FakePolisher(answer)) { model, controller, _ in
            controller.polishReview(of: model.session.id)
            await waitUntil { model.session.pins[0].title == answer.title }
            model.binding(model.session.pins[0].id, \.expectedBehavior, default: "").wrappedValue = "A CSV"
            #expect(model.session.pins[0].title == answer.title)
        }
    }

    /// H1: the title is all that is left of the speech once the note is cleared, made from the generated expectation.
    @Test func deletingSpeechClearsATitleThatOutlivedItsNote() async throws {
        try await withReview(polisher: FakePolisher(polished)) { model, controller, store in
            controller.polishReview(of: model.session.id)
            await waitUntil { model.session.pins[0].note == polished.note && model.polishQueue.isEmpty }
            model.binding(model.session.pins[0].id, \.note, default: "").wrappedValue = ""
            #expect(await model.finishEditing())
            #expect(model.session.pins[0].title == "It downloads a CSV")

            // From here on as after opening the session again.
            let reopened = SessionReviewModel(
                session: try await store.loadSession(id: model.session.id), directory: model.directory, totalBytes: 0,
                groupIssues: false, actions: controller.reviewActions(for: model.session.id)
            )
            reopened.removeTranscriptSegment(reopened.session.transcriptSegments[0].id)
            #expect(await reopened.finishEditing())
            for pin in [reopened.session.pins[0], try await store.loadSession(id: model.session.id).pins[0]] {
                #expect(pin.title.isEmpty && pin.note.isEmpty && pin.expectedBehavior.isEmpty)
            }
        }
    }

    /// H2: cleared and rewritten before the 0.4 s save, the title was stored as the user's own.
    @Test func aTitleRewrittenRightAfterClearingItIsStillGenerated() async throws {
        try await withReview(polisher: FakePolisher(polished)) { model, controller, store in
            let id = model.session.pins[0].id
            model.binding(id, \.title, default: "").wrappedValue = "My title"
            #expect(await model.finishEditing())
            model.binding(id, \.title, default: "").wrappedValue = ""
            model.polish(id)
            await waitUntil { model.polishQueue.isEmpty }
            #expect(await model.finishEditing())

            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.pins[0] == model.session.pins[0])
            #expect(stored.pins[0].title == polished.title && stored.pins[0].isAutoGeneratedTitle)
            let reopened = SessionReviewModel(
                session: stored, directory: model.directory, totalBytes: 0, groupIssues: false,
                actions: controller.reviewActions(for: stored.id)
            )
            reopened.removeTranscriptSegment(stored.transcriptSegments[0].id)
            #expect(await reopened.finishEditing())
            for pin in [reopened.session.pins[0], try await store.loadSession(id: stored.id).pins[0]] {
                #expect(pin.title.isEmpty && pin.note.isEmpty)
            }
        }
    }

    /// H3: a rewrite landed while the ship waited for the Keychain, and was filed without anyone having read it.
    @Test(arguments: ["late", "asked for again"])
    func shipsWhatWasReviewedWhateverIsRewrittenMeanwhile(rewrite: String) async throws {
        let polisher = FakePolisher(polished, holds: true)
        try await withReview(polisher: polisher) { review, controller, store in
            let id = review.session.id
            let gate = RenderGate()
            var shipped: QASession?
            var actions = controller.reviewActions(for: id)
            actions.onShipToLinear = { reviewed, pinIDs, _ in
                await gate.pass()
                let stored = try await store.loadSession(id: id)
                shipped = LinearClient.unshipped(stored.asReviewed(reviewed), pinIDs: pinIDs)
                return stored
            }
            let model = SessionReviewModel(
                session: review.session, directory: review.directory, totalBytes: 0, groupIssues: false,
                actions: actions, polisher: polisher
            )
            controller.review.model = model
            let before = model.session.pins[0]
            controller.polishReview(of: id)
            await waitUntil { polisher.asked.count == 1 }

            let shipping = model.shipToLinear()
            // Settled by the click itself, before anything else gets to run.
            #expect(model.isShipping && model.polishQueue.isEmpty)
            await gate.waitUntilStarted()
            if rewrite == "asked for again" { model.polish(before.id) }
            polisher.finish()
            if rewrite == "asked for again" {
                await waitUntil { polisher.asked.count == 2 }
                polisher.finish()
                await waitUntil { model.polishQueue.isEmpty }
                #expect(try await store.loadSession(id: id).pins[0].title == polished.title)
            } else {
                await settle()
                #expect(model.session.pins[0] == before)
            }
            await gate.open()
            await shipping.value

            let pin = try #require(shipped?.pins.first)
            #expect(pin.title == before.title && pin.note == before.note && pin.expectedBehavior.isEmpty)
            #expect(shipped?.transcriptSegments.isEmpty == false)
            #expect(!model.isShipping && model.errorMessage == nil)
        }
    }

    @Test(arguments: ["walkthrough", "highlight", "menubar"])
    func copiesWhatWasReviewedWhateverIsRewrittenMeanwhile(what: String) async throws {
        let polisher = FakePolisher(polished, holds: true)
        try await withController(SessionEnvironment(polisher: polisher)) { controller, store, pasteboard in
            let id = try await store.createSession().id
            let pin = dictatedPin("Export is dead.")
            try await store.addPin(pin, annotatedPNG: nil, croppedPNG: nil, sessionID: id)
            // Holds the copy between the click and reading the session from disk.
            let gate = RenderGate()
            var actions = controller.reviewActions(for: id)
            let (copyBrief, copyPin) = (actions.onCopyBrief, actions.onCopyPin)
            actions.onCopyBrief = { await gate.pass(); return try await copyBrief($0, $1) }
            actions.onCopyPin = { await gate.pass(); return try await copyPin($0, $1, $2) }
            let model = SessionReviewModel(
                session: try await store.loadSession(id: id), directory: store.directory(for: id), totalBytes: 0,
                groupIssues: false, actions: actions, polisher: polisher
            )
            controller.review.model = model
            model.polish(pin.id)
            await waitUntil { polisher.asked.count == 1 }
            let copying = switch what {
            case "walkthrough": model.copyBrief()
            case "highlight": model.copyPin(pin.id)
            default: controller.copyBrief(id)
            }
            #expect(model.polishQueue.isEmpty)
            await gate.waitUntilStarted()
            polisher.finish()
            // Asked for again, it may land, but not in this copy.
            model.polish(pin.id)
            await waitUntil { polisher.asked.count == 2 }
            polisher.finish()
            await waitUntil { model.polishQueue.isEmpty }
            #expect(try await store.loadSession(id: id).pins[0].title == polished.title)
            await gate.open()
            #expect(await copying.value)
            let copied = try #require(pasteboard.string(forType: .string))
            #expect(copied.contains("Export is dead") && !copied.contains(polished.title))
        }
    }

    @Test func unreviewedChangesOnDiskStayOutOfAnExport() {
        let segment = TranscriptSegment(offsetSeconds: 1, text: "About both")
        let (shown, hidden) = (PinItem(title: "Shown", appName: "Arc"), PinItem(title: "Hidden", appName: "Arc", isSelectedForExport: false))
        var reviewed = QASession(id: "s", pins: [shown, hidden], transcriptSegments: [segment])
        reviewed.pins[0].note = "password=hunter2"
        // Meanwhile the highlight was filed and rewritten, and the unchecked one deleted.
        var stored = QASession(id: "s", pins: [shown], transcriptSegments: [segment])
        stored.pins[0].title = "Rewritten"
        stored.pins[0].linearIssueIdentifier = "ACME-1"
        let session = stored.asReviewed(reviewed)
        #expect(session.pins.map(\.title) == ["Shown"] && session.pins[0].linearIssueIdentifier == "ACME-1")
        #expect(session.pins[0].note == "password=[REDACTED]")
        // The speech covers the highlight that was left out.
        #expect(session.transcriptSegments.isEmpty)
    }

    @Test(arguments: [PinType.bug, .idea])
    func rewritingKeepsTheTypeTheUserPicked(type: PinType) async throws {
        try await withReview(polisher: FakePolisher(polished)) { model, _, store in
            let id = model.session.pins[0].id
            model.chooseType(type, for: id)
            #expect(await model.finishEditing())
            model.polish(id)
            await waitUntil { model.polishQueue.isEmpty }
            #expect(await model.finishEditing())
            for pin in [model.session.pins[0], try await store.loadSession(id: model.session.id).pins[0]] {
                #expect(pin.type == type && pin.hasExplicitType && pin.note == polished.note)
            }
        }
    }

    /// M4: the next highlight used to wait until the model gave up on the one that was gone.
    @Test(arguments: ["edited", "deleted"])
    func aHighlightThatChangedStopsHoldingUpTheNext(how: String) async throws {
        let model = OnDeviceTicketStructurer(timeout: .seconds(60), availability: { .available }) { prompt in
            if prompt.contains("First") { try await Task.sleep(for: .seconds(60)) }
            return .init(title: "Rewritten", observed: "Rewritten.", expectedBehavior: "", kind: "bug")
        }
        let session = QASession(id: "s", pins: ["First is broken.", "Second is broken."].map { dictatedPin($0) })
        let review = SessionReviewModel(
            session: session, directory: URL(fileURLWithPath: "/tmp/s"), totalBytes: 0, groupIssues: false,
            actions: SessionReviewActions(
                onUpdatePin: { _ in }, onDeletePin: { _ in }, onBeginCopy: { 0 }, onCopyBrief: { _, _ in true },
                onCopyPin: { _, _, _ in true }, onShipToLinear: { _, _, _ in session }, onOpenFolder: {}, onReexportBundle: {}
            ),
            polisher: model
        )
        review.polishSpokenHighlights()
        await settle()
        #expect(review.polishQueue.count == 2)
        if how == "edited" {
            review.binding(session.pins[0].id, \.note, default: "").wrappedValue = "Mine"
        } else {
            review.delete(session.pins[0].id)
        }
        await waitUntil { review.polishQueue.isEmpty }
        #expect(review.session.pins.last?.title == "Rewritten")
        #expect(review.session.pins.contains { $0.note == "Mine" } == (how == "edited"))
    }

    @Test func settingsAndHighlightsFromBeforeStillLoad() throws {
        let settings = try JSONDecoder().decode(PinpointSettings.self, from: Data(#"{"linearTeamKey":"ACME"}"#.utf8))
        #expect(settings.structureTicketsOnDevice && settings.linearTeamKey == "ACME")

        let encoded = try JSONEncoder.pinpoint.encode(PinItem(title: "Old", appName: "Arc"))
        var json = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        for key in ["expectedSourceSegmentIDs", "titleSourceSegmentIDs", "hasExplicitType"] { json[key] = nil }
        let pin = try JSONDecoder.pinpoint.decode(PinItem.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(pin.title == "Old" && pin.expectedSourceSegmentIDs.isEmpty)
        #expect(pin.titleSourceSegmentIDs.isEmpty && !pin.hasExplicitType)
    }
}
