import AppKit
import XCTest
@testable import Altranscribe
import AltranscribeCore

@MainActor final class SessionBoundaryTests: XCTestCase {
    private func model(_ root: URL) -> AppModel {
        AppModel(paths: AppPaths(root: root), serviceKeys: ServiceKeys(read: { _ in "" }, contains: { _ in false }))
    }

    func testInputAndDeviceIdentitySurviveRestartAndLegacySettings() throws {
        let root = temporaryRoot()
        let app = model(root)
        XCTAssertEqual(app.sourceChoice, .microphone(nil))
        app.sourceChoice = .microphone("offline-USB")
        app.saveSettings()
        XCTAssertEqual(model(root).sourceChoice, .microphone("offline-USB"))
        app.sourceChoice = .system
        app.saveSettings()
        let loaded = model(root)
        XCTAssertEqual(loaded.sourceChoice, .system)
        XCTAssertEqual(loaded.settings.microphoneDeviceUID, "offline-USB")
        loaded.settings.liveSource = nil
        loaded.saveSettings()
        XCTAssertEqual(model(root).sourceChoice, .microphone("offline-USB"))
        loaded.settings.liveSource = .file
        XCTAssertEqual(loaded.source, .microphone)
    }

    func testStartCommandOnlyRoutesToTheActivePageWhenReady() {
        let app = model(temporaryRoot())
        app.settings.speechProvider = .whisper
        XCTAssertNil(app.startAction)
        app.settings.speechProvider = .compatible
        app.settings.speechBaseURL = "http://127.0.0.1:9/v1"
        XCTAssertEqual(app.startAction, .live)
        app.destination = .files
        XCTAssertNil(app.startAction)
        app.startTranscription()
        XCTAssertFalse(app.busy)
        app.addFiles([app.paths.root.appendingPathComponent("short.wav")])
        XCTAssertEqual(app.startAction, .files)
        app.chooseBatchExport()
        XCTAssertNil(app.startAction)
        app.batchExport = nil
        app.pendingDeletion = UUID()
        XCTAssertNil(app.startAction)
        app.pendingDeletion = nil
        XCTAssertEqual(app.startAction, .files)
        app.phase = .preparing
        XCTAssertNil(app.startAction)
        app.phase = .idle
        app.destination = .transcript(UUID())
        XCTAssertNil(app.startAction)
        app.startTranscription()
        XCTAssertFalse(app.busy)
        app.destination = .live
        app.settings.speechProvider = .cohere
        XCTAssertNil(app.startAction)
    }

    func testLaunchServicesDeliversWholeBatchesBeforeAndAfterTheWindowAppears() throws {
        let app = model(temporaryRoot())
        let urls = ["a.wav", "b.mp4", "c.mov"].map { app.paths.root.appendingPathComponent($0) }
        let delegate = AppDelegate()
        delegate.application(NSApplication.shared, open: [urls[0], urls[0]])
        XCTAssertTrue(app.queue.isEmpty)
        var reopened = 0
        delegate.connect(app) { reopened += 1 }
        delegate.application(NSApplication.shared, open: [urls[1], urls[0]])
        XCTAssertTrue(app.queue.isEmpty)
        settle()
        XCTAssertEqual(app.queue.map(\.url), Array(urls.prefix(2)))
        XCTAssertEqual(app.destination, .files)
        XCTAssertEqual(reopened, 0)
        app.destination = .live
        delegate.application(NSApplication.shared, open: [urls[1], urls[2]])
        XCTAssertEqual(reopened, 1)
        XCTAssertEqual(app.queue.map(\.url), urls)
        XCTAssertEqual(app.destination, .files)
        delegate.application(NSApplication.shared, open: urls)
        XCTAssertEqual(reopened, 2)
        XCTAssertEqual(app.queue.count, 3)
    }

