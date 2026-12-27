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
            let pin = SessionController.makePin(
                from: PinDraft(note: text, rawVoiceTranscript: text), createdAt: Date(), appName: "Arc",
                windowTitle: nil, url: nil, reproSteps: []
            )
            try await store.addPin(pin, annotatedPNG: nil, croppedPNG: nil, sessionID: id)
            try await store.linkNarration([pin.id: [segment.id]], sessionID: id)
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
                title: "Login fails with sk-title12345678", observed: "It shows sk-note12345678.",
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
            Draft(title: "Export", observed: "Nothing happens.", expectedBehavior: "Downloads a CSV", kind: "nonsense")
        }
        let result = try await stated.polish(TicketInput(note: "Export does nothing. It should download a CSV."))
        #expect(result.expectedBehavior == "Downloads a CSV" && result.type == nil)

        let code = structurer { _ in Draft(title: "Save fails", observed: "Error 503.", expectedBehavior: "", kind: "bug") }
        await #expect(throws: (any Error).self) { try await code.polish(TicketInput(note: "Save shows an error")) }
        #expect(try await code.polish(TicketInput(note: "Save shows a 503")).note == "Error 503.")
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
            shipped.pins[0].linearIssueIdentifier = "VID-1"
            shipped.pins[0].linearIssueURL = "https://linear.app/x/issue/VID-1"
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
                #expect(pin.isAutoGeneratedTitle && pin.linearIssueIdentifier == "VID-1" && pin.linearIssueURL != nil)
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

    @Test func settingsAndHighlightsFromBeforeStillLoad() throws {
        let settings = try JSONDecoder().decode(PinpointSettings.self, from: Data(#"{"linearTeamKey":"VID"}"#.utf8))
        #expect(settings.structureTicketsOnDevice && settings.linearTeamKey == "VID")

        let encoded = try JSONEncoder.pinpoint.encode(PinItem(title: "Old", appName: "Arc"))
        var json = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        json["expectedSourceSegmentIDs"] = nil
        let pin = try JSONDecoder.pinpoint.decode(PinItem.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(pin.title == "Old" && pin.expectedSourceSegmentIDs.isEmpty)
    }
}
