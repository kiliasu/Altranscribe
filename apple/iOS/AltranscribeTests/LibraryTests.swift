import AVFoundation
import Foundation
import Testing
@testable import Altranscribe
import AltranscribeCore

/// How the library groups and names transcripts.
struct LibraryTests {
    private let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 15))!

    private func record(_ title: String, daysAgo: Int, text: String = "") -> TranscriptRecord {
        var record = TranscriptRecord(title: title, source: .microphone, language: "en", speechModel: "gemini-transcribe-live-1")
        record.createdAt = Calendar.current.date(byAdding: .day, value: -daysAgo, to: now)!
        record.status = .completed
        if !text.isEmpty { record.segments = [TranscriptSegment(start: 0, end: 2, text: text)] }
        return record
    }

    @Test func newestFirstGroupedByDayThenMonthThenYear() {
        // Whatever order they come in, by the day each was added; a file's own recording date is in its Info.
        let records = [record("c", daysAgo: 3), record("a", daysAgo: 0), record("f", daysAgo: 400), record("b", daysAgo: 1),
                       record("e", daysAgo: 60), record("d", daysAgo: 20)]
        let sections = LibrarySection.make(records, active: nil, now: now)
        #expect(sections.map(\.id) == ["today", "yesterday", "week", "month", "m10", "y2025"])
        #expect(sections.flatMap(\.rows).map(\.title) == ["a", "b", "c", "d", "e", "f"])
    }

    @Test func theRunningSessionIsNotARowUntilItIsSaved() {
        let records = [record("new", daysAgo: 0), record("old", daysAgo: 0)]
        let sections = LibrarySection.make(records, active: records[0].id, now: now)
        #expect(sections.flatMap(\.rows).map(\.title) == ["old"])
    }

    @Test func filesOnTheirWayAreInProgressInThePickedOrder() {
        let records = [record("second", daysAgo: 0), record("first", daysAgo: 0), record("done", daysAgo: 1)]
        let sections = LibrarySection.make(records, active: nil, files: [records[1].id, records[0].id], now: now)
        #expect(sections.map(\.id) == ["inProgress", "yesterday"])
        #expect(sections.first?.rows.map(\.title) == ["first", "second"])
    }

    @Test func searchFindsTitlesAndWordsAndShowsTheLineThatHasThem() async throws {
        let lecture = record("Lecture", daysAgo: 1, text: "Each panel is made of many small cells and every cell holds silicon.")
        let records = [record("Weekly sync", daysAgo: 0), lecture, record("Other", daysAgo: 2)]
        let index = SearchIndex()
        func titles(_ query: String) async -> [String]? {
            await index.sections(records, query: query, active: nil, files: [])?.flatMap(\.rows).map(\.title)
        }
        #expect(await titles("weekly") == ["Weekly sync"])
        #expect(await titles("SILICON") == ["Lecture"])
        #expect(await titles("nothing") == [])
        // Found by its words, a row shows the line that has them; found by its title, none.
        let row = try #require(await index.sections(records, query: "silicon", active: nil, files: [])?.first?.rows.first)
        let snippet = String(try #require(row.snippet).characters)
        #expect(snippet.hasPrefix("…") && snippet.hasSuffix("holds silicon."))
        #expect(await index.sections(records, query: "lect", active: nil, files: [])?.first?.rows.first?.snippet == nil)
        // A file on its way is found in its group.
        #expect(await index.sections(records, query: "weekly", active: nil, files: [records[0].id])?.map(\.id) == ["inProgress"])
    }

    @Test func wordsAreCountedInAnyLanguage() {
        #expect(TranscriptInfo.count("Good morning, everyone.") == 3)
        #expect(TranscriptInfo.count("大家早上好。") == 5)
        #expect(TranscriptInfo.count("Hello 世界") == 3)
    }

}

/// How times and models are written.
struct FormattingTests {
    @Test func aDefaultTitleFollowsTheInterfaceLanguage() {
        var record = TranscriptRecord(title: "新录音 3", source: .microphone, language: "en", speechModel: "")
        record.titleOrigin = .generated
        #expect(record.shownTitle == T("New Recording") + " 3")
        record.title = "New Recording"
        #expect(record.shownTitle == T("New Recording"))
        record.title = "New Recording Ideas"
        #expect(record.shownTitle == "New Recording Ideas")
        record.title = "新录音 3"
        record.titleOrigin = .manual
        #expect(record.shownTitle == "新录音 3")
    }

