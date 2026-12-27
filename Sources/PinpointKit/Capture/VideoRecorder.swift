import AVFoundation
import Carbon.HIToolbox
import ScreenCaptureKit

/// A running session recording, so tests can stand in for the real one.
protocol SessionVideoRecording: Sendable {
    /// Takes no frame from this moment on. Returns at once; `stop()` finishes the file.
    func beginCutoff()
    /// Finishes the file. Returns whether there is a playable recording.
    func stop() async -> Bool
    /// Throws the recording away, file and all.
    func discard()
}

/// Small enough to leave on: about 3 MB a minute, encoded by the Mac's media engine.
enum VideoFormat {
    static let maxWidth = 1440
    static let framesPerSecond: Int32 = 10
    static let averageBitRate = 380_000

    /// Never upscaled. HEVC needs an even width and height.
    static func size(for native: CGSize) -> (width: Int, height: Int) {
        let scaled = ScreenCapturer.scaledSize(native, maxWidth: maxWidth)
        return (max(2, Int(scaled.width) / 2 * 2), max(2, Int(scaled.height) / 2 * 2))
    }

    static func outputSettings(width: Int, height: Int) -> [String: Any] {
        [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: averageBitRate,
                AVVideoExpectedSourceFrameRateKey: framesPerSecond,
                // Jumping to a moment in Review has at most this much to decode first.
                AVVideoMaxKeyFrameIntervalDurationKey: 4,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
    }

    static func streamConfiguration(width: Int, height: Int) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: framesPerSecond)
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        // Room for the frames `VideoFileWriter` holds back, or none would arrive meanwhile.
        configuration.queueDepth = 6
        configuration.showsCursor = true
        // The microphone belongs to dictation, and nothing else is recorded.
        configuration.capturesAudio = false
        return configuration
    }
}

/// The recording's file, which has its final name only once it is known to play.
enum VideoFile {
    static func stagingURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".tmp")
    }

    /// Whether there is a picture to show for some time, whatever the file is called.
    static func isPlayable(_ url: URL) async -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let asset = AVURLAsset(url: url, options: [AVURLAssetOverrideMIMETypeKey: "video/mp4"])
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty,
              let duration = try? await asset.load(.duration)
        else { return false }
        return duration.isNumeric && duration > .zero
    }
}

/// When a password may have been on screen, on the clock frames are stamped with. A frame can reach the encoder long
/// after it was drawn, so what counts is whether Secure Input was on then, not whether it is on now.
final class SecureInputTimeline: @unchecked Sendable {
    /// Added on both sides of every interval.
    static let padding = CMTime(value: 250, timescale: 1000)
    /// Well under `padding`, since macOS doesn't announce changes.
    static let sampleInterval: DispatchTimeInterval = .milliseconds(50)

    private let isOn: @Sendable () -> Bool
    let now: @Sendable () -> CMTime
    private let lock = NSLock()
    private var past: [(start: CMTime, end: CMTime)] = []
    private var onSince: CMTime?
    private var lastSeenOff: CMTime?
    private var timer: (any DispatchSourceTimer)?

    init(
        isOn: @escaping @Sendable () -> Bool = { IsSecureEventInputEnabled() },
        now: @escaping @Sendable () -> CMTime = { CMClockGetTime(CMClockGetHostTimeClock()) }
    ) {
        self.isOn = isOn
        self.now = now
        sample()
    }

    deinit { timer?.cancel() }

    /// Keeps looking until `stop()`, so a change is noticed even while no frame arrives.
    func start() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + Self.sampleInterval, repeating: Self.sampleInterval, leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.sample() }
        lock.withLock { self.timer = timer }
        timer.resume()
    }

    func stop() {
        lock.withLock {
            timer?.cancel()
            timer = nil
        }
    }

    func sample() {
        lock.withLock {
            let time = now()
            if isOn() {
                // It came on some time after it was last seen off.
                onSince = onSince ?? lastSeenOff ?? .negativeInfinity
            } else {
                if let onSince { past.append((onSince, time)) }
                onSince = nil
                lastSeenOff = time
            }
        }
    }

    func covers(_ time: CMTime) -> Bool {
        lock.withLock {
            if let onSince, time >= onSince - Self.padding { return true }
            return past.contains { time >= $0.start - Self.padding && time <= $0.end + Self.padding }
        }
    }
}

