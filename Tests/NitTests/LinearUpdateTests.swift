import Foundation
import Testing
@testable import NitKit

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
    private var asked: [String] = []
    private let failing: String?
    private var held: DispatchSemaphore?

    /// - Parameter failing: The operation that always fails.
    init(_ issues: [String: Issue], failing: String? = nil) {
        stored = issues
        self.failing = failing
        StubbedServer.answer(key) { request in
            let answer = self.answer(request)
            if let held = self.lock.withLock({ self.held }) { _ = held.wait(timeout: .now() + 10) }
            return answer
        }
    }

    /// Keeps every answer back until `release`.
    func hold() { lock.withLock { held = DispatchSemaphore(value: 0) } }

    func release() {
        lock.withLock {
            held?.signal()
            held = nil
        }
    }

    /// Makes the markers of session `s` those of the session with this ID.
    func adopt(_ id: String) {
        lock.withLock {
            for identifier in stored.keys { stored[identifier]!.description.replace("-s-", with: "-\(id)-") }
        }
    }

    /// Mutations and uploads in order, such as `issueUpdate ACME-1`.
    var writes: [String] { lock.withLock { log.filter { !$0.hasPrefix("issue ") && !$0.hasPrefix("teams") } } }
    /// Which issues were asked for, by the ID they were asked for with.
    var lookups: [String] { lock.withLock { asked } }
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
            let operation = ["issueUpdate", "issueCreate", "commentUpdate", "commentCreate", "fileUpload", "teams", "issue"].first { query.contains("\($0)(") }!
            log.append("\(operation) \(id.replacing("uuid-", with: ""))")
            if operation == failing { return (400, #"{"errors":[{"message":"Linear is down"}]}"#) }
            let identifier = id.replacing("uuid-", with: "")
            switch operation {
            case "teams":
                return data(["teams": ["nodes": [["id": "t", "key": "ACME", "name": "V"]]]])
            case "issueCreate":
                let created = "ACME-\(stored.count + 1)"
                stored[created] = Issue(title: input["title"] as! String, description: input["description"] as! String)
                return data(["issueCreate": ["success": true, "issue": reference(created)] as [String: Any]])
            case "issue":
                asked.append(id)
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
    var uploads: [String] { all.compactMap { if case .uploaded(let path, _) = $0 { path } else { nil } } }
    func append(_ event: LinearShipEvent) { lock.withLock { stored.append(event) } }
}

private let nowhere = URL(filePath: "/nonexistent/renn-session")

private func marker(_ kind: String) -> String { "\n\n_Tracked by Renn · `renn-\(kind)`_" }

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
        let linear = FakeLinear(["ACME-1": .init(
            description: "Old\n\n## Recording\n\nOld" + marker("session-s-original"),
            comments: ["chat": "Looks bad!", "context": "Old\n\n_Renn context · `renn-session-s-original`_"]
        )])
        let updated = try await linear.client.updateShippedIssues(
            in: session(["ACME-1", "ACME-1"]), pinIDs: nil, directory: nowhere, apiKey: linear.apiKey
        )
        #expect(updated.map(\.identifier) == ["ACME-1"])
        #expect(linear.writes == ["issueUpdate ACME-1", "commentUpdate context"])
        let issue = linear["ACME-1"]
        #expect(issue.title == "Generated name")
        for text in ["## Summary\n\nThe whole summary.", "Alpha is broken.", "Bravo is broken.", "linear.app/1)", "linear.app/2)", "app/recording)"] {
            #expect(issue.description.contains(text), "\(text)")
        }
        #expect(issue.description.hasSuffix(marker("session-s-original")) && !issue.description.contains("Old"))
        #expect(issue.comments.count == 2 && issue.comments["chat"] == "Looks bad!")
        let context = try #require(issue.comments["context"])
        #expect(context.contains("Spoken story.") && context.contains("BravoError") && !context.contains("Old"))
        #expect(context.hasSuffix("_Renn context · `renn-session-s-original`_"))
    }

    /// Whether this one issue about one highlight is about the session is stored or, for an older one, seen in Linear.
    @Test(arguments: ["stored", "## Recording\n\nOld", "https://uploads.linear.app/recording", "comment"])
    func aGroupOfOneStaysAGroup(evidence: String) async throws {
        let isInComment = evidence == "comment"
        let linear = FakeLinear(["ACME-3993": .init(
            description: (evidence == "stored" || isInComment ? "" : evidence) + marker("session-s-a"),
            comments: isInComment ? ["new": "### Walkthrough Timeline\n\n_Renn context · `renn-session-s-a`_"] : [:]
        )])
        var session = session(["ACME-3993"])
        if evidence == "stored" { session.pins[0].linearIncludesWalkthrough = true }
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: [session.pins[0].id], directory: nowhere, apiKey: linear.apiKey)
        let issue = linear["ACME-3993"]
        #expect(issue.title == "Generated name" && issue.description.contains("The whole summary."))
        #expect(issue.description.contains("app/recording)") && issue.description.hasSuffix(marker("session-s-a")))
        #expect(linear.writes == ["issueUpdate ACME-3993", isInComment ? "commentUpdate new" : "commentCreate ACME-3993"])
        #expect(issue.comments["new"]?.contains("Spoken story.") == true)
        #expect(issue.comments["new"]?.hasSuffix("_Renn context · `renn-session-s-a`_") == true)
    }

    @Test func separateIssuesEachKeepToTheirHighlight() async throws {
        let linear = FakeLinear(["ACME-1": .init(description: marker("pin-s-a")), "ACME-2": .init(description: marker("pin-s-b"))])
        let session = session(["ACME-1", "ACME-2"])
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        for (identifier, own, other) in [("ACME-1", "Alpha", "Bravo"), ("ACME-2", "Bravo", "Alpha")] {
            let issue = linear[identifier]
            let everything = issue.title + issue.description + issue.comments.values.joined()
            #expect(issue.title == own && everything.contains("\(own)Error"))
            for text in [other, "summary", "Spoken", "recording", "Generated"] { #expect(!everything.contains(text), "\(text)") }
        }
        let count = linear.writes.count
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: [session.pins[1].id], directory: nowhere, apiKey: linear.apiKey)
        #expect(linear.writes.dropFirst(count) == ["issueUpdate ACME-2", "commentUpdate new"])
    }

    /// Part of the session never went to Linear, so nothing that may repeat it goes along with the rest.
    @Test(arguments: [["ACME-1", nil], ["ACME-1", "ACME-1", nil]] as [[String?]])
    func whatWasNotShippedStaysPrivate(issues: [String?]) async throws {
        let isGrouped = issues.count > 2
        let linear = FakeLinear(["ACME-1": .init(description: marker(isGrouped ? "session-s-a" : "pin-s-a"))])
        var session = session(issues)
        let hidden = Self.words[issues.count - 1]
        session.pins[0].apply(StructuredTicketResult(title: "T", note: "Rewritten knowing \(hidden)."), context: [UUID()])
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        let issue = linear["ACME-1"]
        let everything = issue.title + issue.description + issue.comments.values.joined()
        #expect(everything.contains("Alpha is broken."))
        for text in [hidden, "summary", "Spoken", "recording", "Generated"] { #expect(!everything.contains(text), "\(text)") }
    }

    /// Once every highlight is in Linear, a rewrite that knew all of them may go into each issue.
    @Test func aRewriteReachesSeparateIssuesOnceAllAreShipped() async throws {
        let linear = FakeLinear(["ACME-1": .init(description: marker("pin-s-a")), "ACME-2": .init(description: marker("pin-s-b"))])
        var session = session(["ACME-1", "ACME-2"])
        session.pins[0].apply(StructuredTicketResult(title: "T", note: "Rewritten."), context: [UUID()])
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        #expect(linear["ACME-1"].description.contains("Rewritten."))
    }

    @Test func aWalkthroughWithoutHighlightsIsUpdated() async throws {
        let linear = FakeLinear(["ACME-9": .init(description: marker("walkthrough-s"))])
        var session = session([])
        let none = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        #expect(none.isEmpty && linear.requestCount == 0)
        session.walkthroughIssueIdentifier = "ACME-9"
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        let issue = linear["ACME-9"]
        #expect(issue.title == "Generated name" && issue.description.contains("The whole summary."))
        #expect(issue.description.contains("app/recording)") && issue.description.hasSuffix(marker("walkthrough-s")))
        #expect(linear.writes == ["issueUpdate ACME-9", "commentCreate ACME-9"])
    }

    /// #3: what was removed may still be in the comment, so nobody is told that all is well.
    @Test(arguments: ["commentUpdate", "commentCreate"])
    func aFailedCommentIsReported(operation: String) async throws {
        let comments = operation == "commentUpdate" ? ["c": "_Renn context · `renn-pin-s-a`_"] : [:]
        let linear = FakeLinear(["ACME-1": .init(description: marker("pin-s-a"), comments: comments)], failing: operation)
        let error = await #expect(throws: NitError.self) {
            _ = try await linear.client.updateShippedIssues(
                in: session(["ACME-1"]), pinIDs: nil, directory: nowhere, apiKey: linear.apiKey
            )
        }
        #expect(error == .linearCommentsOutdated(["ACME-1"], updated: ["ACME-1"], reason: "Linear is down"))
        #expect(error?.errorDescription == "Updated ACME-1, but couldn’t update its context comment: Linear is down")
        #expect(linear["ACME-1"].title == "Alpha" && linear.writes.count == 2)
    }

    /// #3: next to an issue that failed altogether, both are named.
    @Test func aFailedCommentIsReportedAlongAFailedIssue() async throws {
        let linear = FakeLinear(["ACME-2": .init(description: marker("pin-s-b"))], failing: "commentCreate")
        let error = await #expect(throws: NitError.self) {
            _ = try await linear.client.updateShippedIssues(
                in: session(["ACME-1", "ACME-2"]), pinIDs: nil, directory: nowhere, apiKey: linear.apiKey
            )
        }
        let message = try #require(error?.errorDescription)
        #expect(message.contains("Couldn’t update ACME-1: Entity not found"))
        #expect(message.contains("Couldn’t update the context comment of ACME-2: Linear is down"))
    }

    /// What the user removed since doesn't live on in the comment.
    @Test func aCommentWithNothingLeftToSayIsEmptied() async throws {
        let linear = FakeLinear(["ACME-1": .init(
            description: marker("pin-s-a"), comments: ["c": "AlphaError\n\n_Renn context · `renn-pin-s-a`_"]
        )])
        var session = session(["ACME-1"])
        session.pins[0].consoleErrors = []
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        let comment = try #require(linear["ACME-1"].comments["c"])
        #expect(!comment.contains("AlphaError") && comment.contains("_Renn context · `renn-pin-s-a`_"))
    }

    @Test func anIssueThatIsGoneDoesNotHoldUpTheOthers() async throws {
        let linear = FakeLinear(["ACME-2": .init(description: marker("pin-s-b"))])
        await #expect(throws: NitError.linearUpdateFailed(["ACME-1"], updated: ["ACME-2"], reason: "Entity not found")) {
            _ = try await linear.client.updateShippedIssues(
                in: session(["ACME-1", "ACME-2"]), pinIDs: nil, directory: nowhere, apiKey: linear.apiKey
            )
        }
        #expect(linear["ACME-2"].title == "Bravo")
    }

    @Test func onlyWhatIsNotHostedYetIsUploaded() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "nit-update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appending(path: "pins"), withIntermediateDirectories: true)
        for name in ["pins/1.png", "pins/2.png", "recording.mp4"] { try Data([1]).write(to: directory.appending(path: name)) }
        let linear = FakeLinear(["ACME-1": .init(description: marker("session-s-a"))])
        var session = session(["ACME-1", "ACME-1"])
        session.pins[1].uploadedAssetURLs = [:]
        let events = Events()
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: directory, apiKey: linear.apiKey) {
            events.append($0)
        }
        #expect(events.uploads == ["pins/2.png"])
        #expect(linear["ACME-1"].description.contains("https://uploads.linear.app/new/2.png"))
        #expect(linear["ACME-1"].description.contains("https://uploads.linear.app/1)"))
    }

    // MARK: Unchecked highlights

    /// #1: whoever unchecks a highlight takes it out of an issue it shares, and its files are never uploaded.
    @Test(arguments: [true, false])
    func anUncheckedHighlightLeavesASharedIssue(updatesAll: Bool) async throws {
        try await withFiles(["pins/1.png", "pins/2.png", "pins/2-crop.png"]) { directory in
            let linear = FakeLinear(["ACME-1": .init(
                description: "## Recording\n\nBravo" + marker("session-s-a"),
                comments: ["c": "Bravo\n\n_Renn context · `renn-session-s-a`_"]
            )])
            var session = session(["ACME-1", "ACME-1"])
            for index in 0...1 { session.pins[index].uploadedAssetURLs = [:] }
            session.pins[1].croppedImagePath = "pins/2-crop.png"
            session.pins[1].rawVoiceTranscript = "Um, Bravo is so broken."
            session.pins[1].isSelectedForExport = false
            session.pins[0].apply(StructuredTicketResult(title: "T", note: "Rewritten knowing Bravo."), context: [UUID()])
            let events = Events()
            _ = try await linear.client.updateShippedIssues(
                in: session, pinIDs: updatesAll ? nil : [session.pins[0].id], directory: directory, apiKey: linear.apiKey
            ) { events.append($0) }
            #expect(events.uploads == ["pins/1.png"])
            #expect(linear.writes == ["fileUpload ", "PUT", "issueUpdate ACME-1", "commentUpdate c"])
            let issue = linear["ACME-1"]
            let everything = issue.title + issue.description + issue.comments.values.joined()
            #expect(everything.contains("Alpha is broken.") && everything.contains("AlphaError"))
            for text in ["Bravo", "2.png", "2-crop", "linear.app/2", "summary", "Spoken", "app/recording"] {
                #expect(!everything.contains(text), "\(text)")
            }
        }
    }

    /// #1
    @Test func updatingEverythingSkipsTheIssuesOfUncheckedHighlights() async throws {
        let linear = FakeLinear(["ACME-1": .init(description: marker("pin-s-a")), "ACME-2": .init(description: marker("pin-s-b"))])
        var session = session(["ACME-1", "ACME-2"])
        session.pins[1].isSelectedForExport = false
        let updated = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        #expect(updated.map(\.identifier) == ["ACME-1"] && linear.lookups == ["ACME-1"])
        #expect(linear["ACME-2"].title == "Old title")
        let asked = try await linear.client.updateShippedIssues(
            in: session, pinIDs: [session.pins[1].id], directory: nowhere, apiKey: linear.apiKey
        )
        #expect(asked.isEmpty && linear.lookups == ["ACME-1"])
    }

    /// #1
    @Test func withEverythingUncheckedNothingIsUpdated() async throws {
        let linear = FakeLinear(["ACME-1": .init(description: marker("session-s-a")), "ACME-9": .init(description: marker("walkthrough-s"))])
        var session = session(["ACME-1", "ACME-1"])
        session.walkthroughIssueIdentifier = "ACME-9"
        for index in 0...1 { session.pins[index].isSelectedForExport = false }
        for pinIDs in [nil, session.pins.map(\.id)] {
            let updated = try await linear.client.updateShippedIssues(in: session, pinIDs: pinIDs, directory: nowhere, apiKey: linear.apiKey)
            #expect(updated.isEmpty)
        }
        #expect(linear.requestCount == 0)
    }

    // MARK: Partial issues

    /// #2: shipped without Bravo, Alpha's issue never tells the whole story, even once Bravo is deleted. An older
    /// version didn't note that, so then it shows in what is in Linear.
    @Test(arguments: [true, false])
    func aPartialIssueStaysPartialAfterADeletion(isLegacy: Bool) async throws {
        let linear = FakeLinear([:])
        var session = session([nil, nil])
        session.pins[1].isSelectedForExport = false
        let events = Events()
        _ = try await linear.client.shipSession(
            LinearClient.unshipped(session, pinIDs: [session.pins[0].id]), directory: nowhere, apiKey: linear.apiKey,
            teamKey: "ACME", grouped: true
        ) { events.append($0) }
        events.all.forEach { session.record($0) }
        #expect(session.pins[0].linearIncludesWalkthrough == false && session.pins[0].linearIssueID == "uuid-ACME-1")
        if isLegacy { (session.pins[0].linearIncludesWalkthrough, session.pins[0].linearIssueID) = (nil, nil) }

        session.pins.remove(at: 1)
        let updates = Events()
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey) {
            updates.append($0)
        }
        let issue = linear["ACME-1"]
        let everything = issue.title + issue.description + issue.comments.values.joined()
        #expect(everything.contains("Alpha is broken."))
        for text in ["summary", "Spoken", "recording", "Generated", "Timeline"] { #expect(!everything.contains(text), "\(text)") }
        // An older one is noted now, so later updates don't depend on what is in Linear.
        updates.all.forEach { session.record($0) }
        #expect(session.pins[0].linearIncludesWalkthrough == false && session.pins[0].linearIssueID == "uuid-ACME-1")
        #expect(updates.all.isEmpty == !isLegacy)
    }

    /// #2: an issue shipped with the story keeps it, also after an update that had to leave it out.
    @Test func anIssueShippedWithTheStoryGetsItBack() async throws {
        let linear = FakeLinear([:])
        var session = session([nil, nil])
        let events = Events()
        _ = try await linear.client.shipSession(session, directory: nowhere, apiKey: linear.apiKey, teamKey: "ACME", grouped: true) {
            events.append($0)
        }
        events.all.forEach { session.record($0) }
        #expect(session.pins.allSatisfy { $0.linearIncludesWalkthrough == true })
        for isChecked in [false, true] {
            session.pins[1].isSelectedForExport = isChecked
            _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
            #expect(linear["ACME-1"].description.contains("app/recording)") == isChecked)
            #expect(linear["ACME-1"].comments["new"]?.contains("Spoken story.") == isChecked)
        }
    }

    // MARK: Identity

    /// Issues carry the footer with its italics as sent or as Linear returns them, the same from when Renn was called
    /// Nit or Pinpoint, or HTML comments from before that. An old key stays, since it is what the session has saved.
    @Test(arguments: [
        ("<!-- pinpoint-id: KEY -->", "<!-- pinpoint-context: KEY -->", "pinpoint"),
        ("_Tracked by Pinpoint · `KEY`_", "_Pinpoint context · `KEY`_", "pinpoint"),
        ("*Tracked by Pinpoint ·* `KEY`", "*Pinpoint context ·* `KEY`", "pinpoint"),
        ("_Tracked by Nit · `KEY`_", "_Nit context · `KEY`_", "pinpoint"),
        ("_Tracked by Nit · `KEY`_", "_Nit context · `KEY`_", "nit"),
        ("*Tracked by Nit ·* `KEY`", "*Nit context ·* `KEY`", "nit"),
        ("_Tracked by Renn · `KEY`_", "_Renn context · `KEY`_", "nit"),
        ("_Tracked by Renn · `KEY`_", "_Renn context · `KEY`_", "renn"),
        ("*Tracked by Renn ·* `KEY`", "*Renn context ·* `KEY`", "renn"),
    ])
    func everyFormOfTheMarkersIsRecognizedAndBecomesTheFooter(id: String, context: String, product: String) async throws {
        let key = "\(product)-session-s-a"
        let other = "Theirs\n\n" + context.replacing("KEY", with: key + "b")
        let linear = FakeLinear(["ACME-3993": .init(
            description: "Old\n\n" + id.replacing("KEY", with: key),
            comments: ["context": "Old\n\n" + context.replacing("KEY", with: key), "other": other]
        )])
        var session = session(["ACME-3993"])
        session.pins[0].linearSubmissionKey = key
        _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        #expect(linear.writes == ["issueUpdate ACME-3993", "commentUpdate context"])
        let issue = linear["ACME-3993"]
        #expect(issue.description.hasSuffix("\n\n_Tracked by Renn · `\(key)`_"))
        #expect(issue.comments["context"]?.hasSuffix("\n\n_Renn context · `\(key)`_") == true)
        #expect(!issue.description.contains("<!--") && issue.comments["context"]?.contains("<!--") == false)
        #expect(issue.comments["other"] == other)
    }

    /// The query must let the comments of every version through.
    @Test func markersAreFoundByTheirKey() {
        for prefix in ["renn-session-", "renn-pin-", "renn-walkthrough-", "nit-session-", "nit-pin-", "nit-walkthrough-", "pinpoint-"] {
            #expect(LinearClient.issueForUpdateQuery.contains(#"{ body: { contains: "\#(prefix)" } }"#))
        }
        #expect(LinearClient.issueLookupQuery.contains("description: { contains: $key }"))
        #expect(LinearClient.issueLookupQuery.contains("body: { contains: $key }"))
    }

    /// #4: the same identifier in another workspace, or of another session, is somebody else's issue.
    @Test(arguments: [
        "Their issue", "Theirs" + marker("session-other-a"), "Theirs" + marker("pin-s2-a"), "Theirs" + marker("walkthrough-s"),
        marker("session-s-a") + marker("session-other-a"),
    ])
    func anIssueThatIsNotOursIsNeverTouched(description: String) async throws {
        let linear = FakeLinear(["ACME-3993": .init(description: description, comments: ["c": "_Renn context · `renn-session-s-a`_"])])
        let error = await #expect(throws: NitError.self) {
            _ = try await linear.client.updateShippedIssues(
                in: session(["ACME-3993"]), pinIDs: nil, directory: nowhere, apiKey: linear.apiKey
            )
        }
        #expect(error?.errorDescription?.contains("ACME-3993 doesn’t carry this session’s Renn marker") == true)
        #expect(linear.writes.isEmpty && linear["ACME-3993"].description == description)
    }

    /// #4: nor is an issue of this very session that was filed for other highlights.
    @Test func anIssueOfOtherHighlightsIsNeverTouched() async throws {
        let linear = FakeLinear(["ACME-1": .init(description: marker("pin-s-b"))])
        var session = session(["ACME-1"])
        session.pins[0].linearSubmissionKey = "renn-pin-s-a"
        await #expect(throws: NitError.self) {
            _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        }
        #expect(linear.writes.isEmpty)
    }

    /// #4
    @Test func onlyTheCommentOfThisIssueIsRewritten() async throws {
        let other = "Theirs\n\n_Renn context · `renn-pin-s-b`_"
        let linear = FakeLinear(["ACME-1": .init(description: marker("pin-s-a"), comments: ["other": other])])
        _ = try await linear.client.updateShippedIssues(in: session(["ACME-1"]), pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        #expect(linear.writes == ["issueUpdate ACME-1", "commentCreate ACME-1"] && linear["ACME-1"].comments["other"] == other)
    }

    /// #4: Linear's own ID finds the issue; older sessions only have the identifier until their first update.
    @Test func theIssueIsFoundByItsOwnID() async throws {
        let linear = FakeLinear(["ACME-1": .init(description: marker("pin-s-a")), "ACME-9": .init(description: marker("walkthrough-s"))])
        var highlights = session(["ACME-1"])
        var walkthrough = session([])
        walkthrough.walkthroughIssueIdentifier = "ACME-9"
        for _ in 0...1 {
            for index in 0...1 {
                let events = Events()
                _ = try await linear.client.updateShippedIssues(
                    in: index == 0 ? highlights : walkthrough, pinIDs: nil, directory: nowhere, apiKey: linear.apiKey
                ) { events.append($0) }
                for event in events.all { if index == 0 { highlights.record(event) } else { walkthrough.record(event) } }
            }
        }
        #expect(linear.lookups == ["ACME-1", "ACME-9", "uuid-ACME-1", "uuid-ACME-9"])
    }

    /// #2, #4
    @Test func whatIsKnownAboutAnIssueIsSavedAndOlderSessionsStillLoad() throws {
        var session = session(["ACME-1"])
        let old = String(decoding: try JSONEncoder.nit.encode(session), as: UTF8.self)
        #expect(!old.contains("linearIssueID") && !old.contains("linearIncludesWalkthrough") && !old.contains("walkthroughLinearIssueID"))
        #expect(try JSONDecoder.nit.decode(QASession.self, from: Data(old.utf8)).pins[0].linearIncludesWalkthrough == nil)
        session.pins[0].linearIssueID = "i"
        session.pins[0].linearIncludesWalkthrough = false
        session.walkthroughLinearIssueID = "w"
        let loaded = try JSONDecoder.nit.decode(QASession.self, from: JSONEncoder.nit.encode(session))
        #expect(loaded.pins[0].linearIssueID == "i" && loaded.pins[0].linearIncludesWalkthrough == false)
        #expect(loaded.walkthroughLinearIssueID == "w")
    }

    // MARK: Comments and files

    /// #8
    @Test(arguments: [true, false])
    func everyDuplicateOfTheCommentIsRewritten(fails: Bool) async throws {
        let old = "AlphaSecret\n\n_Renn context · `renn-pin-s-a`_"
        let linear = FakeLinear(
            ["ACME-1": .init(description: marker("pin-s-a"), comments: ["one": old, "two": old])], failing: fails ? "commentUpdate" : nil
        )
        let update = {
            try await linear.client.updateShippedIssues(in: session(["ACME-1"]), pinIDs: nil, directory: nowhere, apiKey: linear.apiKey)
        }
        if fails {
            await #expect(throws: NitError.linearCommentsOutdated(["ACME-1"], updated: ["ACME-1"], reason: "Linear is down")) {
                _ = try await update()
            }
        } else {
            _ = try await update()
            #expect(linear["ACME-1"].comments.values.allSatisfy { !$0.contains("AlphaSecret") && $0.contains("AlphaError") })
        }
        #expect(Set(linear.writes) == ["issueUpdate ACME-1", "commentUpdate one", "commentUpdate two"])
    }

    /// #9: once per file, whether one issue shows it twice or several issues share it.
    @Test func aSharedFileIsUploadedOnce() async throws {
        try await withFiles(["pins/1.png"]) { directory in
            let linear = FakeLinear(["ACME-1": .init(description: marker("pin-s-a")), "ACME-2": .init(description: marker("pin-s-b"))])
            var session = session(["ACME-1", "ACME-2"])
            for index in 0...1 {
                session.pins[index].uploadedAssetURLs = [:]
                session.pins[index].annotatedImagePath = "pins/1.png"
                session.pins[index].croppedImagePath = "pins/1.png"
            }
            let events = Events()
            _ = try await linear.client.updateShippedIssues(in: session, pinIDs: nil, directory: directory, apiKey: linear.apiKey) {
                events.append($0)
            }
            #expect(events.uploads == ["pins/1.png"] && linear.writes.count { $0 == "PUT" } == 1)
            for identifier in ["ACME-1", "ACME-2"] { #expect(linear[identifier].description.contains("linear.app/new/1.png")) }
        }
    }

    private func withFiles(_ names: [String], _ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "nit-update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appending(path: "pins"), withIntermediateDirectories: true)
        for name in names { try Data([1]).write(to: directory.appending(path: name)) }
        try await body(directory)
    }
}

