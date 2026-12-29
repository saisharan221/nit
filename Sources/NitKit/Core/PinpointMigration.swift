import Foundation
import os

/// Before it was Nit, Renn was called Pinpoint. For whoever comes straight from there, the first launch copies the API keys
/// and the Whisper models from `~/.pinpoint` and brings the settings over. Everything there stays, and recorded sessions
/// aren't copied. `NitMigration` decides when.
enum PinpointMigration {
    static let formerBaseURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".pinpoint", isDirectory: true)
    private static let logger = Logger(subsystem: "com.renn", category: "migration")

    static let settingsMigratedKey = "renn.migratedPinpointSettings"

    /// Never replaces what Renn already has. What fails is tried again at the next launch.
    static func run(from old: URL, to new: URL) {
        do { try CredentialsStore(baseURL: new).adopt(CredentialsStore(baseURL: old)) } catch {
            logger.error("Copying the API keys failed: \(error.localizedDescription)")
        }
        do { try copyModels(from: old, to: new) } catch {
            logger.error("Copying the Whisper models failed: \(error.localizedDescription)")
        }
    }

    /// Once only, so going back to a default in Renn later isn't undone. Not at all when Renn's own can't be read: they
    /// may hold a no that this would turn into a yes.
    static func migrateSettings(from old: UserDefaults, to new: UserDefaults) {
        let store = SettingsStore(defaults: new)
        guard !new.bool(forKey: settingsMigratedKey), store.knowsUserChoices,
              case .valid(let former) = SettingsStore(defaults: old, key: "pinpoint.settings").stored else { return }
        do {
            if case .valid(let current) = store.stored {
                try store.save(merge(former, into: current))
            } else {
                try store.save(former)
            }
            new.set(true, forKey: settingsMigratedKey)
        } catch {
            logger.error("Copying the settings failed: \(error.localizedDescription)")
        }
    }

    /// Fills in what is still at its default in Renn. Anything else was chosen there and stays.
    static func merge(_ former: NitSettings, into current: NitSettings) -> NitSettings {
        let defaults = NitSettings()
        var merged = current
        func adopt<Value: Equatable>(_ setting: WritableKeyPath<NitSettings, Value>) {
            if current[keyPath: setting] == defaults[keyPath: setting] { merged[keyPath: setting] = former[keyPath: setting] }
        }
        adopt(\.linearTeamKey)
        adopt(\.linearDefaultStateName)
        adopt(\.linearDefaultLabelName)
        adopt(\.githubRepo)
        adopt(\.githubLabel)
        adopt(\.groupLinearIssues)
        adopt(\.maxUnpinnedKeyframes)
        adopt(\.keyframeMinIntervalSeconds)
        adopt(\.maxKeyframeWidth)
        adopt(\.jpegQuality)
        adopt(\.autoListenOnPin)
        adopt(\.autoNarrateOnStart)
        adopt(\.recordSessionVideo)
        adopt(\.structureTicketsOnDevice)
        adopt(\.whisperModel)
        adopt(\.whisperModelRemoved)
        adopt(\.webBridgeEnabled)
        adopt(\.webBridgePort)
        adopt(\.hasCompletedOnboarding)
        // The same keys can carry another label on another keyboard layout.
        if current.hotKeys.customizedCount == 0 { merged.hotKeys = former.hotKeys }
        // Choosing this Mac in Renn looks like the default too, since every save writes every setting. The flags tell.
        if current.transcriptionProvider == defaults.transcriptionProvider, !current.keepsTranscriptionLocal {
            merged.transcriptionProvider = former.transcriptionProvider
            merged.keepsTranscriptionLocal = former.keepsTranscriptionLocal
        }
        if current.writingProvider == defaults.writingProvider, !current.keepsWritingOnDevice {
            merged.writingProvider = former.writingProvider
            merged.keepsWritingOnDevice = former.keepsWritingOnDevice
        }
        // Consent to send screenshots: a no in either app stays a no.
        merged.sendScreenshotsToCloudLLM = current.sendScreenshotsToCloudLLM && former.sendScreenshotsToCloudLLM
        merged.disconnectedAgentApps.formUnion(former.disconnectedAgentApps)
        return merged
    }

    private static func copyModels(from old: URL, to new: URL) throws {
        let files = FileManager.default
        let source = WhisperModelManager.modelsURL(in: old), target = WhisperModelManager.modelsURL(in: new)
        guard files.fileExists(atPath: source.path), !files.fileExists(atPath: target.path) else { return }
        try withStagingFolder(in: new) { staging in
            let copy = WhisperModelManager.modelsURL(in: staging)
            try files.copyItem(at: source, to: copy)
            try WhisperModelManager.renameFormerMarkers(in: staging)
            try files.moveItem(at: copy, to: target)
        }
    }

    /// For copies that are prepared in a folder of their own and then moved into place, so half a copy never counts. On
    /// APFS the copy is a clone, which is instant and takes no space.
    static func withStagingFolder(in new: URL, _ body: (URL) throws -> Void) throws {
        let files = FileManager.default
        try files.createDirectory(at: new, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = new.appendingPathComponent(".migration-\(UUID().uuidString)", isDirectory: true)
        defer { try? files.removeItem(at: staging) }
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try body(staging)
    }
}
