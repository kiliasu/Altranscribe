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
        var transcript = LiveTranscript(direct: false)
        var record = emptyRecord()
        var line = TranscriptSegment(start: 0, end: 0.5, text: "Good")
        #expect(transcript.apply([], partial: line, to: &record, provider: .appleSpeech) == .soon)
        line.text = "Good morning"; line.end = 1
        #expect(transcript.apply([], partial: line, to: &record, provider: .appleSpeech) == .soon)
        #expect(record.segments.map(\.text) == ["Good morning"])
        line.text = "Good morning, everyone."; line.end = 1.7
        #expect(transcript.apply([line], partial: nil, to: &record, provider: .appleSpeech) == .now)
        #expect(record.segments.map(\.text) == ["Good morning, everyone."])
    }

    @Test func aLineThatEmptiesIsRemoved() {
        var transcript = LiveTranscript(direct: false)
        var record = emptyRecord()
        var line = TranscriptSegment(start: 0, end: 0.5, text: "Uh")
        _ = transcript.apply([], partial: line, to: &record, provider: .appleSpeech)
        line.text = " "
        _ = transcript.apply([], partial: line, to: &record, provider: .appleSpeech)
        #expect(record.segments.isEmpty)
    }

    @Test func linesStayInTimeOrder() {
        var transcript = LiveTranscript(direct: false)
        var record = emptyRecord()
        let later = TranscriptSegment(start: 10, end: 12, text: "Second sentence.")
        let earlier = TranscriptSegment(start: 2, end: 4, text: "First sentence.")
        _ = transcript.apply([later], partial: nil, to: &record, provider: .appleSpeech)
        _ = transcript.apply([earlier], partial: nil, to: &record, provider: .appleSpeech)
        #expect(record.segments.map(\.start) == [2, 10])
    }

    @Test func nothingNewSavesNothing() {
        var transcript = LiveTranscript(direct: false)
        var record = emptyRecord()
        let line = TranscriptSegment(start: 0, end: 2, text: "Hello there.")
        _ = transcript.apply([line], partial: nil, to: &record, provider: .appleSpeech)
        #expect(transcript.apply([line], partial: nil, to: &record, provider: .appleSpeech) == .none)
    }
}
