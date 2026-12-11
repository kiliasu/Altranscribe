import XCTest
@testable import AltranscribeCore

final class CohereTests: XCTestCase {
    private func tone(_ seconds: Double) -> [Float] { Array(repeating: 0.2, count: Int(seconds * 16_000)) }

    func testPassagesAreCutAtTheQuietestMomentAndLoseNoAudio() throws {
        // 70 seconds of sound with a breath at 32 s, delivered in the decoder's 20-second chunks.
        var audio = tone(70)
        for index in 32 * 16_000 ..< 32 * 16_000 + 4_800 { audio[index] = 0.001 }
        var splitter = QuietSplitter(), pieces: [AudioChunk] = []
        for start in stride(from: 0, to: audio.count, by: 20 * 16_000) {
            pieces += splitter.append(AudioChunk(samples: Array(audio[start ..< min(audio.count, start + 20 * 16_000)]), start: Double(start) / 16_000))
        }
        XCTAssertFalse(pieces.isEmpty, "Text arrives while a long file is still being read")
        pieces += splitter.flush()
        XCTAssertTrue(splitter.flush().isEmpty)
        XCTAssertEqual(pieces[0].duration, 32.1, accuracy: 0.2, "The first cut falls in the breath")
        XCTAssertTrue(pieces.allSatisfy { $0.duration <= 35 })
        XCTAssertEqual(pieces.flatMap(\.samples), audio)
        for (piece, next) in zip(pieces, pieces.dropFirst()) {
            XCTAssertEqual(piece.start + piece.duration, next.start, accuracy: 0.0001)
        }
    }

    func testAShortFileIsOnePassageAndAGapInTheMediaStartsAnother() {
        var splitter = QuietSplitter()
        XCTAssertTrue(splitter.append(AudioChunk(samples: tone(3), start: 0)).isEmpty)
        let closed = splitter.append(AudioChunk(samples: tone(2), start: 10))
        XCTAssertEqual(closed.map(\.start), [0]); XCTAssertEqual(closed[0].duration, 3, accuracy: 0.001)
        let rest = splitter.flush()
        XCTAssertEqual(rest.map(\.start), [10]); XCTAssertEqual(rest[0].duration, 2, accuracy: 0.001)
    }

    func testSentencesTakeTheTimesOfTheirWords() {
        let words = [("It", 10.2, 10.4), ("costs", 10.4, 10.9), ("3.5", 11.0, 11.6), ("dollars.", 11.6, 12.0), ("Really?", 13.5, 14.1)]
            .map { TimedText.Word(text: $0.0, start: $0.1, end: $0.2) }
        let lines = TimedText.lines(of: "It costs 3.5 dollars. Really?", words: words, range: 10...20)
        XCTAssertEqual(lines.map(\.text), ["It costs 3.5 dollars.", "Really?"])
        XCTAssertEqual(lines.map(\.start), [10.2, 13.5]); XCTAssertEqual(lines.map(\.end), [12.0, 14.1])
        XCTAssertFalse(lines.contains { $0.estimated })

        // Chinese words come without the punctuation, and a character that could not be decoded is skipped.
        let chinese = [("今天", 0.5, 1.0), ("\u{FFFD}", 1.0, 1.1), ("开会", 1.1, 1.8), ("明天", 2.5, 3.0), ("休息", 3.0, 3.6)]
            .map { TimedText.Word(text: $0.0, start: $0.1, end: $0.2) }
        let second = TimedText.lines(of: "今天我们开会。明天休息。", words: chinese, range: 0...5)
        XCTAssertEqual(second.map(\.text), ["今天我们开会。", "明天休息。"])
        XCTAssertEqual(second.map(\.start), [0.5, 2.5]); XCTAssertEqual(second.map(\.end), [1.8, 3.6])
    }

    func testTextWithoutTimesIsSharedOutAndMarkedAsEstimated() {
        let lines = TimedText.lines(of: "First sentence here. Second sentence here.", words: [], range: 100...110)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.allSatisfy(\.estimated))
        XCTAssertEqual(lines[0].start, 100); XCTAssertEqual(lines[1].end, 110)
        XCTAssertLessThanOrEqual(lines[0].end, lines[1].start)
        XCTAssertTrue(TimedText.lines(of: " . ", words: [], range: 0...1).isEmpty, "Punctuation alone is not a line")
        XCTAssertTrue(TimedText.lines(of: "", words: [], range: 0...1).isEmpty)
    }

    func testSettingsDescribeAFileEngineWithItsOwnLanguages() throws {
        var settings = AppSettings(); settings.speechProvider = .cohere
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)), settings)
        XCTAssertTrue(settings.speechProvider.isLocal); XCTAssertFalse(settings.speechProvider.supportsLive)
        XCTAssertFalse(settings.usesCloudLive); XCTAssertFalse(settings.usesBatchLiveAudio)
        XCTAssertFalse(settings.supportsVocabulary)
        XCTAssertTrue(settings.offersLanguageChoice(live: false)); XCTAssertFalse(settings.offersLanguageChoice(live: true))
        XCTAssertEqual(settings.speechSummary(live: false), "Cohere Transcribe 2.0")
        XCTAssertEqual(AppSettings.speechModelDisplayName(CohereModel.id), "Cohere Transcribe 2.0")
        settings.sourceLanguage = "zh"
        XCTAssertEqual(settings.recognitionLanguage, "zh")
        settings.sourceLanguage = "ru"
        XCTAssertEqual(settings.recognitionLanguage, "auto", "A language the model does not know is left to its own detection")
        XCTAssertFalse(settings.languageChoices.contains { $0.0 == "ru" })
        settings.speechProvider = .whisper
        XCTAssertEqual(settings.spokenLanguage, "ru", "The choice is kept for the engines that know it")
    }

    func testAnIncompleteModelIsNotLoaded() async {
        do {
            try await NativeCohere().load(directory: FileManager.default.temporaryDirectory, language: "en")
            XCTFail("Nothing is installed there")
        } catch { XCTAssertEqual((error as? AppError)?.message.key, "Download Cohere Transcribe in Settings first.") }
    }
}
