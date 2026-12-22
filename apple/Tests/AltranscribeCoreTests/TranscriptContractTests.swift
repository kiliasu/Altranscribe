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
            // A session's lines were heard at their times, split however the service sent them.
            XCTAssertFalse(result.contains("≈"), format.rawValue)
        }
        // A file's sentences share a passage's time by length: their times are marked as guesses.
        var file = record
        file.source = .file
        for format in ExportFormat.allCases {
            XCTAssertEqual(TranscriptExport.render(file, as: format).contains("≈"), format != .subtitles && format != .webVTT,
                           format.rawValue)
        }
        // The iPhone app's copy of an imported file is named after the transcript's ID, which no export shows.
        file.sourcePath = file.id.uuidString + ".m4a"
        for format in ExportFormat.allCases {
            XCTAssertFalse(TranscriptExport.render(file, as: format).contains(file.id.uuidString), format.rawValue)
        }
    }

    func testAnAppThatDoesNotShowReviewMarksExportsWithoutThem() {
        var record = TranscriptRecord(title: "Live", source: .microphone, language: "en", speechModel: "fixture")
        var unsure = TranscriptSegment(start: 0, end: 4, text: "Open the door.", estimated: true)
        unsure.translation = "开门。"
        unsure.translationNeedsReview = true
        var reply = TranscriptSegment(start: 5, end: 7, text: "", estimated: true)
        reply.translation = "关灯。"
        reply.translationNeedsReview = true
        record.segments = [unsure, reply]
        for format in ExportFormat.allCases {
            let marked = TranscriptExport.render(record, as: format, language: .english, marksReview: true)
            let plain = TranscriptExport.render(record, as: format, language: .english, marksReview: false)
            XCTAssertTrue(marked.contains("[Check alignment] Open the door.") && marked.contains("[Unpaired translation] 关灯。"), format.rawValue)
            XCTAssertFalse(plain.contains("Check alignment") || plain.contains("Unpaired translation"), format.rawValue)
            XCTAssertTrue(plain.contains("Open the door.") && plain.contains("开门。") && plain.contains("关灯。"), format.rawValue)
        }
    }
    func testSpeechInTheTargetLanguageAlreadyIsShownAndExportedOnce() {
        func line(_ text: String, _ translation: String?) -> TranscriptSegment {
            var line = TranscriptSegment(start: 0, end: 2, text: text)
            line.translation = translation
            return line
        }
        for (text, translation, once) in [("明天下午3点开会。", "明天下午3点开会。", "明天下午3点开会。"),
                                          // Written as the target language is, whatever the marks and the script.
                                          ("你好,今天我們來討論一下項目的進度。", "你好，今天我们来讨论一下项目的进度。", "你好，今天我们来讨论一下项目的进度。"),
                                          ("Thank you", "Thank you.", "Thank you."),
                                          ("No.", "No.", "No."),
                                          // The rest of the translation is still on its way.
                                          ("明天下午3点开会。", "明天下午3", "明天下午3点开会。"),
                                          ("今天我們講一講水。", "今天", "今天我們講一講水。"),
                                          ("Good morning, everyone.", "Good morning,", "Good morning, everyone.")] {
            XCTAssertTrue(line(text, translation).repeatsItself, text)
            XCTAssertEqual(line(text, translation).shown.text, once)
            XCTAssertNil(line(text, translation).shown.translation)
        }
        for (text, translation) in [("Good morning.", "早上好。"), ("开会。", "会议。"), ("Good morning.", nil), ("", "早上好。"), ("今日は会議です。", "今天有会议。"),
                                    // Words that look alike in two languages, and a name at the beginning.
                                    ("Perfect.", "Perfecto."), ("Perfecto.", "Perfect."), ("No.", "Non."), ("Non.", "No."), ("Problem?", "Problema?"),
                                    ("Was?", "Was that?"), ("Maria kommt morgen.", "Maria"), ("東京に行きます。", "东京"), ("日本", "日本人很多"), ("3", "3个")] {
            XCTAssertFalse(line(text, translation).repeatsItself, text)
            XCTAssertEqual(line(text, translation).shown.text, text)
            XCTAssertEqual(line(text, translation).shown.translation, translation)
        }
        // Said twice, it is there twice.
        var record = TranscriptRecord(title: "Live", source: .microphone, language: "auto", speechModel: "fixture")
        record.segments = [line("谢谢。", "谢谢。"), line("谢谢。", "谢谢。"), line("Good morning.", "早上好。")]
        record.segments[1].start = 3; record.segments[1].end = 5; record.segments[2].start = 6; record.segments[2].end = 8
        for format in ExportFormat.allCases {
            let text = TranscriptExport.render(record, as: format, language: .english)
            XCTAssertEqual(text.components(separatedBy: "谢谢。").count - 1, 2, format.rawValue)
            XCTAssertTrue(text.contains("Good morning.") && text.contains("早上好。"), format.rawValue)
        }
    }
}
