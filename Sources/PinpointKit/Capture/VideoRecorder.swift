import AVFoundation
import Carbon.HIToolbox
import ScreenCaptureKit

/// A running session recording, so tests can stand in for the real one.
protocol SessionVideoRecording: Sendable {
    /// Finishes the file. Returns whether there is a playable recording.
    func stop() async -> Bool
}

/// Small enough to leave on: about 4 MB a minute, encoded by the Mac's media engine.
enum VideoFormat {
    static let maxWidth = 1440
    static let framesPerSecond: Int32 = 15
    static let averageBitRate = 500_000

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
        configuration.queueDepth = 4
        configuration.showsCursor = true
        // The microphone belongs to dictation, and nothing else is recorded.
        configuration.capturesAudio = false
        return configuration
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

    /// - Parameter sessionStart: Second zero of the video, so it lines up with the transcript.
    static func start(writingTo url: URL, sessionStart: Date) async throws -> VideoRecorder {
        let (filter, native) = try await ScreenCapturer.recordingFilter()
        let (width, height) = VideoFormat.size(for: native)
        let file = try VideoFileWriter(url: url, width: width, height: height, start: hostTime(of: sessionStart))
        let recorder = VideoRecorder(file: file)
        let configuration = VideoFormat.streamConfiguration(width: width, height: height)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: recorder)
        recorder.stream = stream
        do {
            try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: file.queue)
            try await stream.startCapture()
        } catch {
            file.cancel()
            throw PinpointError.captureFailed(error.localizedDescription)
        }
        return recorder
    }

    func stop() async -> Bool {
        let end = Self.hostTime(of: Date())
        let finishing = Task { [self] in
            // Fails if macOS ended the stream already; what was recorded until then still counts.
            try? await stream?.stopCapture()
            try? stream?.removeStreamOutput(self, type: .screen)
            return await file.finish(at: end)
        }
        if let isPlayable = await finishing.value(within: Self.stopTimeout) { return isPlayable }
        file.cancel()
        return false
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
        file.end(at: Self.hostTime(of: Date()))
    }
}

/// Writes frames to an MP4. Everything runs on `queue`, and a frame that can't be encoded right away is dropped, so
/// frames never pile up in memory.
final class VideoFileWriter: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.pinpoint.video", qos: .utility)

    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let start: CMTime
    private let isSecureInputOn: @Sendable () -> Bool
    private var lastFrameTime: CMTime?
    private var endTime: CMTime?

    /// - Parameters:
    ///   - start: Second zero of the video, on the clock frames are stamped with.
    ///   - isSecureInputOn: A password may be on screen, so frames are skipped while it returns true.
    init(
        url: URL,
        width: Int,
        height: Int,
        start: CMTime,
        isSecureInputOn: @escaping @Sendable () -> Bool = { IsSecureEventInputEnabled() }
    ) throws {
        self.start = start
        self.isSecureInputOn = isSecureInputOn
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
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
            throw PinpointError.captureFailed(writer.error?.localizedDescription ?? "The recording couldn't be created.")
        }
        writer.startSession(atSourceTime: start)
    }

    /// Call on `queue`. Returns whether the frame was written.
    @discardableResult
    func append(_ frame: CVPixelBuffer, at time: CMTime) -> Bool {
        guard writer.status == .writing, endTime == nil, input.isReadyForMoreMediaData, !isSecureInputOn() else { return false }
        // The first frame takes a moment to arrive and stands for everything before it.
        let time = lastFrameTime == nil ? start : time
        guard lastFrameTime.map({ time > $0 }) ?? true, adaptor.append(frame, withPresentationTime: time) else { return false }
        lastFrameTime = time
        return true
    }

    /// Takes no more frames. The last one stays on screen until `time`.
    func end(at time: CMTime) {
        queue.async { self.endTime = self.endTime ?? time }
    }

    /// Returns whether a playable file was written. One without a single frame is deleted.
    func finish(at time: CMTime) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard writer.status == .writing, let lastFrameTime else {
                    if writer.status == .writing { writer.cancelWriting() }
                    return continuation.resume(returning: false)
                }
                let end = max(endTime ?? time, lastFrameTime)
                endTime = end
                input.markAsFinished()
                writer.endSession(atSourceTime: end)
                writer.finishWriting { continuation.resume(returning: self.writer.status == .completed) }
            }
        }
    }

    /// Gives up and deletes the file.
    func cancel() {
        queue.async { [self] in
            if writer.status == .writing { writer.cancelWriting() }
        }
    }
}
