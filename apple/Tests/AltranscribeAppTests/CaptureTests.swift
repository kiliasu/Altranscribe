import XCTest
@preconcurrency import AVFoundation
@testable import Altranscribe
import AltranscribeCore

final class CaptureTests: XCTestCase, @unchecked Sendable {
    private func buffer(seconds: Double, rate: Double = 16_000) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * rate))!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = Float(sin(Double(i) * 0.03) * 0.1) }
        return buffer
    }

    func testPauseResumeAndStopKeepTailWithoutCapturingPausedAudio() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root, recordings: root.appendingPathComponent("Documents/Recordings", isDirectory: true))
        let store = RecordStore(paths: paths)
        var record = TranscriptRecord(title: "Capture", source: .microphone, language: "en", speechModel: "test")
        record.hasRecording = true
        record.recordingFilename = AppPaths.recordingFilename(for: record)
        let sink = CaptureSink(recordingURL: paths.recording(record)) { _, _ in }
        sink.microphone(buffer(seconds: 0.5))
        sink.setPaused(true)
        sink.microphone(buffer(seconds: 1))
        sink.setPaused(false)
        sink.microphone(buffer(seconds: 0.25))
        record.recordingDuration = await sink.finish()
        var chunks: [AudioChunk] = []
        for try await chunk in sink.stream { chunks.append(chunk) }
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks.map(\.start), [0, 0.5])
        XCTAssertEqual(chunks.map(\.duration), [0.5, 0.25])
        XCTAssertEqual(record.recordingDuration ?? 0, 0.75, accuracy: 0.01)
        let file = try AVAudioFile(forReading: paths.recording(record))
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 0.75, accuracy: 0.1)
        file.close()
        try store.save(record)
        XCTAssertEqual(try store.load().records.first?.hasRecording, true)

        // Upgrade a UUID-named recording. A failed move must retain both its transcript and audio;
        // reopening after the destination becomes available must finish the move without re-encoding.
        let audio = try Data(contentsOf: paths.recording(record))
        let legacy = root.appendingPathComponent("Recordings/\(record.id).m4a")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: paths.recording(record), to: legacy)
        record.recordingFilename = nil
        try store.save(record)
        try FileManager.default.removeItem(at: paths.recordings)
        try Data().write(to: paths.recordings) // A file blocks creation of the new recording directory.
        XCTAssertThrowsError(try store.relocateRecording(&record))
        let retained = try XCTUnwrap(store.load().records.first)
        XCTAssertEqual(paths.recording(retained), legacy)
        XCTAssertEqual(try Data(contentsOf: paths.recording(retained)), audio)
        try FileManager.default.removeItem(at: paths.recordings)
        try store.relocateRecording(&record)
        record = try XCTUnwrap(store.load().records.first)
        XCTAssertEqual(paths.recording(record).deletingLastPathComponent(), paths.recordings)
        XCTAssertEqual(try Data(contentsOf: paths.recording(record)), audio)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))

        let custom = root.appendingPathComponent("Chosen Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        let original = paths.recording(record)
        record.recordingDirectory = custom.path
        try FileManager.default.moveItem(at: original, to: paths.recording(record))
        try store.save(record)
        try store.relocateRecording(&record)
        XCTAssertEqual(paths.recording(record).deletingLastPathComponent(), custom)
        record = try store.rename(record, title: "Lecture / notes: 中文")
        XCTAssertTrue(paths.recording(record).lastPathComponent.hasPrefix("Lecture notes 中文 · "))
        XCTAssertEqual(try Data(contentsOf: paths.recording(record)), audio)
        record = try store.rename(record, title: "lecture / notes: 中文")
        XCTAssertEqual(try store.load().records.first?.title, record.title)
        var collision = record; collision.title = "Existing file"
        let occupied = custom.appendingPathComponent(AppPaths.recordingFilename(for: collision))
        try Data("keep".utf8).write(to: occupied)
        XCTAssertThrowsError(try store.rename(record, title: collision.title))
        XCTAssertEqual(try Data(contentsOf: occupied), Data("keep".utf8))
        XCTAssertEqual(try store.load().records.first?.title, record.title)
        var pending = record
        pending.recordingPreviousPath = paths.recording(record).path
        pending.recordingFilename = "pending.m4a"
        try store.save(pending)
        XCTAssertEqual(try Data(contentsOf: paths.recording(try XCTUnwrap(store.load().records.first))), audio)
        try store.save(record)
        XCTAssertLessThan(AppPaths.recordingFilename(for: record, title: String(repeating: "👨‍👩‍👧‍👦中文/", count: 100)).utf8.count, 255)
        try store.delete(record.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.recording(record).path))
        XCTAssertEqual(AppSettings().captionSize, 20)
        var settings = AppSettings(); settings.captionSize = 30
        XCTAssertTrue(settings.keepsRecording)
        var oldSettings = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        oldSettings.removeValue(forKey: "saveRecording")
        XCTAssertTrue(try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: oldSettings)).keepsRecording)
        settings.saveRecording = false; settings.recordingDirectory = custom.path
        try store.saveSettings(settings)
        XCTAssertFalse(try store.loadSettings().keepsRecording)
        XCTAssertEqual(try store.loadSettings().recordingDirectory, custom.path)
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)).captionSize, 30)
        await sink.finish() // Teardown is idempotent.
    }

    func testLiveResampling() async throws {
        let sink = CaptureSink { _, _ in }
        sink.microphone(buffer(seconds: 1, rate: 48_000))
        await sink.finish()
        var count = 0
        for try await chunk in sink.stream { count += chunk.samples.count }
        XCTAssertEqual(Double(count) / 16_000, 1, accuracy: 0.01)
    }

    func testEveryChannelOfAnInputIsHeard() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func tone(_ format: AVAudioFormat, on channels: [Int]) -> AVAudioPCMBuffer {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
            buffer.frameLength = 48_000
            let count = Int(format.channelCount)
            for channel in 0..<count {
                for i in 0..<48_000 {
                    let value = channels.contains(channel) ? Float(sin(Double(i) * 0.05) * 0.2) : 0
                    if format.isInterleaved { buffer.floatChannelData![0][i * count + channel] = value }
                    else { buffer.floatChannelData![channel][i] = value }
                }
            }
            return buffer
        }
        func level(_ format: AVAudioFormat, on channels: [Int], recording: URL? = nil) async throws -> Float {
            let sink = CaptureSink(recordingURL: recording) { _, _ in }
            sink.microphone(tone(format, on: channels))
            await sink.finish()
            var samples: [Float] = []
            for try await chunk in sink.stream { samples += chunk.samples }
            XCTAssertEqual(Double(samples.count) / 16_000, 1, accuracy: 0.01)
            return sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, samples.count)))
        }
        let full: Float = 0.2 / sqrt(2)
        // A stereo input: the microphone can be on either side, or both.
        let stereo = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        let stereoFile = root.appendingPathComponent("stereo.m4a")
        var heard = try await level(stereo, on: [0], recording: stereoFile)
        XCTAssertEqual(heard, full / 2, accuracy: 0.005)
        heard = try await level(stereo, on: [1])
        XCTAssertEqual(heard, full / 2, accuracy: 0.005, "A microphone on the second channel used to be transcribed as silence")
        heard = try await level(stereo, on: [0, 1])
        XCTAssertEqual(heard, full, accuracy: 0.005)
        heard = try await level(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)!, on: [1])
        XCTAssertEqual(heard, full / 2, accuracy: 0.005)
        XCTAssertEqual(try AVAudioFile(forReading: stereoFile).processingFormat.channelCount, 2, "A stereo recording stays stereo")

        // An audio interface with four inputs side by side, the microphone on the last one.
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4))
        let four = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: layout)
        let fourFile = root.appendingPathComponent("four.m4a")
        heard = try await level(four, on: [3], recording: fourFile)
        XCTAssertEqual(heard, full / 4, accuracy: 0.003, "More than two channels used to be transcribed as silence")
        let file = try AVAudioFile(forReading: fourFile)
        XCTAssertEqual(file.processingFormat.channelCount, 1, "Channels without an arrangement are recorded as their mix")
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 1, accuracy: 0.1)
    }

    func testBackpressureFailsInsteadOfSilentlyDroppingAudio() async throws {
        for (seconds, automatic, expected) in [(8.0, false, 8), (4.0, true, 16)] {
            let sink = CaptureSink(chunkSeconds: seconds, automaticChunks: automatic) { _, _ in }
            sink.microphone(buffer(seconds: 72))
            await sink.finish()
            var delivered = 0
            do {
                for try await _ in sink.stream { delivered += 1 }
                XCTFail("An overrun must be reported")
            } catch { XCTAssertTrue(error is AppError) }
            XCTAssertEqual(delivered, expected, "Automatic slicing must keep the same 64-second buffering limit")
        }
    }
}
