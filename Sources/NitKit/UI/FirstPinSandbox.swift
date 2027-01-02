import AppKit
import SwiftUI

/// A pin on a made-up page, drawn and copied like a real one. Nothing is captured or saved.
@MainActor
final class FirstPinSandbox: ObservableObject {
    static let stage = CGSize(width: 508, height: 232)
    /// Shown in the empty note, and copied for whoever only draws.
    static let suggestion = "Button overlaps price — align right"

    let canvas = AnnotationCanvas(bounds: stage, tool: .sketch)
    @Published var note = ""
    /// What the clipboard got. Nil until then.
    @Published private(set) var copiedBrief: String?
    @Published private(set) var isCopyRefused = false
    private let onCopy: @MainActor (String) -> Bool

    /// - Parameter onCopy: Puts text on the clipboard. False when it didn't get there.
    init(onCopy: @escaping @MainActor (String) -> Bool) {
        self.onCopy = onCopy
    }

    /// Pressing Return through the guide never touches the clipboard.
    var canCopy: Bool { copiedBrief == nil && (!canvas.marks.isEmpty || !trimmedNote.isEmpty) }

    private var trimmedNote: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }

    func copy() {
        guard canCopy else { return }
        let brief = Self.brief(note: trimmedNote.isEmpty ? Self.suggestion : trimmedNote)
        isCopyRefused = !onCopy(brief)
        if !isCopyRefused { copiedBrief = brief }
    }

    func startOver() {
        canvas.clear()
        note = ""
        copiedBrief = nil
    }

    /// In the words of a real export, which say it is a sample, so no agent goes looking for the bug.
    static func brief(note: String) -> String {
        let pin = PinItem(
            index: 1, type: .uxPolish, title: VoiceFeedbackStructurer.title(from: note), note: note,
            appName: "Renn welcome guide", windowTitle: "Sample billing page"
        )
        return MarkdownExporter.renderPin(pin, sessionDirectory: URL(filePath: "/")) + "\n"
    }
}

struct FirstPinStep: View {
    @ObservedObject var sandbox: FirstPinSandbox
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isCopied = sandbox.copiedBrief != nil
        VStack(spacing: 0) {
            StepHeading(
                title: isCopied ? "That’s a pin" : "Try your first pin",
                detail: isCopied
                    ? "A real one also brings the screenshot, the page and your last steps."
                    : "That button is in the wrong place. Circle it, say why, press ↵."
            )
            SandboxStage(sandbox: sandbox, canvas: sandbox.canvas, isCopied: isCopied)
            ZStack(alignment: .top) {
                if let brief = sandbox.copiedBrief {
                    BriefPreview(brief: brief).transition(.offset(y: -6).combined(with: .opacity))
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        SandboxNote(sandbox: sandbox, canvas: sandbox.canvas)
                        if sandbox.isCopyRefused { InlineError(message: "The clipboard didn’t accept the copy. Press ↵ to try again.") }
                    }
                    .transition(.opacity)
                }
            }
            .padding(.top, 12)
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.22), value: sandbox.copiedBrief)
    }
}

/// The page, whatever is drawn on it, and the dock, layered as on a frozen screen. Typing the note redraws none of it.
private struct SandboxStage: View {
    private nonisolated static let coordinates = "stage"

    let sandbox: FirstPinSandbox
    @ObservedObject var canvas: AnnotationCanvas
    let isCopied: Bool
    @State private var dockFrame: CGRect?

    var body: some View {
        ZStack(alignment: .top) {
            Well(fill: NitTheme.mat, cornerRadius: 12, depth: 3)
            BillingCard().padding(.top, 20)
            if !isCopied {
                DrawingSurface(canvas: canvas, controlFrames: [dockFrame].compactMap(\.self))
                    .accessibilityElement()
                    .accessibilityLabel("Sample billing page. The Upgrade button covers part of the price.")
            }
            MarksLayer(canvas: canvas, isFrozenScreen: false)
            Group {
                if isCopied {
                    CopiedPill(onRetry: sandbox.startOver).transition(.scale(scale: 0.9).combined(with: .opacity))
                } else {
                    SandboxDock(sandbox: sandbox, canvas: canvas)
                        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.coordinates)) }) { dockFrame = $0 }
                        .transition(.opacity)
                }
            }
            // Out of the way while the pen passes under it.
            .opacity(canvas.draft == nil ? 1 : 0.35)
            .animation(.easeOut(duration: 0.12), value: canvas.draft == nil)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 14)
        }
        .coordinateSpace(.named(Self.coordinates))
        .frame(width: canvas.bounds.width, height: canvas.bounds.height)
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
    }
}

