import XCTest
@testable import Altranscribe
import AltranscribeCore

private final class WorkflowProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((WorkflowProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.handler?(self) }
    override func stopLoading() {}
    func reply(_ text: String, status: Int = 200) {
        replyJSON(["choices": [["message": ["content": text], "finish_reason": "stop"]]], status: status)
    }
    func replyJSON(_ object: [String: Any], status: Int = 200) {
        let data = try! JSONSerialization.data(withJSONObject: object)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class ResponseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [WorkflowProtocol] = []
    func receive(_ request: WorkflowProtocol) { lock.withLock { requests.append(request) } }
    var count: Int { lock.withLock { requests.count } }
    func reply(_ text: String, index: Int = 0) { lock.withLock { requests.indices.contains(index) ? requests[index] : nil }?.reply(text) }
    func replyEcho(index: Int) throws {
        let request = try XCTUnwrap(lock.withLock { requests.indices.contains(index) ? requests[index] : nil })
        var data = request.request.httpBody ?? Data()
        if let stream = request.request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }; data.append(contentsOf: bytes.prefix(count))
            }
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try XCTUnwrap(object["messages"] as? [[String: String]])
        // The line to translate is in the message's <source> tag, after the lines that came before it.
        let message = try XCTUnwrap(messages.last?["content"])
        let line = try XCTUnwrap(message.components(separatedBy: "<source>\n").last?.components(separatedBy: "\n</source>").first)
        request.reply("Translated: " + line)
    }
    var last: WorkflowProtocol? { lock.withLock { requests.last } }
}

@MainActor final class WorkflowTests: XCTestCase {
    override func setUp() async throws {
        // Settings pages read API keys; keep them away from the person's real Keychain items.
        KeychainStore.service = "app.altranscribe.mac.api.tests"
    }

