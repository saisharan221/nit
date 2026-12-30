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

    /// The clip in pieces Whisper can read in one go.
    func windows() throws -> AudioWindows { AudioWindows(try AVAudioFile(forReading: url)) }
}

/// Reads a clip a window at a time, so an hour of speech takes no more memory than half a minute of it.
struct AudioWindows {
    struct Window {
        /// Seconds from the start of the clip.
        let start: Double
        let samples: [Float]
    }

    /// Whisper reads 30 s at a time, and wants a second of silence after the last word.
    static let maxSamples = 29 * PCMResampler.sampleRate

    private let file: AVAudioFile
    /// Read already, but after the cut.
    private var rest: [Float] = []
    private var position = 0

    fileprivate init(_ file: AVAudioFile) { self.file = file }

    /// Nil at the end. A window ends in a pause if there is one in its second half, so that few words are cut in two.
    mutating func next() throws -> Window? {
        var samples = rest
        samples.reserveCapacity(Self.maxSamples)
        while samples.count < Self.maxSamples, let block = try file.nextBlock(upTo: Self.maxSamples - samples.count) {
            samples += block.monoSamples
        }
        guard !samples.isEmpty else { return nil }
        let isLast = file.framePosition >= file.length
        let end = isLast ? samples.count : AudioLevel.quietestPoint(in: samples[(samples.count / 2)...])
        defer {
            rest = Array(samples[end...])
            position += end
        }
        return Window(start: Double(position) / Double(PCMResampler.sampleRate), samples: Array(samples[..<end]))
    }
}

/// The user's voice on disk: readable by nobody else from the moment it exists, and gone again if it can't be opened.
enum TemporaryAudioFile {
    static func create(at url: URL, settings: [String: Any]) throws -> AVAudioFile {
        do {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            // In case the audio framework replaced the file instead of filling it.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return file
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}

extension AVAudioFile {
    /// The next second or less, or nil at the end.
    func nextBlock(upTo limit: Int = .max) throws -> AVAudioPCMBuffer? {
        let length = AVAudioFrameCount(min(Int(processingFormat.sampleRate), Int(max(0, self.length - framePosition)), limit))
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
/// costs no memory. Files are touched only on `queue`: neither the audio thread nor the main thread ever waits for disk.
final class AudioClipWriter: @unchecked Sendable {
    /// Samples stop while the Mac sleeps. After a gap this long a new clip starts, so later words keep their time.
    private static let longestGap: TimeInterval = 1
    private static var fileSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: PCMResampler.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
    }

    let queue = DispatchQueue(label: "com.renn.audio.writer", qos: .utility)

    private let url: @Sendable (_ number: Int) -> URL
    private let onFailure: @Sendable (_ generation: Int) -> Void

    /// Guards what follows, and is never held while a file is.
    private let lock = NSLock()
    private var isOpen = false
    /// Counts how often the microphone was turned on.
    private var generation = 0

    // Only on `queue`.
    private var file: AVAudioFile?
    private var fileGeneration = 0
    /// Where the samples written so far end. Counted, so callbacks that arrive late or in bursts don't shift anything.
    private var writtenUntil = Date.distantPast
    private var clips: [AudioClip] = []
    private var hasLostAudio = false

    /// - Parameter onFailure: Something heard since `open()` returned `generation` couldn't be saved.
    init(url: @escaping @Sendable (_ number: Int) -> URL, onFailure: @escaping @Sendable (_ generation: Int) -> Void = { _ in }) {
        self.url = url
        self.onFailure = onFailure
    }

    /// The microphone is on. The clip itself starts with the first sound that arrives.
    /// - Returns: What `append` needs to tell this microphone from an earlier one.
    @discardableResult
    func open() -> Int {
        lock.withLock {
            if !isOpen { generation += 1 }
            isOpen = true
            return generation
        }
    }

    /// Whether that microphone is still on.
    func isOpen(_ generation: Int) -> Bool { lock.withLock { isOpen && generation == self.generation } }

    /// Takes nothing from here on, not even audio already on its way. What was taken before is still written.
    func close() {
        lock.withLock { isOpen = false }
        queue.async { [self] in file = nil }
    }

    /// Copies `buffer`, in `PCMResampler.outputFormat`, and returns at once.
    /// - Parameters:
    ///   - start: When its first sample was heard.
    ///   - generation: The microphone it comes from. Late audio of one turned off since is dropped.
    func append(_ buffer: AVAudioPCMBuffer, startingAt start: Date, generation: Int? = nil) {
        let samples = buffer.monoSamples
        guard !samples.isEmpty else { return }
        // Enqueued under the lock, so nothing can slip in behind a `close()`.
        lock.withLock {
            guard isOpen, generation ?? self.generation == self.generation else { return }
            queue.async { [self, current = self.generation] in
                do {
                    try write(samples, startingAt: start, generation: current)
                } catch {
                    file = nil
                    hasLostAudio = true
                    onFailure(current)
                }
            }
        }
    }

    /// Closes the last clip and hands over all of them, in the order they were recorded, once they are on disk.
    func finish() async -> [AudioClip] {
        close()
        return await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: clips) }
        }
    }

