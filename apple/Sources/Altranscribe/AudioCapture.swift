@preconcurrency import AVFoundation
import Accelerate
import AudioToolbox
import AltranscribeCore

/// The source ended unexpectedly after all buffered samples were queued for recognition.
/// The session can drain pending speech and mark the point where capture ended.
struct CaptureSourceInterruption: LocalizedError, Sendable {
    let cause: AppError
    var errorDescription: String? { cause.errorDescription }
}

/// Audio callbacks and the chunk buffer are confined to this serial queue.
final class CaptureSink: @unchecked Sendable {
    let queue = DispatchQueue(label: "app.altranscribe.capture", qos: .userInitiated, autoreleaseFrequency: .workItem)
    let stream: AsyncThrowingStream<AudioChunk, Error>
    private let continuation: AsyncThrowingStream<AudioChunk, Error>.Continuation
    private var chunker: LiveAudioChunker
    private var gain = AdaptiveInputGain()
    private let adaptiveGain: Bool
    private var paused = false
    private var finished = false
    private var converter: AVAudioConverter?
    private let recordingURL: URL?
    private var recording: AVAudioFile?
    private var recordingConverter: AVAudioConverter?
    private var recordingFrames: AVAudioFramePosition = 0
    private var recordedDuration: Double?
    private var levelEnergy: Float = 0
    private var levelSamples = 0
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    /// Told why the input ended by itself, at that moment. The stream says it only behind the sound it still holds.
    private let ended: @Sendable (Error) -> Void
    let meter: @Sendable (Float, Double) -> Void

    init(chunkSeconds: Double = 8, automaticChunks: Bool = false, adaptiveGain: Bool = false, recordingURL: URL? = nil,
         ended: @escaping @Sendable (Error) -> Void = { _ in }, meter: @escaping @Sendable (Float, Double) -> Void) {
        chunker = LiveAudioChunker(seconds: chunkSeconds, automatic: automaticChunks)
        self.adaptiveGain = adaptiveGain
        self.recordingURL = recordingURL
        self.ended = ended
        // Keep the same 64-second audio budget for both streaming and batch engines.
        let capacity = max(1, Int(64 / chunkSeconds))
        let pair = AsyncThrowingStream<AudioChunk, Error>.makeStream(bufferingPolicy: .bufferingOldest(capacity))
        stream = pair.stream; continuation = pair.continuation; self.meter = meter
    }

    func microphone(_ input: AVAudioPCMBuffer) {
        // AVAudioEngine reuses its tap buffer after the callback; copy before queueing it.
        guard let copy = Self.copy(input, offset: 0, count: input.frameLength) else { return }
        queue.async { self.consume(copy) }
    }
    /// System audio is delivered on `queue` itself, in a buffer that is only valid during the call.
    func system(_ input: AVAudioPCMBuffer) { consume(input) }

