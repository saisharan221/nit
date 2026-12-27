import Foundation
import Testing
@testable import PinpointKit

private let start = Date(timeIntervalSince1970: 1_798_000_000)
private let directory = URL(fileURLWithPath: "/tmp/s")

private func step(_ summary: String, at seconds: Double, kind: ActionKind = .click) -> ActionEvent {
    ActionEvent(timestamp: start + seconds, kind: kind, appName: "Chrome", summary: summary)
}

/// The text of every pin's section, in order.
private func sections(_ pins: [PinItem], selectedOnly: Bool = true) -> [String] {
    let session = QASession(id: "s", startedAt: start, endedAt: start + 60, pins: pins)
    return Array(MarkdownExporter.renderSession(session, sessionDirectory: directory, selectedOnly: selectedOnly)
        .components(separatedBy: "\n\n---\n\n").dropFirst())
}

// MARK: - Repro trails

@Suite struct DeltaTrailTests {
    private let open = step("Opened Overview", at: 1)
    private let save = step("Clicked Save", at: 5)
    private let menu = step("Clicked Menu", at: 15)
    private let pinned1 = step("Pinned an issue", at: 10, kind: .pin)
    private let pinned2 = step("Pinned an issue", at: 20, kind: .pin)

    private var pins: [PinItem] {
        [
            PinItem(index: 1, createdAt: start + 10, title: "One", appName: "Chrome", reproSteps: [open, save]),
            PinItem(index: 2, createdAt: start + 20, title: "Two", appName: "Chrome", reproSteps: [open, save, pinned1, menu]),
            // Back to back: only Pin #2 itself happened since.
            PinItem(index: 3, createdAt: start + 21, title: "Three", appName: "Chrome", reproSteps: [open, save, pinned1, menu, pinned2]),
        ]
    }

    @Test func laterPinsShowOnlyNewSteps() {
        let sections = sections(pins)
        #expect(sections.count == 3)
        #expect(sections[0].contains("**Repro Trail:**"))
        #expect(sections[0].contains("Opened Overview") && sections[0].contains("Clicked Save"))

        #expect(sections[1].contains("**Steps since Highlight #1:**\n\n1. "))
        #expect(sections[1].contains("Clicked Menu"))
        #expect(!sections[1].contains("Repro Trail") && !sections[1].contains("Clicked Save") && !sections[1].contains("Pinned"))

        #expect(!sections[2].contains("Steps since") && !sections[2].contains("Repro Trail") && !sections[2].contains("Clicked"))
    }

    @Test func aPinOnItsOwnKeepsItsFullTrail() {
        let markdown = MarkdownExporter.renderPin(pins[2], sessionDirectory: directory)
        #expect(markdown.contains("**Repro Trail:**"))
        for summary in ["Opened Overview", "Clicked Save", "Clicked Menu"] { #expect(markdown.contains(summary)) }
        #expect(LinearClient.description(of: pins[1], directory: directory, assetURLs: [:]).contains("Clicked Save"))
    }

    @Test func skippedPinsDontHideTheirSteps() {
        var pins = pins
        pins[0].isSelectedForExport = false
        #expect(sections(pins)[0].contains("**Repro Trail:**"))
        #expect(sections(pins)[0].contains("Clicked Save"))

        pins[0].isSelectedForExport = true
        pins[1].isSelectedForExport = false
        #expect(sections(pins)[1].contains("**Steps since Highlight #1:**\n\n1. "))
        #expect(sections(pins)[1].contains("Clicked Menu"))
    }

    @Test func distinctStepsInTheSameMillisecondAreAllShown() {
        let twin = step("Clicked Save", at: 5)
        let late = step("Clicked Save", at: 5)
        let again = step("Clicked Save", at: 15)
        let againTwin = step("Clicked Save", at: 15)
        let sections = sections([
            PinItem(index: 1, createdAt: start + 10, appName: "Chrome", reproSteps: [save, twin]),
            // `late` was still being inspected when Pin #1 was saved.
            PinItem(index: 2, createdAt: start + 20, appName: "Chrome", reproSteps: [save, twin, late, again, againTwin]),
        ])
        #expect(sections[0].components(separatedBy: "Clicked Save").count - 1 == 2)

        let groups = sections[1].components(separatedBy: "**Steps since Highlight #1:**")
        #expect(groups.count == 2)
        #expect(groups[0].contains("**Earlier steps:**\n\n1. "))
        #expect(groups[0].components(separatedBy: "Clicked Save").count - 1 == 1)
        #expect(groups[1].components(separatedBy: "Clicked Save").count - 1 == 2)
    }

    @Test func aDelayedEarlierStepIsNeverCalledSince() {
        let sections = sections([
            PinItem(index: 1, createdAt: start + 10, appName: "Chrome", reproSteps: [open]),
            PinItem(index: 2, createdAt: start + 20, appName: "Chrome", reproSteps: [open, save]),
        ])
        #expect(sections[1].contains("**Earlier steps:**\n\n1. "))
        #expect(!sections[1].contains("Steps since"))
    }
}

// MARK: - Removing telemetry

@MainActor
@Suite struct RemovingTelemetryTests {
    @Test func removedReportsAreGoneFromDiskAndEveryExport() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "pinpoint-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = SessionStore(baseURL: base)
        let id = try await store.createSession().id
        func request(_ name: String) -> FailedRequestSummary {
            FailedRequestSummary(method: "GET", url: "https://a.com/\(name)", statusCode: 500, timestamp: start, snippet: "\(name) snippet")
        }
        let pin = try await store.addPin(
            PinItem(appName: "Chrome", consoleErrors: ["same", "private", "same"],
                    failedRequests: [request("one"), request("two")], componentHint: "SecretBar"),
            annotatedPNG: nil, croppedPNG: nil, sessionID: id
        )
        let model = SessionReviewModel(
            session: try await store.loadSession(id: id), directory: store.directory(for: id), totalBytes: 0, groupIssues: false,
            actions: SessionReviewActions(
                onUpdatePin: { try await store.updatePin($0, sessionID: id) },
                onDeletePin: { _ in },
                onBeginCopy: { 0 },
                onCopyBrief: { _, _ in true },
                onCopyPin: { _, _, _ in true },
                onShipToLinear: { _, _, _ in QASession(id: id) },
                onOpenFolder: {},
                onReexportBundle: {
                    try await store.finalizeSession(id: id) { MarkdownExporter.renderSession($0, sessionDirectory: $1) }
                }
            )
        )
        model.removeConsoleError(at: 1, from: pin.id)
        model.removeConsoleError(at: 1, from: pin.id)
        model.removeFailedRequest(at: 0, from: pin.id)
        model.removeComponentHint(from: pin.id)
        // Out of range, as after a double click.
        model.removeFailedRequest(at: 5, from: pin.id)
        await model.saveEdits()
        #expect(model.errorMessage == nil)

