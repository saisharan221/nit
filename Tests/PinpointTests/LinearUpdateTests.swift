import Foundation
import Testing
@testable import PinpointKit

/// A Linear workspace that already holds some issues. Answers for one API key and records what it is told.
private final class FakeLinear: @unchecked Sendable {
    struct Issue {
        var title = "Old title"
        var description: String
        /// Body by comment ID.
        var comments: [String: String] = [:]
    }

    let key = "linear-\(UUID().uuidString)"
    private let lock = NSLock()
    private var stored: [String: Issue]
    private var log: [String] = []
    private let failing: String?

    /// - Parameter failing: The operation that always fails.
    init(_ issues: [String: Issue], failing: String? = nil) {
        stored = issues
        self.failing = failing
        StubbedServer.answer(key) { self.answer($0) }
    }

    /// Mutations and uploads in order, such as `issueUpdate VID-1`.
    var writes: [String] { lock.withLock { log.filter { !$0.hasPrefix("issue ") } } }
    var requestCount: Int { lock.withLock { log.count } }
    var client: LinearClient { LinearClient(urlSession: StubbedServer.session) }
    var apiKey: String { "Bearer \(key)" }

    subscript(_ identifier: String) -> Issue { lock.withLock { stored[identifier]! } }

    private func answer(_ request: StubbedServer.Request) -> (status: Int, json: String) {
        lock.withLock {
            guard request.url.contains("api.linear.app") else {
                log.append("PUT")
                return (200, "")
            }
            let json = try! JSONSerialization.jsonObject(with: request.body) as! [String: Any]
            let query = json["query"] as! String
            let variables = json["variables"] as! [String: Any]
            let input = variables["input"] as? [String: Any] ?? [:]
            let id = variables["id"] as? String ?? input["issueId"] as? String ?? ""
            let operation = ["issueUpdate", "commentUpdate", "commentCreate", "fileUpload", "issue"].first { query.contains("\($0)(") }!
            log.append("\(operation) \(id.replacing("uuid-", with: ""))")
            if operation == failing { return (400, #"{"errors":[{"message":"Linear is down"}]}"#) }
            let identifier = id.replacing("uuid-", with: "")
            switch operation {
            case "issue":
                guard let issue = stored[identifier] else { return (200, #"{"errors":[{"message":"Entity not found"}]}"#) }
                let comments = issue.comments.map { ["id": $0.key, "body": $0.value] }
                return data(["issue": reference(identifier).merging(
                    ["description": issue.description, "comments": ["nodes": comments]] as [String: Any]
                ) { $1 }])
            case "issueUpdate":
                stored[identifier]!.title = input["title"] as! String
                stored[identifier]!.description = input["description"] as! String
                return data(["issueUpdate": ["success": true, "issue": reference(identifier)] as [String: Any]])
            case "commentUpdate":
                let owner = stored.first { $0.value.comments[id] != nil }!.key
                stored[owner]!.comments[id] = (input["body"] as! String)
                return data(["commentUpdate": ["success": true]])
            case "commentCreate":
                stored[identifier]!.comments["new"] = (input["body"] as! String)
                return data(["commentCreate": ["success": true, "comment": ["id": "new"]] as [String: Any]])
            default:
                let name = variables["filename"] as! String
                let file: [String: Any] = [
                    "uploadUrl": "https://storage.example.com/\(name)", "assetUrl": "https://uploads.linear.app/new/\(name)",
                    "headers": [["key": "Authorization", "value": apiKey]],
                ]
                return data(["fileUpload": ["success": true, "uploadFile": file] as [String: Any]])
            }
        }
    }

    private func reference(_ identifier: String) -> [String: Any] {
        ["id": "uuid-\(identifier)", "identifier": identifier, "url": "https://linear.app/x/issue/\(identifier)", "title": "T"]
    }

    private func data(_ value: [String: Any]) -> (status: Int, json: String) {
        (200, String(decoding: try! JSONSerialization.data(withJSONObject: ["data": value]), as: UTF8.self))
    }
}

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [LinearShipEvent] = []
    var all: [LinearShipEvent] { lock.withLock { stored } }
    func append(_ event: LinearShipEvent) { lock.withLock { stored.append(event) } }
}

private let nowhere = URL(filePath: "/nonexistent/pinpoint-session")

private func marker(_ kind: String) -> String { "\n\n<!-- pinpoint-id: pinpoint-\(kind) -->" }

@Suite struct LinearUpdateTests {
    private static let words = ["Alpha", "Bravo", "Charlie"]

    /// Highlights called Alpha, Bravo and so on, with everything they need already hosted, and a story around them.
    private func session(_ issues: [String?]) -> QASession {
        let start = Date(timeIntervalSince1970: 1_798_000_000)
        var session = QASession(
            id: "s", startedAt: start, endedAt: start + 60, title: "Generated name", isAutoGeneratedTitle: true,
            pins: zip(1..., zip(Self.words, issues)).map { index, content in
                PinItem(
                    index: index, createdAt: start + Double(index), title: content.0, note: "\(content.0) is broken.", appName: "Arc",
                    annotatedImagePath: "pins/\(index).png", consoleErrors: ["\(content.0)Error"],
                    linearIssueIdentifier: content.1,
                    uploadedAssetURLs: ["pins/\(index).png": "https://uploads.linear.app/\(index)"]
                )
            },
            transcriptSegments: [TranscriptSegment(offsetSeconds: 1, text: "Spoken story.")], videoPath: "recording.mp4"
        )
        session.summary = "The whole summary."
        session.uploadedVideoURL = "https://uploads.linear.app/recording"
        return session
    }

    @Test func aGroupedIssueIsRewrittenInPlace() async throws {
        let linear = FakeLinear(["VID-1": .init(
            description: "Old" + marker("session-s-original"),
            comments: ["chat": "Looks bad!", "context": "Old\n\n<!-- pinpoint-context: pinpoint-session-s-original -->"]
        )])
        let updated = try await linear.client.updateShippedIssues(
            in: session(["VID-1", "VID-1"]), pinIDs: nil, directory: nowhere, apiKey: linear.apiKey
        )
        #expect(updated.map(\.identifier) == ["VID-1"])
        #expect(linear.writes == ["issueUpdate VID-1", "commentUpdate context"])
        let issue = linear["VID-1"]
        #expect(issue.title == "Generated name")
        for text in ["## Summary\n\nThe whole summary.", "Alpha is broken.", "Bravo is broken.", "linear.app/1)", "linear.app/2)", "app/recording)"] {
            #expect(issue.description.contains(text), "\(text)")
        }
        #expect(issue.description.hasSuffix(marker("session-s-original")) && !issue.description.contains("Old"))
        #expect(issue.comments.count == 2 && issue.comments["chat"] == "Looks bad!")
        let context = try #require(issue.comments["context"])
        #expect(context.contains("Spoken story.") && context.contains("BravoError") && !context.contains("Old"))
        #expect(context.hasSuffix("<!-- pinpoint-context: pinpoint-session-s-original -->"))
    }

    /// Only Linear, or only the stored key, knows that this one issue about one highlight is about the session.
    @Test(arguments: [true, false])
    func aGroupOfOneStaysAGroup(isMarkedInLinear: Bool) async throws {
        let linear = FakeLinear(["VID-3993": .init(description: isMarkedInLinear ? marker("session-s-a") : "Marker removed")])
        var session = session(["VID-3993"])
        if !isMarkedInLinear { session.pins[0].linearSubmissionKey = "pinpoint-session-s-a" }
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: [session.pins[0].id], directory: nowhere, apiKey: linear.apiKey)
        let issue = linear["VID-3993"]
        #expect(issue.title == "Generated name" && issue.description.contains("The whole summary."))
        #expect(issue.description.contains("app/recording)") && issue.description.hasSuffix(marker("session-s-a")))
        #expect(linear.writes == ["issueUpdate VID-3993", "commentCreate VID-3993"])
        #expect(issue.comments["new"]?.contains("Spoken story.") == true)
        #expect(issue.comments["new"]?.hasSuffix("<!-- pinpoint-context: pinpoint-session-s-a -->") == true)
    }

    @Test func separateIssuesEachKeepToTheirHighlight() async throws {
        let linear = FakeLinear(["VID-1": .init(description: marker("pin-s-a")), "VID-2": .init(description: marker("pin-s-b"))])
        let session = session(["VID-1", "VID-2"])
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        for (identifier, own, other) in [("VID-1", "Alpha", "Bravo"), ("VID-2", "Bravo", "Alpha")] {
            let issue = linear[identifier]
            let everything = issue.title + issue.description + issue.comments.values.joined()
            #expect(issue.title == own && everything.contains("\(own)Error"))
            for text in [other, "summary", "Spoken", "recording", "Generated"] { #expect(!everything.contains(text), "\(text)") }
        }
        let count = linear.writes.count
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: [session.pins[1].id], directory: nowhere, apiKey: linear.apiKey)
        #expect(linear.writes.dropFirst(count) == ["issueUpdate VID-2", "commentUpdate new"])
    }

    /// Part of the session never went to Linear, so nothing that may repeat it goes along with the rest.
    @Test(arguments: [["VID-1", nil], ["VID-1", "VID-1", nil]] as [[String?]])
    func whatWasNotShippedStaysPrivate(issues: [String?]) async throws {
        let isGrouped = issues.count > 2
        let linear = FakeLinear(["VID-1": .init(description: marker(isGrouped ? "session-s-a" : "pin-s-a"))])
        var session = session(issues)
        let hidden = Self.words[issues.count - 1]
        session.pins[0].apply(StructuredTicketResult(title: "T", note: "Rewritten knowing \(hidden)."), context: [UUID()])
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        let issue = linear["VID-1"]
        let everything = issue.title + issue.description + issue.comments.values.joined()
        #expect(everything.contains("Alpha is broken."))
        for text in [hidden, "summary", "Spoken", "recording", "Generated"] { #expect(!everything.contains(text), "\(text)") }
    }

    /// Once every highlight is in Linear, a rewrite that knew all of them may go into each issue.
    @Test func aRewriteReachesSeparateIssuesOnceAllAreShipped() async throws {
        let linear = FakeLinear(["VID-1": .init(description: marker("pin-s-a")), "VID-2": .init(description: marker("pin-s-b"))])
        var session = session(["VID-1", "VID-2"])
        session.pins[0].apply(StructuredTicketResult(title: "T", note: "Rewritten."), context: [UUID()])
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        #expect(linear["VID-1"].description.contains("Rewritten."))
    }

    @Test func aWalkthroughWithoutHighlightsIsUpdated() async throws {
        let linear = FakeLinear(["VID-9": .init(description: marker("walkthrough-s"))])
        var session = session([])
        let none = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        #expect(none.isEmpty && linear.requestCount == 0)
        session.walkthroughIssueIdentifier = "VID-9"
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        let issue = linear["VID-9"]
        #expect(issue.title == "Generated name" && issue.description.contains("The whole summary."))
        #expect(issue.description.contains("app/recording)") && issue.description.hasSuffix(marker("walkthrough-s")))
        #expect(linear.writes == ["issueUpdate VID-9", "commentCreate VID-9"])
    }

    @Test(arguments: ["commentUpdate", "commentCreate"])
    func aFailedCommentNeverFailsTheUpdate(operation: String) async throws {
        let comments = operation == "commentUpdate" ? ["c": "<!-- pinpoint-context: pinpoint-pin-s-a -->"] : [:]
        let linear = FakeLinear(["VID-1": .init(description: marker("pin-s-a"), comments: comments)], failing: operation)
        let updated = try await linear.client.updateShippedIssues(
            in: session(["VID-1"]), pinIDs: nil, directory: nowhere, apiKey: linear.apiKey
        )
        #expect(updated.map(\.identifier) == ["VID-1"] && linear["VID-1"].title == "Alpha")
        #expect(linear.writes.count == 2)
    }

    /// What the user removed since doesn't live on in the comment.
    @Test func aCommentWithNothingLeftToSayIsEmptied() async throws {
        let linear = FakeLinear(["VID-1": .init(
            description: marker("pin-s-a"), comments: ["c": "AlphaError\n\n<!-- pinpoint-context: pinpoint-pin-s-a -->"]
        )])
        var session = session(["VID-1"])
        session.pins[0].consoleErrors = []
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        let comment = try #require(linear["VID-1"].comments["c"])
        #expect(!comment.contains("AlphaError") && comment.contains("<!-- pinpoint-context: pinpoint-pin-s-a -->"))
    }

    @Test func anIssueThatIsGoneDoesNotHoldUpTheOthers() async throws {
        let linear = FakeLinear(["VID-2": .init(description: marker("pin-s-b"))])
        await #expect(throws: PinpointError.linearUpdateFailed(["VID-1"], updated: ["VID-2"], reason: "Entity not found")) {
            _ = try await linear.client.updateShippedIssues(
                in: session(["VID-1", "VID-2"]), pinIDs: nil, directory: nowhere, apiKey: linear.apiKey
            )
        }
        #expect(linear["VID-2"].title == "Bravo")
    }

    @Test func onlyWhatIsNotHostedYetIsUploaded() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "pinpoint-update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appending(path: "pins"), withIntermediateDirectories: true)
        for name in ["pins/1.png", "pins/2.png", "recording.mp4"] { try Data([1]).write(to: directory.appending(path: name)) }
        let linear = FakeLinear(["VID-1": .init(description: marker("session-s-a"))])
        var session = session(["VID-1", "VID-1"])
        session.pins[1].uploadedAssetURLs = [:]
        let events = Events()
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: directory, apiKey: linear.apiKey) {
            events.append($0)
        }
        #expect(events.all == [.uploaded(relativePath: "pins/2.png", assetURL: "https://uploads.linear.app/new/2.png")])
        #expect(linear["VID-1"].description.contains("https://uploads.linear.app/new/2.png"))
        #expect(linear["VID-1"].description.contains("https://uploads.linear.app/1)"))
    }
}

