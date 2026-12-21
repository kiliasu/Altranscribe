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

    @Test func groupsByDayThenMonthThenYear() {
        let records = [record("a", daysAgo: 0), record("b", daysAgo: 1), record("c", daysAgo: 3), record("d", daysAgo: 20),
                       record("e", daysAgo: 60), record("f", daysAgo: 400)]
        let sections = LibrarySection.make(records, query: "", active: nil, now: now)
        #expect(sections.map(\.id) == ["today", "yesterday", "week", "month", "m10", "y2025"])
        #expect(sections.map { $0.rows.count } == [1, 1, 1, 1, 1, 1])
    }

    @Test func newestFirstByWhenEachWasAdded() {
        // Whatever order they come in, by the day each was added; a file's own recording date is in its Info.
        let records = [record("old file", daysAgo: 3), record("today", daysAgo: 0), record("yesterday", daysAgo: 1)]
        let sections = LibrarySection.make(records, query: "", active: nil, now: now)
        #expect(sections.map(\.id) == ["today", "yesterday", "week"])
    }

    @Test func theRunningSessionIsNotARowUntilItIsSaved() {
        let records = [record("new", daysAgo: 0), record("old", daysAgo: 0)]
        let sections = LibrarySection.make(records, query: "", active: records[0].id, now: now)
        #expect(sections.flatMap(\.rows).map(\.title) == ["old"])
    }

    @Test func filesOnTheirWayAreInProgressInThePickedOrder() {
        let records = [record("second", daysAgo: 0), record("first", daysAgo: 0), record("done", daysAgo: 1)]
        let sections = LibrarySection.make(records, query: "", active: nil, files: [records[1].id, records[0].id], now: now)
        #expect(sections.map(\.id) == ["inProgress", "yesterday"])
        #expect(sections.first?.rows.map(\.title) == ["first", "second"])
        // Searching finds a file on its way too, still in its group.
        let found = LibrarySection.make(records, query: "first", active: nil, files: [records[1].id], now: now)
        #expect(found.map(\.id) == ["inProgress"])
    }

    @Test func aRowFoundByItsWordsShowsTheLineThatHasThem() {
        let lecture = record("Lecture", daysAgo: 1, text: "Each panel is made of many small cells and every cell holds silicon.")
        let row = LibrarySection.make([lecture], query: "silicon", active: nil, now: now).first?.rows.first
        let snippet = try? #require(row?.snippet)
        #expect(snippet.map { String($0.characters) }?.hasSuffix("holds silicon.") == true)
        #expect(snippet.map { String($0.characters) }?.hasPrefix("…") == true)
        // Found by its title, a row needs no line.
        #expect(LibrarySection.make([lecture], query: "lect", active: nil, now: now).first?.rows.first?.snippet == nil)
    }

    @Test func wordsAreCountedInAnyLanguage() {
        #expect(TranscriptInfo.count("Good morning, everyone.") == 3)
        #expect(TranscriptInfo.count("大家早上好。") == 5)
        #expect(TranscriptInfo.count("Hello 世界") == 3)
    }

    @Test func searchFindsTitlesAndWords() {
        let records = [record("Weekly sync", daysAgo: 0), record("Lecture", daysAgo: 1, text: "solar panels"), record("Other", daysAgo: 2)]
        #expect(LibrarySection.make(records, query: "weekly", active: nil, now: now).flatMap(\.rows).map(\.title) == ["Weekly sync"])
        #expect(LibrarySection.make(records, query: "Solar", active: nil, now: now).flatMap(\.rows).map(\.title) == ["Lecture"])
        #expect(LibrarySection.make(records, query: "  ", active: nil, now: now).flatMap(\.rows).count == 3)
        #expect(LibrarySection.make(records, query: "nothing", active: nil, now: now).isEmpty)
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

    @Test func modelsGoByTheirOwnNames() {
        #expect(modelName("gemini-transcribe-live-1") == "gemini-transcribe-live-1")
        #expect(modelName("gpt-live-transcribe") == "gpt-live-transcribe")
    }
}

