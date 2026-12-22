import Foundation
import Testing
@testable import Altranscribe
import AltranscribeCore

/// A live session's words reach its transcript the way the Mac app writes them.
struct LiveTranscriptTests {
    private func emptyRecord() -> TranscriptRecord {
        TranscriptRecord(title: "Test", source: .microphone, language: "en", speechModel: "test")
    }

    @Test func aGrowingLineIsReplacedThenSettles() {
        var transcript = LiveTranscript(direct: nil)
        var record = emptyRecord()
        var line = TranscriptSegment(start: 0, end: 0.5, text: "Good")
        #expect(transcript.apply([], partial: line, to: &record, provider: .appleSpeech) == .soon)
        line.text = "Good morning"; line.end = 1
        #expect(transcript.apply([], partial: line, to: &record, provider: .appleSpeech) == .soon)
        #expect(record.segments.map(\.text) == ["Good morning"])
        line.text = "Good morning, everyone."; line.end = 1.7
        #expect(transcript.apply([line], partial: nil, to: &record, provider: .appleSpeech) == .now)
        #expect(record.segments.map(\.text) == ["Good morning, everyone."])
        // The same words again save nothing.
        #expect(transcript.apply([line], partial: nil, to: &record, provider: .appleSpeech) == .none)
        // A growing line that empties goes.
        var next = TranscriptSegment(start: 2, end: 2.5, text: "Uh")
        _ = transcript.apply([], partial: next, to: &record, provider: .appleSpeech)
        next.text = " "
        _ = transcript.apply([], partial: next, to: &record, provider: .appleSpeech)
        #expect(record.segments.map(\.text) == ["Good morning, everyone."])
    }

    @Test func linesStayInTimeOrder() {
        var transcript = LiveTranscript(direct: nil)
        var record = emptyRecord()
        let later = TranscriptSegment(start: 10, end: 12, text: "Second sentence.")
        let earlier = TranscriptSegment(start: 2, end: 4, text: "First sentence.")
        _ = transcript.apply([later], partial: nil, to: &record, provider: .appleSpeech)
        _ = transcript.apply([earlier], partial: nil, to: &record, provider: .appleSpeech)
        #expect(record.segments.map(\.start) == [2, 10])
    }

    /// OpenAI's timed windows: every window but the newest keeps its translation as it comes, and a lost connection
    /// keeps what was shown; a window still without its translation is heard again from the audio.
    @Test func timedWindowsKeepTheirTranslationsThroughADisconnect() {
        var transcript = LiveTranscript(direct: "gemini-4-live-translate")
        var record = emptyRecord()
        var first = TranscriptSegment(start: 0, end: 5, text: "Good morning, everyone.", estimated: true)
        first.translation = "大家早上好。"
        _ = transcript.apply([], partial: first, directLine: .timedWindow, to: &record, provider: .compatible)
        var second = TranscriptSegment(start: 5, end: 10, text: "Today we look at", estimated: true)
        second.translation = "今天我们来看"
        _ = transcript.apply([], partial: second, directLine: .timedWindow, to: &record, provider: .compatible)
        #expect(record.committedSnapshot.segments.first?.translation == "大家早上好。")
        let third = TranscriptSegment(start: 10, end: 15, text: "solar panels", estimated: true)
        _ = transcript.apply([], partial: third, directLine: .timedWindow, to: &record, provider: .compatible)
        transcript.breakOff(in: &record)
        #expect(record.committedSnapshot.segments.map(\.translation) == ["大家早上好。", "今天我们来看"])
    }
    /// Unbroken speech whose translations trail behind it, cut off: a sentence whose translation never came can still
    /// get one, and those whose translation stands beside them aren't sent again.
    @Test func aLostConnectionLeavesTheUnansweredLinesToBeTranslated() {
        func line(_ start: Double, _ text: String, _ translation: String? = nil) -> TranscriptSegment {
            var line = TranscriptSegment(start: start, end: start + 3, text: text, estimated: true)
            line.translation = translation
            line.translationNeedsReview = true
            return line
        }
        var transcript = LiveTranscript(direct: "gemini-4-live-translate")
        var record = emptyRecord()
        record.targetLanguage = "zh"
        var earlier = line(0, "Hello.", "你好。")
        earlier.translationNeedsReview = nil
        record.segments = [earlier, line(3, "One."), line(4, "", "一。"), line(6, "Two."), line(8, "", "二。"), line(9, "Three."), line(12, "Four.")]
        transcript.breakOff(in: &record)
        #expect(record.segments.filter(\.lacksTranslation).map(\.text) == ["Three.", "Four."])
        #expect(record.segments.count == 7)
        // A sentence begun after the last translation lacks one already, and hides none before it.
        var begun = line(12, "Four.")
        begun.translationNeedsReview = nil
        record.segments = [earlier, line(3, "One."), line(4, "", "一。"), line(6, "Two."), line(9, "Three."), begun]
        transcript.breakOff(in: &record)
        #expect(record.segments.filter(\.lacksTranslation).map(\.text) == ["Two.", "Three.", "Four."])
        // Every sentence has one: nothing is left to translate.
        record.segments = [earlier, line(3, "One."), line(6, "Two."), line(4, "", "一。"), line(8, "", "二。")]
        transcript.breakOff(in: &record)
        #expect(record.segments.filter(\.lacksTranslation).isEmpty)
    }
}
