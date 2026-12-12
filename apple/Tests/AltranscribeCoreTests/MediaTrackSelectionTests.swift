import XCTest
@preconcurrency import AVFoundation
@testable import AltranscribeCore

final class MediaTrackSelectionTests: XCTestCase {
    /// Make real, independent PCM tracks. Passthrough preserves the MOV enabled flags,
    /// including ambiguous files with two stems and no preferred language.
    private func movie(_ tracks: [(enabled: Bool, amplitude: Float)]) async throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let composition = AVMutableComposition()
        for (index, item) in tracks.enumerated() {
            let wav = folder.appendingPathComponent("track-\(index).wav")
            let samples = (0..<16_000).map { item.amplitude * Float(sin(Double($0) * 0.033)) }
            try WaveEncoder.encode(samples).write(to: wav)
            let asset = AVURLAsset(url: wav)
            let sources = try await asset.loadTracks(withMediaType: .audio)
            let source = try XCTUnwrap(sources.first)
            let track = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
            let range = try await source.load(.timeRange)
            try track.insertTimeRange(range, of: source, at: .zero)
            track.isEnabled = item.enabled
        }
        let url = folder.appendingPathComponent("tracks.mov")
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await exporter.export(to: url, as: .mov)
        let movie = AVURLAsset(url: url)
        let exported = try await movie.loadTracks(withMediaType: .audio)
        var flags: [Bool] = []
        for track in exported { flags.append(try await track.load(.isEnabled)) }
        XCTAssertEqual(flags, tracks.map(\.enabled), "The fixture must preserve both track order and enabled state")
        return url
    }

    private func peak(_ url: URL, boost: Bool = false) async throws -> Float {
        let decoder = MediaDecoder(boostQuietAudio: boost)
        _ = try await decoder.open(url)
        let result = try await decoder.next()
        let chunk = try XCTUnwrap(result)
        XCTAssertEqual(chunk.duration, 1, accuracy: 0.002)
        await decoder.cancel()
        return try XCTUnwrap(chunk.samples.map(abs).max())
    }

    func testSecondTrackIsSelectedForBothPassesOfQuietAudioBoost() async throws {
        let url = try await movie([(false, 0), (true, 0.04)])
        let plain = try await peak(url)
        let boosted = try await peak(url, boost: true)
        XCTAssertEqual(plain, 0.04, accuracy: 0.001)
        XCTAssertEqual(boosted, 0.5, accuracy: 0.02)
    }

    func testSilentDefaultIsNotReplacedOrMixedWithAnAlternate() async throws {
        let url = try await movie([(true, 0), (false, 0.35)])
        let level = try await peak(url)
        XCTAssertEqual(level, 0)
    }

    func testOnlyDecodableTrackCanBeReadWithoutAnEnabledFlag() async throws {
        let url = try await movie([(false, 0.2)])
        let level = try await peak(url)
        XCTAssertEqual(level, 0.2, accuracy: 0.001)
    }

    func testAmbiguousTracksRequireAnExplicitChoice() async throws {
        let decoder = MediaDecoder()
        let previous = try await movie([(true, 0.1)])
        for enabled in [true, false] {
            let url = try await movie([(enabled, 0.1), (enabled, 0.2)])
            _ = try await decoder.open(previous)
            do {
                _ = try await decoder.open(url)
                XCTFail("The order of two equally eligible tracks must not decide which one gets transcribed")
            } catch let error as AppError {
                XCTAssertEqual(error.message.key, "Multiple audio tracks. Export the track you want as a separate file.")
            }
            let stale = try await decoder.next()
            XCTAssertNil(stale, "A failed selection must not expose audio from the previous file")
        }
    }
}