/// Apple Speech is told a locale; Detect Automatically means the device's language.
@MainActor struct AppleSpeechLanguageTests {
    @Test func languagesMapToLocales() {
        var settings = AppSettings()
        settings.sourceLanguage = "zh"
        #expect(AppModel.appleLocale(for: settings) == "zh-CN")
        settings.sourceLanguage = "ja"
        #expect(AppModel.appleLocale(for: settings) == "ja-JP")
        settings.sourceLanguage = "auto"
        #expect(AppModel.appleLocale(for: settings).isEmpty == false)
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

    @Test func aKeyRequestWaitsUntilTheScreenTakesIt() throws {
        let (model, root) = try model()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        model.requestKey(then: .summarize(id))
        #expect(model.takeKeyRequest() == .summarize(id))
        #expect(model.takeKeyRequest() == nil)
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

    @Test func theIslandClockMakesRoomForHours() {
        let start = Date.now.addingTimeInterval(-3_600)
        #expect(SessionActivityAttributes.ContentState(clockStart: start, pausedAt: nil).runsPastTheHour)
        #expect(!SessionActivityAttributes.ContentState(clockStart: start, pausedAt: start.addingTimeInterval(600)).runsPastTheHour)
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

    @Test func aPickedFileIsCopiedInAndKeptUntilItIsDone() async throws {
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
        model.delete(record.id)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
    }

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

/// Where plain HTTP may go: this device, a local network and Tailscale, told by the address itself.
struct AddressTests {
    @Test func plainHTTPOnlyForLocalNetworksAndTailscale() {
        let allowed = ["http://10.0.0.5:11434/v1", "http://172.16.0.1/v1", "http://172.31.255.1/v1", "http://192.168.1.20:8080/v1",
                       "http://169.254.3.4/v1", "http://[fd12:3456::1]:8080/v1",
                       "http://[fe80::1]/v1", "http://studio.local:1234/v1", "http://box.tail1234.ts.net/v1", "http://127.0.0.1:11434/v1",
                       "http://localhost:8080/v1", "https://api.example.com/v1", "https://8.8.8.8/v1"]
        for address in allowed { #expect((try? APIEndpoint(address)) != nil, "\(address)") }
        let refused = ["http://172.32.0.1/v1", "http://172.15.0.1/v1", "http://100.128.0.1/v1", "http://100.63.0.1/v1",
                       "http://10.example.com/v1", "http://192.168.1.1.example.com/v1", "http://evil-ts.net/v1", "http://ts.net/v1",
                       "http://example.com/v1", "http://8.8.8.8/v1", "http://[2001:db8::1]/v1", "http://134744072/v1",
                       "http://0x8080808/v1", "http://10.1/v1", "http://printer.home.arpa.example.com/v1"]
        // Names only a local network or Tailscale answers.
        for address in ["http://nas/v1", "http://mac-mini:8080/v1", "http://studio.home.arpa/v1", "http://box.lan/v1"] {
            #expect((try? APIEndpoint(address)) != nil, "\(address)")
        }
        for address in refused { #expect((try? APIEndpoint(address)) == nil, "\(address)") }
    }
}

extension AddressTests {
    @Test func addressesWrittenOtherwiseAreJudgedTheSame() {
        #expect((try? APIEndpoint("http://[::ffff:192.168.1.5]:8080/v1")) != nil)
        #expect((try? APIEndpoint("http://[::ffff:8.8.8.8]/v1")) == nil)
        #expect((try? APIEndpoint("http://box.tail1234.ts.net./v1"))?.base.host == "box.tail1234.ts.net")
        #expect((try? APIEndpoint("http://localhost./v1"))?.isLoopback == true)
    }
}

extension AddressTests {
    @Test func tailscaleNumbersNeedTheirNameUnlessAllowed() {
        let numbers = ["http://100.64.0.1/v1", "http://100.127.255.254/v1", "http://[fd7a:115c:a1e0::1]:8080/v1",
                       "http://[::ffff:100.100.1.1]/v1"]
        // Given the switch, rather than through the app-wide one other tests share.
        for address in numbers { #expect((try? APIEndpoint(address, tailscaleHTTP: false)) == nil, "\(address)") }
        #expect((try? APIEndpoint("https://100.64.0.1/v1", tailscaleHTTP: false)) != nil)
        #expect((try? APIEndpoint("http://box.tail1234.ts.net/v1", tailscaleHTTP: false)) != nil)
        for address in numbers { #expect((try? APIEndpoint(address, tailscaleHTTP: true)) != nil, "\(address)") }
        #expect((try? APIEndpoint("http://100.128.0.1/v1", tailscaleHTTP: true)) == nil)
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
        #expect(RecordingFile.holdsAudio(cut))
        let kept = folder.appendingPathComponent("Recordings/kept.m4a")
        try await RecordingFile.remux(cut, to: kept)
        let m4a = try AVAudioFile(forReading: kept)
        let seconds = Double(m4a.length) / m4a.processingFormat.sampleRate
        #expect(seconds > 4.5 && seconds < 5.2)
        // All of its sound is there, so the stream can go.
        #expect(RecordingFile.frames(kept) >= RecordingFile.frames(cut) * 98 / 100)
        #expect(FileManager.default.fileExists(atPath: cut.path))
    }

    @Test func aStreamWithNothingInItHoldsNoAudio() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let empty = folder.appendingPathComponent("empty.aac")
        FileManager.default.createFile(atPath: empty.path, contents: Data())
        #expect(!RecordingFile.holdsAudio(empty))
    }
}
