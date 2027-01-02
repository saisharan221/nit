import AppKit
import os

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

    /// Whether `executable` is Renn in such a place, which may be gone by now, as after ejecting the disk image.
    static func isTemporaryRenn(_ executable: String, homeURL: URL) -> Bool {
        let inside = "/Contents/MacOS/Renn"
        guard executable.hasSuffix("/Renn.app" + inside) else { return false }
        return temporaryLocation(of: URL(filePath: String(executable.dropLast(inside.count))), homeURL: homeURL) {
            !FileManager.default.fileExists(atPath: $0.path) || isOnReadOnlyVolume($0)
        } != nil
    }

    static func isOnReadOnlyVolume(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
    }

    struct OtherCopyOpen: LocalizedError {
        var errorDescription: String? { "Another copy of Renn is still open, maybe with unsaved edits. Quit it, then try again." }
    }

    /// Installs `bundle` once every other copy has quit. One that stays open may be the installed one, and would be left
    /// running without its files, so then nothing is replaced.
    @MainActor
    static func move(
        _ bundle: URL, to destination: URL = installedURL, closing others: [pid_t], patience: Duration = .seconds(15),
        quit: (pid_t) -> Void = { NSRunningApplication(processIdentifier: $0)?.terminate() }
    ) async throws {
        others.forEach(quit)
        let deadline = ContinuousClock.now + patience
        while others.contains(where: isRunning) {
            guard ContinuousClock.now < deadline else { throw OtherCopyOpen() }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.detached(priority: .userInitiated) { try install(bundle, at: destination) }.value
    }

    private static func isRunning(_ process: pid_t) -> Bool { kill(process, 0) == 0 || errno != ESRCH }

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
        // The user has already allowed this app to open. Still marked, it would be translocated all over again.
        try removeQuarantine(from: copy)
        for case let url as URL in files.enumerator(at: copy, includingPropertiesForKeys: nil)?.allObjects ?? [] {
            do { try removeQuarantine(from: url) } catch {
                logger.error("\(url.lastPathComponent, privacy: .public) is still quarantined: \(error.localizedDescription, privacy: .public)")
            }
        }
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: copy, options: .usingNewMetadataOnly)
        } else {
            try files.moveItem(at: copy, to: destination)
        }
    }

    private static let logger = Logger(subsystem: "com.renn", category: "install")

    /// Looks first, because removing the mark from a read-only file is refused even when there is none.
    static func removeQuarantine(from url: URL) throws {
        let name = "com.apple.quarantine"
        func isClean(_ result: Int) -> Bool { result < 0 && [ENOATTR, ENOENT].contains(errno) }
        if isClean(getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)) { return }
        let result = removexattr(url.path, name, XATTR_NOFOLLOW)
        guard result != 0, !isClean(Int(result)) else { return }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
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
