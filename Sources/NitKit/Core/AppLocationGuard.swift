import Foundation

/// Spots a copy of Renn that runs from where it was downloaded, and installs it for good. That place doesn't last: a disk
/// image is ejected and Downloads gets cleaned up, and with it goes the path AI apps start Renn by.
enum AppLocationGuard {
    enum TemporaryLocation: Equatable, Sendable {
        case diskImage
        /// macOS runs a downloaded app from a random, read-only folder until the user has moved it.
        case translocated
        case downloads
    }

    static let installedURL = URL(filePath: "/Applications/Renn.app", directoryHint: .isDirectory)

    /// Nil when `bundle` is installed, was built here, or is somewhere else the user chose to keep it.
    static func temporaryLocation(
        of bundle: URL = Bundle.main.bundleURL,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        isReadOnly: (URL) -> Bool = isOnReadOnlyVolume
    ) -> TemporaryLocation? {
        let path = bundle.standardizedFileURL.pathComponents
        let isBuild = path.contains { $0.hasPrefix(".build") || $0 == "DerivedData" }
        guard bundle.pathExtension == "app", !isBuild else { return nil }
        if path.contains("AppTranslocation") { return .translocated }
        // An external disk is mounted there too, and an app can stay on that.
        if path.starts(with: ["/", "Volumes"]) { return isReadOnly(bundle) ? .diskImage : nil }
        let downloads = homeURL.appending(path: "Downloads").standardizedFileURL.pathComponents
        return path.starts(with: downloads) ? .downloads : nil
    }

    static func isOnReadOnlyVolume(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
    }

    /// Copies `bundle` to `destination`. A version already there is replaced only once the copy is complete, so a failure
    /// leaves it as it was.
    static func install(_ bundle: URL, at destination: URL = installedURL) throws {
        let files = FileManager.default
        let staging = try files.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true
        )
        defer { try? files.removeItem(at: staging) }
        let copy = staging.appending(path: destination.lastPathComponent, directoryHint: .isDirectory)
        try files.copyItem(at: bundle, to: copy)
        removeQuarantine(from: copy)
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: copy, options: .usingNewMetadataOnly)
        } else {
            try files.moveItem(at: copy, to: destination)
        }
    }

    /// The user has already allowed this app to open. Still marked, the copy would be translocated all over again.
    private static func removeQuarantine(from bundle: URL) {
        let contents = FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: nil)
        for case let url as URL in [bundle] + (contents?.allObjects ?? []) {
            removexattr(url.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        }
    }

    /// Opens `app` once all of `processes` are gone, so two copies never compete for the shortcuts. Gives up on one that is
    /// still running after a minute, as when the user chose to stay with unsaved edits.
    static func open(_ app: URL = installedURL, afterExitOf processes: [pid_t], with opener: String = "/usr/bin/open") throws {
        let waiter = Process()
        waiter.executableURL = URL(filePath: "/bin/sh")
        waiter.arguments = ["-c", """
            opener=$1 app=$2
            shift 2
            for pid; do
                tries=0
                while /bin/kill -0 "$pid" 2>/dev/null; do
                    tries=$((tries + 1))
                    [ "$tries" -le 600 ] || exit 1
                    /bin/sleep 0.1
                done
            done
            exec "$opener" "$app"
            """, "sh", opener, app.path] + processes.map(String.init)
        try waiter.run()
    }
}
