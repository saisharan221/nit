import Accelerate
import AVFoundation
import Combine
import Speech

/// The whole recording as 16 kHz mono samples, capped to the most recent `maxSeconds` (120 s is under 8 MB).
/// Indices count from the start of the recording, so a reader's position survives old audio being dropped.
/// Written on the audio thread, read on the main actor.
final class AudioBufferStore: @unchecked Sendable {
    static let sampleRate = 16_000

    let capacity: Int
    private let lock = NSLock()
    private var samples: [Float] = []
    private var dropped = 0

    init(maxSeconds: Double = 120) {
        capacity = Int(maxSeconds * Double(Self.sampleRate))
    }

    /// One past the newest sample.
    var endIndex: Int { lock.withLock { dropped + samples.count } }
    /// The oldest sample still kept.
    var startIndex: Int { lock.withLock { dropped } }

    func append(_ new: UnsafeBufferPointer<Float>) {
        lock.withLock {
            samples.append(contentsOf: new)
            // Trimmed a second at a time, so the copy doesn't happen on every buffer.
            let excess = samples.count - capacity
            if excess >= Self.sampleRate {
                samples.removeFirst(excess)
                dropped += excess
            }
        }
    }

    func append(_ new: [Float]) {
        new.withUnsafeBufferPointer(append)
    }

    /// Samples in `start..<end`, with `start` moved up to the oldest one still kept.
    func samples(from start: Int, to end: Int? = nil) -> (start: Int, samples: [Float]) {
        lock.withLock {
            let total = dropped + samples.count
            let from = min(max(start, dropped), total)
            let to = min(max(end ?? total, from), total)
            return (from, Array(samples[(from - dropped)..<(to - dropped)]))
        }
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

    /// Whether the last `seconds` of `samples` are all below speech level.
    static func endsInSilence(_ samples: [Float], seconds: Double, sampleRate: Int = AudioBufferStore.sampleRate) -> Bool {
        let length = Int(seconds * Double(sampleRate))
        guard samples.count >= length else { return false }
        return !containsSpeech(samples.suffix(length))
    }
}

/// The live microphone level, 0…1, for the waveforms. Its own object so 30 updates a second redraw only the bars,
/// never the composer around them.
@MainActor
public final class AudioLevelMeter: ObservableObject {
    @Published public private(set) var level: Float = 0

    public init() {}

    /// Rises at once and falls gently, which reads as a voice rather than flicker.
    func receive(_ newLevel: Float) {
        let smoothing: Float = newLevel > level ? 0.65 : 0.3
        let next = level + (newLevel - level) * smoothing
        level = next < 0.01 ? 0 : next
    }

    func reset() {
        level = 0
    }
}

/// Everything the microphone tap does, off the main thread: feed Apple's recognizer when it is in use, keep 16 kHz
/// samples for Whisper, and report the level at most `levelRate` times a second.
final class AudioTapSink: @unchecked Sendable {
    private static let levelRate: Double = 30

    let store: AudioBufferStore
    private let resampler: PCMResampler?
    private let onLevel: @Sendable (Float) -> Void
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var pendingLevel: Float = 0
    private var lastLevelAt: CFAbsoluteTime = 0

    init(inputFormat: AVAudioFormat, store: AudioBufferStore, onLevel: @escaping @Sendable (Float) -> Void) {
        self.store = store
        resampler = PCMResampler(from: inputFormat)
        self.onLevel = onLevel
    }

    /// Where Apple's recognizer gets audio; nil while Whisper transcribes.
    func route(to request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.withLock { self.request = request }
    }

    func receive(_ buffer: AVAudioPCMBuffer) {
        lock.withLock { request }?.append(buffer)
        guard let mono = resampler?.convert(buffer), let channel = mono.floatChannelData?[0] else { return }
        let samples = UnsafeBufferPointer(start: channel, count: Int(mono.frameLength))
        store.append(samples)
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

/// Converts the microphone's native format to the 16 kHz mono Float32 Whisper expects. Used only on the tap thread.
final class PCMResampler: @unchecked Sendable {
    static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: Double(AudioBufferStore.sampleRate),
        channels: 1,
        interleaved: false
    )!

    private let converter: AVAudioConverter
    private let ratio: Double

    init?(from input: AVAudioFormat) {
        guard input.sampleRate > 0, let converter = AVAudioConverter(from: input, to: Self.outputFormat) else { return nil }
        self.converter = converter
        ratio = Self.outputFormat.sampleRate / input.sampleRate
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return nil }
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
