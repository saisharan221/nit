import Accelerate
import AVFoundation
import Combine

/// One stretch of the session during which the microphone was on.
struct AudioClip: Equatable, Sendable {
    /// When its first sample was heard.
    let startedAt: Date
    let url: URL

    /// Reads block by block, so silence is recognized without loading a long clip.
    func containsSpeech() throws -> Bool {
        let file = try AVAudioFile(forReading: url)
        while let block = try file.nextBlock() {
            if AudioLevel.containsSpeech(block.monoSamples[...]) { return true }
        }
        return false
    }

    /// The whole clip, as Whisper expects it.
    func samples() throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        var samples: [Float] = []
        samples.reserveCapacity(Int(file.length))
        while let block = try file.nextBlock() { samples += block.monoSamples }
        return samples
    }
}

extension AVAudioFile {
    /// The next second or less, or nil at the end.
    func nextBlock() throws -> AVAudioPCMBuffer? {
        let length = min(AVAudioFrameCount(processingFormat.sampleRate), AVAudioFrameCount(max(0, self.length - framePosition)))
        guard length > 0, let buffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: length) else { return nil }
        try read(into: buffer, frameCount: length)
        return buffer.frameLength > 0 ? buffer : nil
    }
}

extension AVAudioPCMBuffer {
    var monoSamples: [Float] {
        guard let channel = floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(frameLength)))
    }
}

/// Streams a session's narration to disk, one 16 kHz mono file for every time the microphone is on, so a long session
/// costs no memory. Written on the audio thread, opened and closed on the main actor.
final class AudioClipWriter: @unchecked Sendable {
    /// Samples stop while the Mac sleeps. After a gap this long a new clip starts, so later words keep their time.
    private static let longestGap: TimeInterval = 1
    private static var fileSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: PCMResampler.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
    }

    private let url: @Sendable (_ number: Int) -> URL
    private let lock = NSLock()
    private var isOpen = false
    private var file: AVAudioFile?
    private var lastSampleAt = Date.distantPast
    private var clips: [AudioClip] = []

    init(url: @escaping @Sendable (_ number: Int) -> URL) {
        self.url = url
    }

    /// The microphone is on. The clip itself starts with the first sound that arrives.
    func open() {
        lock.withLock { isOpen = true }
    }

    /// Nothing is written from here on, not even audio already on its way.
    func close() {
        lock.withLock {
            isOpen = false
            file = nil
        }
    }

    /// - Parameter end: When the last sample of `buffer`, in `PCMResampler.outputFormat`, was heard.
    func append(_ buffer: AVAudioPCMBuffer, endingAt end: Date = Date()) throws {
        guard buffer.frameLength > 0 else { return }
        try lock.withLock {
            guard isOpen else { return }
            let start = end.addingTimeInterval(-Double(buffer.frameLength) / Double(PCMResampler.sampleRate))
            if start.timeIntervalSince(lastSampleAt) > Self.longestGap { file = nil }
            let file = try file ?? startClip(at: start)
            try file.write(from: buffer)
            lastSampleAt = end
        }
    }

    /// Closes the last clip and hands over all of them, in the order they were recorded.
    func finish() -> [AudioClip] {
        close()
        return lock.withLock { clips }
    }

    private func startClip(at start: Date) throws -> AVAudioFile {
        let clip = AudioClip(startedAt: start, url: url(clips.count + 1))
        let new = try AVAudioFile(
            forWriting: clip.url, settings: Self.fileSettings, commonFormat: .pcmFormatFloat32, interleaved: false
        )
        clips.append(clip)
        file = new
        return new
    }
}

/// Loudness math for the waveform and for telling speech from silence.
enum AudioLevel {
    /// About -40 dBFS: quiet speech close to a laptop microphone, well above room noise.
    static let speechRMS: Float = 0.008
    private static let floorDB: Float = -55
    private static let ceilingDB: Float = -14
    /// 30 ms at 16 kHz.
    static let frameLength = 480

    static func rms(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard let base = samples.baseAddress, !samples.isEmpty else { return 0 }
        var result: Float = 0
        vDSP_rmsqv(base, 1, &result, vDSP_Length(samples.count))
        return result
    }

    static func rms(_ samples: ArraySlice<Float>) -> Float {
        samples.withUnsafeBufferPointer(rms)
    }

    /// 0 at the noise floor, 1 for loud speech, on a decibel scale so quiet voices still move the bars.
    static func normalized(rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(max((decibels - floorDB) / (ceilingDB - floorDB), 0), 1)
    }

