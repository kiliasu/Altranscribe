#if DEBUG
import XCTest
@testable import Altranscribe
@testable import AltranscribeCore

/// Explicit developer tool. Neither the source trace nor the replay output
/// belongs in the repository. No key, capture device or WebSocket is opened.
@MainActor final class GeminiReplayTests: XCTestCase {
    private struct Frame: Decodable {
        let seq, elapsedUs, audioMs: Int
        let connection, originMs, audioAgeUs: Int?
        let draining, resumed, awaitingOutput: Bool?
        let payloadBase64: Data?

        func bytes(from line: Data) throws -> Data {
            if let payloadBase64 { return payloadBase64 }
            // Portable, sanitized fixtures keep an object in place of the
            // original bytes, including empty placeholders for ignored frames.
            let fields = try JSONSerialization.jsonObject(with: line) as? [String: Any]
            let payload = try XCTUnwrap(fields?["payload"] as? [String: Any])
            return try JSONSerialization.data(withJSONObject: payload)
        }
    }

    func testReplayGeminiServerTrace() async throws {
        guard let value = getenv("ALTRANSCRIBE_GEMINI_REPLAY"), let path = String(validatingCString: value) else {
            throw XCTSkip("Provide a private Gemini server JSONL file for offline replay.")
        }
        guard path.hasPrefix("/"), path.hasSuffix(".jsonl") else { return XCTFail("Expected an absolute JSONL path.") }
        let file = URL(fileURLWithPath: path)
        let properties = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true else {
            return XCTFail("A regular trace file is required.")
        }
        let folder = try XCTUnwrap(GeminiServerTrace.privateFolder(containing: file))
        let root = folder.appendingPathComponent("replay-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        func openStore() -> AppModel {
            AppModel(paths: AppPaths(root: root), serviceKeys: ServiceKeys(read: { _ in "" }, contains: { _ in false }))
        }

        let model = openStore()
        var settings = AppSettings()
        settings.speechProvider = .gemini
        settings.cloudDirectTranslation = true
        settings.translate = true
        settings.summarize = false
        var record = TranscriptRecord(title: "Replay", source: .system, language: "auto", speechModel: settings.liveSpeechModel)
        record.preservesTranslationRanges = true
        record.targetLanguage = "und" // The server trace deliberately excludes outbound setup.
        model.records = [record]
        try model.store.save(record)
        func save(_ updates: [CloudSpeechUpdate]) async throws {
            for update in updates {
                try await model.saveSpeechUpdate(update, recordID: record.id, configuration: settings, textKey: "")
            }
        }

        let epoch = ContinuousClock.now
        var states: [Int: CloudSpeechState] = [:], count = 0, timestamp = 0
        let decoder = JSONDecoder()
        for try await line in file.lines {
            let data = Data(line.utf8)
            let frame = try decoder.decode(Frame.self, from: data)
            guard frame.seq == count + 1, frame.elapsedUs >= timestamp, frame.audioMs >= 0,
                  (frame.connection ?? 1) > 0, (0...frame.audioMs).contains(frame.originMs ?? 0),
                  (frame.audioAgeUs ?? 0) >= 0 else {
                return XCTFail("Invalid frame order or time at message \(count + 1)")
            }
            count += 1
            timestamp = frame.elapsedUs
            let id = frame.connection ?? 1
            var state = states.removeValue(forKey: id) ?? CloudSpeechState(provider: .gemini, direct: true)
            let now = epoch.advanced(by: .microseconds(timestamp))
            let end = Double(frame.audioMs) / 1000
            guard end >= state.end else { return XCTFail("Audio moved backwards in connection \(id)") }
            if let origin = frame.originMs { state.windowStart = Double(origin) / 1000 }
            if let age = frame.audioAgeUs {
                state.lastAudio = now.advanced(by: .microseconds(-age))
            } else if state.end != end || state.first == nil {
                state.lastAudio = now
            }
            state.first = state.windowStart
            state.end = end
            state.finishing = frame.draining ?? (state.lastAudio.duration(to: now) >= .milliseconds(100))
            state.directProgress.resumedSinceText = frame.resumed ?? false
            state.awaitingOutput = frame.awaitingOutput ?? false
            let changes = try state.receivePacket(frame.bytes(from: data), now: now)
            try await save(changes)
            states[id] = state
        }
        for id in states.keys.sorted() { try await save(states[id]!.settleDirectOutput()) }
        if states.values.contains(where: { $0.failure != nil }) {
            model.records[0].status = .interrupted
            model.records[0].retainInterruptedDirectOutput()
            try model.store.save(model.records[0])
        } else {
            try await model.finishRecord(record.id, configuration: settings, textKey: "")
        }

        let reopened = openStore()
        let saved = try XCTUnwrap(reopened.records.first)
        XCTAssertFalse(saved.segments.isEmpty)
        XCTAssertTrue(saved.segments == model.records.first?.segments, "Saved rows changed on reopen")
        let result = await reopened.export([record.id], format: .subtitles, into: root)
        let srt = try XCTUnwrap(result.files.first)
        // Compare the actual file with the reopened record, keeping private
        // transcript contents out of failure diagnostics. Long, untranslated
        // rows can legitimately span several subtitle cues.
        let text = try String(contentsOf: srt, encoding: .utf8)
        let blocks = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n\n")
        let expected = saved.segments.map { $0.text + ($0.translation ?? "") }.joined()
        let actual = blocks.map { $0.components(separatedBy: "\n").dropFirst(2).joined() }.joined()
        XCTAssertFalse(actual.isEmpty)
        XCTAssertTrue(actual.filter { !$0.isWhitespace } == expected.filter { !$0.isWhitespace },
                      "SRT content or bilingual order changed during export")
        if blocks.count == saved.segments.count, saved.segments.allSatisfy({ $0.end > $0.start }),
           zip(saved.segments, saved.segments.dropFirst()).allSatisfy({ $0.end <= $1.start }) {
            for (block, row) in zip(blocks, saved.segments) {
                let time = "\(TranscriptExport.cueTime(row.start)) --> \(TranscriptExport.cueTime(row.end))"
                XCTAssertTrue(block.components(separatedBy: "\n").dropFirst().first == time, "Review subtitle timing")
            }
        }
        try checkReference(beside: file, rows: saved.segments, blocks: blocks)
        print("Gemini replay: \(count) messages, \(saved.segments.count) rows. Output: \(root.lastPathComponent)")
    }