    private func app(at root: URL) -> AppModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WorkflowProtocol.self]
        return AppModel(paths: AppPaths(root: root), api: APIClient(session: URLSession(configuration: config)))
    }
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate(), "The operation did not settle")
    }

    func testLiveTranslationKeepsUpAndPreservesLatePunctuation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); WorkflowProtocol.handler = nil }
        let app = app(at: root)
        var record = TranscriptRecord(title: "Live", source: .microphone, language: "en", speechModel: "nemotron-en-0.6b")
        record.targetLanguage = "zh"
        app.records = [record]; app.activeRecordID = record.id; try app.store.save(record)
        var settings = AppSettings()
        settings.sourceLanguage = "auto"; settings.targetLanguage = "zh"
        settings.translate = true; settings.textModel = "test-model"
        let gate = ResponseGate()
        WorkflowProtocol.handler = { gate.receive($0) }
        var line = TranscriptSegment(start: 0, end: 1, text: "Hello")
        let partial = TranscriptSegment(start: 2, end: 3, text: "Next sentence")
        let firstLine = line, configuration = settings
        let feed = Task {
            try await app.saveSegments([firstLine], recordID: record.id, configuration: configuration, textKey: "")
            try await app.saveSegments([], partial: partial, recordID: record.id, configuration: configuration, textKey: "")
        }
        try await waitUntil { gate.count == 1 }
        XCTAssertEqual(app.records.first?.segments.count, 2, "A slow translation must not block recognition of the next sentence")
        gate.reply("你好")
        try await feed.value
        try await waitUntil { app.records.first?.segments.first?.translation == "你好" }
        app.phase = .recording // Captions follow a live session only while it is captured.
        XCTAssertEqual(app.currentCaptionTranslation?.id, line.id, "Keep the latest completed translation visible while the next sentence is partial")
        app.phase = .idle

        line.text += "."
        WorkflowProtocol.handler = { $0.reply("failed", status: 503) }
        try await app.saveSegments([line], recordID: record.id, configuration: settings, textKey: "")
        XCTAssertEqual(app.records.first?.segments.first?.text, "Hello.")
        XCTAssertEqual(app.records.first?.segments.first?.translation, "你好", "Late punctuation must preserve an existing translation")
        // English Nemotron overrides an earlier Chinese source selection.
        settings.sourceLanguage = "zh"
        let next = TranscriptSegment(start: 4, end: 5, text: "Thank you")
        WorkflowProtocol.handler = { $0.reply("谢谢") }
        try await app.saveSegments([next], recordID: record.id, configuration: settings, textKey: "")
        try await waitUntil { app.records.first?.segments.last?.translation != nil }
        XCTAssertEqual(app.records.first?.segments.last?.translation, "谢谢", "Use the record's English source, not the stale Chinese setting")
        XCTAssertEqual(try app.store.load().records.first?.segments, app.records.first?.segments)

        let backlog = ResponseGate()
        WorkflowProtocol.handler = { backlog.receive($0) }
        try await app.saveSegments([TranscriptSegment(start: 6, end: 7, text: "Waiting")], recordID: record.id, configuration: settings, textKey: "")
        try await waitUntil { backlog.count == 1 }
        for i in 0..<10 {
            let segment = TranscriptSegment(start: Double(i + 8), end: Double(i + 9), text: "Retain original \(i)")
            try await app.saveSegments([segment], recordID: record.id, configuration: settings, textKey: "")
        }
        try await waitUntil { backlog.count == 2 }
        XCTAssertEqual(app.pendingTranslations, 10, "Keep two active translations and at most eight waiting")
        WorkflowProtocol.handler = { $0.reply("已翻译") }
        XCTAssertNotNil(app.records.first?.segments.last?.translationError)
        XCTAssertEqual(app.records.first?.segments.last?.text, "Retain original 9")
        let finishingSettings = settings
        let finish = Task { try await app.finishRecord(record.id, configuration: finishingSettings, textKey: "") }
        await Task.yield()
        XCTAssertEqual(app.records.first?.status, .inProgress, "Stop and Save must wait for pending translations")
        backlog.reply("先完成的第二句", index: 1)
        try await waitUntil { app.records.first?.segments.contains(where: { $0.translation == "先完成的第二句" }) == true }
        XCTAssertEqual(app.records.first?.status, .inProgress, "A later translation must arrive while the first is still pending")
        backlog.reply("等待")
        try await finish.value
        XCTAssertEqual(app.pendingTranslations, 0)
        XCTAssertEqual(app.records.first?.status, .completed)
        XCTAssertEqual(try app.store.load().records.first?.segments, app.records.first?.segments)
    }

    func testStreamingPartialTranslationRemainsProvisionalUntilFinal() async throws {
        for provider in SpeechProvider.allCases {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); WorkflowProtocol.handler = nil }
        let app = app(at: root)
        let record = TranscriptRecord(title: "Draft", source: .microphone, language: "en", speechModel: "Apple SpeechTranscriber")
        app.records = [record]
        var settings = AppSettings(); settings.speechProvider = provider; settings.translate = true; settings.textModel = "test-model"
        settings.cloudDirectTranslation = false
        WorkflowProtocol.handler = { $0.reply("初步译文") }
        var line = TranscriptSegment(start: 0, end: 2, text: "This is an early phrase")
        try await app.saveSegments([], partial: line, recordID: record.id, configuration: settings, textKey: "")
        try await waitUntil { app.records[0].segments[0].translationIsProvisional == true }
        XCTAssertNil(try app.store.load().records.first?.segments.first?.translation, "Do not persist a draft as the final translation")
        WorkflowProtocol.handler = { $0.reply("完整译文") }
        line.text += " followed by the final words."
        try await app.saveSegments([line], recordID: record.id, configuration: settings, textKey: "")
        XCTAssertEqual(app.records[0].segments[0].translation, "初步译文", "Keep the provisional translation visible during revision")
        try await app.finishRecord(record.id, configuration: settings, textKey: "")
        XCTAssertEqual(app.records[0].segments[0].translation, "完整译文")
        XCTAssertNil(app.records[0].segments[0].translationIsProvisional)
        XCTAssertEqual(try app.store.load().records.first?.segments.first?.translation, "完整译文")
        if provider != .nemotron {
            let opening = TranscriptSegment(start: 8, end: 10, text: "The maximum number of.")
            let ending = TranscriptSegment(start: 10.2, end: 12, text: "packets in flight determines the window size.")
            try await app.saveSegments([opening], recordID: record.id, configuration: settings, textKey: "")
            try await app.saveSegments([], partial: ending, recordID: record.id, configuration: settings, textKey: "")
            XCTAssertEqual(app.records[0].segments.count, 2, "A batch or streaming boundary must not become an incomplete short sentence")
            XCTAssertEqual(app.records[0].segments.last?.text, "The maximum number of packets in flight determines the window size.")
            try await app.saveSegments([ending], recordID: record.id, configuration: settings, textKey: "")
            try await app.finishRecord(record.id, configuration: settings, textKey: "")
            XCTAssertEqual(app.records[0].segments.last?.translation, "完整译文")
            var correction = opening; correction.text = "The maximum permitted number of"
            try await app.saveSegments([correction], recordID: record.id, configuration: settings, textKey: "")
            try await app.finishRecord(record.id, configuration: settings, textKey: "")
            XCTAssertEqual(app.records[0].segments.count, 2)
            XCTAssertEqual(app.records[0].segments.last?.text, "The maximum permitted number of packets in flight determines the window size.")
            if provider == .compatible || provider == .gemini {
                settings.cloudDirectTranslation = true
                var direct = TranscriptSegment(start: 20, end: 21, text: "A direct sentence")
                direct.translation = "直译草稿"
                try await app.saveSegments([], partial: direct, recordID: record.id, configuration: settings, textKey: "")
                direct.text += "."; direct.translation = "直译定稿"
                try await app.saveSegments([direct], recordID: record.id, configuration: settings, textKey: "")
                XCTAssertNil(app.records[0].segments.last?.translationIsProvisional)
                XCTAssertEqual(try app.store.load().records.first?.segments.last?.translation, "直译定稿")
            }
        }
        }
    }

    func testRevisedLiveTextCannotReceiveAnOlderTranslation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); WorkflowProtocol.handler = nil }
        let app = app(at: root)
        let record = TranscriptRecord(title: "Revision", source: .microphone, language: "en", speechModel: "whisper")
        app.records = [record]
        var settings = AppSettings(); settings.translate = true; settings.textModel = "test-model"
        let gate = ResponseGate(); WorkflowProtocol.handler = { gate.receive($0) }
        var line = TranscriptSegment(start: 0, end: 2, text: "The rate is 1.5")
        try await app.saveSegments([line], recordID: record.id, configuration: settings, textKey: "")
        try await waitUntil { gate.count == 1 }
        line.text = "The rate is 15"
        try await app.saveSegments([line], recordID: record.id, configuration: settings, textKey: "")
        gate.reply("旧译文")
        try await waitUntil { gate.count == 2 }
        XCTAssertNil(app.records[0].segments[0].translation, "Stale text must never overwrite the correction")
        gate.reply("修正后的译文", index: 1)
        try await app.finishRecord(record.id, configuration: settings, textKey: "")
        XCTAssertEqual(app.records[0].segments[0].translation, "修正后的译文")
        for (before, after) in [("Set it to -10", "Set it to 10"), ("Use C++", "Use C"), ("It is now here", "It is nowhere")] {
            var revised = TranscriptSegment(start: 4, end: 6, text: before)
            WorkflowProtocol.handler = { $0.reply("原译文") }
            try await app.saveSegments([revised], recordID: record.id, configuration: settings, textKey: "")
            try await waitUntil { app.records[0].segments.last?.translation == "原译文" }
            WorkflowProtocol.handler = { $0.reply("更新后的译文") }
            revised.text = after
            try await app.saveSegments([revised], recordID: record.id, configuration: settings, textKey: "")
            try await app.finishRecord(record.id, configuration: settings, textKey: "")
            XCTAssertEqual(app.records[0].segments.last?.translation, "更新后的译文", "A meaningful symbol or word boundary change must invalidate the old translation")
            XCTAssertEqual(try app.store.load().records.first?.segments.last?.translation, "更新后的译文")
        }
    }

    func testRetranslationIsAtomicAndUsesRecordedLanguage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); WorkflowProtocol.handler = nil }
        let app = app(at: root)
        var record = TranscriptRecord(title: "Saved", source: .file, language: "en", speechModel: "whisper")
        let imported = root.appendingPathComponent("original.wav")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("source".utf8).write(to: imported)
        record.sourcePath = imported.path
        record.status = .completed; record.targetLanguage = "zh"
        var first = TranscriptSegment(start: 0, end: 1, text: "Hello")
        first.translation = "你好"
        var second = TranscriptSegment(start: 1, end: 2, text: "Goodbye")
        second.translation = "再见"
        record.segments = [first, second]
        app.records = [record]; try app.store.save(record)
        let saved = try app.store.load().records.first
        app.settings.sourceLanguage = "en"; app.settings.targetLanguage = "fr"; app.settings.textModel = "test-model"
        var requests = 0
        WorkflowProtocol.handler = { request in
            requests += 1
            request.reply("Bonjour", status: requests == 1 ? 200 : 503)
        }
        app.postProcess(record, summary: false)
        try await waitUntil { !app.busy }
        XCTAssertNotNil(app.error)
        XCTAssertEqual(app.records.first?.segments, record.segments, "A failed replacement must retain all previous translations")
        XCTAssertEqual(app.records.first?.targetLanguage, "zh")
        XCTAssertEqual(try app.store.load().records.first, saved)

        app.error = nil
        app.settings.sourceLanguage = "fr"
        WorkflowProtocol.handler = { $0.reply("French translation") }
        app.postProcess(record, summary: false)
        try await waitUntil { !app.busy }
        XCTAssertNil(app.error)
        XCTAssertEqual(app.records.first?.segments.map(\.translation), ["French translation", "French translation"])
        XCTAssertEqual(app.records.first?.targetLanguage, "fr")
        XCTAssertEqual(try app.store.load().records.first?.segments, app.records.first?.segments)

        let translated = try XCTUnwrap(app.records.first)
        let cancelled = ResponseGate()
        WorkflowProtocol.handler = { cancelled.receive($0) }
        app.settings.targetLanguage = "de"
        app.postProcess(translated, summary: false)
        try await waitUntil { cancelled.count == 1 }
        app.cancel()
        try await waitUntil { !app.busy }
        XCTAssertNil(app.error)
        XCTAssertEqual(app.records.first, translated, "Cancelling must preserve the earlier translation")
        XCTAssertEqual(try app.store.load().records.first?.segments, translated.segments)

        // Remote file and history translation share four bounded lanes; replies may finish out of order.
        app.settings.textBaseURL = "https://translation.example/v1"
        try await KeychainStore.save("fixture", endpoint: app.settings.textEndpoint)
        defer { Task { try? await KeychainStore.save("", endpoint: "https://translation.example/v1") } }
        record.segments = (0..<6).map { TranscriptSegment(start: Double($0), end: Double($0 + 1), text: "Sentence \($0)") }
        record.segments[0].translationIsProvisional = true
        app.records = [record]; try app.store.save(record)
        let parallel = ResponseGate()
        WorkflowProtocol.handler = { parallel.receive($0) }
        app.postProcess(record, summary: false)
        try await waitUntil { parallel.count == 4 }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(parallel.count, 4)
        for i in (0..<4).reversed() { try parallel.replyEcho(index: i) }
        try await waitUntil { parallel.count == 6 }
        for i in (4..<6).reversed() { try parallel.replyEcho(index: i) }
        try await waitUntil { !app.busy }
        XCTAssertNil(app.error)
        XCTAssertEqual(app.records[0].segments.map(\.translation), record.segments.map { "Translated: " + $0.text })
        XCTAssertEqual(try app.store.load().records.first?.segments, app.records[0].segments)
        let previous = app.records[0]
        let failed = ResponseGate(); WorkflowProtocol.handler = { failed.receive($0) }
        app.postProcess(previous, summary: false)
        try await waitUntil { failed.count == 4 }
        failed.last?.reply("limited", status: 429)
        try await waitUntil { !app.busy }
        XCTAssertNotNil(app.error)
        XCTAssertEqual(app.records[0], previous)
        app.error = nil
        let cancelParallel = ResponseGate(); WorkflowProtocol.handler = { cancelParallel.receive($0) }
        app.postProcess(previous, summary: false)
        try await waitUntil { cancelParallel.count == 4 }
        app.cancel(); try await waitUntil { !app.busy }
        XCTAssertEqual(app.records[0], previous)
        XCTAssertEqual(cancelParallel.count, 4)
        let fileGate = ResponseGate(); WorkflowProtocol.handler = { fileGate.receive($0) }
        app.records = [record]
        app.settings.translate = true
        let configuration = app.settings, lines = record.segments
        app.records[0].segments = []
        let feed = Task { try await app.saveSegments(lines, recordID: record.id, configuration: configuration, textKey: "fixture") }
        try await waitUntil { fileGate.count == 4 }
        for i in (0..<4).reversed() { try fileGate.replyEcho(index: i) }
        try await waitUntil { fileGate.count == 6 }
        for i in (4..<6).reversed() { try fileGate.replyEcho(index: i) }
        try await feed.value
        XCTAssertEqual(app.records[0].segments.map(\.translation), lines.map { "Translated: " + $0.text })
        XCTAssertEqual(try app.store.load().records.first?.segments, app.records[0].segments)
        app.renameRecord(record.id, title: "New transcript title")
        XCTAssertEqual(try Data(contentsOf: imported), Data("source".utf8))
        XCTAssertEqual(app.records[0].sourcePath, imported.path)

        app.settings.textBaseURL = "http://127.0.0.1:11434/v1"
        var recorded = app.records[0]; recorded.source = .microphone; recorded.hasRecording = true
        recorded.recordingDirectory = root.appendingPathComponent("Audio").path
        recorded.recordingFilename = AppPaths.recordingFilename(for: recorded)
        let audio = app.paths.recording(recorded)
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("recording".utf8).write(to: audio)
        app.records = [recorded]; try app.store.save(recorded)
        WorkflowProtocol.handler = { $0.reply("{\"title\":\"Network lecture\",\"summary\":\"Notes\"}") }
        app.postProcess(recorded, summary: true)
        try await waitUntil { !app.busy }
        XCTAssertNil(app.error)
        XCTAssertEqual(app.records[0].title, "Network lecture")
        XCTAssertTrue(app.paths.recording(app.records[0]).lastPathComponent.hasPrefix("Network lecture · "))
        XCTAssertEqual(try Data(contentsOf: app.paths.recording(app.records[0])), Data("recording".utf8))
        var summarySettings = app.settings; summarySettings.summarize = true
        WorkflowProtocol.handler = { $0.reply("{\"title\":\"Final summary title\",\"summary\":\"Notes\"}") }
        try await app.finishRecord(record.id, configuration: summarySettings, textKey: "")
        XCTAssertTrue(app.paths.recording(app.records[0]).lastPathComponent.hasPrefix("Final summary title · "))
        XCTAssertEqual(try app.store.load().records.first?.recordingFilename, app.records[0].recordingFilename)
    }

    func testRegeneratingSummaryOnlyClearsResolvedErrors() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); WorkflowProtocol.handler = nil }
        let app = app(at: root)
        app.settings.textBaseURL = "http://127.0.0.1:9/v1"; app.settings.textModel = "test-model"
        WorkflowProtocol.handler = { $0.reply(#"{"title":"New title","summary":"Saved summary"}"#) }
        let failure = LocalizedText("The microphone changed or disconnected. Select a microphone and start a new recording.")
        let cloudWarning = LocalizedText("Cloud speech ended before all audio was confirmed. The received text was retained.")
        let summaryError = LocalizedText(error: AppError("Request failed."), context: "Summary failed: ")
        let renameError = LocalizedText(error: AppError("The recording is unavailable. Reconnect its drive before renaming."),
                                        context: "Recording could not be renamed: ")
        let cases: [(RecordStatus, LocalizedText, Bool, LocalizedText?)] = [
            (.failed, failure, false, failure),
            (.failed, failure, true, failure),
            (.completed, cloudWarning, false, cloudWarning),
            (.completed, summaryError, false, nil),
            (.completed, renameError, false, nil),
            (.completed, summaryError, true, renameError),
        ]
        for (status, error, missingAudio, expected) in cases {
            var record = TranscriptRecord(title: "Original", source: .microphone, language: "en", speechModel: "test")
            record.status = status; record.error = error; record.hasRecording = missingAudio
            record.segments = [TranscriptSegment(start: 0, end: 1, text: "Captured speech.")]
            app.records = [record]; try app.store.save(record); app.error = nil
            app.postProcess(record, summary: true)
            try await waitUntil { !app.busy }
            let saved = try XCTUnwrap(app.store.load().records.first { $0.id == record.id })
            XCTAssertEqual(saved.status, status); XCTAssertEqual(saved.error, expected)
            XCTAssertEqual(saved.title, missingAudio ? "Original" : "New title")
            XCTAssertEqual(saved.summary, "Saved summary")
            XCTAssertEqual(app.error, missingAudio && status == .failed ? renameError : nil)
        }
    }

    func testDirectSpeechUpdatesPersistWithoutCallingTextService() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); WorkflowProtocol.handler = nil }
        let app = app(at: root)
        let record = TranscriptRecord(title: "Cloud", source: .system, language: "en", speechModel: "gpt-realtime-translate")
        app.records = [record]; app.activeRecordID = record.id
        var settings = AppSettings(); settings.speechProvider = .compatible; settings.translate = true
        WorkflowProtocol.handler = { _ in XCTFail("Direct translation must not require or call the text service") }
        var line = TranscriptSegment(start: 5, end: 6, text: "Hello", estimated: true)
        try await app.saveSegments([], partial: line, recordID: record.id, configuration: settings, textKey: "")
        line.translation = "你好"; line.text = "Hello."; line.start = 0; line.end = 7
        try await app.saveSegments([line], recordID: record.id, configuration: settings, textKey: "")
        XCTAssertEqual(app.records[0].segments, [line])
        let silent = TranscriptSegment(start: 8, end: 9, text: "")
        try await app.saveSegments([silent], recordID: record.id, configuration: settings, textKey: "")
        try await app.finishRecord(record.id, configuration: settings, textKey: "")
        XCTAssertEqual(app.records[0].segments, [line])
        XCTAssertEqual(app.pendingTranslations, 0)
        XCTAssertEqual(try app.store.load().records.first?.segments, [line])
    }

    func testCaptionsAreEmptyWhenIdleAndNeverShowFiles() throws {
        let root = temporaryRoot()
        let app = app(at: root)
        var live = TranscriptRecord(title: "Live", source: .microphone, language: "en", speechModel: "nemotron-en-0.6b")
        live.segments = [TranscriptSegment(start: 0, end: 1, text: "Last words of the session")]
        app.records = [live]; app.activeRecordID = live.id
        for phase: SessionPhase in [.recording, .paused, .finishing] {
            app.phase = phase
            XCTAssertEqual(app.currentCaption?.text, "Last words of the session", "\(phase)")
        }
        app.records[0].segments += (1...4).map { TranscriptSegment(start: Double($0), end: Double($0 + 1), text: "Sentence \($0)") }
        XCTAssertEqual(app.captionSegments.map(\.text), ["Sentence 2", "Sentence 3", "Sentence 4"])
        app.settings.captionSentenceCount = 1
        XCTAssertEqual(app.captionSegments.map(\.text), ["Sentence 4"])
        app.settings.captionSentenceCount = 8
        XCTAssertEqual(app.captionSegments.count, 5)
        app.phase = .idle
        XCTAssertTrue(app.captionSegments.isEmpty)
        XCTAssertNil(app.currentCaption, "An ended session must not linger in idle captions")
        var file = TranscriptRecord(title: "Lecture", source: .file, language: "en", speechModel: "whisper")
        file.segments = [TranscriptSegment(start: 0, end: 1, text: "File text")]
        app.records.append(file); app.activeRecordID = file.id
        for phase: SessionPhase in [.files, .finishing, .idle] {
            app.phase = phase
            XCTAssertNil(app.currentCaption, "File transcription never drives the captions (\(phase))")
        }
    }

    func testSilentFileKeepsItsDurationAfterTranscription() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = app(at: root)
        defer { try? FileManager.default.removeItem(at: root); WorkflowProtocol.handler = nil }
        let audio = root.appendingPathComponent("silence.wav")
        try WaveEncoder.encode([Float](repeating: 0, count: 32_000)).write(to: audio)
        app.settings.speechProvider = .compatible
        app.settings.speechBaseURL = "http://127.0.0.1:9/v1"
        WorkflowProtocol.handler = { $0.replyJSON(["text": ""]) }
        app.addFiles([audio]); app.startQueue()
        try await waitUntil { !app.busy }
        let record = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(record.status, .completed)
        XCTAssertTrue(record.segments.isEmpty)
        XCTAssertEqual(record.duration, 2, accuracy: 0.001)
    }

    func testFileQueueReportsProgressStagesThenClears() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); WorkflowProtocol.handler = nil }
        let audio = root.appendingPathComponent("lecture.wav")
        try WaveEncoder.encode([Float](repeating: 0.05, count: 32_000)).write(to: audio)
        let app = app(at: root)
        // A loopback speech and text service needs no key; the protocol stub answers both.
        app.settings.speechProvider = .compatible; app.settings.speechBaseURL = "http://127.0.0.1:9/v1"
        app.settings.textBaseURL = "http://127.0.0.1:9/v1"; app.settings.textModel = "test-model"
        app.settings.translate = true; app.settings.targetLanguage = "zh"
        let gate = ResponseGate()
        WorkflowProtocol.handler = { gate.receive($0) }
        app.addFiles([audio])
        app.startQueue()

        try await waitUntil { gate.count == 1 }
        let run = try XCTUnwrap(app.fileRun)
        XCTAssertEqual(run.stage, .transcribing); XCTAssertEqual(run.fileName, "lecture.wav")
        XCTAssertEqual(run.duration, 2, accuracy: 0.05); XCTAssertEqual(run.processed, 0)
        XCTAssertEqual(app.queue.first?.recordID, run.recordID)
        let stored = try XCTUnwrap(app.store.load().records.first { $0.id == run.recordID })
        XCTAssertTrue(stored.segments.isEmpty)
        XCTAssertEqual(stored.duration, 2, accuracy: 0.001, "Even an import without recognized speech has a duration")
        XCTAssertNil(app.currentCaption, "A file being transcribed never drives the captions")
        XCTAssertTrue(gate.last?.request.url?.path.hasSuffix("audio/transcriptions") == true)
        gate.last?.replyJSON(["text": "A sentence from the file."])

        try await waitUntil { gate.count == 2 }
        XCTAssertEqual(app.fileRun?.stage, .translating, "Translating a finished chunk is its own stage")
        XCTAssertEqual(app.records.first?.segments.first?.text, "A sentence from the file.")
        gate.last?.reply("文件里的一句话。")

        try await waitUntil { !app.busy }
        XCTAssertNil(app.fileRun, "The progress clears when the queue stops")
        XCTAssertEqual(app.queue.first?.status, .completed)
        XCTAssertEqual(app.records.first?.segments.first?.translation, "文件里的一句话。")
        app.deleteRecord(run.recordID)
        let queued = try XCTUnwrap(app.queue.first)
        XCTAssertNil(queued.recordID, "The queue must stop offering to open a deleted transcript")
        XCTAssertEqual(queued.status, .completed); XCTAssertEqual(queued.url, audio)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertTrue(try app.store.load().records.isEmpty)
    }

    func testStoppingDuringTheSummaryKeepsTheFinishedTranscript() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); WorkflowProtocol.handler = nil }
        let app = app(at: root)
        app.settings.speechProvider = .compatible; app.settings.speechBaseURL = "http://127.0.0.1:9/v1"
        app.settings.textBaseURL = "http://127.0.0.1:9/v1"; app.settings.textModel = "test-model"
        app.settings.summarize = true
        for stoppedDuringSummary in [true, false] {
            let audio = root.appendingPathComponent(stoppedDuringSummary ? "summary.wav" : "speech.wav")
            try WaveEncoder.encode([Float](repeating: 0.05, count: 32_000)).write(to: audio)
            let gate = ResponseGate()
            WorkflowProtocol.handler = { gate.receive($0) }
            app.addFiles([audio])
            app.startQueue()
            try await waitUntil { gate.count == 1 }
            if stoppedDuringSummary {
                gate.last?.replyJSON(["text": "Every word of the file."])
                try await waitUntil { gate.count == 2 }
                XCTAssertEqual(app.fileRun?.stage, .summarizing)
            }
            app.cancel()
            try await waitUntil { !app.busy }
            let item = try XCTUnwrap(app.queue.last)
            let record = try XCTUnwrap(app.store.load().records.first { $0.id == item.recordID })
            if stoppedDuringSummary {
                // Only the summary was left. The transcript is whole and does not ask to be transcribed again.
                XCTAssertEqual(record.status, .completed)
                XCTAssertEqual(record.segments.map(\.text), ["Every word of the file."])
                XCTAssertNil(record.summary)
                XCTAssertEqual(item.status, .completed)
            } else {
                XCTAssertEqual(record.status, .interrupted, "Stopped while transcribing, it is still marked as unfinished")
                XCTAssertEqual(item.status, .cancelled)
            }
        }
    }

    func testModelMenuOffersWhatIsInstalledAndSwitchesInOneStep() throws {
        let root = temporaryRoot()
        let app = app(at: root)
        try app.paths.prepare()
        for name in ["ggml-tiny.bin", "ggml-base.bin"] { try Data([0]).write(to: app.paths.models.appendingPathComponent(name)) }
        app.settings.speechProvider = .whisper; app.settings.modelPath = ""
        XCTAssertEqual(app.speechModelChoices.map(\.title), ["Tiny", "Base"], "Only downloaded models are offered in place")
        XCTAssertFalse(app.modelReady)
        let base = app.paths.models.appendingPathComponent("ggml-base.bin").path
        app.selectedSpeechModel = base
        XCTAssertEqual(app.settings.modelPath, base)
        XCTAssertTrue(app.modelReady); XCTAssertNil(app.blocker(live: true))
        let custom = root.appendingPathComponent("custom.bin")
        try Data([0]).write(to: custom)
        app.settings.modelPath = custom.path
        XCTAssertEqual(app.speechModelChoices.last?.id, custom.path, "A model chosen from disk stays selectable")
        app.settings.speechProvider = .nemotron
        XCTAssertTrue(app.speechModelChoices.isEmpty); XCTAssertNotNil(app.blocker(live: true))
        app.settings.speechProvider = .compatible; app.settings.speechModelOverride = "my-model"
        XCTAssertEqual(app.speechModelChoices.count, OpenAITranscriptionModel.allCases.count + 1)
        XCTAssertEqual(app.speechModelChoices.last?.id, "my-model", "A model named for another server is listed and stays in use")
        app.selectedSpeechModel = "whisper-1"
        XCTAssertEqual(app.settings.effectiveSpeechModel, "whisper-1")
        XCTAssertNil(app.settings.speechModelOverride, "Choosing a listed model clears a custom name")
        app.settings.speechProvider = .gemini
        XCTAssertEqual(app.selectedSpeechModel, "gemini-transcribe-1")
        XCTAssertEqual(app.speechModelChoices.map(\.id), ["gemini-transcribe-1", "gemini-3.5-transcribe"])
        XCTAssertEqual(app.speechModelChoices.map(\.title), ["gemini-transcribe-1", L("%@ (legacy)", "gemini-3.5-transcribe")],
                       "The newer model comes first and the older one is marked")
        app.selectedSpeechModel = "gemini-3.5-transcribe"
        XCTAssertEqual(app.settings.effectiveGeminiSpeechModel, "gemini-3.5-transcribe", "The older model stays selectable")
        XCTAssertEqual(app.selectedSpeechModel, "gemini-3.5-transcribe")

        // The menu: each engine with its installed or offered models; an engine without a choice is one entry, and one
        // with nothing installed is reached through Settings.
        app.settings.speechProvider = .whisper; app.settings.modelPath = base
        let files = app.speechMenu(live: false)
        XCTAssertEqual(files.map(\.engine), [.appleSpeech, .whisper, .compatible, .gemini])
        XCTAssertEqual(files[0].models, [])
        XCTAssertEqual(app.speechChoice(live: false), SpeechChoice(engine: .whisper, model: base))
        XCTAssertEqual(app.speechTitle(live: false).engine, "Whisper")
        XCTAssertEqual(app.speechTitle(live: false).model, "Base", "The engine, then its model in the quieter tone")
        app.selectSpeech(SpeechChoice(engine: .gemini, model: "gemini-transcribe-1"), live: false)
        XCTAssertEqual(app.settings.speechProvider, .gemini)
        XCTAssertEqual(app.settings.effectiveGeminiSpeechModel, "gemini-transcribe-1", "One choice sets the engine and its model")
        XCTAssertEqual(app.speechTitle(live: false).engine, "gemini-transcribe-1", "A model that says its engine stands alone")
        XCTAssertNil(app.speechTitle(live: false).model)
        // Live sessions use the online engines' live models; a service with one live model is one entry.
        app.settings.speechBaseURL = "https://api.openai.com/v1"
        let live = app.speechMenu(live: true)
        XCTAssertFalse(live.contains { $0.engine == .cohere })
        XCTAssertEqual(live.first { $0.engine == .compatible }?.models, [])
        XCTAssertEqual(live.first { $0.engine == .gemini }?.models.map(\.id), GeminiSpeechModels.liveTranscription)
        app.selectSpeech(SpeechChoice(engine: .compatible), live: true)
        XCTAssertEqual(app.speechChoice(live: true), SpeechChoice(engine: .compatible))
        XCTAssertEqual(app.speechTitle(live: true).engine, "OpenAI")
        XCTAssertNil(app.speechTitle(live: true).model)
    }

    /// Settings has no "Use" button: downloads choose their model, and deleting the model in use moves the engine to
    /// another model of its own that is installed, or leaves it waiting for a download.
    func testDeletingTheModelInUseFallsBackToAnotherOfTheSameEngine() throws {
        let app = app(at: temporaryRoot())
        try app.paths.prepare()
        for name in ["ggml-tiny.bin", "ggml-base.bin"] { try Data([0]).write(to: app.paths.models.appendingPathComponent(name)) }
        let tiny = app.paths.models.appendingPathComponent("ggml-tiny.bin"), base = app.paths.models.appendingPathComponent("ggml-base.bin")
        app.settings.speechProvider = .whisper; app.settings.modelPath = tiny.path
        app.deleteModel(at: tiny, of: .whisper)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tiny.path))
        XCTAssertEqual(app.settings.modelPath, base.path)
        app.deleteModel(at: base, of: .whisper)
        XCTAssertEqual(app.settings.modelPath, "")
        XCTAssertEqual(app.blocker(live: true)?.text.rendered(language: .english), "Download a model to start.")

        // Files of the right sizes stand in for both Nemotron models.
        for item in NemotronModel.catalog {
            let folder = item.directory(in: app.paths.models)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in item.files {
                let url = folder.appendingPathComponent(file.name)
                XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
                let handle = try FileHandle(forWritingTo: url)
                try handle.truncate(atOffset: UInt64(file.bytes)); try handle.close()
            }
        }
        let english = NemotronModel.catalog[0], multilingual = NemotronModel.catalog[1]
        app.settings.speechProvider = .nemotron; app.settings.nemotronModelID = english.id
        app.deleteModel(at: english.directory(in: app.paths.models), of: .nemotron)
        XCTAssertEqual(app.settings.nemotronModelID, multilingual.id)
        XCTAssertTrue(app.modelReady)
        app.deleteModel(at: multilingual.directory(in: app.paths.models), of: .nemotron)
        XCTAssertFalse(app.modelReady)
    }

    func testCohereIsOfferedForFilesAndNotForLiveSessions() async throws {
        let root = temporaryRoot()
        let app = app(at: root)
        XCTAssertFalse(SpeechProvider.choices(live: true, current: .nemotron).contains(.cohere))
        XCTAssertTrue(SpeechProvider.choices(live: true, current: .cohere).contains(.cohere), "The engine in use is never missing from its picker")
        XCTAssertEqual(SpeechProvider.choices(live: false, current: .nemotron), [.appleSpeech, .nemotron, .fluidAudio, .whisper, .cohere, .compatible, .gemini],
                       "Engines on this Mac come first, then the online services")

        app.settings.speechProvider = .cohere
        XCTAssertFalse(app.canStart(live: false))
        XCTAssertEqual(app.blocker(live: false)?.text.rendered(language: .english), "Download a model to start.")
        XCTAssertEqual(app.blocker(live: false)?.action, .settings(.speech, .cohere), "The notice opens Settings on the engine's models")
        XCTAssertTrue(app.speechModelChoices.isEmpty)
        // Files of the right sizes stand in for the model.
        let folder = CohereModel.pinned.directory(in: app.paths.models)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in CohereModel.pinned.files {
            let url = folder.appendingPathComponent(file.name)
            XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(file.bytes)); try handle.close()
        }
        XCTAssertTrue(app.canStart(live: false)); XCTAssertNil(app.blocker(live: false))
        XCTAssertEqual(app.speechModelChoices.map(\.id), [app.selectedSpeechModel])
        XCTAssertFalse(app.canStart(live: true))
        XCTAssertNotNil(app.blocker(live: true))
        // The menu's shortcut starts a session without asking canStart.
        app.startLive()
        try await waitUntil { !app.busy }
        XCTAssertEqual(app.error?.rendered(language: .english), "Choose another engine for live transcription; Cohere Transcribe works with files only.")
        XCTAssertTrue(app.records.isEmpty)
    }

    func testInterimTextIsWrittenLazilyAndFinalTextImmediately() async throws {
        let root = temporaryRoot()
        let app = app(at: root)
        let record = TranscriptRecord(title: "Live", source: .microphone, language: "en", speechModel: "gpt-live-transcribe")
        app.records = [record]; app.activeRecordID = record.id; try app.store.save(record)
        let settings = AppSettings()
        var line = TranscriptSegment(start: 0, end: 1, text: "Hel", estimated: true)
        try await app.saveSegments([], partial: line, recordID: record.id, configuration: settings, textKey: "")
        XCTAssertEqual(app.records[0].segments.map(\.text), ["Hel"])
        XCTAssertEqual(try app.store.load().records.first?.segments.count, 0, "Interim text is coalesced instead of rewriting the record on every delta")
        line.text = "Hello."
        try await app.saveSegments([line], recordID: record.id, configuration: settings, textKey: "")
        XCTAssertEqual(try app.store.load().records.first?.segments, [line], "Final text is written immediately")
        try await app.saveSegments([], partial: TranscriptSegment(start: 2, end: 3, text: "Nex", estimated: true), recordID: record.id, configuration: settings, textKey: "")
        try await waitUntil { (try? app.store.load().records.first?.segments.count) == 2 }
        XCTAssertEqual(try app.store.load().records.first?.segments.last?.text, "Nex", "A lone interim update still reaches the disk within about a second")
    }

    func testAMissingKeyIsNamedBeforeTheSessionStarts() async throws {
        let root = temporaryRoot()
        let app = app(at: root)
        app.settings.speechProvider = .gemini
        try await KeychainStore.save("", endpoint: app.settings.speechEndpoint)
        await app.refreshSavedKeys()
        XCTAssertEqual(app.keyIssue(live: true)?.text.rendered(language: .english), "Add an API key for Gemini.")
        XCTAssertEqual(app.keyIssue(live: true)?.page, .speech)
        XCTAssertEqual(app.blocker(live: true)?.action, .settings(.speech, .gemini))
        XCTAssertFalse(app.canStart(live: true)); XCTAssertFalse(app.canStart(live: false))
        try await KeychainStore.save("test-key", endpoint: app.settings.speechEndpoint)
        defer { Task { try? await KeychainStore.save("", endpoint: "https://generativelanguage.googleapis.com/v1beta") } }
        await app.refreshSavedKeys()
        XCTAssertNil(app.keyIssue(live: true)); XCTAssertTrue(app.canStart(live: true))
        // A summary needs the text service's key too; a local service needs none.
        app.settings.summarize = true; app.settings.textBaseURL = "https://api.openai.com/v1"; app.settings.textModel = "gpt-6.1-sol"
        try await KeychainStore.save("", endpoint: app.settings.textEndpoint)
        await app.refreshSavedKeys()
        XCTAssertEqual(app.keyIssue(live: false)?.page, .text)
        app.settings.textBaseURL = "http://127.0.0.1:11434/v1"
        await app.refreshSavedKeys()
        XCTAssertNil(app.keyIssue(live: false))
    }

    func testStartWaitsForTheModelsTheSessionNeeds() throws {
        let root = temporaryRoot()
        let app = app(at: root)
        app.settings.speechProvider = .compatible; app.settings.speechBaseURL = "https://api.openai.com/v1"
        XCTAssertTrue(app.canStart(live: true)); XCTAssertNil(app.blocker(live: true))
        app.settings.summarize = true; app.settings.textModel = ""
        XCTAssertFalse(app.canStart(live: true), "A summary needs a text model before the session starts")
        app.settings.summarize = false; app.settings.translate = true
        XCTAssertTrue(app.canStart(live: true), "Live direct translation needs only the speech service")
        XCTAssertFalse(app.canStart(live: false), "File translation needs the text model")
        app.settings.textModel = "gpt-6.1-sol"
        XCTAssertTrue(app.canStart(live: false))
        app.settings.speechProvider = .whisper; app.settings.modelPath = ""
        XCTAssertFalse(app.canStart(live: true))
        XCTAssertEqual(app.blocker(live: true)?.text.rendered(language: .english), "Download a model to start.")
        app.settings.modelPath = root.appendingPathComponent("missing.bin").path
        XCTAssertEqual(app.blocker(live: true)?.text.rendered(language: .english), "The model file is missing; choose another model.")
        XCTAssertEqual(app.blocker(live: true)?.action, .settings(.speech, .whisper))
        app.settings.speechProvider = .compatible; app.settings.textProvider = .apple
        app.settings.cloudDirectTranslation = false
        XCTAssertEqual(app.canStart(live: true), NativeAppleText.availabilityIssue == nil)
        XCTAssertEqual(app.textIssue(live: false), NativeAppleText.availabilityIssue)
        app.settings.translate = false
        XCTAssertTrue(app.canStart(live: true), "Unavailable text intelligence must not block transcription by itself")
    }

    func testDirectTranslationIsSavedLineByLineAndSurvivesASessionThatEndsBadly() async throws {
        for provider in [SpeechProvider.compatible, .gemini] {
            let root = temporaryRoot()
            let app = app(at: root)
            let record = TranscriptRecord(title: "Direct", source: .microphone, language: "en", speechModel: "live")
            app.records = [record]; try app.store.save(record)
            var settings = AppSettings(); settings.speechProvider = provider; settings.translate = true
            XCTAssertTrue(settings.usesDirectSpeechTranslation)
            // The speech service sends each line as it grows and only says "final" when the session closes.
            var first = TranscriptSegment(start: 0, end: 4, text: "The first sentence.")
            first.translation = "第一句。"
            var second = TranscriptSegment(start: 6, end: 9, text: "The second")
            second.translation = "第二"
            try await app.saveSegments([], partial: first, recordID: record.id, configuration: settings, textKey: "")
            XCTAssertEqual(app.records[0].segments[0].translationIsProvisional, true, "The line still growing is marked as such")
            try await app.saveSegments([], partial: second, recordID: record.id, configuration: settings, textKey: "")
            XCTAssertEqual(app.records[0].segments.map(\.text), ["The first sentence.", "The second"])
            XCTAssertNil(app.records[0].segments[0].translationIsProvisional, "A line the stream has moved on from is settled")
            XCTAssertEqual(app.records[0].segments[0].translation, "第一句。")
            XCTAssertEqual(app.records[0].segments[1].translationIsProvisional, true)
            second.text += " sentence."; second.translation = "第二句。"
            try await app.saveSegments([], partial: second, recordID: record.id, configuration: settings, textKey: "")
            // The interim save, at most a second later, already holds the settled line's translation:
            // a connection that drops before the session closes no longer takes it along.
            try await Task.sleep(for: .milliseconds(1300))
            let saved = try XCTUnwrap(app.store.load().records.first)
            XCTAssertEqual(saved.segments.map(\.text), ["The first sentence.", "The second sentence."])
            XCTAssertEqual(saved.segments[0].translation, "第一句。")
            XCTAssertNil(saved.segments[1].translation, "Only the line still being written waits for its end")
            // A clean close then makes the last line final as well.
            try await app.saveSegments([first, second], recordID: record.id, configuration: settings, textKey: "")
            XCTAssertEqual(try app.store.load().records.first?.segments.map(\.translation), ["第一句。", "第二句。"])
            XCTAssertTrue(app.records[0].segments.allSatisfy { $0.translationIsProvisional == nil })
        }
    }

    func testLinesFromTwoConnectionsAtAHandOverAreKeptOnceEach() async throws {
        // The connection being retired is still sending the end of its sentence while the new one starts the
        // next: first with that sentence still open, then with it finished before the new one begins.
        for finishedFirst in [false, true] {
            let root = temporaryRoot()
            let app = app(at: root)
            let record = TranscriptRecord(title: "Direct", source: .system, language: "en", speechModel: "gemini-4-live-translate")
            app.records = [record]; try app.store.save(record)
            var settings = AppSettings(); settings.speechProvider = .gemini; settings.translate = true
            var old = TranscriptSegment(start: 0, end: 4, text: finishedFirst ? "Before the hand-over." : "Before the hand", estimated: true)
            old.translation = finishedFirst ? "交接之前。" : "交接"
            var new = TranscriptSegment(start: 5, end: 7, text: "After", estimated: true); new.translation = "之后"
            try await app.saveSegments([], partial: old, recordID: record.id, configuration: settings, textKey: "")
            try await app.saveSegments([], partial: new, recordID: record.id, configuration: settings, textKey: "")
            old.text = "Before the hand-over."; old.translation = "交接之前。"
            try await app.saveSegments([], partial: old, recordID: record.id, configuration: settings, textKey: "")
            new.text = "After the hand-over."; new.translation = "交接之后。"
            try await app.saveSegments([], partial: new, recordID: record.id, configuration: settings, textKey: "")
            // The retired connection ends with its line final, then the session closes with the other.
            try await app.saveSegments([old], recordID: record.id, configuration: settings, textKey: "")
            try await app.saveSegments([new], recordID: record.id, configuration: settings, textKey: "")
            let saved = try XCTUnwrap(app.store.load().records.first)
            // A sentence still open when the next began is kept with it on one line, as in any live session.
            XCTAssertEqual(saved.segments.map(\.text), finishedFirst ? ["Before the hand-over.", "After the hand-over."]
                                                                    : ["Before the hand-over. After the hand-over."])
            XCTAssertEqual(saved.segments.compactMap(\.translation).joined(), "交接之前。交接之后。", "Each translation once")
            XCTAssertTrue(saved.segments.allSatisfy { $0.translationIsProvisional == nil })
        }
    }

    func testStopAndSaveDoesNotWaitOutATextServiceThatStoppedAnswering() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); WorkflowProtocol.handler = nil }
        let app = app(at: root)
        var record = TranscriptRecord(title: "Live", source: .microphone, language: "en", speechModel: "nemotron-en-0.6b")
        record.targetLanguage = "zh"
        // The speech service left a notice about the last sentence before the session's text work began.
        let notice = LocalizedText("The translation service did not confirm the final output. Review the last sentence.")
        record.error = notice
        app.records = [record]; app.activeRecordID = record.id; try app.store.save(record)
        var settings = AppSettings()
        settings.translate = true; settings.summarize = true; settings.textModel = "test-model"
        app.translationPatience = .milliseconds(150)
        let gate = ResponseGate()
        WorkflowProtocol.handler = { gate.receive($0) }
        try await app.saveSegments([TranscriptSegment(start: 0, end: 1, text: "Answered")], recordID: record.id, configuration: settings, textKey: "")
        try await waitUntil { gate.count == 1 }
        gate.reply("已回答")
        try await waitUntil { app.records.first?.segments.first?.translation == "已回答" }
        // From here on the service accepts requests and never answers them.
        for index in 1...3 {
            let line = TranscriptSegment(start: Double(index), end: Double(index) + 1, text: "Unanswered \(index)")
            try await app.saveSegments([line], recordID: record.id, configuration: settings, textKey: "")
        }
        try await waitUntil { gate.count == 3 }
        XCTAssertEqual(app.pendingTranslations, 3, "Two on their way and one waiting")
        let started = Date()
        try await app.finishRecord(record.id, configuration: settings, textKey: "")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "The end of a session does not last as long as the requests take to time out")
        let saved = try XCTUnwrap(app.records.first)
        XCTAssertEqual(saved.status, .completed)
        XCTAssertEqual(saved.segments.map(\.text), ["Answered", "Unanswered 1", "Unanswered 2", "Unanswered 3"])
        XCTAssertEqual(saved.segments.first?.translation, "已回答")
        XCTAssertNil(saved.segments.first?.translationError)
        for line in saved.segments.dropFirst() {
            XCTAssertNil(line.translation)
            XCTAssertNotNil(line.translationError, "A line left untranslated says so, and can be translated later")
        }
        XCTAssertEqual(app.pendingTranslations, 0)
        XCTAssertEqual(gate.count, 3, "No summary is asked of a service that is not answering")
        XCTAssertNil(saved.summary)
        // The earlier notice stays on the transcript; the missing summary is reported beside it.
        XCTAssertEqual(saved.error, notice)
        XCTAssertEqual(app.error?.context, "Summary failed: ")
        XCTAssertEqual(try app.store.load().records.first?.segments, saved.segments)
        XCTAssertEqual(try app.store.load().records.first?.error, notice)

        // With nothing on the transcript yet, a failed summary is what it carries.
        var plain = TranscriptRecord(title: "Plain", source: .microphone, language: "en", speechModel: "nemotron-en-0.6b")
        plain.segments = [TranscriptSegment(start: 0, end: 1, text: "Text")]
        app.records = [plain]; try app.store.save(plain)
        app.error = nil
        settings.translate = false
        WorkflowProtocol.handler = { $0.reply("unavailable", status: 503) }
        try await app.finishRecord(plain.id, configuration: settings, textKey: "")
        XCTAssertEqual(app.records.first?.status, .completed)
        XCTAssertEqual(app.records.first?.error?.context, "Summary failed: ")
        XCTAssertNil(app.error)
    }

    func testARecordingFolderThatCannotBeWrittenIsNamedBeforeTheSessionBegins() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appendingPathComponent("ReadOnly").path)
            try? FileManager.default.removeItem(at: root)
        }
        let app = app(at: root)
        var settings = AppSettings()
        // The default folder is made when it is missing, and nothing is left in it.
        try await app.prepareRecordingFolder(settings)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: app.paths.recordings.path), [])
        // A folder on a drive that is not connected: something else stands where its parent should be.
        try Data().write(to: root.appendingPathComponent("Unplugged"))
        settings.recordingDirectory = root.appendingPathComponent("Unplugged/Recordings").path
        do {
            try await app.prepareRecordingFolder(settings)
            XCTFail("A folder that cannot be made must stop the session before it starts")
        } catch let error as AppError {
            XCTAssertEqual(error.message.arguments, [settings.recordingDirectory!])
            XCTAssertTrue(error.message.rendered(language: .simplifiedChinese).contains("Unplugged/Recordings"))
        }
        // A folder that is there but cannot be written to.
        let readOnly = root.appendingPathComponent("ReadOnly")
        try FileManager.default.createDirectory(at: readOnly, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o500])
        settings.recordingDirectory = readOnly.path
        do {
            try await app.prepareRecordingFolder(settings)
            XCTFail("A folder that cannot be written must stop the session before it starts")
        } catch let error as AppError { XCTAssertEqual(error.message.arguments, [readOnly.path]) }
        // Without a recording there is no folder to ask about.
        settings.saveRecording = false
        try await app.prepareRecordingFolder(settings)
    }

    func testBrokenSettingsDoNotHideSavedTranscripts() throws {
        let root = temporaryRoot()
        let store = RecordStore(paths: AppPaths(root: root))
        let record = TranscriptRecord(title: "Retained", source: .file, language: "en", speechModel: "nemotron-en-0.6b")
        try store.save(record)
        let broken = Data("{broken settings".utf8)
        try broken.write(to: store.paths.settings)
        let app = app(at: root)
        XCTAssertEqual(app.records.first?.id, record.id)
        XCTAssertEqual(app.records.first?.status, .interrupted)
        XCTAssertNotNil(app.error)
        XCTAssertEqual(try Data(contentsOf: store.paths.settings), broken)
    }
}