    private static func copy(_ input: AVAudioPCMBuffer, offset: AVAudioFrameCount, count: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: count) else { return nil }
        copy.frameLength = count
        let stride = Int(input.format.streamDescription.pointee.mBytesPerFrame)
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input.audioBufferList))
        let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (source, target) in zip(source, target) {
            if let src = source.mData, let dst = target.mData { memcpy(dst, src.advanced(by: Int(offset) * stride), Int(count) * stride) }
        }
        return copy
    }

    private func consume(_ captured: AVAudioPCMBuffer) {
        guard !paused, !finished else { return }
        // Recognition hears every channel of the input as one. The recording keeps one or two channels
        // as they are; more than two, an interface's inputs side by side, have no arrangement an audio
        // file of this kind can hold, so their mix is what is recorded.
        let voice = Self.mixed(captured)
        let input = voice ?? captured
        let recorded = captured.format.channelCount > 2 ? input : captured
        if let recordingURL {
            do {
                if recording == nil {
                    try FileManager.default.createDirectory(at: recordingURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                    recording = try AVAudioFile(forWriting: recordingURL,
                        settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: recorded.format.sampleRate,
                                   AVNumberOfChannelsKey: recorded.format.channelCount,
                                   AVEncoderBitRateKey: (recorded.format.sampleRate < 24_000 ? 32_000 : 64_000) * Int(recorded.format.channelCount)],
                        commonFormat: recorded.format.commonFormat, interleaved: recorded.format.isInterleaved)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: recordingURL.path)
                }
                if let recording { try write(recorded, to: recording) }
            } catch {
                terminate(AppError("Could not save the recording. Capture stopped; the transcript and any recorded audio were retained.")); return
            }
        }
        do { try convertInput(input) }
        catch { terminate(error) }
    }

    private func convertInput(_ input: AVAudioPCMBuffer) throws {
        if converter?.inputFormat != input.format {
            try flushConverter()
            converter = AVAudioConverter(from: input.format, to: target)
            // An input that could not be mixed by hand still gives both of its channels, not only the first.
            if input.format.channelCount == 2 { converter?.downmix = true }
        }
        guard let converter else { throw AppError("Could not convert the input audio format.") }
        var offset: AVAudioFrameCount = 0
        try convert(converter) { requested, status in
            guard offset < input.frameLength else { status.pointee = .noDataNow; return nil }
            let count = min(requested, input.frameLength - offset)
            let part = Self.copy(input, offset: offset, count: count)
            offset += count
            status.pointee = .haveData
            return part
        }
    }

    /// The input as a single channel, the average of all it has; nil for one that needs no mixing or
    /// cannot be mixed here. A converter asked for one channel keeps the first and drops the rest, and
    /// gives silence for an input whose channels have no layout: a microphone on an interface's second
    /// input, or on any device with more than two, would be transcribed as nothing at all.
    private static func mixed(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let format = input.format, channels = Int(format.channelCount), frames = Int(input.frameLength)
        guard channels > 1, frames > 0, format.commonFormat == .pcmFormatFloat32, let source = input.floatChannelData,
              let single = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
              let output = AVAudioPCMBuffer(pcmFormat: single, frameCapacity: input.frameLength),
              let mix = output.floatChannelData?[0] else { return nil }
        output.frameLength = input.frameLength
        vDSP_vclr(mix, 1, vDSP_Length(frames))
        for channel in 0..<channels {
            // Interleaved samples sit in one buffer, a channel apart; otherwise each channel has its own.
            if format.isInterleaved { vDSP_vadd(source[0] + channel, channels, mix, 1, mix, 1, vDSP_Length(frames)) }
            else { vDSP_vadd(source[channel], 1, mix, 1, mix, 1, vDSP_Length(frames)) }
        }
        var count = Float(channels)
        vDSP_vsdiv(mix, 1, &count, mix, 1, vDSP_Length(frames))
        return output
    }

    /// A route change may change the input rate and channel count. The
    /// recording keeps its original format and its encoder until Stop.
    private func write(_ input: AVAudioPCMBuffer, to file: AVAudioFile) throws {
        let format = file.processingFormat
        if recordingConverter?.inputFormat != input.format { try flushRecordingConverter() }
        guard input.format != format else {
            try file.write(from: input)
            recordingFrames += AVAudioFramePosition(input.frameLength)
            return
        }
        if recordingConverter == nil {
            recordingConverter = AVAudioConverter(from: input.format, to: format)
            if input.format.channelCount > format.channelCount { recordingConverter?.downmix = true }
        }
        guard let converter = recordingConverter else { throw AppError("Could not convert the input audio format.") }
        var offset: AVAudioFrameCount = 0
        try writeConverted(converter, to: file) { requested, status in
            guard offset < input.frameLength else { status.pointee = .noDataNow; return nil }
            let count = min(requested, input.frameLength - offset)
            let part = Self.copy(input, offset: offset, count: count)
            offset += count
            status.pointee = .haveData
            return part
        }
    }

    private func flushRecordingConverter() throws {
        guard let converter = recordingConverter, let recording else { return }
        recordingConverter = nil
        try writeConverted(converter, to: recording) { _, status in status.pointee = .endOfStream; return nil }
    }

    private func writeConverted(_ converter: AVAudioConverter, to file: AVAudioFile, input: AVAudioConverterInputBlock) throws {
        guard let output = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else {
            throw AppError("Could not convert the input audio format.")
        }
        while true {
            var error: NSError?
            output.frameLength = 0
            let result = converter.convert(to: output, error: &error, withInputFrom: input)
            if let error { throw error }
            guard result != .error else { throw AppError("Audio conversion failed.") }
            if output.frameLength > 0 {
                try file.write(from: output)
                recordingFrames += AVAudioFramePosition(output.frameLength)
            }
            if result != .haveData || output.frameLength == 0 { break }
        }
    }

    private func convert(_ converter: AVAudioConverter, input: AVAudioConverterInputBlock) throws {
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096) else {
            throw AppError("Audio conversion failed.")
        }
        while true {
            var error: NSError?
            output.frameLength = 0
            let result = converter.convert(to: output, error: &error, withInputFrom: input)
            guard result != .error, error == nil else { throw AppError("Audio conversion failed.") }
            if let channel = output.floatChannelData?[0], output.frameLength > 0 {
                try accept(Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength))))
            }
            if result != .haveData || output.frameLength == 0 { break }
        }
    }

    private func flushConverter() throws {
        guard let converter else { return }
        try convert(converter) { _, status in status.pointee = .endOfStream; return nil }
        // A stop while paused must not send a second end-of-stream to an empty converter.
        self.converter = nil
    }

    private func accept(_ samples: [Float]) throws {
        if samples.isEmpty { return }
        let samples = adaptiveGain ? gain.process(samples) : samples
        for chunk in chunker.append(samples) { try emit(chunk) }
        // One level about ten times a second, whatever the size of the source's buffers: a microphone
        // delivers a tenth of a second at a time, system audio about a hundredth.
        levelEnergy += samples.reduce(Float.zero) { $0 + $1 * $1 }
        levelSamples += samples.count
        guard levelSamples >= 1_440 else { return }
        meter(min(1, sqrt(levelEnergy / Float(levelSamples)) * 8), chunker.duration)
        levelEnergy = 0; levelSamples = 0
    }

    private func emit(_ chunk: AudioChunk) throws {
        let result = continuation.yield(chunk)
        if case .terminated = result { throw CancellationError() }
        if case .dropped = result {
            throw AppError("Transcription could not keep up. Capture stopped and text was retained. Try a smaller model.")
        }
    }

    /// A pause and both ways of ending input share the same boundary. A conversion or delivery
    /// failure leaves this path immediately, so a failed converter or a full stream is never retried.
    private func drain() throws {
        try flushConverter()
        if let tail = chunker.flush() { try emit(tail) }
        try flushRecordingConverter()
    }

    private func terminate(_ error: Error? = nil) {
        guard !finished else { return }
        finished = true
        if let recording {
            recordedDuration = Double(recordingFrames) / recording.processingFormat.sampleRate
            recording.close()
            self.recording = nil
        }
        if let error { ended(error) }
        continuation.finish(throwing: error)
    }

    private func finishInput(interruption: AppError? = nil) {
        guard !finished else { return }
        do { try drain() }
        catch { terminate(error); return }
        terminate(interruption.map { CaptureSourceInterruption(cause: $0) })
    }

    func microphoneChanged() {
        interrupted(AppError("The microphone changed or disconnected. Select a microphone and start a new recording."))
    }
    func interrupted(_ error: AppError) {
        queue.async { self.finishInput(interruption: error) }
    }
    func setPaused(_ value: Bool) {
        queue.async {
            guard !self.finished, value != self.paused else { return }
            if value {
                do { try self.drain() }
                catch { self.terminate(error); return }
            }
            self.paused = value
        }
    }
    @discardableResult func finish() async -> Double? {
        await withCheckedContinuation { done in
            queue.async {
                self.finishInput()
                done.resume(returning: self.recordedDuration)
            }
        }
    }
}

