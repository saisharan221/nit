import AppKit
import SwiftUI

/// What the user entered for one pin.
public struct PinDraft: Equatable, Sendable {
    public var note: String
    public var expectedBehavior: String
    public var type: PinType
    /// Empty for a full-screen pin.
    public var selectionRects: [NormalizedRect]
    /// Everything dictated for this pin, word for word. Nil if nothing was, or once the user edited dictated text.
    public var rawVoiceTranscript: String?
    /// The note started as speech, even if the user has since edited it.
    public var isDictated: Bool

    public var selectionRect: NormalizedRect? { selectionRects.first }
    public var usedVoice: Bool { isDictated || rawVoiceTranscript != nil }

    public init(
        note: String = "",
        expectedBehavior: String = "",
        type: PinType = .bug,
        selectionRects: [NormalizedRect] = [],
        rawVoiceTranscript: String? = nil,
        isDictated: Bool = false
    ) {
        self.note = note
        self.expectedBehavior = expectedBehavior
        self.type = type
        self.selectionRects = selectionRects
        self.rawVoiceTranscript = rawVoiceTranscript
        self.isDictated = isDictated
    }

    /// The transcript worth keeping: none once the user edited dictated text, so words they deleted can't come back
    /// through the raw transcript.
    static func keptTranscript(of speech: String, editedByHand: Bool) -> String? {
        editedByHand || speech.isEmpty ? nil : speech
    }
}

/// Spotlight / Granola-inspired quick-capture card beside the selection.
/// Always smoked obsidian dark glass because it floats above arbitrary screenshots.
public struct PinComposerView<Voice: VoiceTranscribing>: View {
    static var width: CGFloat { 356 }

    private enum Field { case note, expected }

    @ObservedObject private var voice: Voice
    private let boxCount: Int
    private let onUndoBox: () -> Void
    private let startVoice: () async throws -> UUID?
    private let stopVoice: () -> Void
    private let onSubmit: (PinDraft) -> Void
    private let onCancel: () -> Void

    @State private var draft: PinDraft
    @State private var speech: ComposerSpeech
    /// The dictation this composer started; typing stops only that one, never live narration.
    @State private var voiceToken: UUID?
    @State private var isStartingVoice = false
    @State private var isSubmitting = false
    @State private var voiceError: String?
    @FocusState private var focus: Field?