    /// The loudest 30 ms frame, so one spoken word in a long pause still counts.
    static func peakFrameRMS(_ samples: ArraySlice<Float>) -> Float {
        stride(from: samples.startIndex, to: samples.endIndex, by: frameLength).reduce(0) { peak, start in
            max(peak, rms(samples[start..<min(start + frameLength, samples.endIndex)]))
        }
    }

    static func containsSpeech(_ samples: ArraySlice<Float>) -> Bool {
        peakFrameRMS(samples) >= speechRMS
    }
}

/// The live microphone level, 0…1, for the waveforms. Its own object so 10 updates a second redraw only the bars,
/// never the views around them.
@MainActor
public final class AudioLevelMeter: ObservableObject {
    /// Changes too small to see. Publishing them would still redraw the blurred pill.
    private static let deadband: Float = 0.03

    @Published public private(set) var level: Float = 0
    /// Kept apart from `level`, so a slow fade adds up to a visible change instead of stalling inside the deadband.
    private var smoothed: Float = 0

    public init() {}

    /// Rises at once and falls gently, which reads as a voice rather than flicker.
    func receive(_ newLevel: Float) {
        let smoothing: Float = newLevel > smoothed ? 0.65 : 0.3
        let next = smoothed + (newLevel - smoothed) * smoothing
        smoothed = next < 0.01 ? 0 : next
        if abs(smoothed - level) < Self.deadband, smoothed > 0 || level == 0 { return }
        level = smoothed
    }

    func reset() {
        smoothed = 0
        if level != 0 { level = 0 }
    }
}

/// Everything the microphone tap does, off the main thread: write 16 kHz samples to the clip, and report the level at
/// most `levelRate` times a second.
final class AudioTapSink: @unchecked Sendable {
    static let levelRate: Double = 10

    private let writer: AudioClipWriter
    private let resampler: PCMResampler?
    private let onLevel: @Sendable (Float) -> Void
    private let onFailure: @Sendable (any Error) -> Void
    private let lock = NSLock()
    private var pendingLevel: Float = 0
    private var lastLevelAt: CFAbsoluteTime = 0

    init(
        inputFormat: AVAudioFormat,
        writer: AudioClipWriter,
        onLevel: @escaping @Sendable (Float) -> Void,
        onFailure: @escaping @Sendable (any Error) -> Void = { _ in }
    ) {
        self.writer = writer
        resampler = PCMResampler(from: inputFormat)
        self.onLevel = onLevel
        self.onFailure = onFailure
    }

    func receive(_ buffer: AVAudioPCMBuffer) {
        guard let mono = resampler?.convert(buffer), let channel = mono.floatChannelData?[0] else { return }
        do { try writer.append(mono) } catch { onFailure(error) }
        let samples = UnsafeBufferPointer(start: channel, count: Int(mono.frameLength))
        reportLevel(AudioLevel.normalized(rms: AudioLevel.rms(samples)))
    }

    private func reportLevel(_ level: Float) {
        let now = CFAbsoluteTimeGetCurrent()
        let due: Float? = lock.withLock {
            pendingLevel = max(pendingLevel, level)
            guard now - lastLevelAt >= 1 / Self.levelRate else { return nil }
            defer { pendingLevel = 0 }
            lastLevelAt = now
            return pendingLevel
        }
        if let due { onLevel(due) }
    }
}

/// Converts the microphone's native format to the 16 kHz mono Float32 Whisper expects. Used only on the tap thread,
/// and reuses one output buffer, so the returned buffer is valid only until the next call.
final class PCMResampler: @unchecked Sendable {
    static let sampleRate = 16_000
    static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: Double(sampleRate),
        channels: 1,
        interleaved: false
    )!

    private let converter: AVAudioConverter
    private let ratio: Double
    private var output: AVAudioPCMBuffer?

    init?(from input: AVAudioFormat) {
        guard input.sampleRate > 0, let converter = AVAudioConverter(from: input, to: Self.outputFormat) else { return nil }
        self.converter = converter
        ratio = Self.outputFormat.sampleRate / input.sampleRate
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        if (output?.frameCapacity ?? 0) < capacity {
            output = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity)
        }
        guard let output else { return nil }
        output.frameLength = 0
        // The converter calls back synchronously, on this thread, before `convert` returns.
        nonisolated(unsafe) let input = buffer
        nonisolated(unsafe) var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return input
        }
        return status == .error ? nil : output
    }
}
