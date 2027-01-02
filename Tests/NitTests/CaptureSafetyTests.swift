import AVFoundation
import Foundation
import Testing
@testable import NitKit

// MARK: - Browser address through Accessibility

/// One accessibility element, recording what is read from it.
private final class FakeNode: AddressNode {
    let attributes: [String: Any]
    let kids: [FakeNode]
    private(set) var reads: Set<String> = []
    private(set) var childLimits: [Int] = []

    init(_ role: String, _ attributes: [String: Any] = [:], _ kids: [FakeNode] = []) {
        self.attributes = attributes.merging(["AXRole": role]) { given, _ in given }
        self.kids = kids
    }

    func values(_ names: [String]) -> [String: Any] {
        reads.formUnion(names)
        return attributes.filter { names.contains($0.key) }
    }

    func children(limit: Int) -> [FakeNode] {
        childLimits.append(limit)
        return Array(kids.prefix(limit))
    }
}

private func address(_ window: FakeNode, secureInput: Bool = false, expiresAfter checks: Int = .max) -> String? {
    var remaining = checks
    return AccessibilityURLReader.address(
        in: window,
        isExpired: {
            remaining -= 1
            return remaining < 0
        },
        isSecureInput: { secureInput }
    )
}

@Suite struct BrowserAddressSafetyTests {
    @Test func neverReadsFormFieldsInsideAPage() {
        let secret = FakeNode("AXTextField", ["AXValue": "bank.example.com/pin-4321", "AXTitle": "Search address"])
        let page = FakeNode("AXWebArea", [:], [FakeNode("AXGroup", [:], [secret])])
        let window = FakeNode("AXWindow", [:], [FakeNode("AXGroup", [:], [page])])
        #expect(address(window) == nil)
        #expect(secret.reads.isEmpty)
        #expect(page.childLimits.isEmpty)
    }

    @Test func secureInputBlocksEverything() {
        let window = FakeNode("AXWindow", ["AXDocument": "https://a.com"], [FakeNode("AXWebArea", ["AXURL": "https://a.com"])])
        #expect(address(window, secureInput: true) == nil)
        #expect(window.reads.isEmpty)
        #expect(address(window) == "https://a.com")
    }