@MainActor protocol LiveCapture: AnyObject, Sendable {
    var recordedDuration: Double? { get }
    func start(source: AudioSource, chunkSeconds: Double, automaticChunks: Bool, adaptiveGain: Bool,
               voiceProcessing: Bool, microphoneUID: String?, recordingURL: URL?,
               ended: @escaping @Sendable (Error) -> Void,
               meter: @escaping @Sendable (Float, Double) -> Void) async throws -> AsyncThrowingStream<AudioChunk, Error>
    func pause(_ value: Bool)
    func refreshMicrophone()
    func stop() async
}

@MainActor final class AudioCapture: LiveCapture {
    private var engine: AVAudioEngine?
    private var systemTap: SystemAudioTap?
    private var sink: CaptureSink?
    private struct Input {
        let uid: String?
        let voiceProcessing: Bool
        let adaptiveGain: Bool
    }
    private var input: Input?
    private var route: (device: MicrophoneDevice, format: AVAudioFormat)?
    private var microphoneObserver: NSObjectProtocol?
    private var changes: MicrophoneChanges?
    private var reopening: Task<Void, Never>?
    private var stopping: Task<Double?, Never>?
    private(set) var recordedDuration: Double?

    func start(source: AudioSource, chunkSeconds: Double = 8, automaticChunks: Bool = false, adaptiveGain: Bool = false, voiceProcessing: Bool = false, microphoneUID: String? = nil, recordingURL: URL? = nil, ended: @escaping @Sendable (Error) -> Void = { _ in }, meter: @escaping @Sendable (Float, Double) -> Void) async throws -> AsyncThrowingStream<AudioChunk, Error> {
        recordedDuration = nil
        let sink = CaptureSink(chunkSeconds: chunkSeconds, automaticChunks: automaticChunks, adaptiveGain: adaptiveGain && !(source == .microphone && voiceProcessing), recordingURL: recordingURL, ended: ended, meter: meter)
        self.sink = sink
        do {
            if source == .microphone {
                guard await AVCaptureDevice.requestAccess(for: .audio) else { throw CapturePermission.microphone.error }
                try Task.checkCancellation()
                let input = Input(uid: microphoneUID, voiceProcessing: voiceProcessing, adaptiveGain: adaptiveGain)
                self.input = input
                try openMicrophone(input, sink: sink)
                changes = MicrophoneChanges { [weak self] in self?.refreshMicrophone() }
            } else {
                let tap = SystemAudioTap(delivery: sink.queue, receive: { sink.system($0) }, interrupted: { sink.interrupted($0) })
                systemTap = tap
                try await tap.start()
                try Task.checkCancellation()
            }
            return sink.stream
        } catch {
            await stop()
            throw error
        }
    }
    func pause(_ value: Bool) { sink?.setPaused(value) }
    /// Select this engine's input, without changing the system default used by other apps.
    static func select(_ device: MicrophoneDevice, on input: AVAudioInputNode) throws {
        var id = device.audioID
        guard let unit = input.audioUnit,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &id, UInt32(MemoryLayout.size(ofValue: id))) == noErr else {
            throw AppError("Could not use the selected microphone. Choose another microphone or turn off Apple voice processing.")
        }
    }
    private func openMicrophone(_ selection: Input, sink: CaptureSink) throws {
        let device = try MicrophoneDevice.resolve(selection.uid)
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if selection.voiceProcessing {
            do {
                try input.setVoiceProcessingEnabled(true)
                input.isVoiceProcessingAGCEnabled = selection.adaptiveGain
                input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            } catch {
                throw AppError("Apple voice processing is unavailable for this input. Turn it off or select another microphone.")
            }
        }
        if selection.uid != nil { try Self.select(device, on: input) }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              selection.uid == nil || Self.uses(device, on: input) else {
            throw AppError("No microphone is available.")
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: nil) { @Sendable buffer, _ in sink.microphone(buffer) }
        engine.prepare()
        do { try engine.start() }
        catch { input.removeTap(onBus: 0); engine.stop(); throw error }
        self.engine = engine
        route = (device, format)
        microphoneObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
            object: engine, queue: nil) { [weak self, weak engine] _ in
                Task { @MainActor [weak self, weak engine] in
                    guard let self, let engine, self.engine === engine else { return }
                    self.refreshMicrophone()
                }
            }
    }

    private static func uses(_ device: MicrophoneDevice, on input: AVAudioInputNode) -> Bool {
        var actual = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard let unit = input.audioUnit else { return false }
        return AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                    &actual, &size) == noErr && actual == device.audioID
    }

    /// Keep the sink, time base, pause state and file. Only the engine and
    /// its tap belong to a particular input route. A pinned UID never falls
    /// back to another device, even briefly while Bluetooth is switching.
    func refreshMicrophone() {
        guard let selection = input, let sink, reopening == nil else { return }
        if let engine, let route, let device = try? MicrophoneDevice.resolve(selection.uid),
           device.id == route.device.id, device.audioID == route.device.audioID,
           selection.uid == nil || Self.uses(device, on: engine.inputNode),
           engine.inputNode.outputFormat(forBus: 0) == route.format {
            do {
                if !engine.isRunning { try engine.start() }
                return
            } catch { /* Rebuild a stopped engine using the same selection. */ }
        }
        closeMicrophone()
        // CoreAudio can report removal before the new default is usable.
        // Sleep time does not consume the route-change grace period.
        reopening = Task { [weak self] in
            let deadline = SuspendingClock.now.advanced(by: .seconds(6))
            while !Task.isCancelled, self?.sink === sink {
                do {
                    try self?.openMicrophone(selection, sink: sink)
                    self?.reopening = nil
                    return
                } catch {
                    if SuspendingClock.now >= deadline { sink.microphoneChanged(); return }
                    try? await Task.sleep(for: .milliseconds(250), clock: .suspending)
                }
            }
        }
    }

    private func closeMicrophone() {
        if let microphoneObserver { NotificationCenter.default.removeObserver(microphoneObserver); self.microphoneObserver = nil }
        if let engine { engine.stop(); engine.inputNode.removeTap(onBus: 0); self.engine = nil }
        route = nil
    }

    func stop() async {
        if let stopping { recordedDuration = await stopping.value; return }
        reopening?.cancel(); reopening = nil
        changes = nil; input = nil
        closeMicrophone()
        // The tap stops in the background: its setup may still be waiting for macOS's permission alert.
        if let systemTap { systemTap.stop(); self.systemTap = nil }
        guard let currentSink = sink else { return }
        sink = nil
        let task = Task { await currentSink.finish() }
        stopping = task
        recordedDuration = await task.value
        stopping = nil
    }
}
