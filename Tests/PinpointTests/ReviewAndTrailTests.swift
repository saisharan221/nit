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
            PinItem(index: 1, title: "One", appName: "Chrome", reproSteps: [open, save]),
            PinItem(index: 2, title: "Two", appName: "Chrome", reproSteps: [open, save, pinned1, menu]),
            // Back to back: only Pin #2 itself happened since.
            PinItem(index: 3, title: "Three", appName: "Chrome", reproSteps: [open, save, pinned1, menu, pinned2]),
        ]
    }

    @Test func laterPinsShowOnlyNewSteps() {
        let sections = sections(pins)
        #expect(sections.count == 3)
        #expect(sections[0].contains("**Repro Trail:**"))
        #expect(sections[0].contains("Opened Overview") && sections[0].contains("Clicked Save"))

        #expect(sections[1].contains("**Steps since Pin #1:**\n\n1. "))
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
        #expect(sections(pins)[1].contains("**Steps since Pin #1:**\n\n1. "))
        #expect(sections(pins)[1].contains("Clicked Menu"))
    }

    @Test func matchesTheSameStepSavedUnderAnotherID() {
        let copy = step("Clicked Save", at: 5)
        let again = step("Clicked Save", at: 9)
        let pins = [
            PinItem(index: 1, appName: "Chrome", reproSteps: [save]),
            PinItem(index: 2, appName: "Chrome", reproSteps: [copy, again]),
        ]
        #expect(sections(pins)[1].components(separatedBy: "Clicked Save").count == 2)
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
                onCopyBrief: { [self] in briefs += 1 },
                onCopyPin: { [self] in self.pins.append($0) },
                onShipToLinear: { _, _ in QASession(id: "s") },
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
        (5, 5, "Copy 5 Pins", "Copied 5 Pins"),
        (5, 3, "Copy 3 of 5 Pins", "Copied 3 Pins"),
        (5, 1, "Copy 1 of 5 Pins", "Copied Pin"),
        (1, 1, "Copy Pin", "Copied Pin"),
        (5, 0, "Copy 0 of 5 Pins", "Copied 0 Pins"),
    ])
    func labelsSayHowManyPinsAreCopied(total: Int, selected: Int, label: String, confirmation: String) {
        let model = CopyHost().model(pins(total, selected: selected))
        #expect(model.copyLabel == label)
        #expect(SessionReviewModel.copiedLabel(model.selectedCount) == confirmation)
    }

    @Test func labelFollowsTheCheckboxes() {
        let model = CopyHost().model(pins(3, selected: 3))
        model.binding(model.session.pins[1].id, \.isSelectedForExport, default: true).wrappedValue = false
        #expect(model.copyLabel == "Copy 2 of 3 Pins")
    }

    @Test func copyPinCopiesOnlyThatPinAfterSavingEdits() async {
        let host = CopyHost()
        let model = host.model(pins(3, selected: 1))
        let id = model.session.pins[2].id
        model.binding(id, \.note, default: "").wrappedValue = "Edited"
        #expect(await model.copyPin(id))
        #expect(host.saved == [id])
        #expect(host.pins == [id])
        #expect(host.briefs == 0)

        #expect(await model.copyBrief())
        #expect(host.briefs == 1 && host.pins == [id])
    }
}
