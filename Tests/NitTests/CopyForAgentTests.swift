import AppKit
import AVFoundation
import Carbon.HIToolbox
import SwiftUI
import Testing
@testable import NitKit

@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<1500 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
}

/// Answers once the test lets it.
private final class GatedWhisper: WhisperTranscribing, @unchecked Sendable {
    let gate = RenderGate()
    private let answer: Result<[TimedSpeech], NitError>

    init(_ answer: Result<[TimedSpeech], NitError>) { self.answer = answer }

    func transcribe(_ samples: [Float]) async throws -> [TimedSpeech] {
        await gate.pass()
        return try answer.get()
    }

    var backend: WhisperModelManager.Backend {
        .init(fetch: { variant, base, _ in
            let folder = WhisperModelManager.modelFolder(variant, in: base)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appending(path: ".renn-complete"))
        }, load: { [self] _, _ in self })
    }
}

private final class RefusingPasteboard: NSPasteboard {
    override func setString(_ string: String, forType dataType: PasteboardType) -> Bool { false }
}

@MainActor private final class Drawing {
    var onDraw: () async throws -> Void = {}
    var isCancelled = false
}

extension SessionStore {
    /// Keeps every other request waiting until `end` is signaled, like a disk that is slow to wake up.
    fileprivate func stall(until end: DispatchSemaphore, onStart: @Sendable () -> Void) {
        onStart()
        _ = end.wait(timeout: .now() + 10)
    }
}

extension LiveSessionTests {
@MainActor
@Suite struct CopyForAgentTests {
    private let drawing = Drawing()

    /// Draws a pin with `note` on it, and quits afterwards, which gives the shortcuts back.
    private func withSession(
        note: String = "",
        whisper: GatedWhisper = GatedWhisper(.success([])),
        copiesOnEnd: Bool = false,
        rendering: RenderGate? = nil,
        _ body: @MainActor (SessionController, SessionStore, NSPasteboard) async throws -> Void
    ) async throws {
        let display = CGMainDisplayID()
        var environment = SessionEnvironment(hasScreenRecording: true, captureDisplay: { _ in
            let context = CGContext(
                data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )!
            return FreezeFrame(image: context.makeImage()!, displayID: display)
        })
        environment.whisper = whisper.backend
        if let rendering {
            environment.renderBrief = { session, _ in
                await rendering.pass()
                return "Brief of \(session.pins.map(\.note))"
            }
        }
        environment.cloudKey = { _ in .missing }
        environment.annotate = { [drawing] _ in
            do { try await drawing.onDraw() } catch { Issue.record(error) }
            return drawing.isCancelled ? nil : PinDraft(note: note, noteAnchor: note.isEmpty ? nil : NormalizedPoint(x: 0.5, y: 0.5))
        }
        try await withController(environment, configure: { $0.autoCopyWalkthroughOnEnd = copiesOnEnd }) { controller, store, pasteboard in
            controller.quitPatience = .milliseconds(50)
            controller.review.present = { _ in }
            try await body(controller, store, pasteboard)
            await whisper.gate.open()
            controller.review.close()
            await controller.prepareToQuit()
        }
    }

    private func speak(into controller: SessionController) throws {
        controller.voice.beginClip(continuous: true)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: PCMResampler.outputFormat, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        for index in 0..<16_000 { buffer.floatChannelData![0][index] = 0.2 * sin(Float(index) * 0.09) }
        controller.voice.append(buffer, startingAt: Date() - 1)
    }

    private func waitForFailure(in controller: SessionController) async -> (title: String, reason: String)? {
        await waitUntil { if case .failed = controller.copyToast.state { true } else { controller.copyToast.state == .copied } }
        guard case .failed(let title, let reason) = controller.copyToast.state else {
            Issue.record("Shows \(String(describing: controller.copyToast.state))")
            return nil
        }
        return (title, reason)
    }

    private func onlySession(_ store: SessionStore) async throws -> SessionSummary {
        try #require(await store.listSessions().first)
    }

    /// The welcome guide can be opened while a pin is still on its way.
    @Test func theGuidesSampleIsNeverReplacedByAnEarlierCopy() async throws {
        let rendering = RenderGate()
        try await withSession(note: "Real", rendering: rendering) { controller, store, pasteboard in
            controller.pinIssue()
            await rendering.waitUntilStarted()
            let asked = controller.copyBrief(try await onlySession(store).id)
            let guide = controller.onboardingHost()
            #expect(guide.onCopy("Sample"))
            await rendering.open()
            #expect(await asked.value == false)
            try await Task.sleep(for: .milliseconds(100))
            #expect(pasteboard.string(forType: .string) == "Sample")
            #expect(controller.copyToast.state == nil && controller.errorMessage == nil)

            object_setClass(pasteboard, RefusingPasteboard.self)
            defer { object_setClass(pasteboard, NSPasteboard.self) }
            #expect(!guide.onCopy("Refused"))
        }
    }

