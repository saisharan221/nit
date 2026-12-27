import Foundation
import os

/// Nit was called Pinpoint. The first launch copies the API keys and the Whisper models from `~/.pinpoint`, so nobody
/// has to add or download them again. Everything there stays, and recorded sessions aren't copied.
enum PinpointMigration {
    static let formerBaseURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".pinpoint", isDirectory: true)
    private static let logger = Logger(subsystem: "com.nit", category: "migration")

    /// Never replaces what Nit already has. What fails is tried again at the next launch.
    static func run(from old: URL = formerBaseURL, to new: URL = SessionStore.defaultBaseURL) {
        do { try CredentialsStore(baseURL: new).adopt(CredentialsStore(baseURL: old)) } catch {
            logger.error("Copying the API keys failed: \(error.localizedDescription)")
        }
        do { try copyModels(from: old, to: new) } catch {
            logger.error("Copying the Whisper models failed: \(error.localizedDescription)")
        }
    }

    /// Prepared in a folder of its own and then moved into place, so half a copy never counts. On APFS the copy is a
    /// clone, which is instant and takes no space.
    private static func copyModels(from old: URL, to new: URL) throws {
        let files = FileManager.default
        let source = WhisperModelManager.modelsURL(in: old), target = WhisperModelManager.modelsURL(in: new)
        guard files.fileExists(atPath: source.path), !files.fileExists(atPath: target.path) else { return }
        try files.createDirectory(at: new, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = new.appendingPathComponent(".migration-\(UUID().uuidString)", isDirectory: true)
        defer { try? files.removeItem(at: staging) }
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        let copy = WhisperModelManager.modelsURL(in: staging)
        try files.copyItem(at: source, to: copy)
        try WhisperModelManager.renameFormerMarkers(in: staging)
        try files.moveItem(at: copy, to: target)
    }
}
