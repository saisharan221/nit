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
    private var unsavedPinIDs: Set<PinItem.ID> = []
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
        var pin = session.pins[index]
        change(&pin)
        guard pin != session.pins[index] else { return }
        session.pins[index] = pin
        unsavedPinIDs.insert(id)
        scheduleSave()
    }

    private func scheduleSave() {
        debounce?.cancel()
        // `updatePin` replaces the whole pin, so saving mid-ship would erase the issue links being written.
        guard !isShipping, !unsavedPinIDs.isEmpty else { return }
        debounce = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await saveEdits()
        }
    }

    /// Saves pending edits now. Returns once every earlier write has finished.
    public func saveEdits() async {
        debounce?.cancel()
        let pending = session.pins.filter { unsavedPinIDs.contains($0.id) }
        unsavedPinIDs = []
        await enqueueWrite {
            guard !pending.isEmpty else { return }
            for pin in pending {
                do {
                    try await self.actions.onUpdatePin(pin)
                } catch {
                    self.unsavedPinIDs.insert(pin.id)
                    throw error
                }
            }
            try await self.actions.onReexportBundle()
        }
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
                try await self.actions.onReexportBundle()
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
        scheduleSave()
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

    func fileURL(_ relativePath: String?) -> URL? { relativePath.map(directory.appendingPathComponent) }
}

// MARK: - Window

/// Owns the single review window. Closing it saves pending edits and releases its images.
@MainActor
public final class SessionReviewWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    public private(set) var model: SessionReviewModel?
    /// Called after the window closes, e.g. to refresh the menubar's session list.
    public var onClose: (() -> Void)?

    public override init() {
        super.init()
    }

    /// Opens the window, or swaps the session shown if it is already open.
    public func show(
        session: QASession,
        directory: URL,
        totalBytes: Int,
        groupIssues: Bool,
        actions: SessionReviewActions
    ) {
        if let model { Task { await model.saveEdits() } }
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
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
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
        if let model { Task { await model.saveEdits() } }
        window?.contentView = nil
        window?.delegate = nil
        window = nil
        model = nil
        onClose?()
    }
}

// MARK: - Root view

public struct SessionReviewView: View {
    @ObservedObject private var model: SessionReviewModel

    public init(model: SessionReviewModel) { self.model = model }

    public var body: some View {
        HStack(spacing: 0) {
            ReviewSidebar(model: model)
                .frame(width: 270)
                .background { GlassBackground(material: .sidebar).ignoresSafeArea() }
            Divider().ignoresSafeArea()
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
                Divider()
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
            VStack(alignment: .leading, spacing: 3) {
                Text(PinpointStyle.relativeDate(model.session.startedAt))
                    .font(.system(size: 15, weight: .semibold))
                HStack(spacing: 12) {
                    Label(PinpointStyle.clock(model.session.durationSeconds), systemImage: "clock")
                    Label(PinpointStyle.pinCount(model.session.pins.count), systemImage: "viewfinder")
                    Label(PinpointStyle.byteCount(model.totalBytes), systemImage: "internaldrive")
                }
                .labelStyle(TightLabelStyle())
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 10)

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

private struct TightLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 10))
            configuration.title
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
                .frame(width: 58, height: 42)
                .background(.black.opacity(0.35))
                .clipShape(.rect(cornerRadius: 5))
                .overlay(alignment: .topLeading) {
                    Text("\(pin.index)")
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(pin.type.tint, in: .rect(cornerRadius: 4))
                        .offset(x: -4, y: -4)
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(pin.displayTitle)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(2)
                Text(pin.linearIssueIdentifier ?? pin.type.label)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Delete Pin", systemImage: "trash", action: onDelete)
                .labelStyle(.iconOnly)
                .buttonStyle(IconButtonStyle())
                .opacity(isHovered ? 1 : 0)
                .help("Delete pin")
        }
        .padding(.vertical, 5)
        .opacity(isIncluded ? 1 : 0.55)
        .contentShape(.rect)
        .onHover { isHovered = $0 }
        .contextMenu { Button("Delete Pin", role: .destructive, action: onDelete) }
    }
}

// MARK: - Detail

