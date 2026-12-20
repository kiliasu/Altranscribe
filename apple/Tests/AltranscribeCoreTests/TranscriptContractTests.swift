import XCTest
@testable import AltranscribeCore

final class TranscriptContractTests: XCTestCase {
    func testAllExportsKeepConfirmedTextAndIgnoreDraftsEvenWhenTimingIsEstimated() {
        var record = TranscriptRecord(title: "Draft", source: .system, language: "en", speechModel: "fixture")
        let source = TranscriptSegment(start: 0, end: 4, text: "New source.", estimated: true)
        var confirmed = TranscriptSegment(start: 65, end: 69, text: "Another.", estimated: true)
        confirmed.translation = "已翻译"
        record.segments = [source, confirmed]
        var draft = record
        draft.segments[0].translation = String(repeating: "Not final. ", count: 20)
        draft.segments[0].translationSource = "Old source."
        draft.segments[0].translationIsProvisional = true
        draft.segments[0].recoveredTranslation = "Recovery only"
        let saved = draft.committedSnapshot
        XCTAssertEqual(saved.committedSnapshot, saved)
        XCTAssertNil(saved.segments[0].translation)
        XCTAssertNil(saved.segments[0].translationSource)
        XCTAssertEqual(saved.segments[0].recoveredTranslation, "Recovery only")
        for format in ExportFormat.allCases {
            let result = TranscriptExport.render(draft, as: format)
            XCTAssertEqual(result, TranscriptExport.render(record, as: format), format.rawValue)
            XCTAssertTrue(result.contains("New source.") && result.contains("已翻译"))
            XCTAssertTrue(result.contains("01:05"))
            XCTAssertEqual(result.contains("≈"), format != .subtitles && format != .webVTT)
        }
    }
}
