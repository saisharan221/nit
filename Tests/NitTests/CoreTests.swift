import CoreGraphics
import Foundation
import Testing
@testable import NitKit

// Swift Testing rather than XCTest, which ships only with full Xcode. With Xcode selected, `swift test` is enough.
// With only Command Line Tools, SwiftPM needs the framework path spelled out:
//
//   D=/Library/Developer/CommandLineTools/Library/Developer
//   swift test -Xswiftc -F$D/Frameworks -Xlinker -rpath -Xlinker $D/Frameworks -Xlinker -rpath -Xlinker $D/usr/lib
//
// Don't move these flags into Package.swift: SwiftPM's generated runner ignores them and exits 0 having run no tests.

@Suite struct SecretRedactorTests {
    @Test(arguments: [
        "token", "access_token", "api_key", "apikey", "key", "secret", "password", "passwd", "auth", "jwt",
        "session", "code", "signature", "sig", "X-Amz-Signature", "bearer", "refreshToken", "client_secret", "%74oken",
    ])
    func stripsSensitiveQueryParameter(name: String) {
        let url = "https://app.example.com/a?tab=1&\(name)=hunter2&q=x%20y#top"
        #expect(SecretRedactor.sanitizeURL(url) == "https://app.example.com/a?tab=1&q=x%20y#top")
    }

    @Test(arguments: [
        ("https://a.com/p?token=x", "https://a.com/p"),
        ("https://user:pw@a.com/p", "https://a.com/p"),
        ("https://a.com/#access_token=x&tab=1", "https://a.com/#tab=1"),
        ("https://a.com/cb?code=x&state=y", "https://a.com/cb"),
        ("https://a.com/#/route?token=x&id=2", "https://a.com/#/route?id=2"),
        ("https://a.com/p?keyword=shoes&page=2", "https://a.com/p?keyword=shoes&page=2"),
        ("https://a.com/invite/eyJhbGciOiJI.eyJzdWIi.c2ln", "https://a.com/invite/[REDACTED]"),
        ("", ""),
    ])
    func sanitizesURL(input: String, expected: String) {
        #expect(SecretRedactor.sanitizeURL(input) == expected)
    }