    /// - Parameters:
    ///   - initialVoiceText: Narration from before the composer opened; starts the note.
    ///   - listensOnOpen: The host started dictation for this pin; what it hears fills the note, even if the
    ///     microphone is still starting.
    ///   - boxCount: Highlight boxes drawn so far.
    ///   - startVoice: Overrides `voice.start()`, for hosts that must make room for a permission prompt first.
    ///   - stopVoice: Stops the host's own dictation when typing takes over.
    ///   - onSubmit: Receives trimmed text with `selectionRects` empty; the host owns the boxes.
    public init(
        voice: Voice,
        initialVoiceText: String = "",
        listensOnOpen: Bool = false,
        boxCount: Int = 0,
        onUndoBox: @escaping () -> Void = {},
        startVoice: (() async throws -> UUID?)? = nil,
        stopVoice: @escaping () -> Void = {},
        onSubmit: @escaping (PinDraft) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.voice = voice
        self.boxCount = boxCount
        self.onUndoBox = onUndoBox
        self.stopVoice = stopVoice
        // Everything heard since the pin began, including while the first box was dragged, keeps feeding the note.
        let speech = ComposerSpeech(
            listening: voice.isRecording || listensOnOpen || !initialVoiceText.isEmpty,
            earlierSpeech: initialVoiceText,
            transcript: voice.transcript
        )
        _speech = State(initialValue: speech)
        _draft = State(initialValue: PinDraft(note: speech.dictation?.text ?? ""))
        self.startVoice = startVoice ?? { try await voice.start() }
        self.onSubmit = onSubmit
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            typeChips
            noteField
            expectedField
            boxRow
            Rectangle()
                .fill(PinpointTheme.darkDivider)
                .frame(height: 1)
                .padding(.top, 2)
            footer
        }
        .padding(14)
        .frame(width: Self.width)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.ultraThickMaterial)
            RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PinpointTheme.obsidian.opacity(0.80))
            RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PinpointTheme.darkSheen)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(PinpointTheme.darkHairline, lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.38), radius: 20, y: 10)
        .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
        .environment(\.colorScheme, .dark)
        .onAppear { focus = .note }
        .onChange(of: voice.transcript) { _, transcript in
            if let note = speech.heard(transcript) { draft.note = note }
        }
    }

    private var isListening: Bool { voice.isRecording && speech.isDictating }

    /// Only the user's own edits come through here; speech updates set `draft.note` directly.
    private var noteText: Binding<String> {
        Binding(
            get: { draft.note },
            set: { note in
                let previous = draft.note
                draft.note = note
                // Typing takes over; later transcript updates would overwrite the edit.
                if speech.edited(from: previous, to: note) { stopOwnVoice() }
            }
        )
    }

    private func stopOwnVoice() {
        if let voiceToken { voice.stop(token: voiceToken) }
        voiceToken = nil
        stopVoice()
    }

    // MARK: Type

    private var typeChips: some View {
        HStack(spacing: 5) {
            ForEach(Array(PinType.allCases.enumerated()), id: \.element) { offset, type in
                TypeChip(type: type, isSelected: draft.type == type, onDarkSurface: true) {
                    draft.type = type
                }
                .keyboardShortcut(KeyEquivalent(Character("\(offset + 1)")), modifiers: .command)
                .help("\(type.label) (⌘\(offset + 1))")
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: Fields

    private var noteField: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("What’s wrong?", text: noteText, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .foregroundStyle(.white.opacity(0.94))
                .lineLimit(3...8)
                .focused($focus, equals: .note)
                .onSubmit(submit)
                .onKeyPress(.return, phases: .down, action: insertNewlineIfShifted)

            HStack(spacing: 8) {
                if let message = voiceError ?? voice.errorMessage {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(PinpointTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                micButton
            }
        }
        .padding(10)
        .fieldChrome(isFocused: focus == .note)
    }

    private var expectedField: some View {
        TextField("Expected behavior (optional)", text: $draft.expectedBehavior, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .foregroundStyle(.white.opacity(0.88))
            .lineLimit(1...4)
            .focused($focus, equals: .expected)
            .onSubmit(submit)
            .onKeyPress(.return, phases: .down, action: insertNewlineIfShifted)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .fieldChrome(isFocused: focus == .expected)
    }

    private func insertNewlineIfShifted(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.contains(.shift),
              let editor = NSApp.keyWindow?.firstResponder as? NSTextView
        else { return .ignored }
        editor.insertNewlineIgnoringFieldEditor(nil)
        return .handled
    }

    // MARK: Dictation

    private var micButton: some View {
        HoverReader { isHovered in
            Button(action: toggleVoice) {
                HStack(spacing: 5) {
                    if isListening {
                        LiveAudioWaveform(meter: voice.levelMeter, color: PinpointTheme.ember, width: 15, height: 10)
                    } else {
                        Image(systemName: "mic")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    Text(isListening ? "Listening" : "Dictate")
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(
                    isListening
                        ? PinpointTheme.ember
                        : .white.opacity(isHovered ? 0.84 : 0.56)
                )
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(
                    isListening
                        ? PinpointTheme.emberWash
                        : .white.opacity(isHovered ? 0.10 : 0.055),
                    in: .capsule
                )
                .overlay {
                    Capsule().strokeBorder(
                        isListening ? PinpointTheme.emberBorder : .white.opacity(0.07),
                        lineWidth: 0.75
                    )
                }
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("d", modifiers: .command)
            .disabled(isStartingVoice)
            .help(isListening ? "Stop dictation (⌘D)" : "Dictate the note (⌘D)")
        }
    }

    private func toggleVoice() {
        if isListening {
            voice.stop()
            return
        }
        voiceError = nil
        let start = speech.beginDictation(after: draft.note)
        if voice.isRecording {
            // Live narration went on while the user typed; pick it up from here.
            voice.clearTranscript()
            return
        }
        isStartingVoice = true
        Task {
            defer { isStartingVoice = false }
            do {
                let token = try await startVoice()
                // Typing took over while the microphone was starting: it must not keep recording unseen.
                guard speech.isCurrent(start) else {
                    if let token { voice.stop(token: token) }
                    return
                }
                voiceToken = token
            } catch {
                guard speech.isCurrent(start) else { return }
                speech.dictationFailed()
                voiceError = error.localizedDescription
            }
            focus = .note
        }
    }

    // MARK: Boxes

    private var boxRow: some View {
        HStack(spacing: 8) {
            Text(boxCount == 0 ? "Drag on screen to highlight" : "Drag again to add #\(boxCount + 1)")
                .foregroundStyle(.white.opacity(0.42))
            Spacer(minLength: 0)
            if boxCount > 0 {
                HoverReader { isHovered in
                    Button(action: onUndoBox) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 10, weight: .medium))
                            Text("Undo #\(boxCount)")
                        }
                        .foregroundStyle(.white.opacity(isHovered ? 0.88 : 0.58))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("Remove highlight #\(boxCount)")
                }
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 2)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Button(action: onCancel) {
                HStack(spacing: 5) {
                    ShortcutBadge("Esc", fontSize: 10, opacity: 0.55)
                    Text("Cancel")
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
            }
            .buttonStyle(TactileButtonStyle(.ghost, cornerRadius: 8, fontSize: 12, onDarkSurface: true))

            Spacer()

            Button(action: submit) {
                HStack(spacing: 6) {
                    ShortcutBadge("⌘↵", fontSize: 10.5, opacity: 0.62)
                    Text("Save")
                }
                .padding(.horizontal, 12)
                .frame(height: 28)
            }
            .buttonStyle(TactileButtonStyle(.strong, cornerRadius: 8, fontSize: 12, onDarkSurface: true))
            .keyboardShortcut(.return, modifiers: .command)
        }
    }

    /// Recognizers run a moment behind, so the last words are fetched before saving.
    private func submit() {
        guard !isSubmitting else { return }
        guard speech.isDictating else { return finishSubmit() }
        isSubmitting = true
        Task {
            await voice.finishPendingSpeech()
            if let note = speech.heard(voice.transcript) { draft.note = note }
            finishSubmit()
        }
    }

    private func finishSubmit() {
        var trimmed = draft
        trimmed.note = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
        trimmed.expectedBehavior = draft.expectedBehavior.trimmingCharacters(in: .whitespacesAndNewlines)
        (trimmed.isDictated, trimmed.rawVoiceTranscript) = speech.voiceFields(for: trimmed.note)
        onSubmit(trimmed)
    }
}

/// What the composer knows about speech: what is flowing into the note, what earlier dictations heard, and whether
/// the user changed dictated text by hand.
struct ComposerSpeech: Equatable {
    /// Text typed before dictation started, plus everything heard since.
    struct Dictation: Equatable {
        var base = ""
        /// Heard before `voice.transcript` was last cleared.
        var earlierSpeech = ""
        var transcript = ""

        var speech: String { [earlierSpeech, transcript].filter { !$0.isEmpty }.joined(separator: " ") }

        var text: String {
            guard !speech.isEmpty, let last = base.last else { return base + speech }
            return base + (last.isWhitespace ? "" : " ") + speech
        }
    }

    /// Set while speech flows into the note.
    private(set) var dictation: Dictation?
    /// What earlier dictations heard, kept after typing takes over.
    private(set) var spoken: [String] = []
    /// Set for good once the user edits the note after anything was dictated.
    private(set) var editedDictation = false
    /// Advanced whenever a microphone start still under way must no longer take effect.
    private(set) var startGeneration = 0

    init(listening: Bool = false, earlierSpeech: String = "", transcript: String = "") {
        dictation = listening ? Dictation(earlierSpeech: earlierSpeech, transcript: transcript) : nil
    }

    var isDictating: Bool { dictation != nil }

    var allSpeech: String {
        (spoken + [dictation?.speech ?? ""]).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// New transcript text. Returns the note to show, or nil when no dictation is flowing into it.
    mutating func heard(_ transcript: String) -> String? {
        guard dictation != nil else { return nil }
        dictation?.transcript = transcript
        return dictation?.text
    }

    /// The user changed the note by hand. Any change once something was dictated counts as editing it, even with no
    /// dictation running, so words they removed can't survive in the raw transcript. Returns whether a dictation was
    /// flowing or starting, which the caller must stop.
    mutating func edited(from previous: String, to note: String) -> Bool {
        guard note != previous else { return false }
        if !allSpeech.isEmpty { editedDictation = true }
        guard let dictation else { return false }
        spoken.append(dictation.speech)
        self.dictation = nil
        startGeneration += 1
        return true
    }

    /// Speech heard from now on follows `note`. Returns the generation of the microphone start this needs.
    mutating func beginDictation(after note: String) -> Int {
        if let dictation { spoken.append(dictation.speech) }
        dictation = Dictation(base: note)
        startGeneration += 1
        return startGeneration
    }

    func isCurrent(_ generation: Int) -> Bool { generation == startGeneration }

    mutating func dictationFailed() {
        dictation = nil
    }

    /// Whether `note` came from speech, and the raw transcript worth keeping with it.
    func voiceFields(for note: String) -> (isDictated: Bool, rawTranscript: String?) {
        let speech = allSpeech
        let isDictated = VoiceFeedbackStructurer.isSpoken(note, in: speech)
        return (isDictated, isDictated ? PinDraft.keptTranscript(of: speech, editedByHand: editedDictation) : nil)
    }
}

private extension View {
    func fieldChrome(isFocused: Bool) -> some View {
        background(
            .white.opacity(isFocused ? 0.068 : 0.038),
            in: .rect(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isFocused ? PinpointTheme.darkHairlineFocused : .white.opacity(0.065),
                    lineWidth: 0.75
                )
        }
    }
}
