import XCTest
@testable import AltranscribeCore

final class CohereTests: XCTestCase {
    private func tone(_ seconds: Double) -> [Float] { Array(repeating: 0.2, count: Int(seconds * 16_000)) }

    /// Feeds audio in the decoder's 20-second chunks and collects every passage, giving back what `giveBack` says.
    private func passages(_ audio: [Float], giveBack: (QuietSplitter.Piece) -> Double? = { _ in nil }) -> [QuietSplitter.Piece] {
        var splitter = QuietSplitter(), pieces: [QuietSplitter.Piece] = []
        func drain() {
            while let piece = splitter.next() {
                pieces.append(piece)
                if let seconds = giveBack(piece) {
                    let count = Int(seconds * 16_000)
                    splitter.giveBack(AudioChunk(samples: Array(piece.audio.samples.suffix(count)),
                                                 start: piece.audio.start + piece.audio.duration - seconds))
                }
            }
        }
        for start in stride(from: 0, to: audio.count, by: 20 * 16_000) {
            splitter.append(AudioChunk(samples: Array(audio[start ..< min(audio.count, start + 20 * 16_000)]), start: Double(start) / 16_000))
            drain()
        }
        pieces += splitter.flush()
        XCTAssertTrue(splitter.flush().isEmpty)
        return pieces
    }

    func testPassagesAreCutAtTheQuietestMomentAndLoseNoAudio() throws {
        // 70 seconds of sound with a breath at 32 s, delivered in the decoder's 20-second chunks.
        var audio = tone(70)
        for index in 32 * 16_000 ..< 32 * 16_000 + 4_800 { audio[index] = 0.001 }
        let pieces = passages(audio)
        XCTAssertGreaterThan(pieces.count, 2, "Text arrives while a long file is still being read")
        XCTAssertEqual(pieces[0].audio.duration, 32.1, accuracy: 0.2, "The first cut falls in the breath")
        XCTAssertTrue(pieces.allSatisfy { $0.audio.duration <= 35 })
        XCTAssertEqual(pieces.map(\.continues), pieces.indices.map { $0 < pieces.count - 1 }, "Only the end of the file is final")
        XCTAssertEqual(pieces.flatMap(\.audio.samples), audio)
        for (piece, next) in zip(pieces, pieces.dropFirst()) {
            XCTAssertEqual(piece.audio.start + piece.audio.duration, next.audio.start, accuracy: 0.0001)
        }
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

    func testAudioGivenBackIsHeardAgainAtTheStartOfTheNextPassage() {
        var audio = tone(100)
        for index in 32 * 16_000 ..< 32 * 16_000 + 4_800 { audio[index] = 0.001 }
        var given: [(start: Double, seconds: Double)] = []
        let pieces = passages(audio) { piece in
            guard piece.continues else { return nil }
            given.append((piece.audio.start + piece.audio.duration - 6, 6)); return 6
        }
        XCTAssertGreaterThan(given.count, 1)
        for ((start, _), next) in zip(given, pieces.dropFirst()) {
            XCTAssertEqual(next.audio.start, start, accuracy: 0.0001, "The next passage begins with the audio given back")
        }
        // Without the parts heard twice, the passages are the file.
        var heard: [Float] = []
        for (index, piece) in pieces.enumerated() {
            heard += index < given.count ? piece.audio.samples.dropLast(6 * 16_000) : piece.audio.samples
        }
        XCTAssertEqual(heard, audio)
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
        XCTAssertNil(SentenceCarry.split([], of: piece))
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

    func testALineThatRunsIntoSilenceEndsAtItsLastSound() {
        // Speech until 2 s, four seconds of silence, then the next sentence's first sound from 5.9 s.
        let audio = AudioChunk(samples: tone(2) + Array(repeating: 0.0001, count: 39 * 1_600) + tone(1.1), start: 10)
        let loudness = Loudness(audio)
        XCTAssertEqual(loudness.end(of: (10.2, 16.05), lastWordStart: 11.5), 12.12, accuracy: 0.02,
                       "The aligner stretched the last word over the silence and into the next sentence's first sound")
        XCTAssertEqual(loudness.end(of: (10.2, 11.9), lastWordStart: 11.5), 11.9, "A line that ends in speech keeps its end")
        XCTAssertEqual(loudness.end(of: (10.2, 12.4), lastWordStart: 11.5), 12.4, "A short pause is not trimmed")
        XCTAssertEqual(loudness.end(of: (10.2, 17.0), lastWordStart: 15.95), 17.0, "A last word spoken after the pause keeps its line")
        // Under steady sound there is no telling speech from the rest.
        XCTAssertEqual(Loudness(AudioChunk(samples: tone(8), start: 0)).end(of: (0, 7), lastWordStart: 1), 7)

        let words = [("Short", 10.5, 11.0), ("one.", 11.5, 16.05), ("Next", 15.95, 16.5)].map { TimedText.Word(text: $0.0, start: $0.1, end: $0.2) }
        let lines = TimedText.lines(of: "Short one. Next", words: words, range: 10...16.9, loudness: loudness)
        XCTAssertEqual(lines.map(\.text), ["Short one.", "Next"])
        XCTAssertEqual(lines[0].end, 12.12, accuracy: 0.02)
        XCTAssertEqual(TimedText.lines(of: "Short one. Next", words: words, range: 10...16.9)[0].end, 16.05, "Without loudness, as aligned")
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

    func testDownloadFailuresSayWhatToDo() {
        func message(_ error: Error) -> String { PinnedModel.failure(error, name: "Cohere Transcribe 2.0").message.rendered(language: .english) }
        XCTAssertEqual(message(URLError(.notConnectedToInternet)),
                       "Cohere Transcribe 2.0 could not be downloaded. Check the network connection and try again.")
        XCTAssertEqual(message(URLError(.timedOut)), message(URLError(.networkConnectionLost)))
        XCTAssertEqual(message(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)),
                       "There is not enough free space to download Cohere Transcribe 2.0.")
        XCTAssertEqual(message(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))), message(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)))
        XCTAssertEqual(message(URLError(.badServerResponse)), "Cohere Transcribe 2.0 model download failed. Please try again.")
        XCTAssertEqual(PinnedModel.failure(URLError(.notConnectedToInternet), name: "Cohere Transcribe 2.0").message.rendered(language: .simplifiedChinese),
                       "无法下载 Cohere Transcribe 2.0，请检查网络连接后重试。")
    }

    func testAnIncompleteModelIsNotLoaded() async {
        do {
            try await NativeCohere().load(directory: FileManager.default.temporaryDirectory, language: "en")
            XCTFail("Nothing is installed there")
        } catch { XCTAssertEqual((error as? AppError)?.message.key, "Download Cohere Transcribe in Settings first.") }
    }
}
