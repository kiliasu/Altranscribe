import XCTest
@testable import Altranscribe
import AltranscribeCore

/// The real model on this Mac's GPU, through the app's file queue. Opt in with
/// ALTRANSCRIBE_TEST_COHERE_ROOT, a data folder that holds (or receives, 2.6 GB) the model, and
/// ALTRANSCRIBE_TEST_COHERE_AUDIO, files separated by colons. ALTRANSCRIBE_TEST_COHERE_LANGUAGE sets the
/// spoken language, and ALTRANSCRIBE_TEST_COHERE_OUTPUT a JSON file for the lines and their times.
@MainActor final class CohereQueueTests: XCTestCase {
    func testRealModelTranscribesFilesThroughTheQueue() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let root = environment["ALTRANSCRIBE_TEST_COHERE_ROOT"], let audio = environment["ALTRANSCRIBE_TEST_COHERE_AUDIO"] else {
            throw XCTSkip("Set ALTRANSCRIBE_TEST_COHERE_ROOT and ALTRANSCRIBE_TEST_COHERE_AUDIO for the real-model test.")
        }
        let paths = AppPaths(root: URL(fileURLWithPath: root))
        try paths.prepare()
        _ = try await CohereModel.pinned.download(to: paths.models)
        let app = AppModel(paths: paths)
        app.settings = AppSettings()
        app.settings.speechProvider = .cohere
        app.settings.sourceLanguage = environment["ALTRANSCRIBE_TEST_COHERE_LANGUAGE"] ?? "auto"
        XCTAssertTrue(app.canStart(live: false))
        let files = audio.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        let started = Date()
        app.addFiles(files); app.startQueue()
        while app.busy, Date().timeIntervalSince(started) < 1800 { try await Task.sleep(for: .milliseconds(50)) }
        guard !app.busy else { app.cancel(); return XCTFail("File transcription timed out") }
        XCTAssertNil(app.error)
        XCTAssertEqual(app.queue.map(\.status), files.map { _ in .completed })
        var lines: [String: [[String: Any]]] = [:]
        for item in app.queue {
            let record = try XCTUnwrap(app.store.load().records.first { $0.id == item.recordID })
            XCTAssertEqual(record.speechModel, CohereModel.id); XCTAssertEqual(record.status, .completed)
            XCTAssertFalse(record.segments.isEmpty)
            XCTAssertTrue(record.segments.allSatisfy { $0.start >= 0 && $0.end >= $0.start && $0.end <= record.duration + 0.1 })
            XCTAssertEqual(record.segments.map(\.start), record.segments.map(\.start).sorted())
            print("COHERE \(item.url.lastPathComponent): \(String(format: "%.1f", record.duration)) s, \(record.segments.count) lines, \(record.segments.count(where: \.estimated)) estimated")
            print(TranscriptExport.render(record, as: .subtitles))
            lines[item.url.lastPathComponent] = record.segments.map { ["start": $0.start, "end": $0.end, "text": $0.text, "estimated": $0.estimated] }
        }
        // ALTRANSCRIBE_TEST_COHERE_OUTPUT names a file that receives every line with its times, for a closer look.
        if let output = environment["ALTRANSCRIBE_TEST_COHERE_OUTPUT"] {
            try JSONSerialization.data(withJSONObject: lines, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: output))
        }
        print("COHERE queue finished in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
    }
}