/// Records the active display, without Pinpoint's own windows and without sound, for one session.
final class VideoRecorder: NSObject, SessionVideoRecording, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let stopTimeout: Duration = .seconds(3)

    private let file: VideoFileWriter
    /// Set once, before the stream starts.
    private var stream: SCStream?

    private init(file: VideoFileWriter) {
        self.file = file
    }

    /// Cancelling the calling task while this starts leaves nothing behind.
    /// - Parameter sessionStart: Second zero of the video, so it lines up with the transcript.
    static func start(writingTo url: URL, sessionStart: Date) async throws -> VideoRecorder {
        let (filter, native) = try await ScreenCapturer.recordingFilter()
        try Task.checkCancellation()
        let (width, height) = VideoFormat.size(for: native)
        let secureInput = SecureInputTimeline()
        let file = try VideoFileWriter(
            url: url, width: width, height: height, start: hostTime(of: sessionStart), secureInput: secureInput
        )
        let recorder = VideoRecorder(file: file)
        let configuration = VideoFormat.streamConfiguration(width: width, height: height)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: recorder)
        recorder.stream = stream
        secureInput.start()
        do {
            try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: file.queue)
            try await withTaskCancellationHandler { try await stream.startCapture() } onCancel: { file.cancel() }
            try Task.checkCancellation()
        } catch {
            recorder.discard()
            throw error is CancellationError ? error : PinpointError.captureFailed(error.localizedDescription)
        }
        return recorder
    }

    func beginCutoff() {
        file.cutOff(at: Self.hostTime(of: Date()))
    }

    func stop() async -> Bool {
        beginCutoff()
        endStream()
        let finishing = Task { [file] in await file.finish() }
        if let isPlayable = await finishing.value(within: Self.stopTimeout) { return isPlayable }
        file.cancel()
        // It may have made it at the very last moment.
        return file.isPublished
    }

    func discard() {
        file.cancel()
        endStream()
    }

    /// Detaches first, so nothing more is delivered however long macOS takes to stop, which nobody waits for.
    private func endStream() {
        guard let stream else { return }
        try? stream.removeStreamOutput(self, type: .screen)
        // Fails if macOS ended the stream already; what was recorded until then still counts.
        Task { try? await stream.stopCapture() }
    }

    /// The moment on the clock ScreenCaptureKit stamps frames with.
    private static func hostTime(of date: Date) -> CMTime {
        CMClockGetTime(CMClockGetHostTimeClock()) - CMTime(seconds: Date().timeIntervalSince(date), preferredTimescale: 600)
    }

    // MARK: Stream

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let image = sampleBuffer.imageBuffer else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]]
        // Anything but a complete frame only says that nothing on screen changed.
        guard attachments?.first?[.status] as? Int == SCFrameStatus.complete.rawValue else { return }
        file.append(image, at: sampleBuffer.presentationTimeStamp)
    }

    /// The display was unplugged or the user stopped sharing it. The recording ends there.
    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        beginCutoff()
    }
}

/// Writes frames to an MP4 under a staging name, and gives it its real name only once it is finished and plays.
/// Every frame is held back until it is certain that no password was on screen when it was drawn. At most
/// `maxHeldFrames` wait, so frames never pile up in memory.
final class VideoFileWriter: @unchecked Sendable {
    private enum State { case recording, finishing, published, discarded }

    static let maxHeldFrames = 4

    /// Everything that touches the writer runs here.
    let queue = DispatchQueue(label: "com.pinpoint.video", qos: .utility)

    private let url: URL
    private let stagingURL: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let start: CMTime
    private let secureInput: SecureInputTimeline
    private let isPlayable: @Sendable (URL) async -> Bool
    private var lastFrameTime: CMTime?
    /// Oldest first.
    private var held: [(image: CVPixelBuffer, time: CMTime)] = []

    /// Guards what follows, which callers change without waiting for `queue`.
    private let lock = NSLock()
    /// Published and discarded are final, so a late finish can't bring back a recording that was given up on.
    private var state = State.recording
    private var cutoff: CMTime?