/// A plan card nobody would ship: the button sits on the price instead of at the right edge.
private struct BillingCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Pro plan").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("Billed monthly").font(.system(size: 11)).foregroundStyle(NitTheme.inkSecondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text("$29").font(.system(size: 28, weight: .semibold)).tracking(-0.6)
                Text("/mo").font(.system(size: 13)).foregroundStyle(NitTheme.inkSecondary)
            }
            .padding(.top, 8)
            .overlay(alignment: .topLeading) {
                Text("Upgrade")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(NitTheme.canvas)
                    .frame(width: 82, height: 28)
                    .background(NitTheme.ink, in: .rect(cornerRadius: 7, style: .continuous))
                    .fixedSize()
                    .offset(x: 62, y: 17)
            }
            RowDivider().padding(.top, 20)
            HStack(spacing: 14) {
                feature("Unlimited projects")
                feature("10 seats")
            }
            .padding(.top, 11)
        }
        .padding(16)
        .frame(width: 272)
        .modifier(CardChrome())
        .accessibilityHidden(true)
    }

    private func feature(_ title: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
            Text(title).font(.system(size: 11.5))
        }
        .foregroundStyle(NitTheme.inkSecondary)
    }
}

/// The overlay's own dock, with only the tools this page needs.
private struct SandboxDock: View {
    @ObservedObject var sandbox: FirstPinSandbox
    @ObservedObject var canvas: AnnotationCanvas

    var body: some View {
        HStack(spacing: 3) {
            ForEach([AnnotationTool.box, .sketch], id: \.self, content: toolButton)
            divider
            Button(action: canvas.clear) { DockItem(label: "Clear", symbol: "arrow.counterclockwise") }
                .buttonStyle(TactileButtonStyle(.ghost, cornerRadius: 14, fontSize: 12, onDarkSurface: true))
                .disabled(canvas.marks.isEmpty)
            divider
            Button(action: sandbox.copy) { DockDoneLabel(title: "Copy") }
                .buttonStyle(TactileButtonStyle(.strong, cornerRadius: 14, fontSize: 12, onDarkSurface: true))
                .keyboardShortcut(.defaultAction)
                .disabled(!sandbox.canCopy)
                .help("Copy for your AI agent (Return)")
        }
        .modifier(DockChrome())
    }

    private func toolButton(_ tool: AnnotationTool) -> some View {
        HoverReader { isHovered in
            let isSelected = canvas.tool == tool
            Button { canvas.tool = tool } label: {
                DockItem(label: tool.label, symbol: tool.symbol, keys: tool.keys[0])
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(isSelected ? 0.96 : isHovered ? 0.84 : 0.60))
                    .background(.white.opacity(isSelected ? 0.14 : isHovered ? 0.06 : 0), in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(KeyEquivalent(Character(tool.keys[0])), modifiers: [])
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }

    private var divider: some View {
        Rectangle().fill(NitTheme.darkDivider).frame(width: 1, height: 14).padding(.horizontal, 3)
    }
}

/// Takes the dock's place once the brief is on the clipboard.
private struct CopiedPill: View {
    let onRetry: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isChecked = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NitTheme.success)
                .scaleEffect(isChecked ? 1 : 0.4)
                .accessibilityHidden(true)
            HStack(spacing: 5) {
                Text("Copied").foregroundStyle(.white.opacity(0.94))
                Text("· Ready to paste with ⌘V").foregroundStyle(.white.opacity(0.62))
            }
            .accessibilityElement(children: .combine)
            Rectangle().fill(NitTheme.darkDivider).frame(width: 1, height: 14).padding(.leading, 4)
            Button(action: onRetry) { Text("Try Again").padding(.horizontal, 10).frame(height: 28) }
                .buttonStyle(TactileButtonStyle(.ghost, cornerRadius: 14, fontSize: 12, onDarkSurface: true))
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.leading, 10)
        .modifier(DockChrome())
        .environment(\.colorScheme, .dark)
        .onAppear {
            withAnimation(reduceMotion ? nil : .spring(duration: 0.42, bounce: 0.5).delay(0.06)) { isChecked = true }
        }
    }
}

private struct SandboxNote: View {
    @ObservedObject var sandbox: FirstPinSandbox
    @ObservedObject var canvas: AnnotationCanvas
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("Note", text: $sandbox.note, prompt: Text(FirstPinSandbox.suggestion))
            .labelsHidden()
            .focused($isFocused)
            .onSubmit(sandbox.copy)
            .modifier(FieldChrome(isFocused: isFocused))
            // What was just circled is what the next words are about.
            .onChange(of: canvas.marks.count) { old, new in
                if old == 0, new == 1 { isFocused = true }
            }
    }
}

/// What the AI app will read, as it is on the clipboard but for the empty lines.
private struct BriefPreview: View {
    let brief: String

    var body: some View {
        let lines = brief.split(separator: "\n")
        VStack(alignment: .leading, spacing: 3) {
            ForEach(lines.indices, id: \.self) { index in
                Text(lines[index])
                    .fontWeight(index == 0 ? .semibold : .regular)
                    .foregroundStyle(index == 0 ? NitTheme.ink : NitTheme.inkSecondary)
                    .lineLimit(1)
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(CardChrome())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("The brief on your clipboard: \(brief)")
    }
}