    @Test func aQuickPinGoesStraightToTheClipboard() async throws {
        try await withSession(note: "Key lin_api_AbC123dEf456 shows") { controller, store, pasteboard in
            drawing.onDraw = { #expect(controller.liveSession?.isQuickPin == true) }
            controller.pinIssue()
            await waitUntil { controller.copyToast.state == .copied }
            #expect(controller.copyToast.state == .copied && controller.liveSession == nil && controller.review.model == nil)
            let copied = try #require(pasteboard.string(forType: .string))
            #expect(copied.contains("Key [REDACTED] shows") && !copied.contains("lin_api_"))
            #expect(controller.copyToast.panel?.canBecomeKey == false && controller.copyToast.panel?.styleMask.contains(.nonactivatingPanel) == true)

            // Nothing the menubar's own Copy wouldn't.
            let id = try await onlySession(store).id
            #expect(await controller.copyBrief(id).value)
            #expect(pasteboard.string(forType: .string) == copied)

            controller.copyToast.review()
            await waitUntil { controller.review.model != nil }
            #expect(controller.review.model?.session.id == id && controller.copyToast.state == nil)
        }
    }

    @Test func aSpokenQuickPinIsCopiedOnlyOnceItsWordsAreThere() async throws {
        let whisper = GatedWhisper(.success([TimedSpeech(start: 0, end: 1, text: "The logo is blurry.")]))
        try await withSession(whisper: whisper) { controller, _, pasteboard in
            drawing.onDraw = { try speak(into: controller) }
            controller.pinIssue()
            await whisper.gate.waitUntilStarted()
            await waitUntil { controller.copyToast.state != nil }
            #expect(controller.copyToast.state == .transcribing("Transcribing pin…"))
            #expect(pasteboard.string(forType: .string) == nil)
            // Closing it says nothing about the copy, which still says when it is there.
            controller.copyToast.hide()

            await whisper.gate.open()
            await waitUntil { controller.copyToast.state == .copied }
            #expect(pasteboard.string(forType: .string)?.contains("The logo is blurry.") == true)
            #expect(controller.review.model == nil)
        }
    }

    @Test(arguments: ["speech", "disk"])
    func whatWentWrongIsNeverCalledCopied(cause: String) async throws {
        let whisper = GatedWhisper(.failure(.transcriptionFailed("The model stopped.")))
        await whisper.gate.open()
        try await withSession(note: "Typed too", whisper: whisper) { controller, store, pasteboard in
            drawing.onDraw = {
                if cause == "speech" { return try speak(into: controller) }
                let sessions = store.baseURL.appending(path: "sessions")
                for folder in try FileManager.default.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil) {
                    try FileManager.default.removeItem(at: folder)
                }
            }
            controller.pinIssue()
            let failure = try #require(await waitForFailure(in: controller))
            #expect(failure.title == "Pin not copied" && !failure.reason.isEmpty)
            if cause == "speech" { #expect(failure.reason.contains("The model stopped.")) }
            #expect(pasteboard.string(forType: .string) == nil && controller.review.model == nil)
        }
    }

    @Test func openingReviewMeanwhileLeavesTheCopyToTheUser() async throws {
        let whisper = GatedWhisper(.success([TimedSpeech(start: 0, end: 1, text: "The logo is blurry.")]))
        try await withSession(whisper: whisper) { controller, _, pasteboard in
            drawing.onDraw = { try speak(into: controller) }
            controller.pinIssue()
            await waitUntil { controller.copyToast.state != nil }
            controller.copyToast.review()
            await waitUntil { controller.review.model != nil }
            await whisper.gate.open()
            await waitUntil { controller.transcribingSessionIDs.isEmpty }
            try await Task.sleep(for: .milliseconds(50))
            #expect(pasteboard.string(forType: .string) == nil && controller.copyToast.state == nil)
            #expect(await controller.review.model?.copyBrief().value == true)
            #expect(pasteboard.string(forType: .string)?.contains("The logo is blurry.") == true)
        }
    }

    @Test func aNewerCopyIsNeverReplaced() async throws {
        let whisper = GatedWhisper(.success([TimedSpeech(start: 0, end: 1, text: "The logo is blurry.")]))
        try await withSession(whisper: whisper) { controller, store, pasteboard in
            let other = try await store.createSession().id
            try await store.addPin(PinItem(title: "Other", appName: "Chrome"), annotatedPNG: nil, croppedPNG: nil, sessionID: other)
            drawing.onDraw = { try speak(into: controller) }
            controller.pinIssue()
            await waitUntil { controller.copyToast.state != nil }
            #expect(await controller.copyBrief(other).value)
            await whisper.gate.open()
            await waitUntil { controller.copyToast.state == nil }
            #expect(pasteboard.string(forType: .string)?.contains("Other") == true && controller.copyToast.state == nil)
        }
    }

    @Test(arguments: ["delete", "review", "session", "quit"])
    func aCopyCalledOffWhileItIsRenderedNeverArrives(by cause: String) async throws {
        let rendering = RenderGate()
        try await withSession(note: "Header is cramped", rendering: rendering) { controller, store, pasteboard in
            controller.pinIssue()
            await rendering.waitUntilStarted()
            let id = try await onlySession(store).id
            switch cause {
            case "delete":
                controller.deleteSession(id)
                while await !store.listSessions().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            case "review":
                controller.openReview(id)
                await waitUntil { controller.review.model != nil }
                let model = try #require(controller.review.model)
                model.binding(model.session.pins[0].id, \.isSelectedForExport, default: true).wrappedValue = false
                await model.saveEdits()
            case "session":
                controller.startSession()
                await waitUntil { controller.liveSession != nil }
            default: #expect(await controller.prepareToQuit())
            }
            await rendering.open()
            try await Task.sleep(for: .milliseconds(100))
            #expect(pasteboard.string(forType: .string) == nil && controller.copyToast.state == nil)
        }
    }

    @Test(arguments: [true, false])
    func startingAnotherCallsOffACopyEvenBeforeItsFolderExists(isQuickPin: Bool) async throws {
        let rendering = RenderGate()
        try await withSession(note: "Header is cramped", rendering: rendering) { controller, store, pasteboard in
            controller.pinIssue()
            await rendering.waitUntilStarted()
            await waitUntil { controller.captureTask == nil }

            let end = DispatchSemaphore(value: 0)
            await withCheckedContinuation { started in
                Task.detached { await store.stall(until: end) { started.resume() } }
            }
            drawing.isCancelled = true
            if isQuickPin { controller.pinIssue() } else { controller.startSession() }
            try await Task.sleep(for: .milliseconds(20))
            await rendering.open()
            try await Task.sleep(for: .milliseconds(100))
            #expect(controller.liveSession == nil)
            #expect(pasteboard.string(forType: .string) == nil && controller.copyToast.state == nil)

            end.signal()
            await waitUntil { isQuickPin ? controller.captureTask == nil : controller.liveSession != nil }
            try await Task.sleep(for: .milliseconds(50))
            #expect((controller.liveSession == nil) == isQuickPin)
            #expect(pasteboard.string(forType: .string) == nil && controller.copyToast.state == nil)
        }
    }

    @Test func openingReviewKeepsACopyTheUserAskedFor() async throws {
        let rendering = RenderGate()
        try await withSession(note: "Header is cramped", rendering: rendering) { controller, store, pasteboard in
            controller.pinIssue()
            await rendering.waitUntilStarted()
            let id = try await onlySession(store).id
            let copy = controller.copyBrief(id)
            controller.openReview(id)
            await waitUntil { controller.review.model != nil }
            await rendering.open()
            #expect(await copy.value)
            #expect(pasteboard.string(forType: .string)?.contains("Header is cramped") == true)
        }
    }

    @Test func aSecondQuickPinCallsOffTheCopyOfTheFirst() async throws {
        let whisper = GatedWhisper(.success([TimedSpeech(start: 0, end: 1, text: "The logo is blurry.")]))
        try await withSession(note: "Header is cramped", whisper: whisper) { controller, _, pasteboard in
            drawing.onDraw = { try speak(into: controller) }
            controller.pinIssue()
            await whisper.gate.waitUntilStarted()
            await waitUntil { controller.copyToast.state != nil && controller.captureTask == nil }

            drawing.onDraw = {
                #expect(controller.copyToast.state == nil)
                await whisper.gate.open()
                await waitUntil { controller.transcribingSessionIDs.isEmpty }
                try await Task.sleep(for: .milliseconds(100))
                #expect(pasteboard.string(forType: .string) == nil && controller.copyToast.state == nil)
            }
            controller.pinIssue()
            await waitUntil { controller.copyToast.state == .copied }
            let copied = try #require(pasteboard.string(forType: .string))
            #expect(copied.contains("Header is cramped") && !copied.contains("The logo is blurry."))
        }
    }

    @Test func aPasswordSaidOutLoudIsNeverCopied() async throws {
        let whisper = GatedWhisper(.success([
            TimedSpeech(start: 0, end: 0.4, text: "The logo is blurry. My password is"),
            TimedSpeech(start: 0.4, end: 0.9, text: "Hunter2, and the password is hidden."),
        ]))
        await whisper.gate.open()
        try await withSession(whisper: whisper) { controller, _, pasteboard in
            drawing.onDraw = { try speak(into: controller) }
            controller.pinIssue()
            await waitUntil { controller.copyToast.state == .copied }
            let copied = try #require(pasteboard.string(forType: .string))
            #expect(!copied.localizedCaseInsensitiveContains("hunter") && copied.contains("the password is hidden"))
            #expect(copied.contains("The logo is blurry"))
        }
    }

    @Test(arguments: [false, true])
    func wordsThatWereNeverSavedAreNotCalledCopied(afterSome: Bool) async throws {
        let whisper = GatedWhisper(.success([TimedSpeech(start: 0, end: 1, text: "The logo is blurry.")]))
        await whisper.gate.open()
        try await withSession(note: "Typed too", whisper: whisper) { controller, store, pasteboard in
            drawing.onDraw = {
                if afterSome {
                    try speak(into: controller)
                    controller.voice.stop()
                }
                let id = try await onlySession(store).id
                // Nothing can be written where a folder is.
                try FileManager.default.createDirectory(
                    at: store.audioClipURL(afterSome ? 2 : 1, sessionID: id), withIntermediateDirectories: false
                )
                try speak(into: controller)
            }
            controller.pinIssue()
            let failure = try #require(await waitForFailure(in: controller))
            #expect(failure.title == "Pin not copied" && failure.reason.contains("couldn’t be saved"))
            #expect(pasteboard.string(forType: .string) == nil)
            #expect(try await onlySession(store).transcriptionStatus == (afterSome ? .partial : .failed))
        }
    }

    @Test(arguments: [false, true])
    func aSessionThatCouldNotBeFinishedIsNotCalledCopied(afterTranscribing: Bool) async throws {
        let whisper = GatedWhisper(.success([TimedSpeech(start: 0, end: 1, text: "The logo is blurry.")]))
        try await withSession(note: "Header is cramped", whisper: whisper) { controller, store, pasteboard in
            func blockBundle() async throws {
                let bundle = store.directory(for: try await onlySession(store).id).appending(path: "bundle.md")
                try? FileManager.default.removeItem(at: bundle)
                try FileManager.default.createDirectory(at: bundle.appending(path: "taken"), withIntermediateDirectories: true)
            }
            drawing.onDraw = { if afterTranscribing { try speak(into: controller) } else { try await blockBundle() } }
            controller.pinIssue()
            if afterTranscribing {
                await whisper.gate.waitUntilStarted()
                try await blockBundle()
                await whisper.gate.open()
            }
            let failure = try #require(await waitForFailure(in: controller))
            #expect(failure.title == "Pin not copied" && !failure.reason.isEmpty)
            #expect(pasteboard.string(forType: .string) == nil)
        }
    }

    @Test func whatTheUserCopiedElsewhereMeanwhileStays() async throws {
        let whisper = GatedWhisper(.success([TimedSpeech(start: 0, end: 1, text: "The logo is blurry.")]))
        try await withSession(whisper: whisper) { controller, _, pasteboard in
            drawing.onDraw = { try speak(into: controller) }
            controller.pinIssue()
            await waitUntil { controller.copyToast.state != nil }
            pasteboard.clearContents()
            pasteboard.setString("From another app", forType: .string)
            await whisper.gate.open()
            let failure = try #require(await waitForFailure(in: controller))
            #expect(failure.title == "Pin not copied" && failure.reason == "You copied something else while transcribing.")
            #expect(pasteboard.string(forType: .string) == "From another app")
            controller.copyToast.review()
            await waitUntil { controller.review.model != nil }
            #expect(controller.review.model != nil)
        }
    }

    @Test func anEmptyWalkthroughLeavesTheClipboardAlone() async throws {
        try await withSession(copiesOnEnd: true) { controller, store, pasteboard in
            pasteboard.setString("From another app", forType: .string)
            controller.startSession()
            await waitUntil { controller.liveSession != nil }
            controller.endSession()
            await waitUntil { controller.liveSession == nil }
            try await Task.sleep(for: .milliseconds(150))
            #expect(try await onlySession(store).endedAt != nil)
            #expect(pasteboard.string(forType: .string) == "From another app")
            #expect(controller.copyToast.state == nil && controller.review.model == nil)
        }
    }

    @Test(arguments: [false, true])
    func aSessionEndsInReviewUnlessItIsAutoCopied(copies: Bool) async throws {
        let whisper = GatedWhisper(.success([TimedSpeech(start: 0, end: 1, text: "The logo is blurry.")]))
        try await withSession(note: "Header is cramped", whisper: whisper, copiesOnEnd: copies) { controller, store, pasteboard in
            drawing.onDraw = { #expect(controller.liveSession?.isQuickPin == false) }
            controller.startSession()
            await waitUntil { controller.liveSession != nil }
            try speak(into: controller)
            controller.pinIssue()
            await controller.captureTask?.value
            // Done goes back to the session, however it is going to end.
            #expect(controller.liveSession?.pinCount == 1 && controller.liveSession?.copiesOnEnd == copies)
            controller.endSession()
            if copies {
                await waitUntil { controller.copyToast.state != nil }
                #expect(controller.copyToast.state == .transcribing("Transcribing walkthrough…"))
                #expect(pasteboard.string(forType: .string) == nil)
                await whisper.gate.open()
                await waitUntil { controller.copyToast.state == .copied }
                let copied = try #require(pasteboard.string(forType: .string))
                #expect(copied.contains("Header is cramped") && copied.contains("The logo is blurry."))
                #expect(controller.review.model == nil)
            } else {
                await waitUntil { controller.review.model != nil }
                #expect(controller.review.model?.session.id == (try await onlySession(store)).id)
                await whisper.gate.open()
                await waitUntil { controller.transcribingSessionIDs.isEmpty }
                #expect(pasteboard.string(forType: .string) == nil && controller.copyToast.state == nil)
            }
        }
    }

    /// ⌘C stays the text fields' own.
    @Test func commandShiftCCopiesFromReviewOnceItIsTranscribed() async throws {
        try await withSession { controller, store, pasteboard in
            let id = try await store.createSession().id
            try await store.addPin(PinItem(title: "First", appName: "Chrome"), annotatedPNG: nil, croppedPNG: nil, sessionID: id)
            let model = SessionReviewModel(
                session: try await store.loadSession(id: id), directory: store.directory(for: id), totalBytes: 0,
                groupIssues: false, actions: controller.reviewActions(for: id), isTranscribing: true
            )
            let window = EditableWindow.onCanvas(title: "", size: NSSize(width: 1000, height: 700), minSize: .zero)
            window.contentView = NSHostingView(rootView: SessionReviewView(model: model))
            @MainActor func press(_ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
                window.contentView?.layoutSubtreeIfNeeded()
                return try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: UInt16(kVK_ANSI_C)
                ))
            }
            #expect(!window.performKeyEquivalent(with: try press([.command, .shift])))
            model.showTranscription(isRunning: false, notice: nil)
            try await Task.sleep(for: .milliseconds(50))
            #expect(pasteboard.string(forType: .string) == nil)
            #expect(window.performKeyEquivalent(with: try press([.command, .shift])))
            await waitUntil { pasteboard.string(forType: .string) != nil }
            #expect(pasteboard.string(forType: .string)?.contains("First") == true)
            #expect(EditingShortcuts.action(for: try press(.command), in: window) == #selector(NSText.copy(_:)))
            #expect(EditingShortcuts.action(for: try press([.command, .shift]), in: window) == nil)
        }
    }

    @Test func theToastWaitsForThePointerToLeave() async throws {
        let toast = CopyToastController(lifetime: .milliseconds(40))
        toast.show(.transcribing("Transcribing pin…")) {}
        try await Task.sleep(for: .milliseconds(100))
        #expect(toast.state == .transcribing("Transcribing pin…"))
        toast.show(.copied) {}
        toast.hover(true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(toast.state == .copied)
        toast.hover(false)
        await waitUntil { toast.state == nil }
        #expect(toast.state == nil)
    }
}
}

@Suite struct AutoCopySettingTests {
    @Test func settingsSavedBeforeItExistedLeaveItOff() throws {
        let name = "nit.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = SettingsStore(defaults: defaults)
        var settings = NitSettings()
        settings.linearTeamKey = "ENG"
        try store.save(settings)
        var saved = try #require(defaults.dictionary(forKey: "renn.settings"))
        #expect(saved.removeValue(forKey: "autoCopyWalkthroughOnEnd") as? Bool == false)
        defaults.set(saved, forKey: "renn.settings")
        #expect(store.load() == settings)

        settings.autoCopyWalkthroughOnEnd = true
        try store.save(settings)
        #expect(store.load().autoCopyWalkthroughOnEnd)
    }
}
