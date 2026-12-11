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

    func testEveryFormatWritesWhatASingleExportWrites() throws {
        let folder = try folder()
        let records = [record("Lecture", "One"), record("Meeting", "Two")]
        for format in ExportFormat.allCases {
            let result = TranscriptExport.write(records, as: format, into: folder, language: .english)
            XCTAssertEqual(result.files.map(\.lastPathComponent), ["Lecture.\(format.rawValue)", "Meeting.\(format.rawValue)"])
            XCTAssertTrue(result.failed.isEmpty); XCTAssertNil(result.reason)
            for (record, file) in zip(records, result.files) {
                XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), TranscriptExport.render(record, as: format, language: .english))
                let single = folder.appendingPathComponent("single")
                try TranscriptExport.write(record, as: format, to: single, language: .english)
                XCTAssertEqual(try Data(contentsOf: single), try Data(contentsOf: file))
            }
        }
    }

    func testSharedTitlesAreNumberedAndFilesAlreadyThereAreKept() throws {
        let folder = try folder()
        let existing = folder.appendingPathComponent("Lecture.txt")
        try Data("mine".utf8).write(to: existing)
        let result = TranscriptExport.write([record("Lecture", "First"), record("lecture", "Second"), record("A/B: C", "Third")],
                                                as: .text, into: folder)
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "mine")
        XCTAssertEqual(result.files.count, 3); XCTAssertEqual(Set(result.files.map { $0.lastPathComponent.lowercased() }).count, 3)
        XCTAssertEqual(result.files[0].lastPathComponent, "Lecture 2.txt")
        XCTAssertEqual(result.files[2].lastPathComponent, "A-B- C.txt")
        for (file, text) in zip(result.files, ["First", "Second", "Third"]) {
            XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains(text))
        }
    }

    /// Transcripts are rendered in batches on several cores; their files are still named in their order.
    func testManyTranscriptsWithOneTitleAreNumberedInOrder() throws {
        let folder = try folder()
        let records = (1...70).map { record("Seminar", "Part \($0).") }
        let result = TranscriptExport.write(records, as: .webVTT, into: folder)
        XCTAssertEqual(result.files.map(\.lastPathComponent), ["Seminar.vtt"] + (2...70).map { "Seminar \($0).vtt" })
        for (index, file) in result.files.enumerated() {
            XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("Part \(index + 1)."), file.lastPathComponent)
        }
    }

    func testProgressIsReportedAndAStopKeepsWhatWasWritten() async throws {
        let folder = try folder()
        let records = (1...4).map { record("Part \($0)", "Text \($0)") }
        var reported: [Int] = []
        let all = TranscriptExport.write(records, as: .text, into: folder) { reported.append($0) }
        XCTAssertEqual(reported, [1, 2, 3, 4]); XCTAssertFalse(all.stopped)
        // A cancelled task stops between two transcripts.
        let stopped = Task {
            TranscriptExport.write(records, as: .markdown, into: folder) { done in
                if done == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let result = await stopped.value
        XCTAssertTrue(result.stopped)
        XCTAssertEqual(result.files.map(\.lastPathComponent), ["Part 1.md", "Part 2.md"])
        XCTAssertTrue(result.failed.isEmpty)
    }

    func testTitlesBecomeUsableFileNames() {
        XCTAssertEqual(TranscriptExport.filename(for: "10/12: Notes"), "10-12- Notes")
        XCTAssertEqual(TranscriptExport.filename(for: "..hidden"), "hidden")
        XCTAssertEqual(TranscriptExport.filename(for: "two\nlines"), "two lines")
        XCTAssertEqual(TranscriptExport.filename(for: "  "), L("Transcript"))
        let long = TranscriptExport.filename(for: String(repeating: "课程", count: 200))
        XCTAssertLessThanOrEqual(long.utf8.count, 230); XCTAssertTrue(long.hasPrefix("课程课程"))
    }

    func testAFolderThatCannotBeWrittenIsReportedForEveryTranscript() throws {
        let folder = try folder()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        let result = TranscriptExport.write([record("One", "1"), record("Two", "2")], as: .markdown, into: folder)
        XCTAssertTrue(result.files.isEmpty)
        XCTAssertEqual(result.failed, ["One", "Two"]); XCTAssertNotNil(result.reason)
    }
}