    @Test func summaryLines() {
        let lines = SummaryLine.lines(of: "## Key points\n- **Cells** hold silicon.\n2. An inverter.\n\nNext week: batteries.")
        #expect(lines == [.heading("Key points"), .point("**Cells** hold silicon."), .point("An inverter."), .text("Next week: batteries.")])
    }

    @Test func clocks() {
        #expect(clock(0) == "0:00")
        #expect(clock(65.9) == "1:05")
        #expect(clock(3_725) == "1:02:05")
        #expect(clock(.nan) == "0:00")
    }
}

/// Where a transcript's recording is found.
@MainActor struct StorageTests {
    @Test func aRecordingIsFoundByNameAfterTheAppsFolderMoves() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root, recordings: root.appendingPathComponent("Recordings", isDirectory: true))
        try paths.prepare()
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "gemini-transcribe-live-1")
        record.status = .completed
        record.hasRecording = true
        record.recordingFilename = "Lecture.m4a"
        // An earlier build kept the folder's full path, which an update or a restore changes.
        record.recordingDirectory = "/private/var/mobile/Containers/Data/Application/OLD/Documents/Recordings"
        try RecordStore(paths: paths).save(record)

        let model = AppModel(paths: paths)
        let loaded = try #require(model.records.first)
        #expect(loaded.recordingDirectory == nil)
        #expect(paths.recording(loaded) == paths.recordings.appendingPathComponent("Lecture.m4a"))
        let reloaded = try #require(try RecordStore(paths: paths).load().records.first)
        #expect(reloaded.recordingDirectory == nil)
    }
}

@MainActor struct FollowUpTests {
    private func model() throws -> (AppModel, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let paths = AppPaths(root: root, recordings: root.appendingPathComponent("Recordings", isDirectory: true))
        try paths.prepare()
        return (AppModel(paths: paths), root)
    }

    @Test func theTextModelFollowsTheKeysSavedAndNeverPicksAppleIntelligence() {
        // No key anywhere: the speech engine's service, or Gemini — not Apple Intelligence (nil current).
        #expect(KeyService.defaultText(saved: [], speech: .appleSpeech, current: nil) == .gemini)
        #expect(KeyService.defaultText(saved: [], speech: .compatible, current: nil) == .openAI)
        // A service with a key in use stays.
        #expect(KeyService.defaultText(saved: [.anthropic], speech: .gemini, current: .anthropic) == nil)
        // One without a key gives way to one with: the speech engine's first.
        #expect(KeyService.defaultText(saved: [.openAI, .gemini], speech: .gemini, current: .anthropic) == .gemini)
        #expect(KeyService.defaultText(saved: [.anthropic], speech: .appleSpeech, current: .gemini) == .anthropic)
        // No key for any: what is set stays.
        #expect(KeyService.defaultText(saved: [], speech: .gemini, current: .openAI) == nil)
    }

    @Test func onlyTheSpeechModelsKeyStopsASession() {
        // Summary and translation on, the LLM's key missing: a session and a file still start, with the speech
        // model's key saved; without it they wait for it. Apple Speech needs none.
        var settings = AppSettings()
        settings.speechProvider = .gemini
        settings.switchTextService(to: .anthropic)
        settings.summarize = true
        settings.translate = true
        #expect(AppModel.missingSpeechKey(settings, saved: [.gemini]) == nil)
        #expect(AppModel.missingSpeechKey(settings, saved: [.anthropic]) == .gemini)
        settings.speechProvider = .appleSpeech
        #expect(AppModel.missingSpeechKey(settings, saved: []) == nil)
    }

