import AppKit

/// Keeps a copy of Renn's browser extension in a folder that outlives app updates, for Chrome's "Load unpacked".
struct BrowserExtensionInstaller: Sendable {
    /// `web/extension`, which `build-app.sh` puts in the app's resources.
    var source: URL? = Bundle.main.resourceURL?.appending(path: "RennExtension")
    /// Chrome remembers this path, so it never changes.
    var folder = URL.applicationSupportDirectory.appending(path: "Renn/Extension")

    struct Missing: LocalizedError {
        var errorDescription: String? {
            "The browser extension is missing from this build. Load web/extension from the repository instead."
        }
    }

    /// Swaps the whole folder at once, so Chrome never loads a half-copied one, and only if something changed.
    func stage() throws {
        let files = FileManager.default
        guard let source, files.fileExists(atPath: source.appending(path: "manifest.json").path) else { throw Missing() }
        guard !files.contentsEqual(atPath: source.path, andPath: folder.path) else { return }
        let parent = folder.deletingLastPathComponent()
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        let copy = parent.appending(path: ".Extension-\(UUID().uuidString)")
        defer { try? files.removeItem(at: copy) }
        try files.copyItem(at: source, to: copy)
        if files.fileExists(atPath: folder.path) {
            _ = try files.replaceItemAt(folder, withItemAt: copy)
        } else {
            try files.moveItem(at: copy, to: folder)
        }
    }

    /// After a Renn update, for those who set the extension up. The browser picks it up the next time it starts.
    func updateIfStaged() {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        try? stage()
    }

    @MainActor func reveal() {
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }
}

/// A browser that can load the extension.
struct ExtensionBrowser: Identifiable, Sendable {
    static let extensionsPage = "chrome://extensions"

    let name: String
    let id: String

    @MainActor static var installed: [ExtensionBrowser] {
        [
            ExtensionBrowser(name: "Chrome", id: "com.google.Chrome"),
            ExtensionBrowser(name: "Arc", id: "company.thebrowser.Browser"),
            ExtensionBrowser(name: "Brave", id: "com.brave.Browser"),
            ExtensionBrowser(name: "Edge", id: "com.microsoft.edgemac"),
        ].filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.id) != nil }
    }

    /// Whether macOS handed the page to the browser. Some versions open but ignore the address, so copy it as well.
    @MainActor func openExtensionsPage() async -> Bool {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
              let page = URL(string: Self.extensionsPage) else { return false }
        return (try? await NSWorkspace.shared.open([page], withApplicationAt: app, configuration: .init())) != nil
    }
}