    @Test(arguments: [
        ("Authorization: Bearer abc123.def", "Authorization: Bearer [REDACTED]"),
        ("jwt eyJhbGciOiJI.eyJzdWIiOiIx.c2ln end", "jwt [REDACTED] end"),
        ("openai sk-proj-abc123DEF456ghi789", "openai [REDACTED]"),
        ("linear lin_api_AbC123dEf456", "linear [REDACTED]"),
        ("github ghp_AbC123dEf456GhI789", "github [REDACTED]"),
        ("password=hunter2&x=1", "password=[REDACTED]&x=1"),
        (#"{"api_key": "abc"}"#, #"{"api_key": "[REDACTED]"}"#),
    ])
    func redactsSecrets(input: String, expected: String) {
        #expect(SecretRedactor.redact(input) == expected)
        #expect(SecretRedactor.redact(expected) == expected)
    }

    @Test(arguments: [
        "The bearer should see a tooltip",
        "Password: label is cut off on the task-list page",
        "Class sk-loading-spinner never disappears",
    ])
    func leavesProseAlone(text: String) {
        #expect(SecretRedactor.redact(text) == text)
    }

    @Test(arguments: [
        ("Password: 'my secret phrase' works", "Password: [REDACTED] works"),
        ("Password: ‘my secret phrase’ works", "Password: [REDACTED] works"),
        ("Password: 'don't tell anyone'.", "Password: [REDACTED]."),
        ("Password: 'hunter2 and it doesn't work", "Password: [REDACTED] and it doesn't work"),
        ("Password: \"my secret phrase\" works", "Password: [REDACTED] works"),
    ])
    func redactsQuotedSecretsWhole(input: String, expected: String) {
        #expect(SecretRedactor.redactLabelled(input) == expected)
        #expect(SecretRedactor.redactLabelled(expected) == expected)
    }

    @Test func redactsAcrossTextsWithoutTouchingTheRest() {
        let texts = ["Look at the password: \"", "It is cut off.", String(repeating: "More words. ", count: 30), "Say \"hi\"."]
        #expect(SecretRedactor.redactLabelled(texts) == ["Look at the password: [REDACTED]"] + texts.dropFirst())
        #expect(SecretRedactor.redactLabelled(["Password: a", "Next one."]) == ["Password: [REDACTED]", "Next one."])
        #expect(SecretRedactor.redactLabelled(["Password:", "[REDACTED] works."]) == ["Password:", "[REDACTED] works."])
        #expect(SecretRedactor.redactLabelled([String]()) == [])
    }

    @Test(arguments: [
        ("My password is hunter2 and the save button broke", "My password is [REDACTED] and the save button broke"),
        ("The password is swordfish.", "The password is [REDACTED]."), ("the Password is Tr0ub4dor&3!", "the Password is [REDACTED]"),
        ("My passcode is 4821, it fails", "My passcode is [REDACTED], it fails"), ("pin code is 48-21", "pin code is [REDACTED]"),
        ("My PIN is 4 8 2 1 today", "My PIN is [REDACTED] today"), ("the PIN number is four eight two one", "the PIN number is [REDACTED]"),
        ("My password is, um, hunter two.", "My password is, um, [REDACTED]."), ("password’s hunter2", "password’s [REDACTED]"),
        ("The password for staging was hunter2", "The password for staging was [REDACTED]"), ("password is set to Sterling", "password is set to [REDACTED]"),
        ("The passphrase is \"correct horse battery staple\" now", "The passphrase is [REDACTED] now"),
        ("The passphrase is purple monkey dishwasher and it fails", "The passphrase is [REDACTED] and it fails"),
        ("The passphrase is correct, horse, battery, staple.", "The passphrase is [REDACTED]."),
        ("My password is... hunter2.", "My password is... [REDACTED]."), ("The verification code is 482913.", "The verification code is [REDACTED]."),
        ("The API key is abc123def456 here", "The API key is [REDACTED] here"), ("password is left-foot-forward", "password is [REDACTED]"),
        ("The password for admin@acme.test is hunter2-red!", "The password for admin@acme.test is [REDACTED]"),
        ("The password I use is swordfish", "The password I use is [REDACTED]"),
        // Numbers, fillers and other small words with something added are none of those.
        ("My password is One12345!", "My password is [REDACTED]"), ("My password is Now84921!", "My password is [REDACTED]"),
        ("My password is, um, Umm2024 today", "My password is, um, [REDACTED] today"),
        ("My PIN code is 4821 Days9", "My PIN code is [REDACTED] Days9"),
        ("The passphrase is correct To9 battery staple.", "The passphrase is [REDACTED]."),
        ("My PIN is 4821!", "My PIN is [REDACTED]"),
        ("My password is now! swordfish", "My password is [REDACTED]"), ("My PIN is now! 4821", "My PIN is [REDACTED]"),
        ("My password is Now!", "My password is [REDACTED]"),
        ("My password is Now! Save button is broken", "My password is [REDACTED] button is broken"),
    ])
    func hidesASecretSaidOutLoud(input: String, expected: String) {
        #expect(SecretRedactor.redactLabelled(input) == expected)
        #expect(SecretRedactor.redactLabelled(expected) == expected)
        // The same words, wherever a transcript is cut between them.
        let words = input.split(separator: " ").map(String.init)
        for cut in 1..<words.count {
            let texts = [words[..<cut], words[cut...]].map { $0.joined(separator: " ") }
            let hidden = SecretRedactor.redactLabelled(texts)
            #expect(SecretRedactor.redactLabelled(hidden) == hidden)
            for word in words where !expected.contains(word.trimmingCharacters(in: .punctuationCharacters)) {
                #expect(!hidden.joined(separator: " ").contains(word), "\(texts) became \(hidden)")
            }
        }
    }

    @Test(arguments: [
        "The password is hidden", "password is not aligned", "Password is required", "the password is still showing in plain text",
        "The password is too short.", "My password is wrong every time", "The password is 8 characters long", "password is 12px too low",
        "Password isn't aligned", "the password is left-aligned, the email is centered", "The password is the same as the email",
        "The password field is hidden and the label is 2px off", "The password is ••••••", "The password is \"too short\"", "the password is.",
        "The passcode is invalid", "the pin code is cut off", "Pin 3 is 1200 pixels wide", "The pin is 3 pixels off", "The pin is blue",
        "The token is expired", "The secret is consistency", "The API key is missing", "The password for staging is outdated",
        "Password should be optional", "The password is unreadable, jagged and overlapping", "I forgot what my password is",
        "The password is now visible", "Passwords are shown as dots", "The password is base64 encoded", "The error code is 500123",
        "Password is Required", "The password is wrong!", "The password is \"Must be 8 characters\"", "password is case-sensitive",
        "The password’s label is cut off", "The password’s “Show” button is gone", "password is upside down",
    ])
    func leavesTalkAboutAPasswordAlone(text: String) {
        #expect(SecretRedactor.redactLabelled(text) == text)
        let words = text.split(separator: " ").map(String.init)
        for cut in 1..<words.count {
            let texts = [words[..<cut], words[cut...]].map { $0.joined(separator: " ") }
            #expect(SecretRedactor.redactLabelled(texts) == texts)
        }
    }

    /// Every hyphen looks like the start of a label, which took seconds when each was tried.
    @Test func longHyphenatedTextIsQuickAndStillRedacted() {
        let run = String(repeating: "a-", count: 3000)
        let began = Date()
        #expect(SecretRedactor.redactLabelled("\(run)token=hunter2 \(run)password: hunter3") == "\(run)token=[REDACTED] \(run)password: [REDACTED]")
        #expect(Date().timeIntervalSince(began) < 3)
    }

    @Test(arguments: [
        ("Open /cb?code=sample-code-123, then wait.", "Open /cb, then wait."), ("(app.test/cb?tab=1&code=abc#top)", "(app.test/cb?tab=1#top)"),
        ("See ?code=abc", "See "), ("/cb?next=%2Flogin%3Fcode%3Dabc", "/cb?next=%2Flogin"), ("Is it? a=b", "Is it? a=b"),
        ("/find?q=café&page=2", "/find?q=café&page=2"), ("https://a.test/cb?code= sample-code-123 fails", "https://a.test/cb [REDACTED] fails"),
        ("The key sk-ant- abc123def456 leaks", "The key [REDACTED] leaks"),
    ])
    func hidesParametersOfRelativeAddresses(input: String, expected: String) {
        #expect(SecretRedactor.redactLabelled(input) == expected)
        #expect(SecretRedactor.redactLabelled(expected) == expected)
    }

    @Test(arguments: [
        (["At https://example.com/cb?code=", "sample-code-123 it fails."], ["At https://example.com/cb", "[REDACTED] it fails."]),
        (["At /cb?tab=2&code=sample-", "code-123, it fails."], ["At /cb?tab=2", "[REDACTED], it fails."]),
        (["At /cb?code=", "sample-", "code-123 it fails."], ["At /cb", "[REDACTED]", "[REDACTED] it fails."]),
        (["The key is sk-ant-abc", "def123456789 here."], ["The key is [REDACTED]", "[REDACTED] here."]),
        (["The key", "sk-ant-abc", "def123456789 here"], ["The key", "[REDACTED]", "[REDACTED] here"]),
        (["The key", "gsk_abc", "def123456789 here"], ["The key", "[REDACTED]", "[REDACTED] here"]),
        (["The", "key", "gsk_", "abc123", "def456789 here"], ["The", "key", "[REDACTED]", "[REDACTED]", "[REDACTED] here"]),
        (["The key", "gsk_abcdefghijkl", "which leaks."], ["The key", "[REDACTED]", "which leaks."]),
        (["Send Bearer", "abc123def456 along."], ["Send Bearer", "[REDACTED] along."]),
        (["It says password=", "hunter2 there."], ["It says password=", "[REDACTED] there."]),
        // Whole, and followed by an ordinary word.
        (["At /cb?code=abc", "and it fails."], ["At /cb", "and it fails."]), (["At /find?q=", "shoes."], ["At /find?q=", "shoes."]),
        (["The key is sk-ant-abcdefghijkl", "which leaks."], ["The key is [REDACTED]", "which leaks."]),
        (["Nothing", "", "to hide."], ["Nothing", "", "to hide."]),
    ])
    func hidesSecretsCutInTwo(texts: [String], expected: [String]) {
        #expect(SecretRedactor.redactLabelled(texts) == expected)
        #expect(SecretRedactor.redactLabelled(expected) == expected)
    }

    @Test func detectsSensitiveFields() {
        #expect(SecretRedactor.isSensitiveField(role: "AXTextField", subrole: "AXSecureTextField", title: nil))
        #expect(SecretRedactor.isSensitiveField(role: "AXTextField", subrole: nil, title: "New Password"))
        #expect(SecretRedactor.isSensitiveField(role: "AXTextField", subrole: nil, title: "API key"))
        #expect(SecretRedactor.isSensitiveField(role: nil, subrole: nil, title: "OTP"))
        #expect(!SecretRedactor.isSensitiveField(role: "AXTextField", subrole: nil, title: "Email"))
        #expect(!SecretRedactor.isSensitiveField(role: "AXButton", subrole: nil, title: "Forgot password?"))
        #expect(!SecretRedactor.isSensitiveField(role: nil, subrole: nil, title: nil))
    }
}

@Suite struct ModelTests {
    @Test func sessionRoundTripsThroughJSON() throws {
        let start = Date(timeIntervalSince1970: 1_798_000_000)
        let event = ActionEvent(
            timestamp: start, kind: .click, appName: "Arc", windowTitle: "W", url: "https://a.com",
            elementRole: "AXButton", elementTitle: "Save", summary: "Clicked Save"
        )
        let pin = PinItem(
            index: 1, createdAt: start, type: .uxPolish, title: "T", note: "N", expectedBehavior: "E", appName: "Arc",
            selectionRect: NormalizedRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4), reproSteps: [event],
            consoleErrors: ["boom"],
            failedRequests: [FailedRequestSummary(method: "GET", url: "/x", statusCode: 500, timestamp: start)],
            linearIssueIdentifier: "ACME-1", isSelectedForExport: false
        )
        let session = QASession(
            id: "s", startedAt: start, endedAt: start.addingTimeInterval(90), pins: [pin],
            keyframes: [
                KeyframeRef(timestamp: start, relativePath: "keyframes/kf-001.jpg", appName: "Arc", byteSize: 10),
                KeyframeRef(timestamp: start, relativePath: "keyframes/kf-002.jpg", appName: "Arc", byteSize: 5),
            ],
            recentEvents: [event], bundleMarkdownPath: "bundle.md"
        )
        let decoded = try JSONDecoder.nit.decode(QASession.self, from: JSONEncoder.nit.encode(session))
        #expect(decoded == session)
        #expect(decoded.durationSeconds == 90)
        #expect(decoded.totalBytes == 15)
    }