// MARK: - Review

private struct Rewriter: TicketPolishing {
    var availability = OnDeviceAvailability.available
    var gate: RenderGate?
    var titleGate: RenderGate?
    /// Highlights that say this can't be rewritten.
    var failing: String?

    func polish(_ ticket: TicketInput) async throws -> StructuredTicketResult {
        await gate?.pass()
        if let failing, "\(ticket)".contains(failing) { throw NitError.writingFailed("No") }
        return StructuredTicketResult(title: "Rewritten title", note: "Rewritten note.")
    }

    func summarizeSessionTitle(for input: SessionTitleInput) async throws -> String? {
        await titleGate?.pass()
        return "Rewritten session"
    }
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
            linear.adopt(id)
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
        FakeLinear(["ACME-1": .init(description: marker("pin-s-a")), "ACME-2": .init(description: marker("pin-s-b"))])
    }

    @Test(arguments: [true, false])
    func rewritingAllUpdatesEveryIssue(usesCloud: Bool) async throws {
        let linear = twoIssues
        let cloud = "sk-ant-\(UUID().uuidString)"
        let highlights = [1, 2].map { ["index": $0, "title": "Rewritten title", "observed": "Rewritten note.", "expectedBehavior": "", "kind": "bug"] as [String: Any] }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: ["sessionTitle": "Button", "summary": "Button does nothing.", "highlights": highlights]), as: UTF8.self)
        let answer = String(decoding: try JSONSerialization.data(withJSONObject: ["type": "message", "content": [["type": "text", "text": text]], "stop_reason": "end_turn"]), as: UTF8.self)
        StubbedServer.answer(cloud) { _ in (200, answer) }
        try await withReview(["ACME-1", "ACME-2"], in: linear, cloud: usesCloud ? cloud : nil) { model, _, store in
            model.rewriteAll()
            await waitUntil { model.linearNotice != nil }
            #expect(model.linearNotice == "Updated 2 issues in Linear" && model.errorMessage == nil && model.rewriteNotice == nil)
            #expect(!model.isUpdatingLinear && (model.session.summary != nil) == usesCloud)
            for identifier in ["ACME-1", "ACME-2"] { #expect(linear[identifier].description.contains("Rewritten note.")) }
            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.pins.map(\.note) == ["Rewritten note.", "Rewritten note."])
            // Stale as soon as there is something newer to send.
            model.binding(model.session.pins[0].id, \.note, default: "").wrappedValue = "Mine"
            #expect(model.linearNotice == nil)
        }
    }

    @Test func rewritingOneHighlightUpdatesOnlyItsIssue() async throws {
        let linear = twoIssues
        try await withReview(["ACME-1", "ACME-2"], in: linear) { model, _, _ in
            model.polish(model.session.pins[1].id)
            await waitUntil { model.linearNotice != nil }
            #expect(model.linearNotice == "Updated ACME-2 in Linear")
            #expect(linear["ACME-2"].title == "Rewritten title" && linear["ACME-1"].title == "Old title")
        }
    }

    @Test(arguments: ["unshipped", "unshipped highlight", "automatic"])
    func nothingElseTouchesLinear(what: String) async throws {
        let linear = twoIssues
        try await withReview(what == "unshipped" ? [nil, nil] : ["ACME-1", nil], in: linear) { model, _, _ in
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
        let linear = FakeLinear(["ACME-3993": .init(description: marker("session-s-a"))], failing: "issueUpdate")
        try await withReview(["ACME-3993"], in: linear) { model, _, store in
            model.rewriteAll()
            await waitUntil { model.linearNotice != nil }
            #expect(model.linearNotice == "Rewritten — couldn’t update ACME-3993: Linear is down")
            #expect(model.errorMessage == nil && model.session.pins[0].note == "Rewritten note.")
            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.pins[0].note == "Rewritten note.")
            await model.updateInLinear().value
            #expect(model.errorMessage == "Couldn’t update ACME-3993: Linear is down" && model.linearNotice == nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment[KeychainHelper.linearAccount] == nil))
    func withoutAKeyTheRewriteStandsAndSaysSo() async throws {
        let linear = twoIssues
        try await withReview(["ACME-1"], in: linear, hasKey: false) { model, _, _ in
            model.rewriteAll()
            await waitUntil { model.linearNotice != nil }
            #expect(model.linearNotice == "Rewritten — couldn’t update ACME-1: Add a Linear API key in Settings first.")
            #expect(model.errorMessage == nil && linear.requestCount == 0 && model.session.pins[0].note == "Rewritten note.")
        }
    }

    /// Whoever types, leaves or deletes the session while it is being rewritten hasn't seen what would be sent.
    @Test(arguments: ["edit", "leave", "delete"])
    func nothingIsSentOnceTheUserMovedOn(action: String) async throws {
        let linear = twoIssues
        let gate = RenderGate()
        try await withReview(["ACME-1", "ACME-2"], in: linear, polisher: Rewriter(gate: gate)) { model, controller, _ in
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

    /// #5: neither the update under way nor the one waiting for it writes anything any more.
    @Test(arguments: ["edit", "highlight", "leave", "delete"])
    func anUpdateUnderWayStopsOnceTheUserMovedOn(action: String) async throws {
        let linear = twoIssues
        try await withReview(["ACME-1", "ACME-2"], in: linear) { model, controller, _ in
            linear.hold()
            model.polish(model.session.pins[0].id)
            await waitUntil { linear.requestCount == 1 }
            #expect(linear.lookups == ["ACME-1"] && model.isUpdatingLinear)
            model.polish(model.session.pins[1].id)
            await waitUntil { !model.isRewriting }
            switch action {
            case "edit": model.binding(model.session.pins[1].id, \.note, default: "").wrappedValue = "Half a sent"
            case "highlight": model.delete(model.session.pins[1].id)
            case "leave": controller.review.model = nil
            default: controller.deleteSession(model.session.id)
            }
            linear.release()
            await waitUntil { !model.isUpdatingLinear }
            await settle()
            #expect(linear.writes.isEmpty && linear.requestCount == 1)
            #expect(model.linearNotice == nil && model.errorMessage == nil && !model.isUpdatingLinear)
        }
    }

    /// #6: a new title alone, or half of a shared issue, isn't what the user asked to have in Linear.
    @Test(arguments: [
        (["ACME-1", "ACME-2"], "Button", []), (["ACME-1", "ACME-1"], "Button 2", []), (["ACME-1", "ACME-2"], "Button 2", ["ACME-1"]),
    ] as [([String?], String, [String])])
    func onlyHighlightsThatWereRewrittenAreSent(issues: [String?], failing: String, updated: [String]) async throws {
        let linear = twoIssues
        try await withReview(issues, in: linear, polisher: Rewriter(failing: failing)) { model, _, _ in
            model.rewriteAll()
            await waitUntil { !model.isRewriting && model.session.title == "Rewritten session" }
            if !updated.isEmpty { await waitUntil { model.linearNotice != nil } }
            await settle()
            #expect(model.session.title == "Rewritten session" && model.session.pins[1].note != "Rewritten note.")
            #expect(linear.lookups == updated)
            #expect((model.linearNotice == nil) == updated.isEmpty && model.canUpdateLinear)
        }
    }

    /// #1: a shipped highlight that is unchecked is rewritten, but stays here.
    @Test func rewritingAllLeavesUncheckedHighlightsOut() async throws {
        let linear = twoIssues
        try await withReview(["ACME-1", "ACME-2"], in: linear) { model, _, _ in
            model.binding(model.session.pins[1].id, \.isSelectedForExport, default: true).wrappedValue = false
            model.rewriteAll()
            await waitUntil { model.linearNotice != nil }
            #expect(model.linearNotice == "Updated ACME-1 in Linear" && linear.lookups == ["ACME-1"])
        }
    }

    /// #7: the highlights are rewritten and only the title is still on its way.
    @Test func updatingByHandEndsTheRewriteUnderWay() async throws {
        let linear = twoIssues
        let gate = RenderGate()
        try await withReview(["ACME-1", "ACME-2"], in: linear, polisher: Rewriter(titleGate: gate)) { model, _, _ in
            let title = model.session.title
            model.rewriteAll()
            await gate.waitUntilStarted()
            await waitUntil { !model.isRewriting }
            await model.updateInLinear().value
            #expect(model.linearNotice == "Updated 2 issues in Linear")
            let count = linear.requestCount
            await gate.open()
            await settle()
            #expect(linear.requestCount == count && model.session.title == title)
            #expect(model.linearNotice == "Updated 2 issues in Linear" && !model.isUpdatingLinear)
        }
    }

    /// #3
    @Test func anOutdatedCommentIsMentioned() async throws {
        let linear = FakeLinear(["ACME-3993": .init(description: marker("session-s-a"))], failing: "commentCreate")
        try await withReview(["ACME-3993"], in: linear) { model, _, store in
            var pin = model.session.pins[0]
            pin.consoleErrors = ["TypeError"]
            try await store.updatePin(pin, sessionID: model.session.id)
            model.binding(pin.id, \.consoleErrors, default: []).wrappedValue = pin.consoleErrors
            #expect(await model.finishEditing())
            model.rewriteAll()
            await waitUntil { model.linearNotice != nil }
            #expect(model.linearNotice == "Rewritten — updated ACME-3993, but couldn’t update its context comment: Linear is down")
            #expect(model.canUpdateLinear)
            await model.updateInLinear().value
            #expect(model.errorMessage == "Updated ACME-3993, but couldn’t update its context comment: Linear is down")
            #expect(model.linearNotice == nil)
        }
    }

    /// The footer button: what was typed is saved first, and what is typed after the click stays out.
    @Test func updatingByHandSendsWhatWasOnScreen() async throws {
        let linear = twoIssues
        try await withReview(["ACME-1", "ACME-2"], in: linear) { model, _, store in
            let ids = model.session.pins.map(\.id)
            #expect(model.canUpdateLinear && !model.canShip && model.updateTitle == "Update in Linear")
            model.binding(ids[1], \.isSelectedForExport, default: true).wrappedValue = false
            #expect(model.updateTitle == "Update ACME-1")
            model.binding(ids[0], \.expectedBehavior, default: "").wrappedValue = "It saves."
            #expect(model.hasUnsavedEdits)

            let updating = model.updateInLinear()
            #expect(model.isUpdatingLinear)
            model.binding(ids[0], \.expectedBehavior, default: "").wrappedValue = "Typed later."
            await updating.value
            #expect(model.linearNotice == "Updated ACME-1 in Linear" && !model.isUpdatingLinear && model.errorMessage == nil)
            #expect(linear["ACME-1"].description.contains("It saves.") && !linear["ACME-1"].description.contains("later"))
            #expect(linear["ACME-2"].title == "Old title")
            #expect(await model.finishEditing())
            let stored = try await store.loadSession(id: model.session.id)
            #expect(stored.pins[0].expectedBehavior == "Typed later.")
        }
    }

    @Test func theFooterShipsBeforeItUpdates() async throws {
        try await withReview(["ACME-1", nil], in: twoIssues) { model, _, _ in
            #expect(model.canShip && !model.canUpdateLinear)
            for pin in model.session.pins { model.binding(pin.id, \.isSelectedForExport, default: true).wrappedValue = false }
            #expect(!model.canShip && !model.canUpdateLinear)
        }
    }
}
