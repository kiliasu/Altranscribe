import Foundation
import Testing
@testable import Altranscribe
import AltranscribeCore

/// The audio a session hears without a connection is kept, read back whole, and survives a relaunch.
struct OfflineGapsTests {
    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    @Test func aStretchIsKeptAndReadBack() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let gaps = OfflineGaps(folder: url)
        try await gaps.append(AudioChunk(samples: [Float](repeating: 0.25, count: 1_600), start: 12))
        try await gaps.append(AudioChunk(samples: [Float](repeating: -0.5, count: 1_600), start: 12.1))
        let gap = try #require(await gaps.close())
        #expect(gap.start == 12)
        #expect(abs(gap.end - 12.2) < 0.0001)
        let samples = try await gaps.samples(of: gap, from: 0, count: 300 * 16_000)
        #expect(samples.count == 3_200)
        #expect(samples.first == 0.25 && samples.last == -0.5)
    }

    @Test func whatIsLeftIsFoundAgainAfterARelaunch() async throws {
        let url = folder()
        defer { try? FileManager.default.removeItem(at: url) }
        let first = OfflineGaps(folder: url)
        try await first.append(AudioChunk(samples: [Float](repeating: 0.1, count: 800), start: 3))
        await first.close()
        let again = OfflineGaps(folder: url)
        #expect(await again.gaps.count == 1)
        let gap = try #require(await again.gaps.first)
        await again.remove(gap)
        #expect(await again.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aStretchStillOpenWhenTheAppEndedIsFoundAgain() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gaps = OfflineGaps(folder: folder)
        try await gaps.append(AudioChunk(samples: Array(repeating: 0.1, count: 16_000), start: 12))
        try await gaps.append(AudioChunk(samples: Array(repeating: 0.2, count: 8_000), start: 13))
        // The app ends here, before the connection came back.
        let found = OfflineGaps.recorded(in: folder).gaps
        #expect(found.count == 1)
        #expect(found.first?.start == 12)
        #expect(abs((found.first?.end ?? 0) - 13.5) < 0.001)
        let again = OfflineGaps(folder: folder)
        let gap = try #require(await again.gaps.first)
        #expect(await again.sampleCount(of: gap) == 24_000)
        let second = try await again.samples(of: gap, from: 16_000, count: 16_000)
        #expect(second.count == 8_000)
        #expect(second.first == 0.2)
    }

    @Test func onlyLostConnectionsAreRetried() {
        #expect(AppError("This Mac went offline. The received text was retained.").isNetworkFailure)
        #expect(AppError("The cloud speech connection was lost. The received text was retained.").isNetworkFailure)
        #expect(!AppError("The service did not accept the API key. Check it in Settings.").isNetworkFailure)
        #expect(!AppError("HTTP %@. Rate limit or quota exceeded.", "429").isNetworkFailure)
    }
}