// MARK: - Review

private struct Rewriter: TicketPolishing {
    var availability = OnDeviceAvailability.available
    var gate: RenderGate?

    func polish(_ ticket: TicketInput) async throws -> StructuredTicketResult {
        await gate?.pass()
        return StructuredTicketResult(title: "Rewritten title", note: "Rewritten note.")
    }

    func summarizeSessionTitle(for input: SessionTitleInput) async throws -> String? { "Rewritten session" }
}

@MainActor
@Suite(.serialized) struct LinearUpdateReviewTests {
    /// The review of a dictated session on disk whose highlights are in these issues, against the real client.
    private func withReview(
        _ issues: [String?], in linear: FakeLinear, polisher: Rewriter = Rewriter(), cloud: String? = nil, hasKey: Bool = true,
        _ body: @MainActor (SessionReviewModel, SessionController, SessionStore) async throws -> Void
    ) async throws {
        var environment = SessionEnvironment(polisher: polisher)
        environment.linear = linear.client
        environment.cloudSession = StubbedServer.session
        environment.cloudKey = { _ in cloud.map(KeychainRead.found) ?? .missing }
        try await withController(environment) { controller, store, _ in
            if hasKey {
                try KeychainHelper(credentials: CredentialsStore(baseURL: store.baseURL), legacy: FakeKeychain().legacy)
                    .saveKey(linear.apiKey, account: KeychainHelper.linearAccount)
            }
            let id = try await store.createSession().id
            for (offset, issue) in issues.enumerated() {
                let segment = TranscriptSegment(offsetSeconds: Double(offset), text: "Button \(offset + 1) does nothing.")
                try await store.addTranscriptSegment(segment, sessionID: id)
                var pin = dictatedPin(segment.text, from: [segment.id])
                pin.linearIssueIdentifier = issue
                pin.linearIssueURL = issue.map { "https://linear.app/x/issue/\($0)" }
                try await store.addPin(pin, annotatedPNG: nil, croppedPNG: nil, sessionID: id)
            }
            let model = SessionReviewModel(
                session: try await store.finalizeSession(id: id) { MarkdownExporter.renderSession($0, sessionDirectory: $1) },
                directory: store.directory(for: id), totalBytes: 0, groupIssues: false,
                actions: controller.reviewActions(for: id), polisher: polisher
            )
            controller.review.model = model
            if cloud != nil {
                model.writer = CloudTicketSynthesizer(
                    .anthropic, sendsScreenshots: false, readKey: environment.cloudKey!, session: StubbedServer.session
                )
            }
            try await body(model, controller, store)
            model.cancelPolishing()
        }
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<1000 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(100)) }

    private var twoIssues: FakeLinear {
        FakeLinear(["VID-1": .init(description: marker("pin-s-a")), "VID-2": .init(description: marker("pin-s-b"))])
    }

    @Test(arguments: [true, false])
    func rewritingAllUpdatesEveryIssue(usesCloud: Bool) async throws {
        let linear = twoIssues
        let cloud = "sk-ant-\(UUID().uuidString)"
        let highlights = [1, 2].map { ["index": $0, "title": "Rewritten title", "observed": "Rewritten note.", "expectedBehavior": "", "kind": "bug"] as [String: Any] }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: ["sessionTitle": "Button", "summary": "Button does nothing.", "highlights": highlights]), as: UTF8.self)
        let answer = String(decoding: try JSONSerialization.data(withJSONObject: ["type": "message", "content": [["type": "text", "text": text]], "stop_reason": "end_turn"]), as: UTF8.self)
        StubbedServer.answer(cloud) { _ in (200, answer) }
        try await withReview(["VID-1", "VID-2"], in: linear, cloud: usesCloud ? cloud : nil) { model, _, store in
            model.rewriteAll()
            await waitUntil { model.linearNotice != nil }
            #expect(model.linearNotice == "Updated 2 issues in Linear" && model.errorMessage == nil && model.rewriteNotice == nil)
            #expect(!model.isUpdatingLinear && (model.session.summary != nil) == usesCloud)
            for identifier in ["VID-1", "VID-2"] { #expect(linear[identifier].description.contains("Rewritten note.")) }
            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.pins.map(\.note) == ["Rewritten note.", "Rewritten note."])
            // Stale as soon as there is something newer to send.
            model.binding(model.session.pins[0].id, \.note, default: "").wrappedValue = "Mine"
            #expect(model.linearNotice == nil)
        }
    }

    @Test func rewritingOneHighlightUpdatesOnlyItsIssue() async throws {
        let linear = twoIssues
        try await withReview(["VID-1", "VID-2"], in: linear) { model, _, _ in
            model.polish(model.session.pins[1].id)
            await waitUntil { model.linearNotice != nil }
            #expect(model.linearNotice == "Updated VID-2 in Linear")
            #expect(linear["VID-2"].title == "Rewritten title" && linear["VID-1"].title == "Old title")
        }
    }

    @Test(arguments: ["unshipped", "unshipped highlight", "automatic"])
    func nothingElseTouchesLinear(what: String) async throws {
        let linear = twoIssues
        try await withReview(what == "unshipped" ? [nil, nil] : ["VID-1", nil], in: linear) { model, _, _ in
            switch what {
            case "unshipped": model.rewriteAll()
            case "automatic": model.polishSpokenHighlights()
            default: model.polish(model.session.pins[1].id)
            }
            await waitUntil { !model.isRewriting }
            await settle()
            #expect(model.session.pins[1].note == "Rewritten note.")
            #expect(linear.requestCount == 0 && model.linearNotice == nil && model.errorMessage == nil)
        }
    }

    @Test func aFailedUpdateKeepsTheRewrite() async throws {
        let linear = FakeLinear(["VID-3993": .init(description: marker("session-s-a"))], failing: "issueUpdate")
        try await withReview(["VID-3993"], in: linear) { model, _, store in
            model.rewriteAll()
            await waitUntil { model.linearNotice != nil }
            #expect(model.linearNotice == "Rewritten — couldn’t update VID-3993: Linear is down")
            #expect(model.errorMessage == nil && model.session.pins[0].note == "Rewritten note.")
            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.pins[0].note == "Rewritten note.")
            await model.updateInLinear().value
            #expect(model.errorMessage == "Couldn’t update VID-3993: Linear is down" && model.linearNotice == nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment[KeychainHelper.linearAccount] == nil))
    func withoutAKeyTheRewriteStandsAndSaysSo() async throws {
        let linear = twoIssues
        try await withReview(["VID-1"], in: linear, hasKey: false) { model, _, _ in
            model.rewriteAll()
            await waitUntil { model.linearNotice != nil }
            #expect(model.linearNotice == "Rewritten — couldn’t update VID-1: Add a Linear API key in Settings first.")
            #expect(model.errorMessage == nil && linear.requestCount == 0 && model.session.pins[0].note == "Rewritten note.")
        }
    }

    /// Whoever types, leaves or deletes the session while it is being rewritten hasn't seen what would be sent.
    @Test(arguments: ["edit", "leave", "delete"])
    func nothingIsSentOnceTheUserMovedOn(action: String) async throws {
        let linear = twoIssues
        let gate = RenderGate()
        try await withReview(["VID-1", "VID-2"], in: linear, polisher: Rewriter(gate: gate)) { model, controller, _ in
            model.polish(model.session.pins[0].id)
            await gate.waitUntilStarted()
            switch action {
            case "edit": model.binding(model.session.pins[1].id, \.note, default: "").wrappedValue = "Half a sent"
            case "leave": controller.review.model = nil
            default: controller.deleteSession(model.session.id)
            }
            await gate.open()
            await waitUntil { !model.isRewriting }
            await settle()
            #expect(linear.requestCount == 0 && model.linearNotice == nil && !model.isUpdatingLinear)
        }
    }

    /// The footer button: what was typed is saved first, and what is typed after the click stays out.
    @Test func updatingByHandSendsWhatWasOnScreen() async throws {
        let linear = twoIssues
        try await withReview(["VID-1", "VID-2"], in: linear) { model, _, store in
            let ids = model.session.pins.map(\.id)
            #expect(model.canUpdateLinear && !model.canShip && model.updateTitle == "Update in Linear")
            model.binding(ids[1], \.isSelectedForExport, default: true).wrappedValue = false
            #expect(model.updateTitle == "Update VID-1")
            model.binding(ids[0], \.expectedBehavior, default: "").wrappedValue = "It saves."
            #expect(model.hasUnsavedEdits)

            let updating = model.updateInLinear()
            #expect(model.isUpdatingLinear)
            model.binding(ids[0], \.expectedBehavior, default: "").wrappedValue = "Typed later."
            await updating.value
            #expect(model.linearNotice == "Updated VID-1 in Linear" && !model.isUpdatingLinear && model.errorMessage == nil)
            #expect(linear["VID-1"].description.contains("It saves.") && !linear["VID-1"].description.contains("later"))
            #expect(linear["VID-2"].title == "Old title")
            #expect(await model.finishEditing())
            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.pins[0].expectedBehavior == "Typed later.")
        }
    }

    @Test func theFooterShipsBeforeItUpdates() async throws {
        try await withReview(["VID-1", nil], in: twoIssues) { model, _, _ in
            #expect(model.canShip && !model.canUpdateLinear)
            for pin in model.session.pins { model.binding(pin.id, \.isSelectedForExport, default: true).wrappedValue = false }
            #expect(!model.canShip && !model.canUpdateLinear)
        }
    }
}
