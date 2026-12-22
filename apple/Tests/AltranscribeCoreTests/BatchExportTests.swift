import XCTest
@testable import AltranscribeCore

final class BatchExportTests: XCTestCase {
    private func record(_ title: String, _ text: String) -> TranscriptRecord {
        var record = TranscriptRecord(title: title, source: .file, language: "en", speechModel: "test")
        var line = TranscriptSegment(start: 0, end: 2, text: text); line.translation = "译文"
        record.segments = [line]
        return record
    }
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    func testBatchPreservesExistingFilesAndKeepsNamesContentsAndProgressInOrder() throws {
        let folder = try folder()
        let existing = folder.appendingPathComponent("Lecture.vtt")
        let lecture = record("Lecture", "Already here")
        try TranscriptExport.write(lecture, as: .webVTT, to: existing)
        let original = try Data(contentsOf: existing)

        // Cross a render batch with repeated titles. Names must still follow selection order.
        let titles = Array(repeating: "Lecture", count: 33) + ["lecture", "..A/B:\nC", "  ", String(repeating: "课程", count: 80)]
        let records = titles.enumerated().map { record($0.element, "Part \($0.offset).") }
        var progress: [Int] = []
        let result = TranscriptExport.write(records, as: .webVTT, into: folder) { progress.append($0) }
        XCTAssertFalse(result.stopped)
        XCTAssertTrue(result.failed.isEmpty)
        XCTAssertEqual(progress, Array(1...records.count))
        XCTAssertEqual(try Data(contentsOf: existing), original)
        let names = result.files.map(\.lastPathComponent)
        XCTAssertEqual(Set(names.map { $0.lowercased() }).count, records.count)
        XCTAssertEqual(Array(names.prefix(33)), (2...34).map { "Lecture \($0).vtt" })
        XCTAssertTrue(names.contains("A-B- C.vtt"))
        XCTAssertTrue(names.contains(L("Transcript") + ".vtt"))
        XCTAssertTrue(try XCTUnwrap(names.last).hasPrefix("课程课程"))
        for (file, record) in zip(result.files, records) {
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), TranscriptExport.render(record, as: .webVTT))
        }
    }

    func testCancellationLeavesOnlyTheWrittenFiles() async throws {
        let folder = try folder()
        let records = (1...4).map { record("Part \($0)", "Text \($0)") }
        let stopped = Task {
            TranscriptExport.write(records, as: .markdown, into: folder) { done in
                if done == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let result = await stopped.value
        XCTAssertTrue(result.stopped)
        XCTAssertEqual(result.files.map(\.lastPathComponent), ["Part 1.md", "Part 2.md"])
        XCTAssertTrue(result.failed.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["Part 1.md", "Part 2.md"])
    }

    func testAFolderThatCannotBeWrittenIsReportedForEveryTranscript() throws {
        let folder = try folder()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        let result = TranscriptExport.write([record("One", "1"), record("Two", "2")], as: .markdown, into: folder)
        XCTAssertTrue(result.files.isEmpty)
        XCTAssertEqual(result.failed, ["One", "Two"]); XCTAssertNotNil(result.reason)
    }
}