private struct PinDetail: View {
    @ObservedObject var model: SessionReviewModel
    let pin: PinItem

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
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
                                Text(pin.displayTitle).lineLimit(1).allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                        .font(.system(size: 19, weight: .semibold))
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
                    }
                }

                PinImageViewer(images: images)

                HStack(alignment: .top, spacing: 16) {
                    field("What’s wrong", prompt: "What happened?", \.note)
                    field("Expected", prompt: "What should happen?", \.expectedBehavior)
                }

                CapturedContext(pin: pin)
            }
            .padding(.horizontal, 22)
            .padding(.top, 8)
            .padding(.bottom, 22)
        }
    }

    private var images: [PinImage] {
        [("Annotated", pin.annotatedImagePath), ("Cropped", pin.croppedImagePath), ("Before", pin.beforeKeyframePath)]
            .compactMap { label, path in model.fileURL(path).map { PinImage(label: label, url: $0) } }
    }

    private func field(_ label: String, prompt: String, _ keyPath: WritableKeyPath<PinItem, String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            TextField(prompt, text: model.binding(pin.id, keyPath, default: ""), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(3...12)
                .padding(10)
                .background(.primary.opacity(0.05), in: .rect(cornerRadius: 8))
                .accessibilityLabel(label)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PinImage: Hashable {
    let label: String
    let url: URL
}

private struct PinImageViewer: View {
    let images: [PinImage]
    @State private var selected: PinImage?

    private var current: PinImage? { selected ?? images.first }

    var body: some View {
        VStack(spacing: 8) {
            DiskImage(url: current?.url, maxPixelSize: 2200, contentMode: .fit)
                .padding(10)
                .frame(maxWidth: .infinity)
                .containerRelativeFrame(.vertical) { height, _ in min(max(height * 0.5, 200), 520) }
                .background(Color(white: 0.09), in: .rect(cornerRadius: 10))
                .accessibilityLabel("\(current?.label ?? "Missing") screenshot")
            if let current {
                HStack {
                    if images.count > 1 {
                        Picker("Screenshot", selection: Binding(get: { current }, set: { selected = $0 })) {
                            ForEach(images, id: \.self) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    Spacer()
                    Button("Open Full Size", systemImage: "arrow.up.left.and.arrow.down.right") {
                        NSWorkspace.shared.open(current.url)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12))
                }
            }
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
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(PinpointStyle.success)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(.green.opacity(0.15), in: .capsule)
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
            VStack(alignment: .leading, spacing: 14) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 6) {
                    if let url = pin.url {
                        GridRow {
                            label("URL")
                            HStack(spacing: 4) {
                                if let destination = URL(string: url) {
                                    Link(url, destination: destination).lineLimit(1).truncationMode(.middle)
                                } else {
                                    Text(url).lineLimit(1).truncationMode(.middle)
                                }
                                Button("Copy URL", systemImage: didCopyURL ? "checkmark" : "doc.on.doc") { copy(url) }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(IconButtonStyle())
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
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Steps before this pin").foregroundStyle(.secondary)
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                            ForEach(Array(pin.reproSteps.enumerated()), id: \.element.id) { offset, step in
                                GridRow {
                                    Text("\(offset + 1)").gridColumnAlignment(.trailing).foregroundStyle(.secondary)
                                    Text(step.timestamp, format: .dateTime.hour().minute().second())
                                        .foregroundStyle(.secondary)
                                    Text(step.summary).textSelection(.enabled)
                                }
                            }
                        }
                        .monospacedDigit()
                    }
                }
            }
            .font(.system(size: 12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 10)
        } label: {
            Text("Captured context").font(.system(size: 13, weight: .semibold))
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary)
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

/// Decodes off the main thread at display size, one image per view, and releases it when the view goes away.
private struct DiskImage: View {
    let url: URL?
    let maxPixelSize: Int
    let contentMode: ContentMode

    @State private var image: CGImage?
    @State private var didFail = false

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: contentMode)
            } else if didFail {
                Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.gray)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .task(id: url) {
            let loaded = await Self.load(url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled else { return }
            image = loaded
            didFail = loaded == nil
        }
        .onDisappear { image = nil }
    }

    private nonisolated static func load(_ url: URL?, maxPixelSize: Int) async -> CGImage? {
        guard let url else { return nil }
        return await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(
                url as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ] as CFDictionary)
        }.value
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
                    .font(.system(size: 12))
                    .foregroundStyle(PinpointStyle.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if !model.linearIssues.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        Text("In Linear").font(.system(size: 12)).foregroundStyle(.secondary)
                        ForEach(model.linearIssues, id: \.identifier) {
                            LinearIssueLink(identifier: $0.identifier, url: $0.url)
                        }
                    }
                }
                .scrollIndicators(.never)
            }
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    barButton("Open Folder", symbol: "folder", .quiet, action: model.openFolder)
                    Button("Open Folder", systemImage: "folder", action: model.openFolder)
                        .labelStyle(.iconOnly)
                        .buttonStyle(IconButtonStyle())
                }
                .help("Open Folder")
                .frame(maxWidth: .infinity, alignment: .leading)

                Picker("Linear issues", selection: $model.groupIssues) {
                    Text("1 issue per pin").tag(false)
                    Text("Grouped").tag(true)
                }
                .labelsHidden()
                .fixedSize()
                .disabled(model.isShipping)

                shipButton
                copyButton
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 11)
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
                    Image(systemName: "paperplane.fill").font(.system(size: 11))
                    Text(count > 0 && count < model.session.pins.count ? "Ship \(count) to Linear" : "Ship to Linear")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
        }
        .buttonStyle(TactileButtonStyle(.quiet, cornerRadius: 8))
        .disabled(model.isShipping || count == 0)
        .fixedSize()
        .help(count == 0 ? "Every selected pin already has an issue, or none is selected" : "Create Linear issues")
    }

    private var copyButton: some View {
        barButton(didCopy ? "Copied!" : "Copy for T3", symbol: didCopy ? "checkmark" : "doc.on.doc", .strong) {
            Task {
                guard await model.copyForT3() else { return }
                didCopy = true
                try? await Task.sleep(for: .seconds(2))
                didCopy = false
            }
        }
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
                Image(systemName: symbol).font(.system(size: 11)).frame(width: 14)
                Text(title)
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
        }
        .buttonStyle(TactileButtonStyle(prominence, cornerRadius: 8))
        .fixedSize()
    }
}
