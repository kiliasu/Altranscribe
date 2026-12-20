import XCTest
@testable import AltranscribeCore

final class CohereTests: XCTestCase {
    private func tone(_ seconds: Double) -> [Float] { Array(repeating: 0.2, count: Int(seconds * 16_000)) }

    func testPassageSplitReplaysOnlyTheRequestedTailAndPreservesEverySample() throws {
        var audio = tone(70)
        for index in 32 * 16_000 ..< 32 * 16_000 + 4_800 { audio[index] = 0.001 }
        var splitter = QuietSplitter(), pieces: [QuietSplitter.Piece] = []
        let overlap = 6 * 16_000
        func drain() {
            while let piece = splitter.next() {
                if pieces.isEmpty {
                    splitter.giveBack(AudioChunk(samples: Array(piece.audio.samples.suffix(overlap)),
                                                 start: piece.audio.start + piece.audio.duration - 6))
                }
                pieces.append(piece)
            }
        }
        for start in stride(from: 0, to: audio.count, by: 20 * 16_000) {
            splitter.append(AudioChunk(samples: Array(audio[start ..< min(audio.count, start + 20 * 16_000)]), start: Double(start) / 16_000))
            drain()
        }
        pieces += splitter.flush()
        XCTAssertTrue(splitter.flush().isEmpty)
        let first = try XCTUnwrap(pieces.first?.audio)
        XCTAssertEqual(first.duration, 32.1, accuracy: 0.2, "Cut in the breath")
        XCTAssertGreaterThan(pieces.count, 2)
        XCTAssertTrue(pieces.allSatisfy { $0.audio.duration <= 35 })
        XCTAssertEqual(pieces.map(\.continues), pieces.indices.map { $0 < pieces.count - 1 }, "Only the end of the file is final")
        let next = try XCTUnwrap(pieces.dropFirst().first?.audio)
        XCTAssertEqual(next.start, first.duration - 6, accuracy: 0.0001)
        XCTAssertEqual(Array(first.samples.suffix(overlap)), Array(next.samples.prefix(overlap)))
        XCTAssertEqual(Array(first.samples.dropLast(overlap)) + pieces.dropFirst().flatMap(\.audio.samples), audio)
    }

    func testAShortFileIsOnePassageAndAGapInTheMediaStartsAnother() {
        var splitter = QuietSplitter()
        splitter.append(AudioChunk(samples: tone(3), start: 0))
        XCTAssertNil(splitter.next())
        splitter.append(AudioChunk(samples: tone(2), start: 10))
        let closed = splitter.next()
        XCTAssertEqual(closed?.audio.start, 0); XCTAssertEqual(closed?.audio.duration ?? 0, 3, accuracy: 0.001)
        XCTAssertEqual(closed?.continues, false, "Nothing continues a passage across a jump in the media")
        XCTAssertNil(splitter.next())
        let rest = splitter.flush()
        XCTAssertEqual(rest.map(\.audio.start), [10]); XCTAssertEqual(rest[0].audio.duration, 2, accuracy: 0.001)
        XCTAssertEqual(rest.map(\.continues), [false])
    }

    func testOnlyTheLastSentenceOfAContinuingPassageWaits() {
        let piece = AudioChunk(samples: tone(32), start: 100)
        func line(_ start: Double, _ end: Double, estimated: Bool = false) -> TranscriptSegment {
            TranscriptSegment(start: start, end: end, text: "Line", estimated: estimated)
        }
        let carried = SentenceCarry.split([line(100.5, 110), line(114, 131.8)], of: piece)
        XCTAssertEqual(carried?.kept.map(\.start), [100.5])
        XCTAssertEqual(carried?.from ?? 0, 113.8, accuracy: 0.001, "A little before the sentence's first word")
        XCTAssertEqual(SentenceCarry.split([line(100.5, 113.9), line(114, 131.8)], of: piece)?.from ?? 0, 113.9, accuracy: 0.001,
                       "Never back into the sentence before it")
        XCTAssertNil(SentenceCarry.split([line(100.5, 131.8)], of: piece), "The only sentence is not heard again")
        XCTAssertNil(SentenceCarry.split([line(100.5, 105), line(106, 131.8)], of: piece), "Nor a sentence longer than 20 seconds")
        XCTAssertNil(SentenceCarry.split([line(100.5, 110), line(114, 131.8, estimated: true)], of: piece), "Nor one without word times")
    }