    @Test func theLLMsMenuAddsOnlyTheModelsAServiceListsThatWriteText() {
        let openAI = ["gpt-6.1-sol", "gpt-6.2", "gpt-4o-2024-08-06", "gpt-4-0613", "o5-mini", "gpt-realtime-translate",
                      "gpt-live-transcribe", "gpt-4o-mini-tts", "gpt-image-2", "text-embedding-3-large", "whisper-1",
                      "omni-moderation-latest", "dall-e-3", "gpt-5-deliver"]
        #expect(KeyService.openAI.writingModels(among: openAI) == ["gpt-6.2", "o5-mini", "gpt-5-deliver"])
        let gemini = ["models/x", "gemini-3.5-flash-lite", "gemini-4-pro", "gemini-2.0-flash-001", "gemini-transcribe-live-1",
                      "gemini-4-live-translate", "gemini-embedding-001", "gemini-2.5-flash-image", "gemini-2.5-flash-preview-tts"]
        #expect(KeyService.gemini.writingModels(among: gemini) == ["gemini-4-pro"])
        #expect(KeyService.anthropic.writingModels(among: ["claude-sonnet-5-5", "claude-opus-4-1-20250805", "other"])
            == ["claude-opus-4-1-20250805"])
    }

    @Test func anExportSaysNothingThePageDoesNotShow() {
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "")
        var unsure = TranscriptSegment(start: 0, end: 4, text: "Open the door.", estimated: true)
        unsure.translation = "开门。"
        unsure.translationNeedsReview = true
        var reply = TranscriptSegment(start: 5, end: 7, text: "", estimated: true)
        reply.translation = "关灯。"
        reply.translationNeedsReview = true
        record.segments = [unsure, reply]
        #expect(TranscriptExport.render(record, as: .webVTT).components(separatedBy: "\n").filter { !$0.isEmpty }
            == ["WEBVTT", "1", "00:00:00.000 --> 00:00:04.000", "Open the door.", "开门。",
                "2", "00:00:05.000 --> 00:00:07.000", "关灯。"])
    }

    @Test func missingTranslationsAreFoundOnlyInTranslatedTranscripts() {
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "")
        var translated = TranscriptSegment(start: 0, end: 1, text: "Hello.")
        translated.translation = "你好。"
        record.segments = [translated, TranscriptSegment(start: 1, end: 2, text: "  ")]
        #expect(!AppModel.missesTranslations(record))
        record.targetLanguage = "zh"
        #expect(!AppModel.missesTranslations(record))
        record.segments.append(TranscriptSegment(start: 2, end: 3, text: "Welcome."))
        #expect(AppModel.missesTranslations(record))
    }

    @Test func aTranslationBesideItsWordsIsNotMissing() {
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "")
        record.targetLanguage = "zh"
        func line(_ start: Double, _ text: String, _ translation: String? = nil, unmatched: Bool = false) -> TranscriptSegment {
            var line = TranscriptSegment(start: start, end: start + 1, text: text, estimated: true)
            line.translation = translation
            line.translationNeedsReview = unmatched ? true : nil
            return line
        }
        // Words and their translations that couldn't be matched to one another, between two lines that were.
        record.segments = [line(0, "Hello.", "你好。"), line(1, "One.", unmatched: true), line(2, "Two.", unmatched: true),
                           line(2.5, "", "一。", unmatched: true), line(3, "", "二。", unmatched: true), line(5, "Bye.", "再见。"),
                           // Its words were never heard.
                           line(7, "", "谢谢。", unmatched: true)]
        #expect(!AppModel.missesTranslations(record))
        #expect(record.detachedTranslations == Set(record.segments[3...4].map(\.id)))
        // Said after the last translation came: that line is still without one.
        record.segments.append(line(9, "Three."))
        #expect(AppModel.missesTranslations(record))
        #expect(record.segments.filter(\.lacksTranslation).map(\.text) == ["Three."])
    }
}

