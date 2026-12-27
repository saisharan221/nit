import Foundation
import Testing
@testable import PinpointKit

// Regression tests for the second review round. Named helpers rather than inline closures next to `#expect`; see the
// note in ExportTests.swift.

// MARK: - Helpers

private func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("PinpointRegression-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func withStore<T>(
    isolation: isolated (any Actor)? = #isolation,
    _ body: (SessionStore) async throws -> T
) async throws -> T {
    let base = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    return try await body(SessionStore(baseURL: base))
}

private func text(at url: URL) -> String {
    (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}

private func renderedMarkdown(_ session: QASession, _ directory: URL) -> String {
    MarkdownExporter.renderSession(session, sessionDirectory: directory)
}

/// Review actions backed by a real store, with deletion failing on request.
@MainActor
private func storeActions(_ store: SessionStore, sessionID: String, failDeletes: Bool = false) -> SessionReviewActions {
    SessionReviewActions(
        onUpdatePin: { try await store.updatePin($0, sessionID: sessionID) },
        onDeletePin: { id in
            if failDeletes { throw PinpointError.storageFailed("disk full") }
            try await store.removePin(id: id, sessionID: sessionID)
        },
        onBeginCopy: { 0 },
        onCopyBrief: { _ in true },
        onCopyPin: { _, _ in true },
        onShipToLinear: { _, _ in QASession(id: sessionID) },
        onOpenFolder: {},
        onReexportBundle: {}
    )
}

@MainActor
private func review(_ store: SessionStore, sessionID: String, failDeletes: Bool = false) async throws -> SessionReviewModel {
    SessionReviewModel(
        session: try await store.loadSession(id: sessionID),
        directory: store.directory(for: sessionID),
        totalBytes: 0,
        groupIssues: false,
        actions: storeActions(store, sessionID: sessionID, failDeletes: failDeletes)
    )
}

@MainActor
private func type(_ text: String, into keyPath: WritableKeyPath<PinItem, String>, of id: PinItem.ID, in model: SessionReviewModel) {
    model.binding(id, keyPath, default: "").wrappedValue = text
}

@MainActor
private func pinIDs(_ model: SessionReviewModel) -> [PinItem.ID] {
    model.session.pins.map(\.id)
}

private func navigationCount(_ events: [ActionEvent]) -> Int {
    events.count { $0.kind == .navigation }
}

private func mcpText(_ reply: String) throws -> String {
    let json = try #require(try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
    let result = try #require(json["result"] as? [String: Any])
    let content = try #require(result["content"] as? [[String: Any]])
    return try #require(content.first?["text"] as? String)
}

@MainActor
private final class Log {
    var entries: [String] = []
}

// MARK: - C3 Relative redirects

@Suite struct RelativeRedirectRedactionTests {
    @Test(arguments: [
        ("https://a.invalid/?next=%2Fcb%3Fcode%3DSAMPLE", "https://a.invalid/?next=%2Fcb"),
        (
            "https://a.invalid/login?next=%2Fauth%2Fcallback%3Ftoken%3Dxyz%26state%3Dabc%26page%3D2",
            "https://a.invalid/login?next=%2Fauth%2Fcallback%3Fpage%3D2"
        ),
        ("https://a.invalid/?next=%2Fcb%23access_token%3DSAMPLE%26tab%3D1", "https://a.invalid/?next=%2Fcb%23tab%3D1"),
        ("https://a.invalid/#/home?next=%2Fcb%3Fcode%3DSAMPLE", "https://a.invalid/#/home?next=%2Fcb"),
    ])
    func scrubsEncodedRelativeRedirects(input: String, expected: String) {
        let once = SecretRedactor.sanitizeURL(input)
        #expect(once == expected)
        #expect(SecretRedactor.sanitizeURL(once) == once)
        #expect(SecretRedactor.redact("Opened \(input) today") == "Opened \(expected) today")
    }
}

// MARK: - H2 Failed deletion

@MainActor
@Suite struct FailedDeletionTests {
    @Test func failedDeleteKeepsTheUnsavedEditAndTheNextSaveWritesIt() async throws {
        try await withStore { store in
            let session = try await store.createSession()
            let pin = try await store.addPin(PinItem(title: "Before", appName: "Arc"), annotatedPNG: nil, croppedPNG: nil, sessionID: session.id)
            let model = try await review(store, sessionID: session.id, failDeletes: true)

            type("After", into: \.title, of: pin.id, in: model)
            await model.delete(pin.id)?.value
            #expect(pinIDs(model) == [pin.id])
            #expect(model.unsavedPinIDs == [pin.id])
            #expect(model.errorMessage != nil)

            await model.saveEdits()
            #expect(model.unsavedPinIDs.isEmpty)
            #expect(try await store.loadSession(id: session.id).pins[0].title == "After")
        }
    }
}

// MARK: - H4 Quit during End

@MainActor
@Suite struct FinalizationGateTests {
    @Test func quitDuringEndWaitsForTheEndToFinishInsteadOfReturningEarly() async {
        let gate = FinalizationGate()
        let log = Log()
        let end = Task {
            await gate.run {
                try? await Task.sleep(for: .milliseconds(50))
                log.entries.append("end saved")
            }
        }
        while !gate.isRunning { await Task.yield() }

        await gate.run { log.entries.append("second finalization") }
        log.entries.append("quit returned")
        #expect(log.entries == ["end saved", "quit returned"])
        await end.value
        #expect(!gate.isRunning)
    }
}

// MARK: - H6 Sensitive clicks that navigate

@MainActor
@Suite struct SensitiveNavigationTests {
    @Test func sensitiveClickThatNavigatesNeverTriggersAScreenshot() async {
        let tracker = EventTracker(lookUpURL: { _, _ in "https://bank.example.com/home" }, navigationSettleDelay: .milliseconds(10))
        let (reported, continuation) = AsyncStream.makeStream(of: ActionEvent.self)
        tracker.onSignificantAction = { continuation.yield($0) }
        let browser = EventTracker.TrackedApp(pid: 1, name: "Arc", bundleID: "company.thebrowser.Browser")
        let passwordField = ElementInspector.Element(pid: 1, role: "AXTextField", title: "Password")

        // The delayed check after the click sees /login → /home.
        tracker.recordClick(
            .click, in: browser, windowTitle: nil, url: "https://bank.example.com/login",
            element: passwordField, at: Date(), isSecureInput: false
        )
        await tracker.settleTask?.value
        // Secure Input: the click itself reveals /home → /account, then the delayed check /account → /home.
        tracker.recordClick(
            .click, in: browser, windowTitle: nil, url: "https://bank.example.com/account",
            element: nil, at: Date(), isSecureInput: true
        )
        await tracker.settleTask?.value
        tracker.record(.click, appName: "Arc", elementRole: "AXButton", elementTitle: "Next")

        var iterator = reported.makeAsyncIterator()
        #expect(await iterator.next()?.elementTitle == "Next")
        #expect(navigationCount(tracker.snapshotRecentEvents(limit: 10)) == 3)
    }
}

// MARK: - H10 CLI and MCP agree

@Suite struct LatestMarkdownAgreementTests {
    @Test func cliAndMCPReturnTheSameFreshMarkdownWhenBundleIsStale() async throws {
        try await withStore { store in
            let session = try await store.createSession()
            let pin = try await store.addPin(
                PinItem(title: "Checkout fails", note: "Call Alice Smith at home, checkout fails", appName: "Arc"),
                annotatedPNG: nil, croppedPNG: nil, sessionID: session.id
            )
            try await store.finalizeSession(id: session.id, markdown: renderedMarkdown)
            // The privacy edit reached session.json, but rewriting bundle.md failed.
            var edited = pin
            edited.note = "Checkout fails"
            try await store.updatePin(edited, sessionID: session.id)
            let bundle = store.directory(for: session.id).appendingPathComponent("bundle.md")
            #expect(text(at: bundle).contains("Alice"))

            let cli = try #require(await store.latestMarkdown())
            let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pinpoint_get_latest_session","arguments":{"includeImages":false}}}"#
            let mcp = try mcpText(try #require(await MCPServer.handleRequestLine(request, store: store)))
            #expect(cli == mcp)
            #expect(!cli.contains("Alice"))
            #expect(cli.contains("**Note / Observed:** Checkout fails"))
        }
    }
}

// MARK: - C2 Generated titles

@MainActor
@Suite struct AutoGeneratedTitleTests {
    @Test func editingADictatedNoteDropsPrivateSpeechFromTranscriptAndTitle() async throws {
        try await withStore { store in
            let spoken = "My password is hunter2 and the save button broke"
            let dictated = SessionController.makePin(
                from: PinDraft(note: spoken, rawVoiceTranscript: spoken, isDictated: true),
                createdAt: Date(), appName: "Arc", windowTitle: nil, url: nil, reproSteps: []
            )
            #expect(dictated.isAutoGeneratedTitle)
            #expect(dictated.title.contains("hunter2"))
            let session = try await store.createSession()
            let pin = try await store.addPin(dictated, annotatedPNG: nil, croppedPNG: nil, sessionID: session.id)
            let model = try await review(store, sessionID: session.id)

            type("The save button broke", into: \.note, of: pin.id, in: model)
            await model.saveEdits()
            let saved = try await store.loadSession(id: session.id)
            #expect(saved.pins[0].rawVoiceTranscript == nil)
            #expect(saved.pins[0].title == "The save button broke")
            #expect(saved.pins[0].isAutoGeneratedTitle)
            #expect(!renderedMarkdown(saved, store.directory(for: session.id)).contains("hunter2"))

            // A title typed by hand is the user's from then on.
            type("Save is broken", into: \.title, of: pin.id, in: model)
            type("The save button broke in Safari", into: \.note, of: pin.id, in: model)
            await model.saveEdits()
            let typed = try await store.loadSession(id: session.id).pins[0]
            #expect(typed.title == "Save is broken")
            #expect(!typed.isAutoGeneratedTitle)
        }
    }

    @Test func pinsSavedBeforeTheFlagDecodeAsTyped() throws {
        let json = #"{"id":"\#(UUID())","index":1,"createdAt":"2026-01-01T00:00:00.000Z","type":"bug","title":"T","note":"","expectedBehavior":"","appName":"Arc","reproSteps":[],"consoleErrors":[],"failedRequests":[],"isSelectedForExport":true}"#
        let pin = try JSONDecoder.pinpoint.decode(PinItem.self, from: Data(json.utf8))
        #expect(!pin.isAutoGeneratedTitle)
        #expect(pin.linearSubmissionKey == nil)
    }
}

// MARK: - C4 Canonical containment

@Suite final class CanonicalContainmentTests {
    private let root: URL
    private let session: URL

    init() throws {
        root = try makeTemporaryDirectory()
        session = root.appendingPathComponent("sessions/s1", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: session.appendingPathComponent("pins"), withIntermediateDirectories: true)
        try Data("png".utf8).write(to: session.appendingPathComponent("pins/pin-001-annotated.png"))
        try Data("secret".utf8).write(to: root.appendingPathComponent("outside.png"))
        try manager.createSymbolicLink(
            at: session.appendingPathComponent("pins/link.png"),
            withDestinationURL: root.appendingPathComponent("outside.png")
        )
        try manager.createSymbolicLink(at: session.appendingPathComponent("escape"), withDestinationURL: root)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    @Test func markdownSkipsAssetsThatEscapeThroughSymlinks() {
        let pin = PinItem(
            index: 1, title: "Pin", appName: "Arc",
            annotatedImagePath: "pins/link.png", croppedImagePath: "escape/outside.png",
            beforeKeyframePath: "pins/pin-001-annotated.png"
        )
        let local = MarkdownExporter.renderPin(pin, sessionDirectory: session)
        #expect(!local.contains("link.png"))
        #expect(!local.contains("outside.png"))
        #expect(local.contains("![Before](\(session.path)/pins/pin-001-annotated.png)"))

        let hosted = MarkdownExporter.renderPin(
            pin, sessionDirectory: session, assetURLOverrides: ["pins/link.png": "https://uploads.linear.app/x"]
        )
        #expect(!hosted.contains("uploads.linear.app/x"))
    }

    @Test func storeRefusesWritesThroughSymlinkedFolders() async throws {
        try await withStore { store in
            let manager = FileManager.default
            let outside = try makeTemporaryDirectory()
            defer { try? manager.removeItem(at: outside) }

            let first = try await store.createSession(startedAt: Date(timeIntervalSince1970: 1_798_000_000))
            let pins = store.directory(for: first.id).appendingPathComponent("pins")
            try manager.removeItem(at: pins)
            try manager.createSymbolicLink(at: pins, withDestinationURL: outside)
            await #expect(throws: PinpointError.self) {
                try await store.addPin(PinItem(appName: "Arc"), annotatedPNG: Data("png".utf8), croppedPNG: nil, sessionID: first.id)
            }
            #expect(try manager.contentsOfDirectory(atPath: outside.path).isEmpty)

            let second = try await store.createSession(startedAt: Date(timeIntervalSince1970: 1_798_000_100))
            let folder = store.directory(for: second.id)
            let moved = outside.appendingPathComponent("moved", isDirectory: true)
            try manager.moveItem(at: folder, to: moved)
            try manager.createSymbolicLink(at: folder, withDestinationURL: moved)
            let before = text(at: moved.appendingPathComponent("session.json"))
            await #expect(throws: PinpointError.self) {
                try await store.updateSession(second.id) { $0.endedAt = Date() }
            }
            #expect(text(at: moved.appendingPathComponent("session.json")) == before)
        }
    }
}