    /// - Parameters:
    ///   - start: Second zero of the video, on the clock frames are stamped with.
    ///   - secureInput: Frames drawn while a password may have been on screen are skipped.
    init(
        url: URL,
        width: Int,
        height: Int,
        start: CMTime,
        secureInput: SecureInputTimeline,
        isPlayable: @escaping @Sendable (URL) async -> Bool = VideoFile.isPlayable
    ) throws {
        self.url = url
        self.start = start
        self.secureInput = secureInput
        self.isPlayable = isPlayable
        stagingURL = VideoFile.stagingURL(for: url)
        writer = try AVAssetWriter(outputURL: stagingURL, fileType: .mp4)
        // Leaves a playable file behind if Pinpoint is killed mid-session.
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: VideoFormat.outputSettings(width: width, height: height)
        )
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input)
        guard writer.canAdd(input) else { throw PinpointError.captureFailed("This Mac can't encode the recording.") }
        writer.add(input)
        guard writer.startWriting() else {
            try? FileManager.default.removeItem(at: stagingURL)
            throw PinpointError.captureFailed(writer.error?.localizedDescription ?? "The recording couldn't be created.")
        }
        writer.startSession(atSourceTime: start)
    }

    var isPublished: Bool { lock.withLock { state == .published } }

    /// Call on `queue`. Returns whether the frame was taken. It is written once it has been held long enough.
    @discardableResult
    func append(_ frame: CVPixelBuffer, at time: CMTime) -> Bool {
        secureInput.sample()
        guard lock.withLock({ state == .recording && cutoff == nil }), writer.status == .writing else { return false }
        let isAllowed = !secureInput.covers(time)
        if isAllowed { held.append((frame, time)) }
        let settled = secureInput.now() - SecureInputTimeline.padding
        while let next = held.first, next.time <= settled, input.isReadyForMoreMediaData { write(held.removeFirst()) }
        if held.count > Self.maxHeldFrames { held.removeFirst() }
        return isAllowed
    }

    private func write(_ frame: (image: CVPixelBuffer, time: CMTime)) {
        guard !secureInput.covers(frame.time) else { return }
        // The first frame takes a moment to arrive and stands for everything before it.
        let time = lastFrameTime == nil ? start : frame.time
        guard lastFrameTime.map({ time > $0 }) ?? true, adaptor.append(frame.image, withPresentationTime: time) else { return }
        lastFrameTime = time
    }

    /// Writes what is still held back, giving the encoder a second to keep up.
    private func writeHeldFrames() {
        secureInput.sample()
        let deadline = Date(timeIntervalSinceNow: 1)
        while !held.isEmpty, writer.status == .writing, Date() < deadline {
            if input.isReadyForMoreMediaData { write(held.removeFirst()) } else { usleep(5_000) }
        }
        held = []
    }

    /// Takes no more frames, not even ones already on their way. The last one stays on screen until `time`.
    /// Only the first call counts.
    func cutOff(at time: CMTime) {
        lock.withLock { cutoff = cutoff ?? time }
    }

    /// Call after `cutOff(at:)`. Returns whether a playable file was written; anything else is deleted.
    func finish() async -> Bool {
        // The last frames are as old as the rest by then.
        try? await Task.sleep(for: .seconds(SecureInputTimeline.padding.seconds))
        let isWritten = await withCheckedContinuation { continuation in
            queue.async { [self] in
                let end: CMTime? = lock.withLock {
                    guard state == .recording, let cutoff else { return nil }
                    state = .finishing
                    return cutoff
                }
                if end != nil { writeHeldFrames() }
                secureInput.stop()
                guard let end, let lastFrameTime, writer.status == .writing else {
                    return continuation.resume(returning: false)
                }
                input.markAsFinished()
                writer.endSession(atSourceTime: max(end, lastFrameTime))
                writer.finishWriting { continuation.resume(returning: self.writer.status == .completed) }
            }
        }
        guard isWritten, await isPlayable(stagingURL), publish() else {
            cancel()
            return false
        }
        return true
    }

    /// Gives up and deletes the file, unless it is finished already.
    func cancel() {
        let isOpen = lock.withLock {
            guard state == .recording || state == .finishing else { return false }
            state = .discarded
            return true
        }
        guard isOpen else { return }
        secureInput.stop()
        // Now, in case the app quits before the encoder lets go, and again after it has.
        try? FileManager.default.removeItem(at: stagingURL)
        queue.async { [self] in
            held = []
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: stagingURL)
        }
    }

    private func publish() -> Bool {
        lock.withLock {
            guard state == .finishing, rename(stagingURL.path, url.path) == 0 else { return false }
            state = .published
            return true
        }
    }
}
