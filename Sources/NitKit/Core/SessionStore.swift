import Darwin
import Foundation
import os

/// Sole owner of `~/.renn/`, except for the API keys in `CredentialsStore`. Disk is the only source of truth: every mutation loads, changes and atomically
/// rewrites `session.json`, so a crash loses nothing and the separate `--mcp` process always reads current data.
/// `MemoryStore` keeps a searchable copy in step.
/// Every write is redacted here, so no caller can persist an unscrubbed note, title, transcript or URL.
public actor SessionStore {
    public static let defaultBaseURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".renn", isDirectory: true)

    public nonisolated let baseURL: URL
    nonisolated let memory: MemoryStore
    private var maxUnpinnedKeyframes: Int
    private let fileManager = FileManager.default
    /// Held from the start of a recording until everything said in it has been read.
    private var locks: [String: SessionLock] = [:]

    private static let sessionName = "session.json"
    private static let bundleName = "bundle.md"
    private static let videoName = "recording.mp4"
    private nonisolated var sessionsURL: URL { baseURL.appendingPathComponent("sessions", isDirectory: true) }
    private nonisolated var latestJSONURL: URL { baseURL.appendingPathComponent("latest.json") }
    private nonisolated var latestMarkdownURL: URL { baseURL.appendingPathComponent("latest.md") }

    public init(
        baseURL: URL = SessionStore.defaultBaseURL,
        maxUnpinnedKeyframes: Int = NitSettings().maxUnpinnedKeyframes
    ) {
        self.init(baseURL: baseURL, maxUnpinnedKeyframes: maxUnpinnedKeyframes, memory: MemoryStore(baseURL: baseURL))
    }

    init(baseURL: URL, maxUnpinnedKeyframes: Int = NitSettings().maxUnpinnedKeyframes, memory: MemoryStore) {
        self.baseURL = baseURL
        self.memory = memory
        self.maxUnpinnedKeyframes = max(1, maxUnpinnedKeyframes)
    }

    public func setMaxUnpinnedKeyframes(_ count: Int) {
        maxUnpinnedKeyframes = max(1, count)
    }

    /// Resolve any model `relativePath` with `directory(for: id).appendingPathComponent(path)`.
    public nonisolated func directory(for sessionID: String) -> URL {
        sessionsURL.appendingPathComponent(sessionID, isDirectory: true)
    }

    // MARK: Recording

    /// - Parameter isRecording: Marks the session as in use, for other Renns too, until `release(_:)`.
    public func createSession(startedAt: Date = Date(), isRecording: Bool = false) throws -> QASession {
        let session = QASession(id: Self.makeID(for: startedAt), startedAt: startedAt)
        let directory = directory(for: session.id)
        try storage {
            for folder in ["keyframes", "pins"] {
                // Owner-only: sessions contain screenshots.
                try fileManager.createDirectory(
                    at: directory.appendingPathComponent(folder),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            if isRecording { locks[session.id] = try SessionLock(in: directory) }
        }
        try write(session)
        return session
    }

    /// Nobody is recording or transcribing the session any more.
    func release(_ id: String) {
        locks.removeValue(forKey: id)?.release()
    }

    /// Whether any running Renn is recording or transcribing the session.
    nonisolated func isInUse(_ id: String) -> Bool {
        Self.isValidID(id) && SessionLock.isHeld(in: directory(for: id))
    }

    /// Saves a keyframe, then evicts the oldest unpinned keyframes beyond the cap.
    @discardableResult
    public func saveKeyframe(_ frame: CapturedFrame, sessionID: String) throws -> KeyframeRef {
        var session = try loadSession(id: sessionID)
        let directory = directory(for: sessionID)
        let number = (session.keyframes.compactMap { Self.fileNumber(in: $0.relativePath) }.max() ?? 0) + 1
        let keyframe = KeyframeRef(
            timestamp: frame.capturedAt,
            relativePath: String(format: "keyframes/kf-%03d.jpg", number),
            appName: frame.appName,
            url: frame.url.map(SecretRedactor.sanitizeURL),
            byteSize: frame.jpegData.count
        )
        try write(frame.jpegData, to: keyframe.relativePath, inSession: sessionID)
        session.keyframes.append(keyframe)
        let evicted = evictExcessKeyframes(from: &session)
        // Memory has nothing about keyframes, and there is one every few seconds.
        try write(session, remembering: false)
        deleteAssets(evicted.map(\.relativePath), in: directory)
        return keyframe
    }

    /// Persists a pin and its screenshots, assigning `index` and asset paths. Each is named for what it is, JPEG or PNG,
    /// since uploads go by the extension. Keeps the caller's `beforeKeyframePath` if it
    /// still exists, else uses the last keyframe taken at or before `pin.createdAt`; either way it is exempt from eviction.
    @discardableResult
    public func addPin(
        _ pin: PinItem,
        annotatedPNG: Data?,
        croppedPNG: Data?,
        sessionID: String
    ) throws -> PinItem {
        var session = try loadSession(id: sessionID)
        var pin = pin.redacted()
        pin.index = (session.pins.map(\.index).max() ?? 0) + 1

        func save(_ image: Data?, _ suffix: String) throws -> String? {
            guard let image else { return nil }
            let type = image.starts(with: [0xFF, 0xD8, 0xFF]) ? "jpg" : "png"
            let path = String(format: "pins/pin-%03d-%@.%@", pin.index, suffix, type)
            try write(image, to: path, inSession: sessionID)
            return path
        }
        pin.annotatedImagePath = try save(annotatedPNG, "annotated")
        pin.croppedImagePath = try save(croppedPNG, "crop")

        let before = session.keyframes.firstIndex { $0.relativePath == pin.beforeKeyframePath }
            ?? session.keyframes.lastIndex { $0.timestamp <= pin.createdAt }
        pin.beforeKeyframePath = before.map { session.keyframes[$0].relativePath }
        if let before { session.keyframes[before].isPinned = true }

        session.pins.append(pin)
        try write(session)
        return pin
    }

    /// Where a session's screen recording goes. Throws if that would lead outside its folder.
    public func videoURL(sessionID: String) throws -> URL {
        try containedURL(for: Self.videoName, inSession: sessionID)
    }

    /// Links the recording if there is one on disk with anything in it.
    @discardableResult
    public func attachVideo(sessionID: String) throws -> QASession {
        let url = try videoURL(sessionID: sessionID)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return try updateSession(sessionID) { $0.videoPath = size > 0 ? Self.videoName : nil }
    }

    /// After a crash: links the recording if it plays, finished or not, and deletes whatever doesn't.
    @discardableResult
    public func recoverVideo(sessionID: String) async throws -> QASession {
        let url = try videoURL(sessionID: sessionID)
        let staging = try stagedVideoURL(sessionID: sessionID)
        if await !VideoFile.isPlayable(url) {
            try? fileManager.removeItem(at: url)
            if await VideoFile.isPlayable(staging) { try storage { try fileManager.moveItem(at: staging, to: url) } }
        }
        try? fileManager.removeItem(at: staging)
        return try attachVideo(sessionID: sessionID)
    }

    /// Deletes what is left of a recording that was never finished.
    public func discardStagedVideo(sessionID: String) throws {
        try? fileManager.removeItem(at: stagedVideoURL(sessionID: sessionID))
    }

    private func stagedVideoURL(sessionID: String) throws -> URL {
        try containedURL(for: VideoFile.stagingURL(for: videoURL(sessionID: sessionID)).lastPathComponent, inSession: sessionID)
    }

    // MARK: Temporary audio

    private static let temporaryAudioPrefix = "audio.tmp-"

    /// Where the narration recorded while the microphone was on for the `number`th time waits to be transcribed.
    nonisolated func audioClipURL(_ number: Int, sessionID: String) -> URL {
        directory(for: sessionID).appendingPathComponent("\(Self.temporaryAudioPrefix)\(number).wav")
    }

    /// Deletes every recording of the user's voice in a session's folder. Not isolated, so it can run in a `defer`.
    /// Returns whether there was any. Throws if some is still there afterwards, or if there is no telling.
    @discardableResult
    nonisolated func discardTemporaryAudio(sessionID: String) throws -> Bool {
        let directory = directory(for: sessionID)
        guard Self.isValidID(sessionID), Self.isContained(directory.path, in: sessionsURL) else { return false }
        let found = try Self.temporaryAudio(in: directory)
        var remaining = found
        for _ in 0..<3 where !remaining.isEmpty {
            for file in remaining { try? FileManager.default.removeItem(at: file) }
            remaining = try Self.temporaryAudio(in: directory)
            if !remaining.isEmpty {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            }
        }
        guard remaining.isEmpty else { throw NitError.audioNotDeleted(directory.path) }
        return !found.isEmpty
    }

    /// Deletes what a crash left behind, in any session that isn't in use. Returns the sessions that had some, and why
    /// any of it is still there.
    func discardLeftoverAudio() -> (sessions: Set<String>, failure: (any Error)?) {
        var sessions: Set<String> = []
        var failure: (any Error)?
        do { _ = try Self.contents(of: sessionsURL) } catch { failure = error }
        for id in sessionIDs() where !isInUse(id) {
            do {
                if try discardTemporaryAudio(sessionID: id) { sessions.insert(id) }
            } catch {
                sessions.insert(id)
                failure = error
            }
        }
        return (sessions, failure)
    }

    private static func temporaryAudio(in directory: URL) throws -> [URL] {
        try contents(of: directory)
            .filter { $0.hasPrefix(temporaryAudioPrefix) || $0.hasSuffix(".m4a") }
            .map(directory.appendingPathComponent)
    }

    /// Empty if there is no such folder. One that lost its permissions gets them back first.
    private static func contents(of directory: URL) throws -> [String] {
        func list() throws -> [String] {
            do {
                return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            } catch CocoaError.fileReadNoSuchFile {
                return []
            }
        }
        do { return try list() } catch {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            do { return try list() } catch { throw NitError.audioNotDeleted(directory.path) }
        }
    }

    // MARK: Editing

    /// Atomic read-modify-write for anything without a dedicated method, e.g. `recentEvents` or Linear links.
    @discardableResult
    public func updateSession(
        _ id: String,
        _ mutate: @Sendable (inout QASession) throws -> Void
    ) throws -> QASession {
        var session = try loadSession(id: id)
        try mutate(&session)
        return try write(session)
    }

    /// Saves the review window's edits to the stored pin with the same `id`; no-op if it was removed. Only
    /// user-editable fields are taken, so a stale copy can't erase Linear links or uploads written meanwhile.
    @discardableResult
    public func updatePin(_ pin: PinItem, sessionID: String) throws -> QASession {
        try updateSession(sessionID) { session in
            guard let index = session.pins.firstIndex(where: { $0.id == pin.id }) else { return }
            session.pins[index].applyEditableFields(from: pin)
        }
    }

    /// Removes a pin and its screenshots. Other pins keep their indexes. Its "before" keyframe loses its protection unless
    /// another pin uses it, and the keyframe cap applies again. Whatever else may repeat what the pin said goes too: a
    /// generated session title and summary, and what a rewrite of the whole session wrote about the other pins.
    @discardableResult
    public func removePin(id: UUID, sessionID: String) throws -> QASession {
        var session = try loadSession(id: sessionID)
        guard let removed = session.pins.first(where: { $0.id == id }) else { return session }
        session.removePin(id)
        session.clearGeneratedText()
        _ = session.restoreOwnText()
        let referenced = Set(session.pins.compactMap(\.beforeKeyframePath))
        for index in session.keyframes.indices {
            session.keyframes[index].isPinned = referenced.contains(session.keyframes[index].relativePath)
        }
        let evicted = evictExcessKeyframes(from: &session)
        session = try write(session)
        let assets = [removed.annotatedImagePath, removed.croppedImagePath].compactMap(\.self)
        deleteAssets(assets + evicted.map(\.relativePath), in: directory(for: sessionID))
        return session
    }

    // MARK: Finalizing

    /// Ends the session, writes `bundle.md`, and refreshes `latest.json` / `latest.md`. Safe to call again after review
    /// edits: the original end time is kept, and an older session never displaces a newer one as latest.
    /// `markdown` receives the ended session and its absolute directory.
    @discardableResult
    public func finalizeSession(
        id: String,
        endedAt: Date = Date(),
        markdown: @Sendable (QASession, URL) throws -> String
    ) throws -> QASession {
        var session = try loadSession(id: id)
        session.endedAt = session.endedAt ?? endedAt
        session.bundleMarkdownPath = Self.bundleName
        session = session.redacted()
        let bundle = Data(try markdown(session, directory(for: id)).utf8)
        try write(bundle, to: Self.bundleName, inSession: id)
        try write(session)

        if let latest = try? latestSession(), latest.startedAt > session.startedAt { return session }
        try writeLatest(session, bundle: bundle)
        return session
    }

    // MARK: Reading

    public func loadSession(id: String) throws -> QASession { try readSession(id: id) }

    private nonisolated func readSession(id: String) throws -> QASession {
        let url = try validatedDirectory(for: id).appendingPathComponent(Self.sessionName)
        guard FileManager.default.fileExists(atPath: url.path) else { throw NitError.sessionNotFound(id) }
        let session = try storage { try JSONDecoder.nit.decode(QASession.self, from: Data(contentsOf: url)) }
        // Its asset paths are trusted relative to this folder, so it must really be this folder's session.
        guard session.id == id else { throw NitError.storageFailed("\(id)/session.json is for “\(session.id)”.") }
        return session
    }

    /// The newest finalized session, or nil if there is none.
    public func latestSession() throws -> QASession? {
        guard let data = try? Data(contentsOf: latestJSONURL),
              let summary = try? JSONDecoder.nit.decode(SessionSummary.self, from: data),
              let session = try? loadSession(id: summary.id)
        else { return newestFinalizedSession() }
        return session
    }

    /// The session `latest.json` points at, rendered fresh from `session.json` exactly as MCP renders it, so the CLI
    /// and MCP agree even when a `bundle.md` write failed after an edit. `latest.md` is only a copy for people.
    public func latestMarkdown() -> String? {
        guard let session = try? latestSession() else { return nil }
        return MarkdownExporter.renderSession(session, sessionDirectory: directory(for: session.id))
    }

    /// Newest first, including a live session (`endedAt == nil`). Unreadable sessions are skipped.
    public func listSessions(limit: Int = 10) -> [SessionSummary] {
        newestSessions(limit) { _ in true }.map(summary)
    }

    public func totalDiskUsage() -> Int {
        Self.size(of: baseURL)
    }

    // MARK: Deleting

    public func deleteSession(id: String) throws {
        let directory = try validatedDirectory(for: id)
        guard fileManager.fileExists(atPath: directory.path) else { throw NitError.sessionNotFound(id) }
        try storage { try fileManager.removeItem(at: directory) }
        updateMemory(of: id)
        release(id)
        try repairLatest()
    }

    /// Deletes sessions started before `cutoff`, returning how many. Sessions in use are kept.
    @discardableResult
    public func pruneSessions(olderThan cutoff: Date, activeSessionID: String? = nil) throws -> Int {
        let expired = sessionIDs().filter { id in
            guard id != activeSessionID, !isInUse(id) else { return false }
            return startDate(ofSession: id) < cutoff
        }
        for id in expired { try deleteSession(id: id) }
        return expired.count
    }

    // MARK: Memory

    /// Brings memory in line with the sessions on disk: those that came from Nit, changed while memory couldn't be written,
    /// or are gone. Quick when nothing changed. Reads files itself, so a first run never keeps the actor from recording.
    nonisolated func syncMemory() throws {
        for id in try outdatedMemories() { try syncMemory(of: id) }
    }

    /// Looks something up, never in a memory that is behind the disk: that could bring up what the user deleted. Checked
    /// again afterwards, since a session or a rule may go while this reads.
    nonisolated func recall<T>(_ read: (MemoryStore) throws -> T) throws -> T {
        // Each try takes milliseconds, and only constant deleting makes for more than one or two.
        for _ in 0..<10 {
            try syncMemory()
            let erasures = try memory.erasures()
            let result = try read(memory)
            // Another copy of Renn may have deleted a session from both, so they agree again. The count tells, and comes last,
            // so it covers the comparison too.
            if try outdatedMemories().isEmpty, try memory.erasures() == erasures { return result }
        }
        throw NitError.memoryUnavailable("sessions are being changed")
    }

    /// Sessions that memory has another version of than the disk, or that only one of them has.
    private nonisolated func outdatedMemories() throws -> [String] {
        let found: [String]
        do {
            found = try FileManager.default.contentsOfDirectory(atPath: sessionsURL.path)
        } catch CocoaError.fileReadNoSuchFile {
            found = []
        } catch {
            throw NitError.memoryUnavailable(error.localizedDescription)
        }
        let indexed = try memory.indexedSessions()
        return Set(found.filter(Self.isValidID)).union(indexed.keys).sorted(by: >).filter { changed($0) != indexed[$0] }
    }

    private nonisolated func syncMemory(of id: String) throws {
        try memory.sync(id) {
            // Before reading, so a change right after counts as one.
            changed(id).map { (try? readSession(id: id), $0) }
        }
    }

    /// Never fails a save or a deletion. `recall` makes up for it, or refuses to answer.
    private func updateMemory(of id: String) {
        do { try syncMemory(of: id) } catch {
            Self.logger.error("Remembering session \(id) failed: \(error.localizedDescription)")
        }
    }

    /// When the file of the session last changed in any way, in nanoseconds. Nil if there is none.
    private nonisolated func changed(_ id: String) -> Int64? {
        var info = stat()
        guard Self.isValidID(id), stat(directory(for: id).appendingPathComponent(Self.sessionName).path, &info) == 0 else { return nil }
        return Int64(info.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(info.st_ctimespec.tv_nsec)
    }

    // MARK: - Private

    private static let logger = Logger(subsystem: "com.renn", category: "store")

    /// Points `latest.*` at the newest remaining session after a deletion.
    private func repairLatest() throws {
        guard let session = try latestSession() else {
            try? fileManager.removeItem(at: latestJSONURL)
            try? fileManager.removeItem(at: latestMarkdownURL)
            return
        }
        let bundleURL = directory(for: session.id).appendingPathComponent(Self.bundleName)
        try writeLatest(session, bundle: storage { try Data(contentsOf: bundleURL) })
    }

    /// `latest.json` is the one authoritative pointer; `latest.md` follows it on a best-effort basis.
    private func writeLatest(_ session: QASession, bundle: Data) throws {
        try write(storage { try JSONEncoder.nit.encode(summary(session)) }, to: latestJSONURL)
        try? bundle.write(to: latestMarkdownURL, options: .atomic)
    }

    /// Drops the oldest unpinned keyframes beyond the cap, returning them so their files can be deleted after saving.
    private func evictExcessKeyframes(from session: inout QASession) -> [KeyframeRef] {
        let evicted = Array(session.keyframes.filter { !$0.isPinned }.dropLast(maxUnpinnedKeyframes))
        let ids = Set(evicted.map(\.id))
        session.keyframes.removeAll { ids.contains($0.id) }
        return evicted
    }

    private func deleteAssets(_ paths: [String], in directory: URL) {
        for url in paths.compactMap({ Self.safeAssetURL(relativePath: $0, in: directory) }) {
            try? fileManager.removeItem(at: url)
        }
    }

    private func newestFinalizedSession() -> QASession? {
        newestSessions(1) { $0.bundleMarkdownPath != nil }.first
    }

    /// Reads each session once. A lazy `compactMap` reads it twice, and crashes if it was deleted in between.
    private func newestSessions(_ limit: Int, where isIncluded: (QASession) -> Bool) -> [QASession] {
        var sessions: [QASession] = []
        for id in sessionIDs() where sessions.count < limit {
            if let session = try? loadSession(id: id), isIncluded(session) { sessions.append(session) }
        }
        return sessions
    }

    /// Newest first; IDs start with a sortable timestamp.
    private func sessionIDs() -> [String] {
        ((try? fileManager.contentsOfDirectory(atPath: sessionsURL.path)) ?? [])
            .filter(Self.isValidID)
            .sorted(by: >)
    }

    private func startDate(ofSession id: String) -> Date {
        if let session = try? loadSession(id: id) { return session.startedAt }
        // Corrupt session: fall back to file dates so it can still be pruned.
        let attributes = try? fileManager.attributesOfItem(atPath: directory(for: id).path)
        return attributes?[.modificationDate] as? Date ?? .distantFuture
    }

    private func summary(_ session: QASession) -> SessionSummary {
        let directory = directory(for: session.id)
        return SessionSummary(session: session, directory: directory, totalBytes: Self.size(of: directory))
    }

    /// The persistence boundary: returns the redacted session that was actually written.
    @discardableResult
    private func write(_ session: QASession, remembering: Bool = true) throws -> QASession {
        let session = session.redacted()
        let data = try storage { try JSONEncoder.nit.encode(session) }
        try write(data, to: Self.sessionName, inSession: session.id)
        if remembering { updateMemory(of: session.id) }
        return session
    }

    private func write(_ data: Data, to relativePath: String, inSession id: String) throws {
        try write(data, to: containedURL(for: relativePath, inSession: id))
    }

    /// Refuses a path that a planted symlink would send outside the session folder, or the folder outside `sessions/`.
    private func containedURL(for relativePath: String, inSession id: String) throws -> URL {
        let directory = try validatedDirectory(for: id)
        guard Self.isContained(directory.path, in: sessionsURL),
              let url = Self.safeAssetURL(relativePath: relativePath, in: directory)
        else { throw NitError.storageFailed("\(id)/\(relativePath) leads outside its session folder.") }
        return url
    }

    private func write(_ data: Data, to url: URL) throws {
        try storage { try data.write(to: url, options: .atomic) }
    }

    private nonisolated func storage<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch { throw NitError.storageFailed(error.localizedDescription) }
    }

    /// IDs arrive from MCP clients and the CLI, so reject anything that could escape `sessions/`.
    private nonisolated func validatedDirectory(for id: String) throws -> URL {
        guard Self.isValidID(id) else { throw NitError.sessionNotFound(id) }
        return directory(for: id)
    }

    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "-"): true
            default: false
            }
        }
    }

    // MARK: Asset paths

    /// Whether a model `relativePath` stays inside its session folder on paper: not absolute, no `.` or `..`.
    public static func isSafeRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.hasPrefix("~")
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
                !part.isEmpty && part != "." && part != ".."
            }
    }

    /// The file a model `relativePath` names, or nil unless it is inside `directory` even after resolving symlinks.
    /// Paths come from `session.json`, which anything running as the user can edit, so check before every read,
    /// upload or delete.
    public static func safeAssetURL(relativePath: String, in directory: URL) -> URL? {
        guard isSafeRelativePath(relativePath) else { return nil }
        let candidate = directory.appendingPathComponent(relativePath)
        return isContained(candidate.path, in: directory) ? candidate : nil
    }

    /// What a model `relativePath` names, unless there is a symlink anywhere on the way: even one that stays inside the
    /// session folder could pass off one highlight's screenshot as another's.
    static func readAsset(relativePath: String, in directory: URL) -> Data? {
        guard safeAssetURL(relativePath: relativePath, in: directory) != nil,
              let parent = realPath(directory.deletingLastPathComponent().path)
        else { return nil }
        let path = "\(parent)/\(directory.lastPathComponent)/\(relativePath)"
        // Without O_NONBLOCK, a planted pipe would hang this forever.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return try? file.readToEnd()
    }

    /// Whether `path` is strictly inside `directory` once both are resolved through symlinks.
    private static func isContained(_ path: String, in directory: URL) -> Bool {
        guard let root = realPath(directory.path) else { return false }
        // A missing file can't be a symlink, so resolve the part that exists and append the rest.
        var existing = path
        var missing: [String] = []
        var info = stat()
        while lstat(existing, &info) != 0, existing != "/" {
            missing.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        guard let resolved = realPath(existing) else { return false }
        return ([resolved] + missing).joined(separator: "/").hasPrefix(root + "/")
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Exactly what `makeID` makes, like `20261227-203436-e7ea95`, so an ID that was cut short is none.
    static func isGeneratedID(_ id: String) -> Bool { id.wholeMatch(of: /[0-9]{8}-[0-9]{6}-[0-9a-f]{6}/) != nil }

    private static func makeID(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "\(formatter.string(from: date))-\(UUID().uuidString.prefix(6).lowercased())"
    }

    private static func fileNumber(in path: String) -> Int? {
        Int(path.filter(\.isNumber))
    }

    private static func size(of directory: URL) -> Int {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        return files?.reduce(0) { total, file in
            total + ((try? (file as? URL)?.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        } ?? 0
    }
}

/// Tells every running Renn that a session's folder is in use. macOS drops it when the process ends, however that
/// happens, so a session that crashed never looks busy.
final class SessionLock: Sendable {
    private static let name = ".active.lock"

    private let descriptor: Int32
    private let path: String

    init(in directory: URL) throws {
        path = directory.appendingPathComponent(Self.name).path
        descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            let code = errno
            close(descriptor)
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
    }

    /// Call once.
    func release() {
        unlink(path)
        close(descriptor)
    }

    static func isHeld(in directory: URL) -> Bool {
        let descriptor = open(directory.appendingPathComponent(name).path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }
}
