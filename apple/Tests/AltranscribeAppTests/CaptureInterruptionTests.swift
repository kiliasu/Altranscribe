import XCTest
@preconcurrency import AVFoundation
@testable import Altranscribe
import AltranscribeCore

/// All input comes from generated PCM. Neither an audio device nor a system tap is opened.
final class CaptureInterruptionTests: XCTestCase, @unchecked Sendable {
    private func tone(_ seconds: Double, rate: Double = 16_000) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * rate))!
        buffer.frameLength = buffer.frameCapacity
        let samples = buffer.floatChannelData![0]
        for index in 0..<Int(buffer.frameLength) { samples[index] = 0.12 * sin(Float(index) * 0.16) }
        return buffer
    }

    private func output(_ sink: CaptureSink) async -> (chunks: [AudioChunk], error: Error?) {
        var chunks: [AudioChunk] = []
        do {
            for try await chunk in sink.stream { chunks.append(chunk) }
            return (chunks, nil)
        } catch { return (chunks, error) }
    }

    func testMicrophoneChangeDeliversTheTailOnceBeforeItsOriginalError() async throws {
        let sink = CaptureSink(chunkSeconds: 4, automaticChunks: true) { _, _ in }
        sink.microphone(tone(2.5))
        sink.microphoneChanged()
        sink.interrupted(AppError("System audio capture stopped. Start a new session to continue."))
        sink.microphone(tone(0.25))
        await sink.finish()
        await sink.finish()
        let result = await output(sink)
        XCTAssertEqual(result.chunks.map(\.samples.count), [40_000])
        XCTAssertEqual(result.chunks.first?.start, 0)
        let interruption = try XCTUnwrap(result.error as? CaptureSourceInterruption)
        XCTAssertEqual(interruption.cause.message,
                       LocalizedText("The microphone changed or disconnected. Select a microphone and start a new recording."))
    }

    func testInterruptedTapFlushesTheResamplerLikeANormalStop() async throws {
        let input = tone(2.5, rate: 48_000)
        let reference = CaptureSink(chunkSeconds: 0.32) { _, _ in }
        let tap = CaptureSink(chunkSeconds: 0.32) { _, _ in }
        reference.queue.sync { reference.system(input) }
        tap.queue.sync { tap.system(input) }
        let cause = AppError("System audio capture stopped. Start a new session to continue.")
        tap.interrupted(cause)
        await reference.finish()
        await tap.finish()
        let expected = await output(reference)
        let result = await output(tap)
        XCTAssertNil(expected.error)
        XCTAssertEqual(result.chunks.map(\.start), expected.chunks.map(\.start))
        XCTAssertEqual(result.chunks.map(\.samples.count), expected.chunks.map(\.samples.count))
        XCTAssertEqual(result.chunks.reduce(0.0) { $0 + $1.duration }, 2.5, accuracy: 0.01)
        XCTAssertEqual((result.error as? CaptureSourceInterruption)?.cause.message, cause.message)
    }

    func testInterruptedTapDeliversThePartialAutomaticChunk() async {
        let tap = CaptureSink(chunkSeconds: 4, automaticChunks: true) { _, _ in }
        let cause = AppError("System audio capture stopped. Start a new session to continue.")
        let input = tone(2.5)
        tap.queue.sync { tap.system(input) }
        tap.interrupted(cause)
        await tap.finish()
        let result = await output(tap)
        XCTAssertEqual(result.chunks.map(\.samples.count), [40_000])
        XCTAssertEqual(result.chunks.first?.containsSpeech, true)
        XCTAssertEqual((result.error as? CaptureSourceInterruption)?.cause.message, cause.message)
    }

    func testPausedInterruptionDoesNotDuplicateOrRecordPausedSamples() async throws {
        let recording = temporaryRoot().appendingPathComponent("synthetic.m4a")
        let sink = CaptureSink(chunkSeconds: 4, automaticChunks: true, recordingURL: recording) { _, _ in }
        sink.microphone(tone(2.5))
        sink.setPaused(true)
        sink.microphone(tone(1))
        sink.microphoneChanged()
        let first = await sink.finish()
        let second = await sink.finish()
        let result = await output(sink)
        XCTAssertEqual(result.chunks.map(\.samples.count), [40_000])
        XCTAssertTrue(result.error is CaptureSourceInterruption)
        XCTAssertEqual(first, second)
        XCTAssertEqual(try XCTUnwrap(first), 2.5, accuracy: 0.001)
        let file = try AVAudioFile(forReading: recording)
        defer { file.close() }
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 2.5, accuracy: 0.1)
    }

    func testStopTakesPrecedenceOverALateDeviceChange() async {
        let sink = CaptureSink(chunkSeconds: 4, automaticChunks: true) { _, _ in }
        sink.microphone(tone(2.5))
        await sink.finish()
        sink.microphoneChanged()
        await sink.finish()
        let result = await output(sink)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.chunks.map(\.samples.count), [40_000])
    }

    func testFullStreamDuringTailDeliveryReportsBackpressure() async throws {
        let sink = CaptureSink(chunkSeconds: 8) { _, _ in }
        let full = tone(8)
        for _ in 0..<8 { sink.microphone(full) }
        sink.microphone(tone(0.25))
        sink.microphoneChanged()
        await sink.finish()
        let result = await output(sink)
        XCTAssertEqual(result.chunks.count, 8)
        let failure = try XCTUnwrap(result.error as? AppError)
        XCTAssertEqual(failure.message, LocalizedText("Transcription could not keep up. Capture stopped and text was retained. Try a smaller model."))
    }
}
