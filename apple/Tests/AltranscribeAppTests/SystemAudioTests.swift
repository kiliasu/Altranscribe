import XCTest
@preconcurrency import AVFoundation
@testable import Altranscribe
import AltranscribeCore

/// System audio is read from a Core Audio tap, which macOS only opens for a process it has allowed.
///
/// The checks that open a real tap therefore run only when asked, through `ALTRANSCRIBE_TEST_SYSTEM_AUDIO`:
/// - `allowed`: whatever runs the tests has the "System Audio Recording Only" permission. A tone is
///   played at about -66 dBFS, which no speaker makes audible, and has to arrive in the captured audio.
/// - `refused`: it has no such permission and cannot be asked (a terminal without the usage text,
///   for one). Starting has to explain the permission instead of recording silence.
final class SystemAudioTests: XCTestCase, @unchecked Sendable {
    private var mode: String? { ProcessInfo.processInfo.environment["ALTRANSCRIBE_TEST_SYSTEM_AUDIO"] }
    private let amplitude: Float = 0.0005

    private func buffer(seconds: Double, rate: Double, amplitude: Float = 0.1) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * rate))!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) {
            buffer.floatChannelData![0][i] = Float(sin(2 * Double.pi * 300 * Double(i) / rate)) * amplitude
        }
        return buffer
    }
    private func tone(seconds: Double, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("tone.wav")
        let samples = buffer(seconds: seconds, rate: 48_000, amplitude: amplitude)
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true], commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: samples)
        file.close()
        return url
    }
    /// Another process plays the file, as a browser or a player would.
    private func play(_ url: URL) throws -> Process {
        let player = Process()
        player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        player.arguments = [url.path]
        try player.run()
        return player
    }
    private func level(_ samples: [Float]) -> (peak: Float, rms: Float) {
        guard !samples.isEmpty else { return (0, 0) }
        return (samples.reduce(0) { max($0, abs($1)) }, sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)))
    }

    func testARefusalIsExplainedInsteadOfRecordingSilence() async throws {
        let tap = SystemAudioTap(delivery: DispatchQueue(label: "test"), access: { .denied },
                                 receive: { _ in XCTFail("Nothing may be captured") }, interrupted: { _ in XCTFail("Capture never began") })
        do {
            try await tap.start()
            XCTFail("A refused permission must not start a session")
        } catch let error as AppError {
            XCTAssertEqual(error.message, CapturePermission.systemAudio.message)
        }
        tap.stop()
        // The alert offers the way to the right switch for these two messages, and for no other.
        XCTAssertEqual(CapturePermission.named(by: LocalizedText(error: CapturePermission.systemAudio.error)), .systemAudio)
        XCTAssertEqual(CapturePermission.named(by: LocalizedText(error: CapturePermission.microphone.error)), .microphone)
        XCTAssertNil(CapturePermission.named(by: LocalizedText("Ready")))
        XCTAssertNil(CapturePermission.named(by: nil))
        XCTAssertEqual(CapturePermission.systemAudio.settings.query, "Privacy_AudioCapture")
        XCTAssertEqual(CapturePermission.microphone.settings.query, "Privacy_Microphone")
        for permission in CapturePermission.allCases {
            XCTAssertNotEqual(permission.message.rendered(language: .simplifiedChinese), permission.message.rendered(language: .english))
        }
        // The panes are named the way System Settings shows them, which follows the Mac's language, not the app's.
        XCTAssertEqual(CapturePermission.settingsNames(systemLanguage: "en-US").audioOnly, "System Audio Recording Only")
        XCTAssertEqual(CapturePermission.settingsNames(systemLanguage: "zh-Hans-US").audioOnly, "仅系统录音")
        XCTAssertEqual(CapturePermission.settingsNames(systemLanguage: "zh-CN").recording, "录屏与系统录音")
        XCTAssertEqual(CapturePermission.settingsNames(systemLanguage: "zh-Hant-TW").privacy, "Privacy & Security")
        XCTAssertEqual(CapturePermission.settingsNames(systemLanguage: "ja-JP").microphone, "Microphone")
    }

    func testTheRecordingKeepsItsFormatWhenSystemAudioChangesRate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Recordings/session.m4a")
        let sink = CaptureSink(chunkSeconds: 0.5, recordingURL: url) { _, _ in }
        // The sound moves from a 48 kHz output to a 44.1 kHz one and back in the middle of a session.
        for rate in [48_000.0, 44_100, 48_000] {
            let part = buffer(seconds: 1, rate: rate)
            sink.queue.sync { sink.system(part) }
        }
        let recorded = await sink.finish()
        var samples: [Float] = []
        for try await chunk in sink.stream { samples += chunk.samples }
        XCTAssertEqual(Double(samples.count) / 16_000, 3, accuracy: 0.05)
        XCTAssertEqual(level(samples).rms, 0.1 / sqrt(2), accuracy: 0.01, "Every part arrives at its own pitch and level")
        XCTAssertEqual(recorded ?? 0, 3, accuracy: 0.05)
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.processingFormat.sampleRate, 48_000)
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 3, accuracy: 0.15)
    }

    @MainActor func testSystemAudioFromAnotherProcessIsCaptured() async throws {
        try XCTSkipUnless(mode == "allowed", "Needs the System Audio Recording Only permission; set ALTRANSCRIBE_TEST_SYSTEM_AUDIO=allowed")
        XCTAssertEqual(SystemAudioAccess.current, .granted)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sound = try tone(seconds: 2, in: root)
        let recording = root.appendingPathComponent("Recordings/system.m4a")
        let capture = AudioCapture()
        let started = Date()
        let chunks = try await capture.start(source: .system, chunkSeconds: 0.25, recordingURL: recording) { _, _ in }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "With the permission in place nothing waits")
        // Half a second of silence, the tone, then silence again: the device delivers all three.
        try await Task.sleep(for: .milliseconds(500))
        let player = try play(sound)
        player.waitUntilExit()
        try await Task.sleep(for: .milliseconds(500))
        await capture.stop()
        var samples: [Float] = [], loud = 0.0
        for try await chunk in chunks {
            samples += chunk.samples
            if level(chunk.samples).rms > amplitude / 4 { loud += chunk.duration }
        }
        let seconds = Double(samples.count) / 16_000
        XCTAssertGreaterThan(seconds, 2.9, "Silence before and after the tone is captured too")
        XCTAssertEqual(level(samples).peak, amplitude, accuracy: amplitude / 4)
        XCTAssertEqual(loud, 2, accuracy: 0.6)
        XCTAssertEqual(capture.recordedDuration ?? 0, seconds, accuracy: 0.2)
        let file = try AVAudioFile(forReading: recording)
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, seconds, accuracy: 0.3)
    }

    func testTheAppsOwnSoundStaysOutAndASetupAgainKeepsCapturing() async throws {
        try XCTSkipUnless(mode == "allowed", "Needs the System Audio Recording Only permission; set ALTRANSCRIBE_TEST_SYSTEM_AUDIO=allowed")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sound = try tone(seconds: 1, in: root)
        final class Heard: @unchecked Sendable { var peak: Float = 0; var frames = 0 }
        let heard = Heard(), queue = DispatchQueue(label: "test.delivery")
        let tap = SystemAudioTap(delivery: queue, receive: { buffer in
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            heard.peak = max(heard.peak, samples.reduce(0) { max($0, abs($1)) })
            heard.frames += samples.count
        }, interrupted: { _ in XCTFail("Capture must keep running") })
        try await tap.start()
        defer { tap.stop() }

        // This process plays the tone itself: a recording played back in the app is not transcribed again.
        let own = try AVAudioPlayer(contentsOf: sound)
        XCTAssertTrue(own.play())
        try await Task.sleep(for: .milliseconds(1300))
        own.stop()
        let (ownPeak, ownFrames) = queue.sync { (heard.peak, heard.frames) }
        XCTAssertGreaterThan(ownFrames, 40_000, "The device delivers audio the whole time")
        XCTAssertLessThan(ownPeak, amplitude / 10)

        // Setting the tap up again, as after sleep or a change of output, goes unnoticed by the session.
        tap.renew()
        try await Task.sleep(for: .milliseconds(400))
        queue.sync { heard.peak = 0; heard.frames = 0 }
        try play(sound).waitUntilExit()
        try await Task.sleep(for: .milliseconds(300))
        let (peak, frames) = queue.sync { (heard.peak, heard.frames) }
        XCTAssertGreaterThan(frames, 40_000)
        XCTAssertEqual(peak, amplitude, accuracy: amplitude / 4)
    }

    @MainActor func testASystemAudioSessionRunsFromStartToASavedRecording() async throws {
        try XCTSkipUnless(mode == "allowed", "Needs the System Audio Recording Only permission; set ALTRANSCRIBE_TEST_SYSTEM_AUDIO=allowed")
        KeychainStore.service = "app.altranscribe.mac.api.tests"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(paths: AppPaths(root: root))
        // A local speech service is only asked about chunks that hold speech, and nothing is playing.
        model.settings.speechProvider = .compatible; model.settings.speechBaseURL = "http://127.0.0.1:9/v1"
        model.source = .system
        func wait(for phase: SessionPhase) async throws {
            let deadline = Date().addingTimeInterval(8)
            while model.phase != phase, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(model.phase, phase)
        }
        model.startLive()
        try await wait(for: .recording)
        let id = try XCTUnwrap(model.activeRecordID)
        try await Task.sleep(for: .milliseconds(2300))
        XCTAssertGreaterThanOrEqual(model.elapsed, 2, "The clock runs while nothing plays")
        model.togglePause()
        XCTAssertEqual(model.phase, .paused)
        try await Task.sleep(for: .milliseconds(600))
        model.togglePause()
        try await Task.sleep(for: .milliseconds(700))
        model.stopAndSave()
        try await wait(for: .idle)
        XCTAssertNil(model.error)
        let record = try XCTUnwrap(model.records.first { $0.id == id })
        XCTAssertEqual(record.status, .completed)
        XCTAssertEqual(record.source, .system)
        XCTAssertEqual(record.hasRecording, true)
        XCTAssertEqual(record.recordingDuration ?? 0, 3, accuracy: 0.5, "The pause is left out")
        let file = try AVAudioFile(forReading: model.paths.recording(record))
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 3, accuracy: 0.6)
        XCTAssertEqual(try model.store.load().records.first?.status, .completed)
    }

    @MainActor func testASessionThatCannotStartLeavesNoEmptyTranscript() async throws {
        try XCTSkipUnless(mode == "refused", "Needs a host macOS refuses without asking; set ALTRANSCRIBE_TEST_SYSTEM_AUDIO=refused")
        KeychainStore.service = "app.altranscribe.mac.api.tests"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(paths: AppPaths(root: root))
        var earlier = TranscriptRecord(title: "Earlier", source: .microphone, language: "en", speechModel: "test")
        earlier.status = .completed
        try model.store.save(earlier)
        model.records = [earlier]; model.activeRecordID = earlier.id
        // A local speech service needs neither a model on disk nor a key, so only the permission is in the way.
        model.settings.speechProvider = .compatible; model.settings.speechBaseURL = "http://127.0.0.1:9/v1"
        model.source = .system
        model.startLive()
        XCTAssertEqual(model.phase, .preparing)
        let deadline = Date().addingTimeInterval(5)
        while model.phase != .idle, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.phase, .idle)
        XCTAssertEqual(model.error, CapturePermission.systemAudio.message)
        XCTAssertEqual(CapturePermission.named(by: model.error), .systemAudio)
        // The alert explains it. The library keeps what it had, and the live page goes back to the earlier session.
        XCTAssertEqual(model.records.map(\.id), [earlier.id])
        XCTAssertEqual(model.activeRecordID, earlier.id)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: model.paths.records.path), ["\(earlier.id).json"])
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: model.paths.recordings.path)) ?? [], [])
    }

    @MainActor func testWithoutThePermissionStartingExplainsItAndLeavesNothingRunning() async throws {
        try XCTSkipUnless(mode == "refused", "Needs a host macOS refuses without asking; set ALTRANSCRIBE_TEST_SYSTEM_AUDIO=refused")
        XCTAssertNotEqual(SystemAudioAccess.current, .granted)
        let capture = AudioCapture()
        let started = Date()
        do {
            _ = try await capture.start(source: .system) { _, _ in }
            XCTFail("Silence must not pass for a session")
        } catch let error as AppError {
            XCTAssertEqual(error.message, CapturePermission.systemAudio.message)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        await capture.stop()

        // Cancelling while the setup runs ends the wait at once and undoes the setup.
        let task = Task { @MainActor in try await capture.start(source: .system) { _, _ in } }
        task.cancel()
        do { _ = try await task.value; XCTFail("A cancelled start must not return a session") } catch { }
        await capture.stop()
    }
}