@MainActor struct FileImportTests {
    /// A second of a quiet tone as an AAC file, made where the test runs.
    private func sampleFile(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("Sample lecture.m4a")
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000,
                                                              AVNumberOfChannelsKey: 1])
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
        buffer.frameLength = 16_000
        for frame in 0..<16_000 { buffer.floatChannelData![0][frame] = 0.1 * sin(Float(frame) * 0.2) }
        try file.write(from: buffer)
        return url
    }

    /// Apple Speech fails on the simulator, which lacks it; on a device the file would be transcribed.
    @Test(.enabled(if: FileImportTests.simulator)) func aPickedFileIsCopiedInAndKeptUntilItIsDone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root, recordings: root.appendingPathComponent("Recordings", isDirectory: true))
        try paths.prepare()
        // Picked from a folder of the person's own, not one the app is lent.
        let own = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: own) }
        let picked = try sampleFile(in: own)
        let model = AppModel(paths: paths)
        // Apple Speech, which the simulator lacks: the file is copied, queued, and stops before anything is heard or
        // sent — whatever key the simulator may keep.
        model.settings.speechProvider = .appleSpeech
        await model.importFiles([picked])
        let record = try #require(model.records.first { $0.source == .file })
        #expect(record.title == "Sample lecture")
        for _ in 0..<200 where !model.fileOrder.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(model.fileOrder.isEmpty)
        let done = try #require(model.records.first { $0.id == record.id })
        #expect(done.status == .failed)
        #expect(done.error != nil)
        let copy = model.imports.appendingPathComponent(try #require(done.sourcePath))
        #expect(FileManager.default.fileExists(atPath: copy.path))
        #expect(model.canTranscribeAgain(done))
        // The original stays where it was picked from.
        #expect(FileManager.default.fileExists(atPath: picked.path))
        // Deleted, it goes to Recently Deleted with its copy, and comes back with it.
        model.delete(record.id)
        for _ in 0..<100 where model.records.contains(where: { $0.id == record.id }) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!model.records.contains { $0.id == record.id })
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(await model.recentlyDeleted().map(\.id) == [record.id])
        await model.recover(record.id)
        #expect(model.records.contains { $0.id == record.id })
        #expect(FileManager.default.fileExists(atPath: copy.path))
        #expect(model.deletedCount == 0)
    }

    #if targetEnvironment(simulator)
    nonisolated static let simulator = true
    #else
    nonisolated static let simulator = false
    #endif

    @Test func somethingThatIsNotSoundOrVideoIsTurnedAway() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root, recordings: root.appendingPathComponent("Recordings", isDirectory: true))
        try paths.prepare()
        let text = root.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: text)
        let model = AppModel(paths: paths)
        await model.importFiles([text])
        #expect(!model.records.contains { $0.source == .file })
        #expect(model.alert != nil)
    }
}

struct FileAudioTests {
    /// A tone with a pause at 18 s: the part ends inside the pause, not at the 20 s mark in the middle of a sound.
    @Test func partsEndInAPause() {
        let rate = 16_000
        var samples = (0..<(rate * 30)).map { Float(sin(Double($0) * 0.05)) * 0.3 }
        for index in (rate * 18)..<(rate * 18 + rate * 3 / 10) { samples[index] = 0 }
        var cutter = SilenceCutter(seconds: 20, leeway: 5)
        var parts: [AudioChunk] = []
        for start in stride(from: 0, to: samples.count, by: rate * 10) {
            let stretch = Array(samples[start..<min(samples.count, start + rate * 10)])
            parts += cutter.push(AudioChunk(samples: stretch, start: Double(start) / Double(rate)))
        }
        if let last = cutter.flush() { parts.append(last) }
        #expect(parts.count == 2)
        let cut = parts[0].duration
        #expect(cut > 18 && cut < 18.3)
        #expect(parts[1].start == cut)
        #expect(parts.map(\.samples.count).reduce(0, +) == samples.count)
    }
}

struct TranslationMarkTests {
    @Test func aTranscriptWithLinesThatFailedIsMarked() {
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "")
        record.status = .completed
        var line = TranscriptSegment(start: 0, end: 1, text: "Hello.")
        line.translationError = LocalizedText("Connect to the internet and try again.")
        record.segments = [line]
        #expect(!AppModel.failedTranslation(record))
        record.targetLanguage = "zh"
        #expect(AppModel.failedTranslation(record))
        #expect(RowInfo(record).attention)
        record.segments[0].translation = "你好。"
        #expect(!AppModel.failedTranslation(record))
        #expect(!RowInfo(record).attention)
        // Only lines that failed are marked: one simply not translated yet — a live translation's gap, a line still
        // to go out — is not.
        record.segments.append(TranscriptSegment(start: 1, end: 2, text: "Welcome."))
        #expect(!RowInfo(record).attention)
        record.segments[1].translationError = LocalizedText("Connect to the internet and try again.")
        #expect(RowInfo(record).attention)
        // A file still on its way isn't marked: its lines are translated last.
        record.status = .inProgress
        #expect(!RowInfo(record).attention)
        // A session the system ended is kept as far as it was heard: marked only when something went wrong.
        record.segments = [TranscriptSegment(start: 0, end: 1, text: "Hello.")]
        record.status = .interrupted
        #expect(!RowInfo(record).attention)
        record.error = LocalizedText("Connect to the internet and try again.")
        #expect(RowInfo(record).attention)
    }

    @Test func aCloudPassageBecomesOneLinePerSentence() {
        let passage = TranscriptSegment(start: 0, end: 300, text: "Good morning. Today we look at panels. They make power.", estimated: true)
        let lines = AppModel.sentenceLines([passage])
        #expect(lines.map(\.text) == ["Good morning.", "Today we look at panels.", "They make power."])
        #expect(lines.first?.start == 0)
        #expect(lines.last?.end == 300)
        #expect(zip(lines, lines.dropFirst()).allSatisfy { $0.end <= $1.start })
        // Lines with times of their own are kept.
        let timed = TranscriptSegment(start: 3, end: 5, text: "One. Two.")
        #expect(AppModel.sentenceLines([timed]).count == 1)
    }
}