    @Test func prefersTheDocumentThenThePageThenTheAddressBar() throws {
        let bar = FakeNode("AXTextField", ["AXDescription": "Address and search bar", "AXValue": "typed.example.com/x"])
        let page = FakeNode("AXWebArea", ["AXURL": try #require(URL(string: "https://page.example.com/a"))])
        #expect(address(FakeNode("AXWindow", ["AXDocument": "https://doc.example.com"], [bar, page])) == "https://doc.example.com")
        let toolbar = FakeNode("AXToolbar", [:], [FakeNode("AXGroup", [:], [bar])])
        #expect(address(FakeNode("AXWindow", [:], [toolbar, page])) == "https://page.example.com/a")
        #expect(address(FakeNode("AXWindow", [:], [toolbar, FakeNode("AXWebArea")])) == "https://typed.example.com/x")
    }

    @Test func addressBarIsSanitizedBeforeItIsStored() throws {
        let bar = FakeNode("AXComboBox", ["AXIdentifier": "urlbar-input", "AXValue": "app.example.com/cases?id=7&token=hunter2"])
        let raw = try #require(address(FakeNode("AXWindow", [:], [FakeNode("AXToolbar", [:], [bar])])))
        #expect(BrowserURLReader.sanitized(raw) == "https://app.example.com/cases?id=7")
    }

    @Test func ignoresFieldsThatAreNotClearlyTheAddressBar() {
        let fields = [
            FakeNode("AXTextField", ["AXValue": "a.example.com"]),
            FakeNode("AXTextField", ["AXValue": "b.example.com", "AXTitle": "Notes"]),
            FakeNode("AXTextField", ["AXValue": "c.example.com", "AXTitle": "URL", "AXSubrole": "AXSecureTextField"]),
            FakeNode("AXTextField", ["AXValue": "d.example.com", "AXTitle": "Search password"]),
            FakeNode("AXTextArea", ["AXValue": "e.example.com", "AXTitle": "Address"]),
        ]
        #expect(address(FakeNode("AXWindow", [:], [FakeNode("AXToolbar", [:], fields)])) == nil)
        #expect(fields.allSatisfy { !$0.reads.contains("AXValue") })
    }

    /// Someone looking for `private.example.com` in their history isn't on that page.
    @Test(arguments: ["Search bookmarks", "Search history", "Search tabs", "Find", "Search", ""])
    func ignoresTheBrowsersOwnSearchFields(_ label: String) {
        for container in ["AXGroup", "AXToolbar"] {
            for name in ["AXTitle", "AXDescription", "AXIdentifier"] {
                let field = FakeNode("AXTextField", [name: label, "AXValue": "private.example.com", "AXSubrole": "AXSearchField"])
                #expect(address(FakeNode("AXWindow", [:], [FakeNode(container, [:], [field])])) == nil)
                #expect(!field.reads.contains("AXValue"))
            }
        }
    }

    @Test func acceptsAnAddressBarByItsToolbarOrItsIdentifier() {
        let labelled = FakeNode("AXTextField", ["AXDescription": "Address and search bar", "AXValue": "a.example.com"])
        #expect(address(FakeNode("AXWindow", [:], [FakeNode("AXToolbar", [:], [labelled])])) == "https://a.example.com")
        // The same label elsewhere, say in a contact form of the browser's own, proves nothing.
        #expect(address(FakeNode("AXWindow", [:], [FakeNode("AXGroup", [:], [labelled])])) == nil)
        let known = FakeNode("AXTextField", ["AXIdentifier": "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", "AXValue": "b.example.com"])
        #expect(address(FakeNode("AXWindow", [:], [known])) == "https://b.example.com")
    }

    @Test func boundsChildrenAndStopsWhenTimeIsUp() {
        let page = FakeNode("AXWebArea", ["AXURL": "https://late.example.com"])
        let window = FakeNode("AXWindow", [:], (0..<40).map { _ in FakeNode("AXButton") } + [page])
        #expect(address(window) == nil)
        #expect(window.childLimits == [40])
        let near = FakeNode("AXWindow", [:], [page])
        #expect(address(near, expiresAfter: 0) == nil)
        #expect(address(near, expiresAfter: 2) == nil)
        #expect(address(near) == "https://late.example.com")
    }
}

@MainActor
@Suite struct ClickTargetTests {
    private let app = EventTracker.TrackedApp(pid: 100, name: "Chrome", bundleID: "com.google.Chrome")
    private let other = EventTracker.TrackedApp(pid: 200, name: "Dock", bundleID: "com.apple.dock")

    @Test(arguments: ["com.apple.UserNotificationCenter", "com.apple.coreservices.uiagent", "com.apple.SecurityAgent"])
    func answeringASystemDialogIsNotAClickInTheApp(_ dialog: String) {
        #expect(EventTracker.clickTarget(clicked: nil, active: app, frontmostBundleID: dialog) == nil)
    }

    @Test func otherClicksKeepTheirApp() {
        #expect(EventTracker.clickTarget(clicked: nil, active: app, frontmostBundleID: "com.google.Chrome") == app)
        #expect(EventTracker.clickTarget(clicked: nil, active: app, frontmostBundleID: nil) == app)
        #expect(EventTracker.clickTarget(clicked: other, active: app, frontmostBundleID: "com.google.Chrome") == other)
    }
}

// MARK: - Dictation

/// A microphone whose start waits until the test lets it through, like a permission prompt.
@MainActor
private final class SlowVoice: VoiceRecording {
    @Published var isRecording = false
    var isContinuous = false
    @Published var errorMessage: String?
    let levelMeter = AudioLevelMeter()
    private var current: UUID?
    private var gate: CheckedContinuation<Void, Never>?

    var isWaiting: Bool { gate != nil }

    func start(continuous: Bool) async throws -> UUID {
        await withCheckedContinuation { gate = $0 }
        let token = UUID()
        current = token
        isRecording = true
        return token
    }

    func open() {
        gate?.resume()
        gate = nil
    }

    func stop(token: UUID?) {
        guard token == nil || token == current else { return }
        current = nil
        isRecording = false
    }
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<2000 where !condition() { try? await Task.sleep(for: .milliseconds(2)) }
}

@MainActor
@Suite struct LateMicrophoneTests {
    @Test func closingWhileTheMicrophoneStartsStopsTheLateStart() async throws {
        let voice = SlowVoice()
        let listening = OverlayVoiceSession(voice: voice, microphoneAllowed: { true }, willPrompt: { false })
        let start = Task { try await listening.listen() }
        await waitUntil { voice.isWaiting }
        #expect(listening.isStarting)
        listening.end()
        voice.open()
        try await start.value
        #expect(!listening.isStarting)
        #expect(!voice.isRecording)
        #expect(listening.token == nil)
    }
}

// MARK: - Whisper model recovery

private enum ModelFailure: Error { case broken }

private final class Attempts: @unchecked Sendable {
    private let lock = NSLock()
    private var fetched = 0
    private var fetchedWeights = 0
    var count: Int { lock.withLock { fetched } }
    var weightsCount: Int { lock.withLock { fetchedWeights } }
    func add() { lock.withLock { fetched += 1 } }
    func addWeights() { lock.withLock { fetchedWeights += 1 } }
}

@MainActor
@Suite struct WhisperModelRecoveryTests {
    private func base() -> URL { FileManager.default.temporaryDirectory.appending(path: "nit-model-\(UUID().uuidString)") }

    private func isFailed(_ model: WhisperModelManager) -> Bool {
        if case .failed = model.status { true } else { false }
    }

    /// Fetches put the files in place; loading them always fails.
    private func brokenModel(_ base: URL, _ attempts: Attempts, removedByUser: Bool = false) -> WhisperModelManager {
        WhisperModelManager(variant: .fast, baseURL: base, removedByUser: removedByUser, backend: .init(
            fetch: { variant, base, _ in
                attempts.add()
                let folder = WhisperModelManager.modelFolder(variant, in: base)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                // Like the Hub client, keeps files that are already there.
                let weights = folder.appending(path: "weights.bin")
                if !FileManager.default.fileExists(atPath: weights.path) { attempts.addWeights() }
                try Data().write(to: weights)
                let cache = WhisperModelManager.downloadCacheFolder(variant, in: base)
                try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
                try Data().write(to: folder.appending(path: ".renn-complete"))
            },
            load: { _, _ in throw ModelFailure.broken }
        ))
    }

    @Test func retryFetchesADamagedModelAgain() async {
        let (base, attempts) = (base(), Attempts())
        defer { try? FileManager.default.removeItem(at: base) }
        let model = brokenModel(base, attempts)
        model.download()
        await waitUntil { isFailed(model) }
        #expect(isFailed(model))
        // Nothing damaged is left for Retry to pick up again.
        #expect(!model.isDownloaded && !model.hasFilesOnDisk)
        #expect(!FileManager.default.fileExists(atPath: WhisperModelManager.downloadCacheFolder(.fast, in: base).path))
        model.download()
        await waitUntil { attempts.count == 2 && isFailed(model) }
        #expect(attempts.count == 2 && attempts.weightsCount == 2)
    }

    @Test func removingAFailedModelIsRememberedUntilTheNextDownload() async {
        let (base, attempts) = (base(), Attempts())
        defer { try? FileManager.default.removeItem(at: base) }
        let model = brokenModel(base, attempts)
        var saved: [Bool] = []
        model.onRemovedByUserChange = { saved.append($0) }
        model.download()
        await waitUntil { isFailed(model) }
        await model.remove()
        #expect(model.status == .notDownloaded && !model.hasFilesOnDisk)
        #expect(saved == [true])
        // Dictation doesn't bring it back; the user can.
        model.downloadIfWanted()
        #expect(model.status == .notDownloaded)
        #expect(attempts.count == 1)
        model.download()
        #expect(saved == [true, false])
        await waitUntil { isFailed(model) }

        let relaunched = brokenModel(base, attempts, removedByUser: true)
        relaunched.downloadIfWanted()
        #expect(attempts.count == 2)
    }

    /// Downloads that go on until they are cancelled or let through, and then need a moment to stop.
    @Test func anotherSpeechEngineStopsTheDownload() async throws {
        let (base, started, active, finished) = (base(), Attempts(), Attempts(), Attempts())
        defer { try? FileManager.default.removeItem(at: base) }
        let gate = RenderGate()
        let model = WhisperModelManager(variant: .fast, baseURL: base, backend: .init(
            fetch: { variant, base, _ in
                started.add()
                #expect(active.count == finished.count)
                active.add()
                defer { finished.add() }
                if started.count < 3 {
                    while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
                    try? await Task.detached { try await Task.sleep(for: .milliseconds(40)) }.value
                    throw CancellationError()
                }
                await gate.pass()
                let folder = WhisperModelManager.modelFolder(variant, in: base)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data().write(to: folder.appending(path: ".renn-complete"))
            },
            load: { _, _ in Silent() }
        ))
        model.fetchAhead()
        await waitUntil { started.count == 1 }
        model.isChosen = false
        #expect(model.status == .notDownloaded && !model.isOffered)
        await waitUntil { finished.count == 1 }
        #expect(finished.count == 1)
        model.fetchAhead()
        #expect(model.status == .notDownloaded && started.count == 1)

        // Back and forth faster than a download can stop. Never two at once, which would write the same files.
        model.isChosen = true
        model.fetchAhead()
        await waitUntil { started.count == 2 }
        model.isChosen = false
        // A recording made before the switch still gets its words.
        let reading = Task { try await model.loadedRunner() }
        await waitUntil { started.count == 3 }
        #expect(finished.count == 2)
        await gate.open()
        _ = try await reading.value
        #expect(model.status == .ready && model.isDownloaded && started.count == 3)
    }

    private struct Silent: WhisperTranscribing {
        func transcribe(_ samples: [Float]) async throws -> [TimedSpeech] { [] }
    }

    @Test func switchingModelsDuringARemovalKeepsTheNewOnesStatus() async throws {
        let base = base()
        defer { try? FileManager.default.removeItem(at: base) }
        let model = brokenModel(base, Attempts())
        let other = WhisperModelManager.modelFolder(.accurate, in: base)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data().write(to: other.appending(path: ".renn-complete"))
        let removal = Task { await model.remove() }
        await waitUntil { model.isRemoving }
        model.select(.accurate)
        await removal.value
        #expect(model.variant == .accurate)
        #expect(model.status != .notDownloaded)
    }
}
