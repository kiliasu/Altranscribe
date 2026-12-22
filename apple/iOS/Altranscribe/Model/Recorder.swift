import AVFoundation
import Synchronization
import AltranscribeCore

/// The microphone as the speech engines take it: 16 kHz mono chunks, its level for the screen, and the session's own
/// recording on disk. Every change to the engine — start, a change of route, an interruption and its end, stop — runs
/// on one serial queue; the audio thread touches only the locked state.
final class Recorder: @unchecked Sendable {
    struct Progress: Sendable {
        let level: Float
        let seconds: Double
    }

    private struct State: ~Copyable {
        var converter: AVAudioConverter?
        var continuation: AsyncThrowingStream<AudioChunk, Error>.Continuation?
        var pending: [Float] = []
        var delivered = 0
        var chunkSamples = 1_600
        var paused = false
        var file: AVAudioFile?
        var fileFormat: AVAudioFormat?
        var fileConverter: AVAudioConverter?
        var progress: (@Sendable (Progress) -> Void)?
    }

    private static let speech = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "app.altranscribe.recorder", qos: .userInitiated)
    // Confined to `queue`.
    private var engine = AVAudioEngine()
    private var observer: (any NSObjectProtocol)?
    private var reducesNoise = false
    private var running = false
    private var interrupted = false
    private var needsRestart = false
    private var needsNewEngine = false
    /// After an interruption or a reset the session's setup is made again; a change of route leaves it as it is.
    private var needsSessionSetup = false

    /// Starts listening. Chunks arrive every `chunkSeconds`; the stream ends when `stop()` is called.
    func start(chunkSeconds: Double, recording url: URL?, reducesNoise: Bool,
               progress: @escaping @Sendable (Progress) -> Void) throws -> AsyncThrowingStream<AudioChunk, Error> {
        try queue.sync {
            self.reducesNoise = reducesNoise
            try configureSession()
            do {
                let format = try prepareInput()
                let file = try url.map { try Self.openRecording($0, format: format) }
                let (stream, continuation) = AsyncThrowingStream<AudioChunk, Error>.makeStream(bufferingPolicy: .unbounded)
                state.withLock {
                    $0 = State()
                    $0.converter = AVAudioConverter(from: format, to: Self.speech)
                    $0.continuation = continuation
                    $0.chunkSamples = max(160, Int(chunkSeconds * 16_000))
                    $0.file = file
                    $0.fileFormat = file?.processingFormat
                    $0.progress = progress
                }
                install(format: format)
                engine.prepare()
                try startEngine()
                observeEngine()
                running = true
                return stream
            } catch {
                // Nothing keeps the microphone, and other apps' sound comes back.
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
                state.withLock { $0 = State() }
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                throw error
            }
        }
    }

    /// Drops what the microphone hears while paused; the engine keeps running so the session stays alive in the background.
    func pause(_ paused: Bool) { state.withLock { $0.paused = paused } }

    /// A call, Siri or an alarm took the microphone: the system has stopped the engine.
    func interrupt() { queue.sync { interrupted = true; needsRestart = true; needsSessionSetup = true } }

    /// The media services were reset: the engine and the session's setup are gone and must be made again.
    func mediaReset() { queue.sync { interrupted = true; needsRestart = true; needsNewEngine = true; needsSessionSetup = true } }

    /// Listening goes on after an interruption or a pause: the engine is set up again if anything stopped it.
    func resume() throws {
        try queue.sync {
            interrupted = false
            guard running else { return }
            if needsRestart || !engine.isRunning { try restart() }
        }
    }

    /// Delivers what is still pending and ends the stream. The recording is closed.
    func stop() {
        queue.sync {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            let wasRunning = running
            running = false
            state.withLock { state in
                if !state.pending.isEmpty {
                    state.continuation?.yield(AudioChunk(samples: state.pending, start: Double(state.delivered) / 16_000))
                    state.delivered += state.pending.count
                    state.pending = []
                }
                state.continuation?.finish()
                state.continuation = nil
                state.file = nil
                state.converter = nil
                state.fileConverter = nil
            }
            if wasRunning { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        }
    }

    /// The length of what was heard, without the paused parts.
    var duration: Double { state.withLock { Double($0.delivered + $0.pending.count) / 16_000 } }

    // MARK: The engine, on `queue`

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            if reducesNoise {
                // Voice processing runs on the system's voice I/O, which plays as well as records.
                try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
            } else {
                try session.setCategory(.record, mode: .measurement, options: [.allowBluetoothHFP])
            }
            try session.setActive(true)
        } catch { throw Self.microphoneTaken }
    }

    /// A call, or another app that holds the microphone, keeps it from starting; the system's own error names neither.
    private static let microphoneTaken = AppError("End the call or close other apps using the microphone, then try again.")

    private func startEngine() throws {
        do { try engine.start() } catch { throw Self.microphoneTaken }
    }

    private func prepareInput() throws -> AVAudioFormat {
        let input = engine.inputNode
        if reducesNoise && !input.isVoiceProcessingEnabled {
            do { try input.setVoiceProcessingEnabled(true) } catch {
                throw AppError("Turn off Reduce Background Noise and try again.")
            }
            // Voice I/O needs the output side of the graph; nothing is played through it.
            engine.mainMixerNode.outputVolume = 0
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw AppError("No microphone is available.") }
        return format
    }

    private func install(format: AVAudioFormat) {
        engine.inputNode.installTap(onBus: 0, bufferSize: 2_048, format: format) { [weak self] buffer, _ in self?.receive(buffer) }
    }

    private func observeEngine() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                          queue: nil) { [weak self] _ in self?.routeChanged() }
    }

    /// Takes the input as it now is — another microphone, another rate — and listens again.
    private func restart() throws {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if needsNewEngine {
            engine = AVAudioEngine()
            needsNewEngine = false
            observeEngine()
        }
        if needsSessionSetup {
            try configureSession()
            needsSessionSetup = false
        }
        let format = try prepareInput()
        state.withLock { $0.converter = AVAudioConverter(from: format, to: Self.speech); $0.fileConverter = nil }
        install(format: format)
        engine.prepare()
        try startEngine()
        needsRestart = false
    }

    /// The input changed under the engine, which stops it. During an interruption the restart waits for its end.
    private func routeChanged() {
        queue.async { [self] in
            guard running else { return }
            if interrupted { needsRestart = true; return }
            do { try restart() } catch {
                // An interruption may be announced just after the change that it caused: look again shortly.
                needsRestart = true
                queue.asyncAfter(deadline: .now() + 0.5) { [self] in
                    guard running, needsRestart, !interrupted else { return }
                    do { try restart() } catch { fail(error) }
                }
            }
        }
    }

    private func fail(_ error: Error) {
        state.withLock { state in
            state.continuation?.finish(throwing: error)
            state.continuation = nil
        }
    }

    // MARK: Audio, on the tap's thread

    private func receive(_ buffer: AVAudioPCMBuffer) {
        state.withLock { state in
            guard !state.paused, let converter = state.converter else { return }
            Self.write(buffer, to: &state)
            let ratio = Self.speech.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
            guard let output = AVAudioPCMBuffer(pcmFormat: Self.speech, frameCapacity: capacity) else { return }
            Self.convert(buffer, with: converter, into: output)
            guard let channel = output.floatChannelData?[0], output.frameLength > 0 else { return }
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            state.pending.append(contentsOf: samples)
            while state.pending.count >= state.chunkSamples {
                let chunk = Array(state.pending.prefix(state.chunkSamples))
                state.pending.removeFirst(state.chunkSamples)
                state.continuation?.yield(AudioChunk(samples: chunk, start: Double(state.delivered) / 16_000))
                state.delivered += chunk.count
            }
            let power = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(max(1, samples.count))
            let decibels = 10 * log10(max(power, 1e-10))
            let level = max(0, min(1, (decibels + 55) / 50))
            state.progress?(Progress(level: level, seconds: Double(state.delivered + state.pending.count) / 16_000))
        }
    }

    private static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, into output: AVAudioPCMBuffer) {
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let source = buffer
        _ = converter.convert(to: output, error: nil) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true
            status.pointee = .haveData
            return source
        }
    }

    /// The recording keeps the format it was opened in; after a route change the new input is converted to it.
    private static func write(_ buffer: AVAudioPCMBuffer, to state: inout State) {
        guard let file = state.file, let target = state.fileFormat else { return }
        if buffer.format == target { try? file.write(from: buffer); return }
        if state.fileConverter == nil || state.fileConverter?.inputFormat != buffer.format {
            state.fileConverter = AVAudioConverter(from: buffer.format, to: target)
        }
        guard let converter = state.fileConverter else { return }
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        convert(buffer, with: converter, into: output)
        if output.frameLength > 0 { try? file.write(from: output) }
    }

    /// AAC at the rate the Mac app uses: 32 kbps a channel below 24 kHz, as from a Bluetooth headset, 64 kbps above.
    /// The file's name says the container: see `RecordingFile`.
    static func openRecording(_ url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        let channels = min(2, Int(format.channelCount))
        let bitRate = (format.sampleRate < 24_000 ? 32_000 : 64_000) * channels
        var settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate,
                                       AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: bitRate]
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do { return try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false) }
            catch {
                // An encoder that refuses the rate at this sample rate picks its own.
                settings[AVEncoderBitRateKey] = nil
                return try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            }
        } catch {
            throw AppError("Free up space or turn off Save Recording, then try again.")
        }
    }
}

