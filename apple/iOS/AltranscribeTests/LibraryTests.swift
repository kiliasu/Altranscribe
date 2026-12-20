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

    @Test func theRunningSessionIsNotARowUntilItIsSaved() {
        let records = [record("new", daysAgo: 0), record("old", daysAgo: 0)]
        let sections = LibrarySection.make(records, query: "", active: records[0].id, now: now)
        #expect(sections.flatMap(\.rows).map(\.title) == ["old"])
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

    @Test func modelNames() {
        #expect(modelName("gemini-transcribe-live-1") == "Gemini Transcribe Live 1")
        #expect(modelName("gemini-3.5-transcribe-live") == "Gemini 3.5 Transcribe Live")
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

    @Test func aKeyRequestWaitsUntilTheScreenTakesIt() throws {
        let (model, root) = try model()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        model.requestKey(then: .summarize(id))
        #expect(model.takeKeyRequest() == .summarize(id))
        #expect(model.takeKeyRequest() == nil)
    }

    @Test func missingTranslationsAreFoundOnlyInTranslatedTranscripts() throws {
        let (model, root) = try model()
        defer { try? FileManager.default.removeItem(at: root) }
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "")
        var translated = TranscriptSegment(start: 0, end: 1, text: "Hello.")
        translated.translation = "你好。"
        record.segments = [translated, TranscriptSegment(start: 1, end: 2, text: "  ")]
        #expect(!model.missesTranslations(record))
        record.targetLanguage = "zh"
        #expect(!model.missesTranslations(record))
        record.segments.append(TranscriptSegment(start: 2, end: 3, text: "Welcome."))
        #expect(model.missesTranslations(record))
    }

    @Test func theIslandClockMakesRoomForHours() {
        let start = Date.now.addingTimeInterval(-3_600)
        #expect(SessionActivityAttributes.ContentState(clockStart: start, pausedAt: nil).runsPastTheHour)
        #expect(!SessionActivityAttributes.ContentState(clockStart: start, pausedAt: start.addingTimeInterval(600)).runsPastTheHour)
    }
}
