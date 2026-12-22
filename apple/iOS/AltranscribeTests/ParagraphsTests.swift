import Foundation
import Testing
@testable import Altranscribe
import AltranscribeCore

/// Sentences become paragraphs the way a reader takes them in.
struct ParagraphsTests {
    private func segment(_ start: Double, _ end: Double, _ text: String, _ translation: String? = nil) -> TranscriptSegment {
        var segment = TranscriptSegment(start: start, end: end, text: text)
        segment.translation = translation
        return segment
    }

    @Test func aPauseOrALongRunStartsANewParagraph() {
        let paragraphs = Paragraphs.make([segment(0, 1.7, "Good morning, everyone."),
                                          segment(2.0, 7.6, "Today we look at solar panels."),
                                          segment(9.8, 15, "Each panel has many cells.")], translated: false)
        #expect(paragraphs.map(\.original) == ["Good morning, everyone. Today we look at solar panels.", "Each panel has many cells."])
        #expect(paragraphs.map(\.start) == [0, 9.8])
        // Without a pause, a run is cut after a few sentences: fewer with a translation under each.
        let sentences = (0..<7).map { segment(Double($0), Double($0) + 0.9, "Sentence \($0).") }
        #expect(Paragraphs.make(sentences, translated: false).count == 2)
        #expect(Paragraphs.make(sentences, translated: true).count == 3)
    }

    @Test func sentencesJoinAsTheirLanguageWritesThem() {
        let chinese = Paragraphs.make([segment(0, 1, "Hello.", "大家好。"), segment(1.2, 2, "Welcome.", "欢迎。")], translated: true)
        #expect(chinese.first?.translation == "大家好。欢迎。")
        #expect(chinese.first?.original == "Hello. Welcome.")
        let korean = Paragraphs.make([segment(0, 1, "Hello.", "안녕하세요."), segment(1.2, 2, "Welcome.", "환영합니다.")], translated: true)
        #expect(korean.first?.translation == "안녕하세요. 환영합니다.")
        #expect(Paragraphs.join("こんにちは。", "ようこそ。") == "こんにちは。ようこそ。")
    }

    @Test func theNewestUntranslatedLineWaits() {
        let paragraphs = Paragraphs.make([segment(0, 1, "Hello.", "大家好。"), segment(1.2, 2, "Welcome.")], translated: true)
        #expect(paragraphs.last?.awaitingTranslation == true)
    }

    @Test func aTranslationWithoutItsWordsGoesOnWithTheParagraph() {
        // Unbroken speech whose translation comes a sentence behind, in lines of its own.
        let lines = [segment(0, 3, "One."), segment(3, 6, "Two."), segment(3, 7, "", "一。"), segment(6, 9, "Three."),
                     segment(7, 10, "", "二。"), segment(10, 13, "", "三。"), segment(15, 17, "Four."), segment(17, 21, "", "四。")]
        let paragraphs = Paragraphs.make(lines, translated: true)
        #expect(paragraphs.map(\.original) == ["One. Two. Three.", "Four."])
        #expect(paragraphs.map(\.translation) == ["一。二。三。", "四。"])
        #expect(paragraphs.map(\.start) == [0, 15])
        // With nothing before it, it is a paragraph.
        #expect(Paragraphs.make([segment(0, 2, "", "零。")], translated: true).map(\.translation) == ["零。"])
    }

    @Test func whatIsSaidInTheTargetLanguageAlreadyStandsOnceByItself() {
        let lines = [segment(0, 1, "Hello.", "大家好。"), segment(1.2, 2, "今天開會。", "今天开会。"), segment(2.2, 3, "明天休息。", "明天休息。"),
                     segment(3.2, 4, "Goodbye.", "再见。")]
        let paragraphs = Paragraphs.make(lines, translated: true)
        #expect(paragraphs.map(\.original) == ["Hello.", "今天开会。明天休息。", "Goodbye."])
        #expect(paragraphs.map(\.translation) == ["大家好。", nil, "再见。"])
        #expect(paragraphs.filter(\.awaitingTranslation).isEmpty)
        // The same when the service gave the words and their repetition apart.
        #expect(Paragraphs.make([segment(0, 1, "谢谢。"), segment(1, 2, "", "谢谢。")], translated: true).map(\.translation) == [nil])
        // Really said twice, it is there twice.
        #expect(Paragraphs.make([segment(0, 1, "谢谢。", "谢谢。"), segment(1.5, 2.5, "谢谢。", "谢谢。")], translated: true).map(\.original) == ["谢谢。谢谢。"])
    }

    @Test func gapsSitWhereTheyWereHeard() {
        let paragraphs = Paragraphs.make([segment(0, 1, "Before."), segment(30, 31, "After.")], translated: false)
        let blocks = Paragraphs.blocks(paragraphs, gaps: [AppModel.GapState(start: 10, end: 20)])
        #expect(blocks.map(\.start) == [0, 10, 30])
    }
}

/// Paragraphs carried on from the last ones made are the ones made afresh.
struct ParagraphCacheTests {
    @Test func growingAWordAtATimeMakesWhatMakingAfreshDoes() {
        let cache = Paragraphs.Cache()
        var segments: [TranscriptSegment] = []
        var time = 0.0
        for index in 0..<120 {
            if index % 3 == 0 || segments.isEmpty {
                // A new line, now and then after a pause.
                time += index % 7 == 0 ? 3 : 0.4
                segments.append(TranscriptSegment(start: time, end: time + 1, text: "Word"))
            } else {
                segments[segments.count - 1].text += " more"
                segments[segments.count - 1].end += 0.3
            }
            time = segments[segments.count - 1].end
            if index % 5 == 0 { segments[max(0, segments.count - 2)].translation = "译文 \(index)" }
            if index % 9 == 4 {
                // A translation without its words, which may be matched to them later.
                var reply = TranscriptSegment(start: time, end: time, text: index % 18 == 4 ? "" : " ")
                reply.translation = "回答 \(index)"
                segments.append(reply)
            }
            if index % 27 == 20, let reply = segments.lastIndex(where: { $0.text.isEmpty }) { segments.remove(at: reply) }
            if index == 60 { segments.remove(at: 10) }
            #expect(cache.paragraphs(segments, translated: true) == Paragraphs.make(segments, translated: true))
        }
        #expect(cache.paragraphs(segments, translated: false) == Paragraphs.make(segments, translated: false))
        #expect(cache.paragraphs([], translated: false).isEmpty)
    }
}