/// A session's recording. While it is heard it is written as an ADTS stream, in which every frame stands on its own: if
/// the system ends the app — swiped away, out of battery, a crash — what was heard still plays up to its last second.
/// An M4A, by contrast, can be read only once it is closed. When the session stops, the stream moves into the
/// transcript's M4A packet for packet, which takes a moment even for hours of audio.
enum RecordingFile {
    /// Where a session's audio is written while it is heard, out of sight of the Files app.
    static func working(_ id: UUID, paths: AppPaths) -> URL {
        paths.root.appendingPathComponent("Working", isDirectory: true).appendingPathComponent("\(id.uuidString).aac")
    }

    /// The stream as an M4A at `target`. The stream stays where it is; the caller removes it once the M4A is kept.
    static func remux(_ source: URL, to target: URL) async throws {
        let manager = FileManager.default
        let partial = source.deletingPathExtension().appendingPathExtension("m4a")
        try? manager.removeItem(at: partial)
        guard let session = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do { try await session.export(to: partial, as: .m4a) } catch { try? manager.removeItem(at: partial); throw error }
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: target.path) { _ = try manager.replaceItemAt(target, withItemAt: partial) }
        else { try manager.moveItem(at: partial, to: target) }
    }

    /// How many samples a recording holds; none when it can't be read. A stream is read through to count them; an M4A
    /// says at once.
    static func frames(_ url: URL) -> AVAudioFramePosition { (try? AVAudioFile(forReading: url))?.length ?? 0 }

    /// How long a recording runs, when it can be read.
    static func seconds(_ url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return nil }
        return Double(file.length) / file.processingFormat.sampleRate
    }
}
