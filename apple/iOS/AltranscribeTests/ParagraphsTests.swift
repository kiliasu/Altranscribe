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

    @Test func aPauseStartsANewParagraph() {
        let paragraphs = Paragraphs.make([segment(0, 1.7, "Good morning, everyone."),
                                          segment(2.0, 7.6, "Today we look at solar panels."),
                                          segment(9.8, 15, "Each panel has many cells.")], translated: false)
        #expect(paragraphs.map(\.original) == ["Good morning, everyone. Today we look at solar panels.", "Each panel has many cells."])
        #expect(paragraphs.map(\.start) == [0, 9.8])
    }

    @Test func aLongRunIsCutAfterAFewSentences() {
        let sentences = (0..<7).map { segment(Double($0), Double($0) + 0.9, "Sentence \($0).") }
        #expect(Paragraphs.make(sentences, translated: false).count == 2)
        #expect(Paragraphs.make(sentences, translated: true).count == 3)
    }

    @Test func chineseJoinsWithoutSpaces() {
        let paragraphs = Paragraphs.make([segment(0, 1, "Hello.", "大家好。"), segment(1.2, 2, "Welcome.", "欢迎。")], translated: true)
        #expect(paragraphs.first?.translation == "大家好。欢迎。")
        #expect(paragraphs.first?.original == "Hello. Welcome.")
    }

    @Test func koreanJoinsWithSpaces() {
        let paragraphs = Paragraphs.make([segment(0, 1, "Hello.", "안녕하세요."), segment(1.2, 2, "Welcome.", "환영합니다.")], translated: true)
        #expect(paragraphs.first?.translation == "안녕하세요. 환영합니다.")
        #expect(Paragraphs.join("こんにちは。", "ようこそ。") == "こんにちは。ようこそ。")
    }

    @Test func theNewestUntranslatedLineWaits() {
        let paragraphs = Paragraphs.make([segment(0, 1, "Hello.", "大家好。"), segment(1.2, 2, "Welcome.")], translated: true)
        #expect(paragraphs.last?.awaitingTranslation == true)
    }

    @Test func gapsSitWhereTheyWereHeard() {
        let paragraphs = Paragraphs.make([segment(0, 1, "Before."), segment(30, 31, "After.")], translated: false)
        let blocks = Paragraphs.blocks(paragraphs, gaps: [AppModel.GapState(start: 10, end: 20)])
        #expect(blocks.map(\.start) == [0, 10, 30])
    }
}