    func testMissingWordTimesAreEstimatedWithoutChangingTheText() {
        // Chinese words come without the punctuation, and a character that could not be decoded is skipped.
        let chinese = [("今天", 0.5, 1.0), ("\u{FFFD}", 1.0, 1.1), ("开会", 1.1, 1.8), ("明天", 2.5, 3.0), ("休息", 3.0, 3.6)]
            .map { TimedText.Word(text: $0.0, start: $0.1, end: $0.2) }
        let text = "今天我们开会。明天休息。"
        let timed = TimedText.lines(of: text, words: chinese, range: 0...5)
        XCTAssertEqual(timed.map(\.text), ["今天我们开会。", "明天休息。"])
        XCTAssertEqual(timed.map(\.start), [0.5, 2.5])
        XCTAssertEqual(timed.map(\.end), [1.8, 3.6])
        XCTAssertFalse(timed.contains(where: \.estimated))
        let estimated = TimedText.lines(of: text, words: [], range: 0...5)
        XCTAssertEqual(estimated.map(\.text), timed.map(\.text))
        XCTAssertTrue(estimated.allSatisfy(\.estimated))
        XCTAssertEqual(estimated.first?.start, 0)
        XCTAssertEqual(estimated.last?.end, 5)
        XCTAssertTrue(TimedText.lines(of: " . ", words: [], range: 0...1).isEmpty)
    }

    func testMeasuredSilenceShortensAStretchedWordWithoutSplittingADecimal() {
        let audio = AudioChunk(samples: tone(2) + Array(repeating: 0.0001, count: 39 * 1_600) + tone(1.1), start: 10)
        let loudness = Loudness(audio)
        XCTAssertEqual(loudness.end(of: (10.2, 12.4), lastWordStart: 11.5), 12.4, "A short pause is not trimmed")
        XCTAssertEqual(loudness.end(of: (10.2, 17.0), lastWordStart: 15.95), 17.0, "A last word spoken after the pause keeps its line")
        let words = [("Only", 10.5, 11.0), ("3.5", 11.0, 11.4), ("dollars.", 11.5, 16.05), ("Next", 15.95, 16.5)]
            .map { TimedText.Word(text: $0.0, start: $0.1, end: $0.2) }
        let lines = TimedText.lines(of: "Only 3.5 dollars. Next", words: words, range: 10...16.9, loudness: loudness)
        XCTAssertEqual(lines.map(\.text), ["Only 3.5 dollars.", "Next"])
        XCTAssertEqual(lines.first?.end ?? 0, 12.12, accuracy: 0.02)
    }

    func testSettingsDescribeAFileEngineWithItsOwnLanguages() throws {
        var settings = AppSettings(); settings.speechProvider = .cohere
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)), settings)
        XCTAssertTrue(settings.speechProvider.isLocal); XCTAssertFalse(settings.speechProvider.supportsLive)
        XCTAssertFalse(settings.usesCloudLive); XCTAssertFalse(settings.usesBatchLiveAudio)
        XCTAssertFalse(settings.supportsVocabulary)
        XCTAssertTrue(settings.offersLanguageChoice(live: false)); XCTAssertFalse(settings.offersLanguageChoice(live: true))
        XCTAssertEqual(AppSettings.speechModelDisplayName(CohereModel.id), "Cohere Transcribe 2.0")
        XCTAssertEqual(Set(settings.languageChoices.map(\.0)), CohereModel.languages.union(["auto"]))
        XCTAssertTrue(settings.languageChoices.allSatisfy { !$0.1.isEmpty })
        settings.spokenLanguage = "nl"
        XCTAssertEqual(settings.recognitionLanguage, "nl")
        settings.speechProvider = .gemini
        XCTAssertEqual(settings.geminiLanguage, "auto")
        XCTAssertFalse(AppSettings.languages.contains { $0.0 == "nl" })
        settings.speechProvider = .cohere
        XCTAssertEqual(settings.recognitionLanguage, "nl")
        settings.sourceLanguage = "ru"
        XCTAssertEqual(settings.recognitionLanguage, "auto", "A language the model does not know is left to its own detection")
        XCTAssertFalse(settings.languageChoices.contains { $0.0 == "ru" })
        settings.speechProvider = .whisper
        XCTAssertEqual(settings.spokenLanguage, "ru", "The choice is kept for the engines that know it")
    }

    func testDownloadFailuresSayWhatToDo() {
        func message(_ error: Error) -> String { PinnedModel.failure(error, name: "Cohere Transcribe 2.0").message.rendered(language: .english) }
        XCTAssertEqual(message(URLError(.notConnectedToInternet)),
                       "Check your network and download Cohere Transcribe 2.0 again.")
        XCTAssertEqual(message(URLError(.timedOut)), message(URLError(.networkConnectionLost)))
        XCTAssertEqual(message(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)),
                       "Free up space to download Cohere Transcribe 2.0.")
        XCTAssertEqual(message(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))), message(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)))
        XCTAssertEqual(message(URLError(.badServerResponse)), "Try downloading Cohere Transcribe 2.0 again.")
        XCTAssertEqual(PinnedModel.failure(URLError(.notConnectedToInternet), name: "Cohere Transcribe 2.0").message.rendered(language: .simplifiedChinese),
                       "请检查网络后重新下载 Cohere Transcribe 2.0。")
    }

    func testAnIncompleteModelIsNotLoaded() async {
        do {
            try await NativeCohere().load(directory: FileManager.default.temporaryDirectory, language: "en")
            XCTFail("Nothing is installed there")
        } catch { XCTAssertEqual((error as? AppError)?.message.key, "Download Cohere Transcribe in Settings first.") }
    }
}
