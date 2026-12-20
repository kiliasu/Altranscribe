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
        let samples = try await gaps.samples(of: gap)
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

    @Test func onlyLostConnectionsAreRetried() {
        #expect(AppError("This Mac went offline. The received text was retained.").isNetworkFailure)
        #expect(AppError("The cloud speech connection was lost. The received text was retained.").isNetworkFailure)
        #expect(!AppError("The service did not accept the API key. Check it in Settings.").isNetworkFailure)
        #expect(!AppError("HTTP %@. Rate limit or quota exceeded.", "429").isNetworkFailure)
    }
}
