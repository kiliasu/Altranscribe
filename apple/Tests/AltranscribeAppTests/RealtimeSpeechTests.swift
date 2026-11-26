import XCTest
@preconcurrency import AVFoundation
@testable import Altranscribe
import AltranscribeCore

private actor LiveProbe {
    var lines: [TranscriptSegment] = []
    var firstPartial: Double?
    var firstFinal: Double?
    let start = Date()
    func receive(_ finalized: [TranscriptSegment], partial: TranscriptSegment? = nil) {
        if partial != nil && firstPartial == nil { firstPartial = Date().timeIntervalSince(start) }
        if !finalized.isEmpty && firstFinal == nil { firstFinal = Date().timeIntervalSince(start) }
        if ProcessInfo.processInfo.environment["ALTRANSCRIBE_LIVE_TRACE"] == "1" {
            print("UPDATE \(Date().timeIntervalSince(start)) final=\(finalized.map(\.text)) partial=\(partial?.text ?? "")")
        }
        for line in finalized {
            if let index = lines.firstIndex(where: { $0.id == line.id }) { lines[index] = line }
            else { lines.append(line) }
        }
    }
}

@MainActor final class RealtimeSpeechTests: XCTestCase {
    func testFluidAudioSavesShortVoicedTailsAtPauseStopAndFileEnd() async throws {
        guard let models = ProcessInfo.processInfo.environment["ALTRANSCRIBE_REALTIME_MODELS"],
              let file = ProcessInfo.processInfo.environment["ALTRANSCRIBE_TEST_AUDIO"] else {
            throw XCTSkip("Opt in with the installed Parakeet Ultra model and a JFK speech fixture.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root)
        try paths.prepare()
        let model = FluidAudioModel.ultra
        try FileManager.default.createSymbolicLink(at: model.directory(in: paths.models),
            withDestinationURL: model.directory(in: URL(fileURLWithPath: models)))
        let app = AppModel(paths: paths)
        app.settings.speechProvider = .fluidAudio; app.settings.fluidAudioModelID = model.id

        // Both live (4 s) and file (20 s) slicing leave a voiced 200 ms tail after silence.
        let decoder = MediaDecoder()
        _ = try await decoder.open(URL(fileURLWithPath: file))
        let decoded = try await decoder.next()
        let speech = try XCTUnwrap(decoded).samples
        await decoder.cancel()
        var samples = [Float](repeating: 0, count: 20 * 16_000)
        let opening = speech.prefix(12 * 16_000)
        samples.replaceSubrange(0..<opening.count, with: opening)
        let tail = (0..<3_200).map { Float(0.1 * sin(Double($0) * 0.1)) }
        samples += tail

        var record = TranscriptRecord(title: "Live test", source: .microphone, language: "en", speechModel: model.id)
        record.hasRecording = true
        let sink = CaptureSink(chunkSeconds: 4, recordingURL: paths.recording(record)) { _, _ in }
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        func feed(_ samples: [Float]) {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = buffer.frameCapacity
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
            sink.microphone(buffer)
        }
        feed(samples)
        sink.setPaused(true); sink.setPaused(false)
        feed([Float](repeating: 0, count: 4 * 16_000) + tail)
        record.recordingDuration = await sink.finish()
        XCTAssertEqual(record.recordingDuration ?? 0, 24.4, accuracy: 0.001)
        app.records = [record]
        let engine = NativeFluidAudio()
        try await engine.load(model: model, models: paths.models, live: true)
        var shortTailStarts: [Double] = []
        for try await chunk in sink.stream {
            if chunk.containsSpeech && chunk.samples.count == tail.count { shortTailStarts.append(chunk.start) }
            let lines = try await engine.transcribe(chunk)
            XCTAssertTrue(lines.allSatisfy { $0.start <= $0.end && $0.end <= chunk.start + chunk.duration + 0.000001 })
            try await app.saveSegments(lines, recordID: record.id, configuration: app.settings, textKey: "")
        }
        XCTAssertEqual(shortTailStarts, [20, 24.2])
        await engine.unload()
        try await app.finishRecord(record.id, configuration: app.settings, textKey: "")
        let saved = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(saved.status, .completed); XCTAssertNil(saved.error)
        XCTAssertTrue(saved.fullText.lowercased().contains("country"))
        XCTAssertEqual(saved.recordingDuration, record.recordingDuration)

        let audio = root.appendingPathComponent("short-tail.wav")
        try WaveEncoder.encode(samples).write(to: audio)
        app.addFiles([audio]); app.startQueue()
        let deadline = Date().addingTimeInterval(90)
        while app.busy && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        guard !app.busy else { app.cancel(); XCTFail("File transcription timed out"); return }
        XCTAssertEqual(app.queue.first?.status, .completed, app.queue.first?.error?.text ?? "")
        let imported = try XCTUnwrap(app.store.load().records.first { $0.source == .file })
        XCTAssertEqual(imported.status, .completed); XCTAssertNil(imported.error)
        XCTAssertTrue(imported.fullText.lowercased().contains("country"))
        XCTAssertTrue(imported.segments.allSatisfy { $0.end <= 20.2 })
    }

    func testQuietPacedAudioAcrossLocalEngines() async throws {
        guard let models = ProcessInfo.processInfo.environment["ALTRANSCRIBE_REALTIME_MODELS"],
              let file = ProcessInfo.processInfo.environment["ALTRANSCRIBE_TEST_AUDIO"] else {
            throw XCTSkip("Opt in with installed models and a retained speech fixture; no downloads or playback.")
        }
        let directory = URL(fileURLWithPath: models)
        let decoder = MediaDecoder()
        _ = try await decoder.open(URL(fileURLWithPath: file))
        var source: [Float] = []
        while let part = try await decoder.next() { source += part.samples }
        await decoder.cancel()
        let only = ProcessInfo.processInfo.environment["ALTRANSCRIBE_REALTIME_ENGINE"]
        for provider in [SpeechProvider.whisper, .fluidAudio, .nemotron, .appleSpeech] where only == nil || provider.rawValue == only {
            let whisper = NativeWhisper(), fluid = NativeFluidAudio(), nemotron = NativeNemotron(), apple = NativeAppleSpeech()
            var settings = AppSettings(); settings.speechProvider = provider
            switch provider {
            case .whisper: try await whisper.load(model: directory.appendingPathComponent("ggml-tiny.bin").path, useGPU: true, live: true)
            case .fluidAudio: try await fluid.load(model: .english, models: directory, live: true)
            case .nemotron: try await nemotron.load(model: settings.nemotronModel, directory: settings.nemotronModel.directory(in: directory), language: "en", live: true)
            case .appleSpeech: try await apple.load(locale: "en-US")
            default: break
            }
            let probe = LiveProbe()
            if provider == .appleSpeech {
                try await apple.startLive(vocabulary: "") { await probe.receive($0.finalized, partial: $0.partial) }
            }
            var chunker = LiveAudioChunker(seconds: settings.liveChunkSeconds, automatic: settings.usesBatchLiveAudio)
            var gain = AdaptiveInputGain()
            let started = Date()
            func process(_ chunk: AudioChunk) async throws {
                if ProcessInfo.processInfo.environment["ALTRANSCRIBE_LIVE_TRACE"] == "1" { print("CHUNK \(chunk.start) \(chunk.duration) speech=\(chunk.containsSpeech)") }
                switch provider {
                case .whisper: await probe.receive(try await whisper.transcribe(chunk, language: "en", vocabulary: ""))
                case .fluidAudio: await probe.receive(try await fluid.transcribe(chunk))
                case .nemotron:
                    let update = try await nemotron.accept(chunk)
                    await probe.receive(update.finalized, partial: update.partial)
                case .appleSpeech: try await apple.acceptLive(chunk)
                default: break
                }
            }
            for offset in stride(from: 0, to: source.count, by: 1_600) {
                let end = min(source.count, offset + 1_600)
                // -28 dB source attenuation emulates low level input. No speaker or audio device is used.
                let samples = gain.process(source[offset..<end].map { $0 * 0.04 })
                for chunk in chunker.append(samples) { try await process(chunk) }
                let wait = Double(end) / 16_000 - Date().timeIntervalSince(started)
                if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
            }
            if let tail = chunker.flush() { try await process(tail) }
            if provider == .nemotron { await probe.receive(try await nemotron.finish().finalized) }
            if provider == .appleSpeech { try await apple.finishLive() }
            let lines = await probe.lines
            let text = lines.map(\.text).joined(separator: " ").lowercased()
            let first = await probe.firstFinal ?? .infinity
            print("LIVE \(provider.rawValue): firstFinal=\(first), partial=\(await probe.firstPartial ?? -1), text=\(text)")
            if [.nemotron, .appleSpeech].contains(provider) {
                let partial = await probe.firstPartial ?? .infinity
                XCTAssertLessThan(partial, 4, "Streaming must display text without forcing a premature sentence boundary")
            } else { XCTAssertLessThan(first, 8, "A first stable phrase must arrive before the previous 8-second batch") }
            XCTAssertTrue(text.contains("ask not"), text)
            if provider == .nemotron { XCTAssertTrue(text.contains("americans"), "Do not split word pieces across captions: " + text) }
            XCTAssertTrue(text.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines)).hasSuffix("country"), text)
            XCTAssertTrue(lines.allSatisfy { $0.start >= 0 && $0.end <= Double(source.count) / 16_000 + 0.05 })
            if [.nemotron, .appleSpeech].contains(provider) { let partial = await probe.firstPartial; XCTAssertNotNil(partial) }
            await whisper.unload(); await fluid.unload(); await nemotron.unload(); await apple.unload()
        }
    }
    func testNemotronRetainsFirstSentenceAfterSilentStereoCapture() async throws {
        guard let file = ProcessInfo.processInfo.environment["ALTRANSCRIBE_TEST_AUDIO"],
              let models = ProcessInfo.processInfo.environment["ALTRANSCRIBE_REALTIME_MODELS"] else {
            throw XCTSkip("Opt in with installed models and a JFK speech fixture")
        }
        let decoder = MediaDecoder(); _ = try await decoder.open(URL(fileURLWithPath: file))
        var source = [Float](repeating: 0, count: 160_000)
        while let chunk = try await decoder.next() { source += chunk.samples.map { $0 * 0.04 } }
        await decoder.cancel()
        let sink = CaptureSink(chunkSeconds: 0.32, adaptiveGain: true) { _, _ in }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        for offset in stride(from: 0, to: source.count * 3, by: 2_048) {
            let count = min(2_048, source.count * 3 - offset)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
            buffer.frameLength = buffer.frameCapacity
            for channel in 0..<2 { for i in 0..<count { buffer.floatChannelData![channel][i] = source[(offset + i) / 3] } }
            sink.microphone(buffer)
        }
        await sink.finish()
        let engine = NativeNemotron(), model = AppSettings().nemotronModel
        try await engine.load(model: model, directory: model.directory(in: URL(fileURLWithPath: models)), language: "en", live: true)
        let probe = LiveProbe()
        for try await chunk in sink.stream { await probe.receive(try await engine.accept(chunk).finalized) }
        await probe.receive(try await engine.finish().finalized)
        let lines = await probe.lines
        let text = lines.map(\.text).joined(separator: " ").lowercased()
        let opening = text.components(separatedBy: "for you").first ?? text
        XCTAssertTrue(opening.contains("americans"), text)
        XCTAssertTrue(opening.contains("ask not"), "The first utterance must not lose words after initial silence: " + text)
        XCTAssertGreaterThan(lines.first?.start ?? 0, 9, "Skipping encoder silence must retain capture timestamps")
        XCTAssertTrue(text.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines)).hasSuffix("country"), text)
        await engine.unload()
    }

    func testNemotronFileKeepsItsFirstSentenceAfterASilentLeadIn() async throws {
        guard let file = ProcessInfo.processInfo.environment["ALTRANSCRIBE_TEST_AUDIO"],
              let models = ProcessInfo.processInfo.environment["ALTRANSCRIBE_REALTIME_MODELS"] else {
            throw XCTSkip("Opt in with installed models and a JFK speech fixture")
        }
        let decoder = MediaDecoder(); _ = try await decoder.open(URL(fileURLWithPath: file))
        var speech: [Float] = []
        while let chunk = try await decoder.next() { speech += chunk.samples }
        await decoder.cancel()
        let model = AppSettings().nemotronModel
        // A screen recording or a video with a silent opening: thirty seconds of digital silence, then
        // speech, handed over twenty seconds at a time as the file queue does. Quiet speech used to lose
        // "ask not what your country" here.
        for gain in [Float(1), 0.04] {
            let source = [Float](repeating: 0, count: 30 * 16_000) + speech.map { $0 * gain }
            let engine = NativeNemotron()
            try await engine.load(model: model, directory: model.directory(in: URL(fileURLWithPath: models)), language: "en", live: false)
            await engine.beginStream()
            var lines: [UUID: TranscriptSegment] = [:]
            for offset in stride(from: 0, to: source.count, by: 320_000) {
                let chunk = AudioChunk(samples: Array(source[offset..<min(source.count, offset + 320_000)]), start: Double(offset) / 16_000)
                for line in try await engine.accept(chunk).finalized { lines[line.id] = line }
            }
            for line in try await engine.finish().finalized { lines[line.id] = line }
            let ordered = lines.values.sorted { $0.start < $1.start }
            let text = ordered.map(\.text).joined(separator: " ").lowercased()
            XCTAssertTrue(text.contains("my fellow"), text)
            XCTAssertTrue(text.contains("ask not what your country can do for you"), "gain \(gain): " + text)
            XCTAssertTrue(text.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines)).hasSuffix("country"), text)
            XCTAssertGreaterThan(ordered.first?.start ?? 0, 29.5, "Skipping the silence must keep the file's timestamps")
            XCTAssertLessThan(ordered.first?.start ?? 0, 32)
            await engine.unload()
        }
    }

    func testLongNemotronSessionReleasesOldStreamsWithoutLosingSpeech() async throws {
        guard ProcessInfo.processInfo.environment["ALTRANSCRIBE_LONG_AUDIO"] == "1",
              let file = ProcessInfo.processInfo.environment["ALTRANSCRIBE_TEST_AUDIO"],
              let models = ProcessInfo.processInfo.environment["ALTRANSCRIBE_REALTIME_MODELS"] else {
            throw XCTSkip("Opt in to a ten-minute equivalent local speech stress check; no playback.")
        }
        let decoder = MediaDecoder(); _ = try await decoder.open(URL(fileURLWithPath: file))
        var source: [Float] = []
        while let chunk = try await decoder.next() { source += chunk.samples }
        await decoder.cancel()
        source += [Float](repeating: 0, count: 48_000)
        let engine = NativeNemotron(), model = AppSettings().nemotronModel
        try await engine.load(model: model, directory: model.directory(in: URL(fileURLWithPath: models)), language: "en", live: true)
        var lines: [UUID: TranscriptSegment] = [:], memory: [Double] = []
        for repetition in 0..<40 {
            for offset in stride(from: 0, to: source.count, by: 5_120) {
                let end = min(source.count, offset + 5_120)
                let chunk = AudioChunk(samples: Array(source[offset..<end]), start: Double(repetition * source.count + offset) / 16_000)
                for line in try await engine.accept(chunk).finalized { lines[line.id] = line }
            }
            if repetition % 10 == 9 {
                var info = task_vm_info_data_t()
                var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
                let status = withUnsafeMutablePointer(to: &info) { pointer in
                    pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                    }
                }
                XCTAssertEqual(status, KERN_SUCCESS)
                memory.append(Double(info.phys_footprint) / 1_048_576)
            }
        }
        for line in try await engine.finish().finalized { lines[line.id] = line }
        let ordered = lines.values.sorted { $0.start < $1.start }
        let text = ordered.map(\.text).joined(separator: " ").lowercased()
        XCTAssertEqual(text.components(separatedBy: "americans").count - 1, 40, "Every opening must survive stream renewal")
        XCTAssertEqual(text.components(separatedBy: "ask not").count - 1, 40)
        XCTAssertGreaterThan(ordered.last?.end ?? 0, 550)
        XCTAssertLessThan((memory.last ?? 0) - (memory.first ?? 0), 128, "Memory must settle after model warmup")
        print("LONG_NEMOTRON audio_seconds=\(Double(source.count * 40) / 16_000) rows=\(lines.count) footprint_MB=\(memory)")
        await engine.unload()
    }

}