struct CaptionWordsTests {
    @Test func aLineStillWaitingShowsItsLastWholeWords() {
        let line = "Each panel is made of many small cells, and every"
        let shown = CaptionsView.latestWords(line, fitting: 24)
        #expect(shown.hasPrefix("…"))
        #expect(line.hasSuffix(shown.dropFirst()))
        // It starts at a word: what follows the ellipsis begins where a word of the line begins.
        let rest = String(shown.dropFirst())
        #expect(line.contains(" " + rest))
        #expect(CaptionsView.latestWords("Short line.", fitting: 24) == "Short line.")
        // Chinese counts two half-widths a character, and keeps whole words too.
        let chinese = CaptionsView.latestWords("每个电池板都由许多小单元组成，每个单元都包含一层薄薄的硅", fitting: 16)
        #expect(chinese.hasPrefix("…"))
        #expect(chinese.dropFirst().count <= 8)
    }
}

/// A recording outlasts the app: what the system ends mid-session still plays, and becomes the transcript's M4A.
struct RecordingFileTests {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func aRecordingCutShortStillPlaysAndBecomesAnM4A() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let live = folder.appendingPathComponent("live.aac"), cut = folder.appendingPathComponent("cut.aac")
        var file: AVAudioFile? = try Recorder.openRecording(live, format: format)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
        buffer.frameLength = 4_800
        for index in 0..<4_800 { buffer.floatChannelData![0][index] = Float(sin(Double(index) * 2 * .pi * 440 / 48_000)) * 0.3 }
        for _ in 0..<50 { try file?.write(from: buffer) }
        // What the system ending the app leaves behind: the file as it is, never closed.
        try FileManager.default.copyItem(at: live, to: cut)
        file = nil
        #expect(RecordingFile.frames(cut) > 0)
        let kept = folder.appendingPathComponent("Recordings/kept.m4a")
        try await RecordingFile.remux(cut, to: kept)
        let m4a = try AVAudioFile(forReading: kept)
        let seconds = Double(m4a.length) / m4a.processingFormat.sampleRate
        #expect(seconds > 4.5 && seconds < 5.2)
        // All of its sound is there, so the stream can go.
        #expect(RecordingFile.frames(kept) >= RecordingFile.frames(cut) * 98 / 100)
        #expect(FileManager.default.fileExists(atPath: cut.path))
    }

    @MainActor @Test func aRecordingLeftByAnEndedAppBecomesTheTranscriptsRecording() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root, recordings: root.appendingPathComponent("Recordings", isDirectory: true))
        try paths.prepare()
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "test")
        record.hasRecording = true
        record.recordingFilename = AppPaths.recordingFilename(for: record)
        try RecordStore(paths: paths).save(record)
        // The stream a session was writing when the app was ended: three seconds, never closed by the session.
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let working = RecordingFile.working(record.id, paths: paths)
        var file: AVAudioFile? = try Recorder.openRecording(working, format: format)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
        buffer.frameLength = 4_800
        for _ in 0..<30 { try file?.write(from: buffer) }
        file = nil
        let model = AppModel(paths: paths)
        for _ in 0..<100 where FileManager.default.fileExists(atPath: working.path) { try await Task.sleep(for: .milliseconds(50)) }
        let kept = try #require(model.records.first { $0.id == record.id })
        #expect(kept.hasRecording == true)
        #expect(FileManager.default.fileExists(atPath: paths.recording(kept).path))
        #expect(!FileManager.default.fileExists(atPath: working.path))
        #expect(abs((kept.recordingDuration ?? 0) - 3) < 0.3)
    }

    @Test func aStreamWithNothingInItHoldsNoAudio() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let empty = folder.appendingPathComponent("empty.aac")
        FileManager.default.createFile(atPath: empty.path, contents: Data())
        #expect(RecordingFile.frames(empty) == 0)
    }
}
