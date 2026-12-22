import XCTest
@testable import AltranscribeCore

/// Every build of the app reads and writes the same settings file and the same transcripts. A file
/// written by another build, or damaged in one place, must cost as little as possible.
final class StorageToleranceTests: XCTestCase {
    private func store() throws -> (RecordStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = RecordStore(paths: AppPaths(root: root))
        try store.paths.prepare()
        return (store, root)
    }
    private func object(at url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func testSettingsFromALaterBuildKeepWhatEachBuildKnows() throws {
        let (store, root) = try store()
        defer { try? FileManager.default.removeItem(at: root) }
        // An engine and an option this build has never heard of, beside settings it knows.
        let later: [String: Any] = ["speechProvider": "hologram", "holographicDepth": ["near": 1, "far": 9],
                                    "vocabulary": "Altranscribe, 转写", "translate": true, "captionSize": 30,
                                    "microphoneDeviceUID": "usb-microphone", "textProvider": "anthropic"]
        try JSONSerialization.data(withJSONObject: later).write(to: store.paths.settings)
        var settings = try store.loadSettings()
        XCTAssertEqual(settings.speechProvider, AppSettings().speechProvider, "Only the unreadable setting falls back")
        XCTAssertEqual(settings.vocabulary, "Altranscribe, 转写")
        XCTAssertTrue(settings.translate)
        XCTAssertEqual(settings.captionSize, 30)
        XCTAssertNil(settings.liveSource)
        XCTAssertTrue(settings.keepsRecording)
        XCTAssertEqual(settings.microphoneDeviceUID, "usb-microphone")
        XCTAssertEqual(settings.textProvider, .anthropic)

        // Saving from this build keeps the later build's option, and still clears what the person cleared here.
        settings.microphoneDeviceUID = nil
        settings.summarize = true
        try store.saveSettings(settings)
        let saved = try object(at: store.paths.settings)
        XCTAssertEqual(saved["holographicDepth"] as? [String: Int], ["near": 1, "far": 9])
        XCTAssertNil(saved["microphoneDeviceUID"])
        XCTAssertEqual(saved["summarize"] as? Bool, true)
        XCTAssertEqual(try store.loadSettings(), settings)

        // An older file without the newer keys reads as before.
        try Data(#"{"speechProvider":"whisper","modelPath":"/tmp/model.bin","useGPU":false}"#.utf8).write(to: store.paths.settings)
        let older = try store.loadSettings()
        XCTAssertEqual(older.speechProvider, .whisper)
        XCTAssertEqual(older.modelPath, "/tmp/model.bin")
        XCTAssertFalse(older.useGPU)
        XCTAssertTrue(older.keepsRecording)
    }

    func testATranscriptWhoseAudioWasDeletedCanStillBeRenamed() throws {
        let (store, root) = try store()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Audio", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "tiny")
        record.hasRecording = true
        record.recordingDirectory = folder.path
        record.recordingFilename = AppPaths.recordingFilename(for: record)
        try Data("audio".utf8).write(to: store.paths.recording(record))
        try store.save(record)
        // The person removes the audio file in Finder. The transcript is what is left to rename.
        try FileManager.default.removeItem(at: store.paths.recording(record))
        let renamed = try store.rename(record, title: "Renamed")
        XCTAssertEqual(renamed.title, "Renamed")
        XCTAssertNil(renamed.hasRecording, "It no longer claims a recording")
        XCTAssertEqual(try store.load().records.first?.title, "Renamed")
        XCTAssertNil(try store.load().records.first?.hasRecording)

        // With the whole folder out of reach the audio may be on a drive that is not connected: nothing is renamed.
        var away = record
        away.recordingDirectory = root.appendingPathComponent("Unplugged/Audio").path
        try store.save(away)
        XCTAssertThrowsError(try store.rename(away, title: "Later"))
        XCTAssertEqual(try store.load().records.first?.title, "Lecture")
        XCTAssertEqual(try store.load().records.first?.hasRecording, true)
    }

    func testTheModelThatTranslatedIsKeptWhereItIsKnownAndAddsNothingToOlderTranscripts() throws {
        let (store, root) = try store()
        defer { try? FileManager.default.removeItem(at: root) }
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "gemini-transcribe-live-1")
        record.status = .completed
        record.targetLanguage = "zh"
        record.segments = [TranscriptSegment(start: 0, end: 1, text: "Good morning.")]
        record.segments[0].translation = "早上好。"
        try store.save(record)
        let url = store.paths.records.appendingPathComponent("\(record.id).json")
        let older = try Data(contentsOf: url)
        XCTAssertNil(try object(at: url)["translationModel"])
        let loaded = try XCTUnwrap(store.load().records.first)
        XCTAssertNil(loaded.translationModel)
        try RecordStore(paths: store.paths).save(loaded)
        XCTAssertEqual(try Data(contentsOf: url), older, "A transcript that doesn't know its model is written as it was")

        record.translationModel = "claude-sonnet-5-5"
        try store.save(record)
        let known = try object(at: url)
        XCTAssertEqual(known["translationModel"] as? String, "claude-sonnet-5-5")
        XCTAssertEqual(known["version"] as? Int, 2)
        // Read, renamed and saved by an app that never shows it.
        let reopened = RecordStore(paths: store.paths)
        let renamed = try reopened.rename(try XCTUnwrap(reopened.load().records.first), title: "Renamed")
        XCTAssertEqual(renamed.translationModel, "claude-sonnet-5-5")
        XCTAssertEqual(try reopened.load().records.first, renamed)
        XCTAssertNil(reopened.recoveryFolder(for: record.id), "Nothing in it was unfamiliar")
    }

    func testATranscriptWithAnUnknownValueOrADamagedLineStillOpens() throws {
        let (store, root) = try store()
        defer { try? FileManager.default.removeItem(at: root) }
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "tiny")
        record.status = .completed
        record.summary = "A summary"
        record.hasRecording = true
        record.recordingFilename = "Lecture.m4a"
        record.segments = (0..<3).map { TranscriptSegment(start: Double($0), end: Double($0) + 1, text: ["One", "Two", "Three"][$0]) }
        record.segments[0].translation = "一"
        try store.save(record)
        let url = store.paths.records.appendingPathComponent("\(record.id).json")
        var stored = try object(at: url)
        stored["status"] = "archived"              // a state only a later build has
        stored["source"] = "podcast"               // likewise
        stored["chapters"] = [["title": "Intro"]]  // and a field this build does not read
        var lines = try XCTUnwrap(stored["segments"] as? [[String: Any]])
        lines[1].removeValue(forKey: "estimated")  // one line has lost a key
        lines[2]["start"] = "soon"                 // another holds the wrong kind of value
        lines.append(["note": "not a line"])
        stored["segments"] = lines
        try JSONSerialization.data(withJSONObject: stored).write(to: url)

        let loaded = try store.load()
        XCTAssertEqual(loaded.unreadable, 0)
        let restored = try XCTUnwrap(loaded.records.first)
        XCTAssertEqual(restored.id, record.id)
        XCTAssertEqual(restored.title, "Lecture")
        XCTAssertEqual(restored.createdAt.timeIntervalSince(record.createdAt), 0, accuracy: 1)
        XCTAssertEqual(restored.segments.map(\.text), ["One", "Two", "Three"])
        XCTAssertEqual(restored.segments[0], record.segments[0])
        XCTAssertEqual(restored.segments[1].id, record.segments[1].id)
        XCTAssertEqual(restored.segments[2].end, 3)
        XCTAssertEqual(restored.summary, "A summary")
        XCTAssertEqual(restored.recordingFilename, "Lecture.m4a")
        XCTAssertEqual(restored.status, .interrupted, "A state this build does not know is shown as unfinished")
        // It is in the library again, so it can be searched, exported and deleted like any other.
        XCTAssertTrue(restored.matches("three"))
        try store.delete(record.id)
        XCTAssertTrue(try store.load().records.isEmpty)

        // A file that is no transcript at all is still counted, and kept.
        try Data("[1, 2, 3]".utf8).write(to: store.paths.records.appendingPathComponent("\(UUID()).json"))
        try Data("broken".utf8).write(to: store.paths.records.appendingPathComponent("broken.json"))
        XCTAssertEqual(try store.load().unreadable, 2)
    }
}
