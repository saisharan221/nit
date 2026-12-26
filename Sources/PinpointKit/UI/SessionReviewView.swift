import AppKit
import ImageIO
import SwiftUI

/// Everything the review window asks its host to do. The window shows thrown errors inline.
public struct SessionReviewActions {
    public var onUpdatePin: @MainActor (PinItem) async throws -> Void
    public var onDeletePin: @MainActor (PinItem.ID) async throws -> Void
    public var onCopyForT3: @MainActor () async throws -> Void
    public var onShipToLinear: @MainActor (_ pinIDs: [PinItem.ID], _ grouped: Bool) async throws -> QASession
    public var onOpenFolder: @MainActor () -> Void
    public var onReexportBundle: @MainActor () async throws -> Void

    /// - Parameters:
    ///   - onUpdatePin: Called about 0.4s after the last keystroke, and before copy, ship and close.
    ///   - onCopyForT3: Pending edits are already saved when this runs.
    ///   - onShipToLinear: Ship exactly `pinIDs`: selected pins that have no issue yet, so shipping twice never
    ///     files duplicates. Return the session with `linearIssueIdentifier` and `linearIssueURL` filled in.
    ///   - onReexportBundle: Called after edits or a deletion are saved, to keep `bundle.md` current for MCP.
    public init(
        onUpdatePin: @escaping @MainActor (PinItem) async throws -> Void,
        onDeletePin: @escaping @MainActor (PinItem.ID) async throws -> Void,
        onCopyForT3: @escaping @MainActor () async throws -> Void,
        onShipToLinear: @escaping @MainActor (_ pinIDs: [PinItem.ID], _ grouped: Bool) async throws -> QASession,
        onOpenFolder: @escaping @MainActor () -> Void,
        onReexportBundle: @escaping @MainActor () async throws -> Void
    ) {
        self.onUpdatePin = onUpdatePin
        self.onDeletePin = onDeletePin
        self.onCopyForT3 = onCopyForT3
        self.onShipToLinear = onShipToLinear
        self.onOpenFolder = onOpenFolder
        self.onReexportBundle = onReexportBundle
    }
}

// MARK: - Model

@MainActor
public final class SessionReviewModel: ObservableObject {
    @Published public private(set) var session: QASession
    @Published public var totalBytes: Int
    @Published public var groupIssues: Bool
    @Published public private(set) var isShipping = false
    @Published public private(set) var errorMessage: String?
    @Published var selectedPinID: PinItem.ID?

    public let directory: URL

    private let actions: SessionReviewActions
    /// Pins edited since their own last successful save.
    private(set) var unsavedPinIDs: Set<PinItem.ID> = []
    /// `bundle.md` may be behind what is saved, so the next save, copy, ship or close regenerates it.
    private(set) var needsBundleExport = false
    private var debounce: Task<Void, Never>?
    /// Writes run one after another, so an older edit can never land on top of a newer one.
    private var lastWrite: Task<Void, Never>?

    public init(
        session: QASession,
        directory: URL,
        totalBytes: Int,
        groupIssues: Bool,
        actions: SessionReviewActions
    ) {
        self.session = session
        self.directory = directory
        self.totalBytes = totalBytes
        self.groupIssues = groupIssues
        self.actions = actions
        selectedPinID = session.pins.first?.id
    }

    var selectedPin: PinItem? { session.pins.first { $0.id == selectedPinID } }

    var unshippedSelection: [PinItem.ID] {
        session.pins.filter { $0.isSelectedForExport && $0.linearIssueIdentifier == nil }.map(\.id)
    }

    /// One entry per created issue, even when several pins share a grouped one.
    var linearIssues: [(identifier: String, url: URL)] {
        var seen: Set<String> = []
        return session.pins.compactMap { pin in
            guard let identifier = pin.linearIssueIdentifier,
                  let url = pin.linearIssueURL.flatMap(URL.init(string:)),
                  seen.insert(identifier).inserted
            else { return nil }
            return (identifier, url)
        }
    }

