import XCTest
@testable import AltranscribeCore

final class SubtitleTimingTests: XCTestCase {
    private func record(_ segments: [TranscriptSegment]) -> TranscriptRecord {
        var record = TranscriptRecord(title: "Lecture", source: .file, language: "en", speechModel: "test")
        record.segments = segments
        return record
    }

    func testTenMinutePassageKeepsSentencePairsAndYieldsToTheNextTimedLine() {
        let sentences = (1...120).map { "Line \($0) covers the highlights of today's session." }
        let translations = (1...120).map { "第\($0)句概述了今天讨论的内容。" }
        var passage = TranscriptSegment(start: 0, end: 605, text: sentences.joined(separator: " "), estimated: true)
        passage.translation = translations.joined()
        let exact = TranscriptSegment(start: 600, end: 615, text: String(repeating: "A precise line. ", count: 8))
        let input = record([passage, exact])
        let cues = TranscriptExport.cues(input)
        XCTAssertEqual(cues.count, 121)
        XCTAssertEqual(cues.first?.start, 0)
        for (index, cue) in cues.prefix(120).enumerated() {
            XCTAssertEqual(cue.lines, [sentences[index], translations[index]])
            XCTAssertTrue((4...6).contains(cue.end - cue.start))
        }
        for (previous, next) in zip(cues, cues.dropFirst()) { XCTAssertEqual(previous.end, next.start) }
        XCTAssertEqual(cues.last?.start, 600)
        XCTAssertEqual(cues.last?.end, 615)
        XCTAssertEqual(cues.last?.lines, [exact.text.trimmingCharacters(in: .whitespaces)])

        let srt = TranscriptExport.render(input, as: .subtitles)
        let vtt = TranscriptExport.render(input, as: .webVTT)
        XCTAssertEqual(srt.components(separatedBy: " --> ").count - 1, 121)
        XCTAssertEqual(vtt, "WEBVTT\n\n" + srt.replacingOccurrences(of: ",", with: "."))
        XCTAssertTrue(TranscriptExport.render(input, as: .text).contains(passage.text))
    }

    func testLiveMergedTranslationKeepsItsSourceRange() {
        var input = TranscriptRecord(title: "Orders", source: .system, language: "zh", speechModel: GeminiSpeechModels.liveTranslation[0])
        let source = "请把101号的红苹果送到东门。请把102号的白茶送到南站。"
        let translation = "For orders 101 and 102, take red apples to the east gate and white tea to the south station!"
        var passage = TranscriptSegment(start: 0, end: 8, text: source, estimated: true)
        passage.translation = translation
        input.segments = [passage]
        let cues = TranscriptExport.cues(input)
        XCTAssertEqual(cues.map(\.lines), [[source, translation]])
        XCTAssertEqual(cues.first?.start, 0)
        XCTAssertEqual(cues.last?.end, 8)
    }

    func testUnpunctuatedSpeechAndDifferentSentenceCountsKeepBothTails() {
        let original = String(repeating: "这是一段包含图标👩‍💻且没有标点的中文", count: 48)
        let translation = Array(repeating: "An entire clause with multiple words. This one is also included!", count: 24)
            .joined(separator: " ")
        var passage = TranscriptSegment(start: -0.1, end: 180, text: original, estimated: true)
        passage.translation = translation
        let cues = TranscriptExport.cues(record([passage]))
        XCTAssertGreaterThan(cues.count, 20)
        XCTAssertEqual(cues.first?.start, 0)
        XCTAssertEqual(cues.last?.end, 180)
        XCTAssertTrue(cues.allSatisfy { $0.end > $0.start && $0.lines.count == 2 })
        XCTAssertEqual(cues.compactMap { $0.lines.first }.joined(), original)
        XCTAssertEqual(cues.compactMap { $0.lines.last }.joined(separator: " "), translation)

        passage.translation = "Yes."
        let short = TranscriptExport.cues(record([passage]))
        XCTAssertEqual(short.compactMap { $0.lines.first }.joined(), original)
        XCTAssertEqual(short.flatMap { $0.lines.dropFirst() }, ["Yes."])
    }

    func testLongerSentenceTakesMoreTimeAndTheLastCueKeepsTheOriginalEnd() throws {
        let passage = TranscriptSegment(start: 3.5, end: 11.5,
            text: "A short introduction. And now here are the details that participants asked for.", estimated: true)
        let cues = TranscriptExport.cues(record([passage]))
        XCTAssertEqual(cues.count, 2)
        let first = try XCTUnwrap(cues.first), last = try XCTUnwrap(cues.last)
        XCTAssertEqual(first.start, 3.5)
        XCTAssertEqual(first.lines, ["A short introduction."])
        XCTAssertLessThan(first.end - first.start, last.end - last.start)
        XCTAssertEqual(first.end, last.start)
        XCTAssertEqual(last.end, 11.5)
    }

    func testWordBoundariesAndGraphemesSurviveWhenSpeechHasNoPeriods() {
        let phrase = "wir besprechen die besonderen Herausforderungen verschiedener Kommunikationsinfrastrukturen"
        let words = Array(repeating: phrase, count: 30).joined(separator: " ")
        let passage = TranscriptSegment(start: 2, end: 482, text: words, estimated: true)
        let cues = TranscriptExport.cues(record([passage]))
        XCTAssertGreaterThan(cues.count, 30)
        XCTAssertEqual(cues.flatMap(\.lines).joined(separator: " "), words)
        XCTAssertTrue(cues.allSatisfy { $0.lines.count == 1 && $0.lines[0].count <= 80 })
    }

    func testUnconfirmedTranslationCannotChangeTheExportOrItsCueBoundaries() {
        var line = TranscriptSegment(start: 1, end: 5, text: "A short reply.", estimated: true)
        let confirmed = record([line])
        line.translation = String(repeating: "An unfinished translation. ", count: 10)
        line.translationIsProvisional = true
        line.recoveredTranslation = "An earlier draft"
        let draft = record([line])
        for format in ExportFormat.allCases {
            XCTAssertEqual(TranscriptExport.render(draft, as: format), TranscriptExport.render(confirmed, as: format))
        }
    }
}