        let saved = try await store.loadSession(id: id).pins[0]
        #expect(saved.consoleErrors == ["same"])
        #expect(saved.failedRequests.map(\.snippet) == ["two snippet"])
        #expect(saved.componentHint == nil)
        let bundle = try String(contentsOf: store.directory(for: id).appending(path: "bundle.md"), encoding: .utf8)
        #expect(bundle.contains("two snippet"))
        for removed in ["private", "one snippet", "SecretBar"] { #expect(!bundle.contains(removed)) }
    }
}

// MARK: - Copying

@MainActor
private final class CopyHost {
    var briefs = 0
    var pins: [PinItem.ID] = []
    var saved: [PinItem.ID] = []

    func model(_ pins: [PinItem]) -> SessionReviewModel {
        SessionReviewModel(
            session: QASession(id: "s", pins: pins), directory: directory, totalBytes: 0, groupIssues: false,
            actions: SessionReviewActions(
                onUpdatePin: { [self] in saved.append($0.id) },
                onDeletePin: { _ in },
                onBeginCopy: { 0 },
                onCopyBrief: { [self] _, _ in briefs += 1; return true },
                onCopyPin: { [self] _, id, _ in self.pins.append(id); return true },
                onShipToLinear: { _, _, _ in QASession(id: "s") },
                onOpenFolder: {},
                onReexportBundle: {}
            )
        )
    }
}

@MainActor
@Suite struct ReviewCopyTests {
    private func pins(_ count: Int, selected: Int) -> [PinItem] {
        (0..<count).map { PinItem(index: $0 + 1, appName: "Chrome", isSelectedForExport: $0 < selected) }
    }

    @Test(arguments: [
        (5, 5, "Walkthrough", true),
        (5, 3, "3 Highlights", true),
        (5, 1, "1 Highlight", true),
        (1, 1, "Walkthrough", true),
        (5, 0, "0 Highlights", false),
        // Nothing was said or recorded either.
        (0, 0, "Walkthrough", false),
    ])
    func labelsSayExactlyWhatIsCopied(total: Int, selected: Int, subject: String, canCopy: Bool) {
        let model = CopyHost().model(pins(total, selected: selected))
        #expect(model.copySubject == subject)
        #expect(model.canCopy == canCopy)
    }

    @Test func labelFollowsTheCheckboxes() {
        let model = CopyHost().model(pins(3, selected: 3))
        model.binding(model.session.pins[1].id, \.isSelectedForExport, default: true).wrappedValue = false
        #expect(model.copySubject == "2 Highlights")
    }

    @Test func copyPinCopiesOnlyThatPinAfterSavingEdits() async {
        let host = CopyHost()
        let model = host.model(pins(3, selected: 1))
        let id = model.session.pins[2].id
        model.binding(id, \.note, default: "").wrappedValue = "Edited"
        #expect(await model.copyPin(id).value)
        #expect(host.saved == [id])
        #expect(host.pins == [id])
        #expect(host.briefs == 0)

        #expect(await model.copyBrief().value)
        #expect(host.briefs == 1 && host.pins == [id])
    }
}