    @Test func datesDoNotDriftAcrossRepeatedSaves() throws {
        for millis in 0..<1000 {
            let original = try JSONEncoder.nit.encode([Date(timeIntervalSince1970: 1_798_000_000 + Double(millis) / 1000)])
            let resaved = try JSONEncoder.nit.encode(JSONDecoder.nit.decode([Date].self, from: original))
            #expect(resaved == original)
        }
    }

    @Test func normalizedRectClampsAndScales() throws {
        let clamped = NormalizedRect(x: -0.5, y: 0.5, width: 1, height: 1)
        #expect(clamped == NormalizedRect(x: 0, y: 0.5, width: 0.5, height: 0.5))

        let size = CGSize(width: 200, height: 100)
        let draggedUpLeft = CGRect(x: 100, y: 50, width: -50, height: -25)
        let rect = try #require(NormalizedRect(draggedUpLeft, in: size))
        #expect(rect.rect(in: size) == CGRect(x: 50, y: 25, width: 50, height: 25))
        #expect(NormalizedRect(draggedUpLeft, in: .zero) == nil)
    }

    @Test func pinDisplayTitleFallsBack() {
        #expect(PinItem(index: 2, title: "Title", note: "Note", appName: "A").displayTitle == "Title")
        #expect(PinItem(index: 2, note: "\nFirst\nSecond", appName: "A").displayTitle == "First")
        #expect(PinItem(index: 2, appName: "A").displayTitle == "Bug 2")
    }