    /// Only use explicit, human-checked cue boundaries. Arbitrary streams
    /// can merge, omit or split phrases, even with identical sentence counts.
    private func checkReference(beside file: URL, rows: [TranscriptSegment], blocks: [String]) throws {
        let reference = file.deletingPathExtension().appendingPathExtension("expected.tsv")
        guard FileManager.default.fileExists(atPath: reference.path) else { return }
        let properties = try reference.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true else {
            return XCTFail("A regular reference file is required.")
        }
        let cues = try String(contentsOf: reference, encoding: .utf8).split(whereSeparator: \.isNewline)
        guard rows.count == cues.count, blocks.count == cues.count else {
            return XCTFail("Expected \(cues.count) reference spans, found \(rows.count) saved rows and \(blocks.count) cues")
        }
        func containsTerms(_ terms: Substring, in value: String) -> Bool {
            var rest = value.lowercased()[...]
            for term in terms.lowercased().split(separator: "|", omittingEmptySubsequences: false) {
                guard !term.isEmpty, let match = rest.range(of: term) else { return false }
                rest = rest[match.upperBound...]
            }
            return true
        }
        var start = 0
        for i in cues.indices {
            let fields = cues[i].split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 3, let end = Int(fields[0]), end > start else {
                return XCTFail("Invalid reference at cue \(i + 1)")
            }
            let row = rows[i]
            let lines = blocks[i].components(separatedBy: "\n")
            let time = "\(TranscriptExport.cueTime(row.start)) --> \(TranscriptExport.cueTime(row.end))"
            guard Int((row.start * 1000).rounded()) == start, Int((row.end * 1000).rounded()) == end,
                  containsTerms(fields[1], in: row.text), containsTerms(fields[2], in: row.translation ?? ""),
                  lines.count == 4, lines[1] == time,
                  containsTerms(fields[1], in: lines[2]), containsTerms(fields[2], in: lines[3]) else {
                return XCTFail("Review source, translation or timing at cue \(i + 1)")
            }
            start = end
        }
        print("Verified \(cues.count) reference spans in the reopened record and SRT.")
    }
}
#endif