    func testReaddingAndRetryingAnAliasKeepOnePendingJobAndTheSavedTranscript() throws {
        let app = model(temporaryRoot())
        let audio = app.paths.root.appendingPathComponent("test.wav")
        let alias = app.paths.root.appendingPathComponent("same.wav")
        try WaveEncoder.encode([Float](repeating: 0, count: 16_000)).write(to: audio)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: audio)
        let interrupted = TranscriptRecord(title: "test", source: .file, language: "en", speechModel: "fixture")
        app.records = [interrupted]
        app.addFiles([audio, alias])
        XCTAssertEqual(app.queue.count, 1)
        for status in [QueueStatus.cancelled, .failed] {
            app.queue[0].status = status
            app.queue[0].recordID = interrupted.id
            let previous = app.queue[0].id
            app.addFiles([alias, audio])
            let scheduled = try XCTUnwrap(app.queue.last?.id)
            app.retryQueued(previous)
            XCTAssertEqual(app.queue.map(\.id), [scheduled])
            XCTAssertEqual(app.queue.first?.status, .waiting)
            XCTAssertEqual(app.records, [interrupted])
        }
        app.queue[0].status = .processing
        app.addFiles([audio])
        XCTAssertEqual(app.queue.count, 1)
        app.queue[0].status = .completed
        app.addFiles([audio])
        XCTAssertEqual(app.queue.map(\.status), [.completed, .waiting])
    }

    func testOnlyTranslatedCaptionsFilterBeforeTakingTheLastSentences() {
        let app = model(temporaryRoot())
        var record = TranscriptRecord(title: "Captions", source: .system, language: "en", speechModel: "test")
        record.targetLanguage = "zh"
        record.segments = (0..<4).map { TranscriptSegment(start: Double($0), end: Double($0 + 1), text: "Line \($0)") }
        app.records = [record]
        app.activeRecordID = record.id
        app.phase = .recording
        app.settings.captionTranslationOnly = true
        app.settings.captionSentenceCount = 1
        app.records[0].segments[3].translation = " \n"
        XCTAssertTrue(app.captionSegments.isEmpty)
        XCTAssertEqual(app.captionPlaceholder?.key, "Waiting for translation…")
        app.records[0].segments[3].translationError = LocalizedText("Request failed.")
        XCTAssertEqual(app.captionPlaceholder?.key, "Request failed.")
        app.records[0].segments[1].translation = "上一句"
        app.records[0].segments[0].translation = "更早一句"
        XCTAssertEqual(app.captionSegments.map(\.text), ["Line 1"])
        XCTAssertEqual(app.currentCaption?.translation, "上一句")
        app.settings.captionSentenceCount = 2
        XCTAssertEqual(app.captionSegments.map(\.text), ["Line 0", "Line 1"])
        app.settings.captionTranslationOnly = false
        XCTAssertEqual(app.captionSegments.map(\.text), ["Line 2", "Line 3"])
        app.settings.captionTranslationOnly = true
        app.records[0].targetLanguage = nil
        XCTAssertEqual(app.captionSegments.map(\.text), ["Line 2", "Line 3"])
        app.phase = .idle
        XCTAssertTrue(app.captionSegments.isEmpty)
        XCTAssertNil(app.captionPlaceholder)
    }

    func testSearchExportStartsWithMatchesAndChangesOfSelectionDoNotReorderIt() throws {
        let app = model(temporaryRoot())
        app.records = (0..<20).map { index in
            var item = TranscriptRecord(title: "Document \(index)", source: .file, language: "en", speechModel: "test")
            item.segments = [TranscriptSegment(start: 0, end: 10, text: index == 19 ? "marker" : "body", estimated: index == 19)]
            return item
        }
        app.search = "marker"
        app.chooseBatchExport()
        let request = try XCTUnwrap(app.batchExport)
        let last = app.records[19].id
        XCTAssertEqual(request.selection, [last])
        XCTAssertEqual(request.items.map(\.id), [last] + app.records.dropLast().map(\.id))
        XCTAssertNotNil(request.notes(for: [last], format: .webVTT))
        XCTAssertNil(request.notes(for: [last], format: .markdown))
        XCTAssertNil(request.notes(for: [], format: .webVTT))
        app.search = "no match"
        app.chooseBatchExport()
        XCTAssertEqual(app.batchExport?.selection, [])
        XCTAssertEqual(app.batchExport?.items.map(\.id), app.records.map(\.id))
        let chosen = app.exportRecords([last])
        app.records[19].segments[0].text = "Later edit"
        XCTAssertEqual(chosen[0].segments[0].text, "marker")
    }

    func testExportNotesDistinguishOmittedDraftsFromOtherMissingResults() throws {
        var a = TranscriptRecord(title: "A", source: .system, language: "en", speechModel: "direct")
        a.targetLanguage = "zh"
        a.segments = [TranscriptSegment(start: 0, end: 5, text: "First", estimated: true)]
        a.segments[0].recoveredTranslation = "暂译"
        XCTAssertEqual(ExportNotes(a), [.unconfirmed, .estimated])
        var b = TranscriptRecord(title: "B", source: .file, language: "en", speechModel: "file")
        b.targetLanguage = "zh"
        b.summaryRequested = true
        b.segments = [TranscriptSegment(start: 1, end: 2, text: "Second")]
        XCTAssertEqual(ExportNotes(b), [.translation, .summary])
        let selection: Set<UUID> = [a.id, b.id]
        let request = BatchExportRequest(records: [a, b], selection: selection)
        let subtitle = try XCTUnwrap(request.notes(for: selection, format: .subtitles))
        let document = try XCTUnwrap(request.notes(for: selection, format: .markdown))
        for notice in [subtitle, document] {
            XCTAssertTrue(notice.contains(L("Some lines have no translation.")))
            XCTAssertTrue(notice.contains(L("Unconfirmed translations are omitted.")))
        }
        XCTAssertTrue(subtitle.contains(L("Some subtitle times are estimated.")))
        XCTAssertFalse(subtitle.contains(L("A requested summary is missing.")))
        XCTAssertFalse(document.contains(L("Some subtitle times are estimated.")))
        XCTAssertTrue(document.contains(L("A requested summary is missing.")))
    }

    func testCancellingASeparateDownloadKeepsTheCurrentFileAndConfiguration() async throws {
        let app = model(temporaryRoot())
        let settings = app.settings
        app.downloadModel(CohereModel.id) { _, progress in
            progress(0.3)
            try await Task.sleep(for: .seconds(60))
            return SpeechChoice(engine: .cohere)
        }
        let downloading = try XCTUnwrap(app.downloadTask)
        app.phase = .files
        app.queueRunning = true
        XCTAssertEqual(app.downloadingModelTitle, CohereModel.title)
        app.cancelDownload()
        XCTAssertTrue(downloading.isCancelled)
        await downloading.value
        XCTAssertNil(app.downloadTask)
        XCTAssertNil(app.downloadID)
        XCTAssertNil(app.downloadProgress)
        XCTAssertNil(app.error)
        XCTAssertEqual(app.phase, .files)
        XCTAssertTrue(app.queueRunning)
        XCTAssertEqual(app.settings, settings)
        XCTAssertTrue(app.busy)
    }

    func testDownloadCompletionRespectsALaterSelectionOrASessionThatHasStarted() async throws {
        let app = model(temporaryRoot())
        app.settings.speechProvider = .whisper
        app.settings.modelPath = "initial"
        func begin() throws -> Task<Void, Never> {
            app.downloadModel("background") { _, progress in
                progress(1)
                return SpeechChoice(engine: .whisper, model: "downloaded")
            }
            return try XCTUnwrap(app.downloadTask)
        }

        let first = try begin()
        app.settings.modelPath = "chosen"
        await first.value
        XCTAssertEqual(app.settings.modelPath, "chosen")

        let second = try begin()
        app.phase = .files
        await second.value
        XCTAssertEqual(app.settings.modelPath, "chosen")
        XCTAssertEqual(app.phase, .files)
        XCTAssertNil(app.downloadingModelTitle)

        app.phase = .idle
        try await begin().value
        XCTAssertEqual(app.settings.modelPath, "downloaded")
        XCTAssertEqual(try app.store.loadSettings().modelPath, "downloaded")
        XCTAssertNil(app.downloadProgress)
        XCTAssertNil(app.error)
    }

    func testOneCollidingRecordingDoesNotPreventTheNextMigration() async throws {
        let root = temporaryRoot()
        let app = model(root)
        try FileManager.default.createDirectory(at: app.paths.recordings, withIntermediateDirectories: true)
        app.records = try ["First", "Second"].map { title in
            var item = TranscriptRecord(title: title, source: .system, language: "en", speechModel: "fixture")
            item.hasRecording = true
            item.status = .completed
            try app.store.save(item)
            try Data(title.utf8).write(to: app.paths.recording(item))
            return item
        }
        let first = app.records[0]
        let collision = app.paths.recordings.appendingPathComponent(AppPaths.recordingFilename(for: first))
        try Data("unrelated".utf8).write(to: collision)
        await app.prepareRecordingLocation()
        XCTAssertEqual(app.error?.arguments, ["1"])
        XCTAssertEqual(try Data(contentsOf: collision), Data("unrelated".utf8))
        XCTAssertEqual(try Data(contentsOf: app.paths.recording(app.records[0])), Data("First".utf8))
        XCTAssertNotNil(app.records[1].recordingFilename)
        XCTAssertEqual(try Data(contentsOf: app.paths.recording(app.records[1])), Data("Second".utf8))
    }
}