    /// Whether anything heard couldn't be saved. Complete once `finish()` has returned.
    func lostAudio() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: hasLostAudio) }
        }
    }

    private func write(_ samples: [Float], startingAt start: Date, generation: Int) throws {
        if generation != fileGeneration || start.timeIntervalSince(writtenUntil) > Self.longestGap { file = nil }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: PCMResampler.outputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { throw CocoaError(.fileWriteUnknown) }
        channel.update(from: samples, count: samples.count)
        buffer.frameLength = buffer.frameCapacity
        try (file ?? startClip(at: start, generation: generation)).write(from: buffer)
        writtenUntil += Double(samples.count) / Double(PCMResampler.sampleRate)
    }

    private func startClip(at start: Date, generation: Int) throws -> AVAudioFile {
        let clip = AudioClip(startedAt: start, url: url(clips.count + 1))
        let new = try TemporaryAudioFile.create(at: clip.url, settings: Self.fileSettings)
        clips.append(clip)
        file = new
        fileGeneration = generation
        writtenUntil = start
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

    /// The middle of the longest pause or, when nobody pauses, the quietest 30 ms.
    static func quietestPoint(in samples: ArraySlice<Float>) -> Int {
        var (pause, longest) = (samples.startIndex..<samples.startIndex, samples.startIndex..<samples.startIndex)
        var (quietest, lowest) = (samples.endIndex, Float.infinity)
        for start in stride(from: samples.startIndex, to: samples.endIndex, by: frameLength) {
            let end = min(start + frameLength, samples.endIndex)
            let level = rms(samples[start..<end])
            if level < lowest { (quietest, lowest) = (end, level) }
            pause = level < speechRMS ? pause.lowerBound..<end : end..<end
            if pause.count > longest.count { longest = pause }
        }
        return longest.isEmpty ? quietest : longest.lowerBound + longest.count / 2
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

/// Everything the microphone tap does, off the main thread: hand 16 kHz samples to the writer, and report the level at
/// most `levelRate` times a second. Never touches a file.
final class AudioTapSink: @unchecked Sendable {
    static let levelRate: Double = 10

    private let writer: AudioClipWriter
    private let generation: Int
    private let resampler: PCMResampler?
    private let onLevel: @Sendable (Float) -> Void
    private let lock = NSLock()
    private var pendingLevel: Float = 0
    private var lastLevelAt: CFAbsoluteTime = 0

    /// - Parameter generation: What `writer.open()` returned for this microphone.
    init(inputFormat: AVAudioFormat, writer: AudioClipWriter, generation: Int, onLevel: @escaping @Sendable (Float) -> Void) {
        self.writer = writer
        self.generation = generation
        resampler = PCMResampler(from: inputFormat)
        self.onLevel = onLevel
    }

    /// - Parameter time: When the microphone heard the first sample, which can be well before this is called.
    func receive(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        let start = Self.date(of: time) ?? Date(timeIntervalSinceNow: -Double(buffer.frameLength) / buffer.format.sampleRate)
        guard let mono = resampler?.convert(buffer), let channel = mono.floatChannelData?[0] else { return }
        writer.append(mono, startingAt: start, generation: generation)
        let samples = UnsafeBufferPointer(start: channel, count: Int(mono.frameLength))
        reportLevel(AudioLevel.normalized(rms: AudioLevel.rms(samples)))
    }

    /// Nil when the audio system didn't say.
    static func date(of time: AVAudioTime) -> Date? {
        guard time.isHostTimeValid else { return nil }
        let age = AVAudioTime.seconds(forHostTime: mach_absolute_time()) - AVAudioTime.seconds(forHostTime: time.hostTime)
        return Date(timeIntervalSinceNow: -age)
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
