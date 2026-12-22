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
        let gaps = OfflineGaps(folder: url)
        try await gaps.append(AudioChunk(samples: [Float](repeating: 0.1, count: 800), start: 3))
        await gaps.close()
        try await gaps.append(AudioChunk(samples: Array(repeating: 0.1, count: 16_000), start: 12))
        try await gaps.append(AudioChunk(samples: Array(repeating: 0.2, count: 8_000), start: 13))
        // The app ends here, before the connection came back: the stretch that closed is found, and so is the one still
        // open, to where its audio ends.
        let found = OfflineGaps.recorded(in: url).gaps
        #expect(found.map(\.start) == [3, 12])
        #expect(abs((found.last?.end ?? 0) - 13.5) < 0.001)
        let again = OfflineGaps(folder: url)
        let open = try #require(await again.gaps.last)
        #expect(await again.sampleCount(of: open) == 24_000)
        let second = try await again.samples(of: open, from: 16_000, count: 16_000)
        #expect(second.count == 8_000)
        #expect(second.first == 0.2)
        // Once transcribed, nothing of them is left.
        for gap in await again.gaps { await again.remove(gap) }
        #expect(await again.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func onlyLostConnectionsAreRetried() {
        #expect(AppError("This Mac went offline. The received text was retained.").isNetworkFailure)
        #expect(AppError("The cloud speech connection was lost. The received text was retained.").isNetworkFailure)
        #expect(!AppError("The service did not accept the API key. Check it in Settings.").isNetworkFailure)
        #expect(!AppError("HTTP %@. Rate limit or quota exceeded.", "429").isNetworkFailure)
        // Turned down for good only by its key, model or vocabulary: a request rejected otherwise, mid-session, is
        // tried again on a new connection.
        #expect(AppError("The service did not accept the API key. Check it in Settings.").refusesSession)
        #expect(!AppError("The cloud speech service rejected the request. Check the model, language and credentials.").refusesSession)
    }
}