    @Test func settingsPersistAndTolerateMissingKeys() throws {
        let suite = "NitTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        #expect(store.load() == NitSettings())

        var settings = NitSettings()
        settings.linearTeamKey = "ABC"
        settings.groupLinearIssues = true
        settings.linearDefaultStateName = "Triage"
        settings.linearDefaultLabelName = "renn"
        try store.save(settings)
        #expect(store.load() == settings)

        defaults.set(["linearTeamKey": "OLD"], forKey: "renn.settings")
        #expect(store.load().linearTeamKey == "OLD")
        #expect(store.load().maxUnpinnedKeyframes == 30)
        #expect(store.load().linearDefaultStateName.isEmpty && store.load().linearDefaultLabelName.isEmpty)

        let legacy = try JSONDecoder().decode(NitSettings.self, from: Data(#"{"linearTeamKey":"ENG"}"#.utf8))
        #expect(legacy.linearDefaultStateName.isEmpty && legacy.linearDefaultLabelName.isEmpty)
    }
}

/// A class so `deinit` can remove each test's temporary directory.
@Suite final class SessionStoreTests {
    private let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("NitTests-\(UUID().uuidString)", isDirectory: true)
    private let start = Date(timeIntervalSince1970: 1_798_000_000)

    deinit { try? FileManager.default.removeItem(at: base) }

    private func store(cap: Int = 30) -> SessionStore {
        SessionStore(baseURL: base, maxUnpinnedKeyframes: cap)
    }

    private func frame(at offset: Double) -> CapturedFrame {
        CapturedFrame(jpegData: Data("jpeg".utf8), capturedAt: start.addingTimeInterval(offset), appName: "Arc")
    }

    private func files(_ session: QASession, _ folder: String) throws -> [String] {
        try FileManager.default
            .contentsOfDirectory(atPath: base.appendingPathComponent("sessions/\(session.id)/\(folder)").path)
            .sorted()
    }

    private func bundle(of session: QASession) -> String? {
        try? String(contentsOf: base.appendingPathComponent("sessions/\(session.id)/bundle.md"), encoding: .utf8)
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: base.appendingPathComponent(name).path)
    }

    @Test func createsSessionOnDisk() async throws {
        let store = store()
        let session = try await store.createSession(startedAt: start)
        #expect(session.id.wholeMatch(of: /\d{8}-\d{6}-[0-9a-f]{6}/) != nil)
        #expect(try files(session, "keyframes").isEmpty)
        #expect(try files(session, "pins").isEmpty)
        #expect(try await store.loadSession(id: session.id) == session)
    }

    @Test func evictsOldestUnpinnedKeyframesButKeepsPinned() async throws {
        let store = store(cap: 3)
        let session = try await store.createSession(startedAt: start)
        for i in 1...2 { try await store.saveKeyframe(frame(at: Double(i)), sessionID: session.id) }
        let pin = try await store.addPin(
            PinItem(createdAt: start.addingTimeInterval(1.5), appName: "Arc"),
            annotatedPNG: nil, croppedPNG: nil, sessionID: session.id
        )
        #expect(pin.beforeKeyframePath == "keyframes/kf-001.jpg")
        for i in 3...6 { try await store.saveKeyframe(frame(at: Double(i)), sessionID: session.id) }

        let expected = ["kf-001.jpg", "kf-004.jpg", "kf-005.jpg", "kf-006.jpg"]
        #expect(try files(session, "keyframes") == expected)
        let reloaded = try await store.loadSession(id: session.id)
        #expect(reloaded.keyframes.map(\.relativePath) == expected.map { "keyframes/\($0)" })
        #expect(reloaded.keyframes.map(\.isPinned) == [true, false, false, false])
    }

    @Test func persistsUpdatesAndRemovesPins() async throws {
        let store = store()
        let session = try await store.createSession(startedAt: start)
        let annotated = Data("annotated".utf8), crop = Data("crop".utf8)
        var first = try await store.addPin(
            PinItem(createdAt: start, title: "One", appName: "Arc"),
            annotatedPNG: annotated, croppedPNG: crop, sessionID: session.id
        )
        let second = try await store.addPin(
            PinItem(createdAt: start, title: "Two", appName: "Arc"),
            annotatedPNG: annotated, croppedPNG: nil, sessionID: session.id
        )
        #expect(first.index == 1)
        #expect(first.annotatedImagePath == "pins/pin-001-annotated.png")
        #expect(first.croppedImagePath == "pins/pin-001-crop.png")
        #expect(second.index == 2)
        #expect(second.croppedImagePath == nil)
        let cropURL = store.directory(for: session.id).appendingPathComponent("pins/pin-001-crop.png")
        #expect(try Data(contentsOf: cropURL) == crop)

        first.title = "Edited"
        try await store.updatePin(first, sessionID: session.id)
        #expect(try await store.loadSession(id: session.id).pins == [first, second])

        try await store.removePin(id: first.id, sessionID: session.id)
        #expect(try await store.loadSession(id: session.id).pins == [second])
        #expect(try files(session, "pins") == ["pin-002-annotated.png"])
    }

    @Test func finalizeWritesBundleAndLatest() async throws {
        let store = store()
        let older = try await store.createSession(startedAt: start)
        let newer = try await store.createSession(startedAt: start.addingTimeInterval(60))
        #expect(try await store.latestSession() == nil)

        let end = start.addingTimeInterval(120)
        let ended = try await store.finalizeSession(id: newer.id, endedAt: end) { session, directory in
            "newer \(session.endedAt != nil) \(directory.lastPathComponent)"
        }
        #expect(ended.endedAt == end)
        #expect(ended.bundleMarkdownPath == "bundle.md")
        #expect(bundle(of: newer) == "newer true \(newer.id)")
        let latest = MarkdownExporter.renderSession(ended, sessionDirectory: store.directory(for: newer.id))
        #expect(await store.latestMarkdown() == latest)
        #expect(try await store.latestSession() == ended)

        let summary = try JSONDecoder.nit.decode(
            SessionSummary.self, from: Data(contentsOf: base.appendingPathComponent("latest.json"))
        )
        #expect(summary.id == newer.id)
        #expect(summary.bundleMarkdownPath == store.directory(for: newer.id).appendingPathComponent("bundle.md").path)

        // An older session finalized later has its own bundle but doesn't become latest.
        try await store.finalizeSession(id: older.id) { _, _ in "older" }
        #expect(bundle(of: older) == "older")
        #expect(await store.latestMarkdown() == latest)

        // Re-exporting refreshes content and keeps the original end time.
        let again = try await store.finalizeSession(id: newer.id) { _, _ in "revised" }
        #expect(again.endedAt == end)
        #expect(bundle(of: newer) == "revised")
    }

    @Test func listsNewestFirstAndDeletes() async throws {
        let store = store()
        var ids: [String] = []
        for i in 0..<3 {
            let session = try await store.createSession(startedAt: start.addingTimeInterval(Double(i) * 60))
            try await store.finalizeSession(id: session.id) { session, _ in session.id }
            ids.append(session.id)
        }
        #expect(await store.listSessions().map(\.id) == ids.reversed())
        #expect(await store.listSessions(limit: 2).map(\.id) == [ids[2], ids[1]])
        #expect(await store.totalDiskUsage() > 0)

        try await store.deleteSession(id: ids[2])
        #expect(await store.listSessions().map(\.id) == [ids[1], ids[0]])
        #expect(try await store.latestSession()?.id == ids[1])
        #expect(await store.latestMarkdown()?.hasPrefix("# Renn Session `\(ids[1])`") == true)

        try await store.deleteSession(id: ids[1])
        try await store.deleteSession(id: ids[0])
        #expect(!exists("latest.json"))
        #expect(!exists("latest.md"))
        await #expect(throws: NitError.sessionNotFound(ids[0])) { try await store.deleteSession(id: ids[0]) }
    }

    /// As when another Renn deletes them. The bug: each was read twice, and gone by the second time was a crash.
    @Test func listingSurvivesSessionsDisappearing() async throws {
        let store = store()
        for round in 0..<5 {
            var folders: [URL] = []
            for i in 0..<100 {
                let session = try await store.createSession(startedAt: start.addingTimeInterval(Double(round * 100 + i)))
                folders.append(store.directory(for: session.id))
            }
            let deletion = Task.detached { [folders] in
                for folder in folders.reversed() { try FileManager.default.removeItem(at: folder) }
            }
            while await !store.listSessions(limit: 100).isEmpty {}
            try await deletion.value
        }
    }

    @Test func prunesOldSessionsExceptActive() async throws {
        let store = store()
        let active = try await store.createSession(startedAt: start)
        let old = try await store.createSession(startedAt: start.addingTimeInterval(60))
        let recent = try await store.createSession(startedAt: start.addingTimeInterval(600))
        let removed = try await store.pruneSessions(
            olderThan: start.addingTimeInterval(300), activeSessionID: active.id
        )
        #expect(removed == 1)
        #expect(await store.listSessions().map(\.id) == [recent.id, active.id])
        #expect(!exists("sessions/\(old.id)"))
    }

    @Test(arguments: ["", "..", "../..", "a/b", "/etc", "missing"])
    func rejectsUnknownOrUnsafeIDs(id: String) async throws {
        let store = store()
        _ = try await store.createSession(startedAt: start)
        await #expect(throws: NitError.sessionNotFound(id)) { try await store.loadSession(id: id) }
        await #expect(throws: NitError.sessionNotFound(id)) { try await store.deleteSession(id: id) }
        #expect(await store.listSessions().count == 1)
    }
}