    func binding<Value>(_ id: PinItem.ID, _ keyPath: WritableKeyPath<PinItem, Value>, default fallback: Value) -> Binding<Value> {
        Binding(
            get: { self.session.pins.first { $0.id == id }?[keyPath: keyPath] ?? fallback },
            set: { value in self.edit(id) { $0[keyPath: keyPath] = value } }
        )
    }

    private func edit(_ id: PinItem.ID, _ change: (inout PinItem) -> Void) {
        guard let index = session.pins.firstIndex(where: { $0.id == id }) else { return }
        let original = session.pins[index]
        var pin = original
        change(&pin)
        // Words deleted from dictated text mustn't live on in the verbatim transcript.
        if pin.note != original.note || pin.expectedBehavior != original.expectedBehavior {
            pin.rawVoiceTranscript = nil
        }
        guard pin != original else { return }
        session.pins[index] = pin
        unsavedPinIDs.insert(id)
        scheduleSave()
    }

    func removeRawVoice(_ id: PinItem.ID) {
        edit(id) { $0.rawVoiceTranscript = nil }
    }

    private func scheduleSave() {
        debounce?.cancel()
        guard !unsavedPinIDs.isEmpty else { return }
        debounce = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await saveEdits()
        }
    }

    /// Saves pending edits now, then regenerates the bundle if needed. Returns once every earlier write has finished.
    /// A pin counts as saved only once its own write succeeds, so a failure never drops an edit.
    public func saveEdits() async {
        debounce?.cancel()
        await enqueueWrite {
            for pin in self.session.pins where self.unsavedPinIDs.contains(pin.id) {
                try await self.actions.onUpdatePin(pin)
                self.needsBundleExport = true
                // Typed into again while it saved: still unsaved.
                if self.session.pins.first(where: { $0.id == pin.id }) == pin { self.unsavedPinIDs.remove(pin.id) }
            }
            try await self.exportBundleIfNeeded()
        }
    }

    private func exportBundleIfNeeded() async throws {
        guard needsBundleExport else { return }
        try await actions.onReexportBundle()
        needsBundleExport = false
    }

    private func enqueueWrite(_ write: @escaping @MainActor () async throws -> Void) async {
        let previous = lastWrite
        let task = Task {
            await previous?.value
            do {
                try await write()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        lastWrite = task
        await task.value
    }

    func delete(_ id: PinItem.ID) {
        guard let index = session.pins.firstIndex(where: { $0.id == id }) else { return }
        let pin = session.pins.remove(at: index)
        unsavedPinIDs.remove(id)
        if selectedPinID == id {
            selectedPinID = session.pins.isEmpty ? nil : session.pins[min(index, session.pins.count - 1)].id
        }
        Task {
            await enqueueWrite {
                do {
                    try await self.actions.onDeletePin(id)
                } catch {
                    self.session.pins.insert(pin, at: min(index, self.session.pins.count))
                    throw error
                }
                self.needsBundleExport = true
                try await self.exportBundleIfNeeded()
            }
        }
    }

    /// Returns whether the copy succeeded.
    func copyForT3() async -> Bool {
        errorMessage = nil
        await saveEdits()
        guard errorMessage == nil else { return false }
        do {
            try await actions.onCopyForT3()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func shipToLinear() async {
        guard !isShipping else { return }
        errorMessage = nil
        await saveEdits()
        let pinIDs = unshippedSelection
        guard errorMessage == nil, !pinIDs.isEmpty, !isShipping else { return }
        isShipping = true
        do {
            applyLinearLinks(from: try await actions.onShipToLinear(pinIDs, groupIssues))
        } catch {
            errorMessage = error.localizedDescription
        }
        isShipping = false
    }

    /// Takes only the issue links, keeping edits typed meanwhile. Call it directly to show links from a ship that
    /// failed partway.
    public func applyLinearLinks(from shipped: QASession) {
        for pin in shipped.pins where pin.linearIssueIdentifier != nil {
            guard let index = session.pins.firstIndex(where: { $0.id == pin.id }) else { continue }
            session.pins[index].linearIssueIdentifier = pin.linearIssueIdentifier
            session.pins[index].linearIssueURL = pin.linearIssueURL
        }
    }

    func openFolder() { actions.onOpenFolder() }

    func fileURL(_ relativePath: String?) -> URL? {
        relativePath.flatMap { SessionStore.safeAssetURL(relativePath: $0, in: directory) }
    }
}

// MARK: - Window

/// Owns the single review window. Closing it saves pending edits and releases its images.
@MainActor
public final class SessionReviewWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    public private(set) var model: SessionReviewModel?
    /// Called after the window closes and its edits are saved, e.g. to refresh the menubar's session list.
    public var onClose: (() -> Void)?
    /// Saving the edits of a model that was closed or swapped out.
    private var retiringSave: Task<Void, Never>?

    public override init() {
        super.init()
    }

    /// Brings the window forward if it already shows `sessionID`, keeping its unsaved edits. Returns whether it did.
    public func reveal(sessionID: String) -> Bool {
        guard let window, model?.session.id == sessionID else { return false }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return true
    }

    /// Returns once a closed or swapped-out window's edits are on disk, so reading the session sees them.
    public func waitForPendingSaves() async {
        await retiringSave?.value
    }

    /// Opens the window, or swaps the session shown if it is already open.
    public func show(
        session: QASession,
        directory: URL,
        totalBytes: Int,
        groupIssues: Bool,
        actions: SessionReviewActions
    ) {
        if let model { retire(model) }
        let model = SessionReviewModel(
            session: session,
            directory: directory,
            totalBytes: totalBytes,
            groupIssues: groupIssues,
            actions: actions
        )
        self.model = model

        let window = window ?? makeWindow()
        self.window = window
        let host = NSHostingView(rootView: SessionReviewView(model: model).id(session.id))
        host.sizingOptions = []
        window.contentView = host
        window.title = "Pinpoint Review"
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    public func close() { window?.close() }

    private func makeWindow() -> NSWindow {
        let window = EditableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentMinSize = NSSize(width: 820, height: 540)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("PinpointReview")
        return window
    }

    public func windowWillClose(_ notification: Notification) {
        if let model { retire(model) }
        window?.contentView = nil
        window?.delegate = nil
        window = nil
        model = nil
        let onClose = onClose
        Task {
            await waitForPendingSaves()
            onClose?()
        }
    }

    private func retire(_ model: SessionReviewModel) {
        let previous = retiringSave
        retiringSave = Task {
            await previous?.value
            await model.saveEdits()
        }
    }
}

// MARK: - Root view

public struct SessionReviewView: View {
    @ObservedObject private var model: SessionReviewModel

    public init(model: SessionReviewModel) { self.model = model }

    public var body: some View {
        HStack(spacing: 0) {
            ReviewSidebar(model: model)
                .frame(width: 264)
                .background { GlassBackground(material: .sidebar).ignoresSafeArea() }

            Rectangle()
                .fill(PinpointTheme.hairline)
                .frame(width: 1)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                if let pin = model.selectedPin {
                    PinDetail(model: model, pin: pin).id(pin.id)
                } else {
                    ContentUnavailableView(
                        "No pins in this session",
                        systemImage: "viewfinder",
                        description: Text("Press ⌘⇧P during a session to freeze the screen and pin an issue.")
                    )
                }
                Rectangle().fill(PinpointTheme.hairline).frame(height: 1)
                ReviewActionBar(model: model)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        }
    }
}

// MARK: - Sidebar

private struct ReviewSidebar: View {
    @ObservedObject var model: SessionReviewModel
    @State private var pinPendingDeletion: PinItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(PinpointTheme.relativeDate(model.session.startedAt))
                    .font(.system(size: 14, weight: .semibold))
                    .tracking(-0.1)
                HStack(spacing: 6) {
                    Text(PinpointTheme.clock(model.session.durationSeconds))
                    Text("·").foregroundStyle(.quaternary)
                    Text(PinpointTheme.pinCount(model.session.pins.count))
                    Text("·").foregroundStyle(.quaternary)
                    Text(PinpointTheme.byteCount(model.totalBytes))
                }
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 12)

            Rectangle()
                .fill(PinpointTheme.hairline)
                .frame(height: 1)
                .padding(.horizontal, 12)

            List(selection: $model.selectedPinID) {
                ForEach(model.session.pins) { pin in
                    PinRow(
                        pin: pin,
                        thumbnailURL: model.fileURL(pin.croppedImagePath ?? pin.annotatedImagePath),
                        isIncluded: model.binding(pin.id, \.isSelectedForExport, default: true),
                        onDelete: { pinPendingDeletion = pin }
                    )
                    .tag(pin.id)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .onDeleteCommand { pinPendingDeletion = model.selectedPin }
        }
        .confirmationDialog(
            "Delete “\(pinPendingDeletion?.displayTitle ?? "")”?",
            isPresented: Binding(get: { pinPendingDeletion != nil }, set: { if !$0 { pinPendingDeletion = nil } }),
            presenting: pinPendingDeletion
        ) { pin in
            Button("Delete Pin", role: .destructive) { model.delete(pin.id) }
        } message: { _ in
            Text("Its screenshots are deleted from disk too.")
        }
    }
}

private struct PinRow: View {
    let pin: PinItem
    let thumbnailURL: URL?
    @Binding var isIncluded: Bool
    let onDelete: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 9) {
            Toggle("Include in export", isOn: $isIncluded)
                .toggleStyle(.checkbox)
                .labelsHidden()
                .help("Include in Copy for T3 and Linear")

            DiskImage(url: thumbnailURL, maxPixelSize: 160, contentMode: .fill)
                .frame(width: 54, height: 38)
                .background(PinpointTheme.canvasBackdrop)
                .clipShape(.rect(cornerRadius: 6, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(PinpointTheme.hairline, lineWidth: 0.75)
                }
                .overlay(alignment: .topLeading) {
                    Text(verbatim: "\(pin.index)")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 4.5)
                        .frame(minWidth: 16, minHeight: 15)
                        .background(PinpointTheme.obsidian.opacity(0.88), in: .rect(cornerRadius: 4, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
                        }
                        .padding(3)
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(pin.displayTitle)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(2)
                HStack(spacing: 5) {
                    if let identifier = pin.linearIssueIdentifier {
                        Text(identifier)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(PinpointTheme.success)
                    } else {
                        Circle()
                            .fill(pin.type.dotColor)
                            .frame(width: 5, height: 5)
                        Text(pin.type.shortLabel)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            Button("Delete Pin", systemImage: "trash", action: onDelete)
                .labelStyle(.iconOnly)
                .buttonStyle(IconButtonStyle(size: 22))
                .opacity(isHovered ? 1 : 0)
                .help("Delete pin")
        }
        .padding(.vertical, 5)
        .opacity(isIncluded ? 1 : 0.48)
        .contentShape(.rect)
        .onHover { isHovered = $0 }
        .contextMenu { Button("Delete Pin", role: .destructive, action: onDelete) }
    }
}

// MARK: - Detail (Granola Document Hierarchy)

private struct PinDetail: View {
    @ObservedObject var model: SessionReviewModel
    let pin: PinItem

    private enum Field { case note, expected }
    @FocusState private var focusedField: Field?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                documentHeader
                PinImageViewer(images: images)
                editorialFields
                if let transcript = pin.rawVoiceTranscript, !transcript.isEmpty {
                    rawVoice(transcript)
                }
                Rectangle().fill(PinpointTheme.hairline).frame(height: 1)
                CapturedContext(pin: pin)
            }
            .padding(.horizontal, 28)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
    }

    private var documentHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                TextField(
                    "Title",
                    text: model.binding(pin.id, \.title, default: ""),
                    prompt: Text(verbatim: "")
                )
                .textFieldStyle(.plain)
                .overlay(alignment: .leading) {
                    // A prompt is always grey on macOS, which makes the pin's name look disabled.
                    if pin.title.isEmpty {
                        Text(pin.displayTitle)
                            .lineLimit(1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .font(.system(size: 21, weight: .semibold))
                .tracking(-0.25)
                .accessibilityLabel("Title")

                if let identifier = pin.linearIssueIdentifier,
                   let url = pin.linearIssueURL.flatMap(URL.init(string:)) {
                    LinearIssueLink(identifier: identifier, url: url)
                }
            }

            HStack(spacing: 6) {
                ForEach(PinType.allCases, id: \.self) { type in
                    TypeChip(type: type, isSelected: pin.type == type) {
                        model.binding(pin.id, \.type, default: type).wrappedValue = type
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 5) {
                    Text(pin.appName)
                    Text("·").foregroundStyle(.quaternary)
                    Text(pin.createdAt, format: .dateTime.hour().minute().second())
                        .monospacedDigit()
                }
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
            }
        }
    }

    private var editorialFields: some View {
        HStack(alignment: .top, spacing: 16) {
            field("What’s wrong", prompt: "What happened?", \.note, equals: .note)
            field("Expected", prompt: "What should happen?", \.expectedBehavior, equals: .expected)
        }
    }

    /// Always visible when present, because it is exported to T3 and Linear word for word.
    private func rawVoice(_ transcript: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Raw voice · exported with this pin")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Remove raw voice", systemImage: "xmark.circle") { model.removeRawVoice(pin.id) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11.5, weight: .medium))
                    .help("Stop exporting the word-for-word transcript; your note stays")
            }
            Text(transcript)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary.opacity(0.85))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(11)
                .background(PinpointTheme.surface, in: .rect(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(PinpointTheme.hairline, lineWidth: 0.75)
                }
        }
    }

    private var images: [PinImage] {
        [("Annotated", pin.annotatedImagePath), ("Crop", pin.croppedImagePath), ("Before", pin.beforeKeyframePath)]
            .compactMap { label, path in model.fileURL(path).map { PinImage(label: label, url: $0) } }
    }

    private func field(
        _ label: String,
        prompt: String,
        _ keyPath: WritableKeyPath<PinItem, String>,
        equals focusTag: Field
    ) -> some View {
        let isFocused = focusedField == focusTag
        return VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(prompt, text: model.binding(pin.id, keyPath, default: ""), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(3...12)
                .focused($focusedField, equals: focusTag)
                .padding(11)
                .background(
                    isFocused ? PinpointTheme.surfaceElevated : PinpointTheme.surface,
                    in: .rect(cornerRadius: 10, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            isFocused ? PinpointTheme.hairlineFocused : PinpointTheme.hairline,
                            lineWidth: 0.75
                        )
                }
                .accessibilityLabel(label)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PinImage: Hashable {
    let label: String
    let url: URL
}

/// Crisp screenshot showcase with a quiet custom segmented toggle (`Annotated` / `Crop` / `Before`).
private struct PinImageViewer: View {
    let images: [PinImage]
    @State private var selected: PinImage?

    private var current: PinImage? { selected ?? images.first }

    var body: some View {
        VStack(spacing: 10) {
            DiskImage(url: current?.url, maxPixelSize: 1600, contentMode: .fit)
                .padding(12)
                .frame(maxWidth: .infinity)
                .containerRelativeFrame(.vertical) { height, _ in min(max(height * 0.48, 210), 500) }
                .background(PinpointTheme.canvasBackdrop, in: .rect(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(PinpointTheme.hairline, lineWidth: 1)
                }
                .accessibilityLabel("\(current?.label ?? "Missing") screenshot")

            if let current {
                HStack(spacing: 8) {
                    if images.count > 1 {
                        quietSegmentedToggle(current: current)
                    }
                    Spacer()
                    HoverReader { isHovered in
                        Button {
                            NSWorkspace.shared.open(current.url)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 10, weight: .medium))
                                Text("Open Full Size")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(isHovered ? .primary : .secondary)
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .background(
                                isHovered ? PinpointTheme.surfaceHover : .clear,
                                in: .rect(cornerRadius: 6, style: .continuous)
                            )
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func quietSegmentedToggle(current: PinImage) -> some View {
        HStack(spacing: 2) {
            ForEach(images, id: \.self) { image in
                let isActive = image == current
                Button {
                    selected = image
                } label: {
                    Text(image.label)
                        .font(.system(size: 11.5, weight: isActive ? .medium : .regular))
                        .foregroundStyle(isActive ? .primary : .secondary)
                        .padding(.horizontal, 10)
                        .frame(height: 22)
                        .background(
                            isActive ? PinpointTheme.mutedPillSelected : .clear,
                            in: .rect(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isActive ? .isSelected : [])
            }
        }
        .padding(2)
        .background(PinpointTheme.surface, in: .rect(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(PinpointTheme.hairline, lineWidth: 0.75)
        }
    }
}

private struct LinearIssueLink: View {
    let identifier: String
    let url: URL

    var body: some View {
        Link(destination: url) {
            HStack(spacing: 4) {
                Text(identifier).fontDesign(.monospaced)
                Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .bold))
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(PinpointTheme.success)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(PinpointTheme.success.opacity(0.12), in: .capsule)
            .overlay {
                Capsule().strokeBorder(PinpointTheme.success.opacity(0.24), lineWidth: 0.75)
            }
        }
        .fixedSize()
        .help("Open \(identifier) in Linear")
    }
}

private struct CapturedContext: View {
    let pin: PinItem
    @State private var isExpanded = true
    @State private var didCopyURL = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 16) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 6) {
                    if let url = pin.url {
                        GridRow {
                            label("URL")
                            HStack(spacing: 4) {
                                if let destination = URL(string: url) {
                                    Link(url, destination: destination)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                } else {
                                    Text(url)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Button("Copy URL", systemImage: didCopyURL ? "checkmark" : "doc.on.doc") { copy(url) }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(IconButtonStyle(size: 22))
                                    .foregroundStyle(didCopyURL ? PinpointTheme.success : .secondary)
                                    .help("Copy URL")
                            }
                        }
                    }
                    GridRow {
                        label("App")
                        Text(pin.appName).textSelection(.enabled)
                    }
                    if let title = pin.windowTitle, !title.isEmpty {
                        GridRow {
                            label("Window")
                            Text(title).lineLimit(2).textSelection(.enabled)
                        }
                    }
                }

                if !pin.reproSteps.isEmpty {
                    reproTimeline
                }
            }
            .font(.system(size: 12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 12)
        } label: {
            HStack(spacing: 8) {
                Text("Captured context")
                    .font(.system(size: 12.5, weight: .semibold))
                if !pin.reproSteps.isEmpty {
                    Text("\(pin.reproSteps.count) \(pin.reproSteps.count == 1 ? "step" : "steps")")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .frame(height: 18)
                        .background(PinpointTheme.mutedPill, in: .capsule)
                }
            }
        }
    }

    private var reproTimeline: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Repro timeline")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(pin.reproSteps.enumerated()), id: \.element.id) { offset, step in
                    let isLast = offset == pin.reproSteps.count - 1
                    HStack(alignment: .top, spacing: 10) {
                        VStack(spacing: 0) {
                            Circle()
                                .fill(isLast ? PinpointTheme.ember.opacity(0.85) : Color.primary.opacity(0.24))
                                .frame(width: 5.5, height: 5.5)
                                .padding(.top, 5)
                            if !isLast {
                                Rectangle()
                                    .fill(PinpointTheme.hairline)
                                    .frame(width: 1)
                                    .frame(maxHeight: .infinity)
                                    .padding(.top, 3)
                            }
                        }
                        .frame(width: 8)

                        Text(step.timestamp, format: .dateTime.hour().minute().second())
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                            .padding(.top, 1)

                        Text(step.summary)
                            .font(.system(size: 12))
                            .foregroundStyle(.primary.opacity(0.9))
                            .textSelection(.enabled)
                            .padding(.bottom, isLast ? 0 : 9)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PinpointTheme.surface, in: .rect(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(PinpointTheme.hairline, lineWidth: 0.75)
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.tertiary)
    }

    private func copy(_ url: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        didCopyURL = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            didCopyURL = false
        }
    }
}

/// Decodes off the main thread at display size into a small shared cache, so the window never holds more than a
/// few downscaled bitmaps. Leaving the view or changing its image cancels the decode.
private struct DiskImage: View {
    @MainActor private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    let url: URL?
    let maxPixelSize: Int
    let contentMode: ContentMode

    @State private var image: NSImage?
    @State private var didFail = false

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: contentMode)
            } else if didFail {
                Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .task(id: url) {
            image = nil
            didFail = false
            guard let url else { return didFail = true }
            let key = "\(maxPixelSize)|\(url.path)" as NSString
            if let cached = Self.cache.object(forKey: key) { return image = cached }
            let decoded = await Self.decode(url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled else { return }
            guard let decoded else { return didFail = true }
            let loaded = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
            Self.cache.setObject(loaded, forKey: key, cost: decoded.bytesPerRow * decoded.height)
            image = loaded
        }
        .onDisappear { image = nil }
    }

    private nonisolated static func decode(_ url: URL, maxPixelSize: Int) async -> CGImage? {
        let work = Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard !Task.isCancelled,
                  let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ] as CFDictionary)
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }
}

// MARK: - Action bar

private struct ReviewActionBar: View {
    @ObservedObject var model: SessionReviewModel
    @State private var didCopy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let message = model.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(PinpointTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if !model.linearIssues.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        Text("In Linear").font(.system(size: 11.5)).foregroundStyle(.secondary)
                        ForEach(model.linearIssues, id: \.identifier) {
                            LinearIssueLink(identifier: $0.identifier, url: $0.url)
                        }
                    }
                }
                .scrollIndicators(.never)
            }
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    barButton("Open Folder", symbol: "folder", .ghost, action: model.openFolder)
                    Button("Open Folder", systemImage: "folder", action: model.openFolder)
                        .labelStyle(.iconOnly)
                        .buttonStyle(IconButtonStyle(size: 28))
                }
                .help("Open Folder")
                .frame(maxWidth: .infinity, alignment: .leading)

                Picker("Linear issues", selection: $model.groupIssues) {
                    Text("1 issue per pin").tag(false)
                    Text("Grouped").tag(true)
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .disabled(model.isShipping)

                shipButton
                copyButton
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }

    private var shipButton: some View {
        let count = model.unshippedSelection.count
        return Button {
            Task { await model.shipToLinear() }
        } label: {
            HStack(spacing: 6) {
                if model.isShipping {
                    ProgressView().controlSize(.small)
                    Text("Shipping…")
                } else {
                    Image(systemName: "paperplane")
                        .font(.system(size: 11, weight: .medium))
                    Text(count > 0 && count < model.session.pins.count ? "Ship \(count) to Linear" : "Ship to Linear")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
        }
        .buttonStyle(TactileButtonStyle(.quiet, cornerRadius: 8, fontSize: 12))
        .disabled(model.isShipping || count == 0)
        .fixedSize()
        .help(count == 0 ? "Every selected pin already has an issue, or none is selected" : "Create Linear issues")
    }

    private var copyButton: some View {
        Button {
            Task {
                guard await model.copyForT3() else { return }
                didCopy = true
                try? await Task.sleep(for: .seconds(2))
                didCopy = false
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 13)
                Text(didCopy ? "Copied" : "Copy for T3")
                if !didCopy {
                    ShortcutBadge("⌘⇧C", fontSize: 10, opacity: 0.6)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 32)
        }
        .buttonStyle(TactileButtonStyle(.strong, cornerRadius: 8, fontSize: 12.5))
        .fixedSize()
        .keyboardShortcut("c", modifiers: [.command, .shift])
        .disabled(model.session.pins.isEmpty)
        .help("Copy the agent-ready brief (⌘⇧C)")
    }

    private func barButton(
        _ title: String,
        symbol: String,
        _ prominence: TactileButtonStyle.Prominence,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 11, weight: .medium)).frame(width: 14)
                Text(title)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
        }
        .buttonStyle(TactileButtonStyle(prominence, cornerRadius: 8, fontSize: 12))
        .fixedSize()
    }
}
