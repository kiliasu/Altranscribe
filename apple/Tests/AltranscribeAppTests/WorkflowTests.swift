import XCTest
import SwiftUI
@preconcurrency import AVFoundation
@testable import Altranscribe
@testable import AltranscribeCore

private final class WorkflowProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((WorkflowProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.handler?(self) }
    override func stopLoading() {}
    func encodedBody() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var body = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            body.append(contentsOf: buffer.prefix(count))
        }
        return body
    }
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
        let data = request.encodedBody()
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

    private var fixtureKeys: [String: String] = [:]

    private func app(at root: URL, capture: any LiveCapture = AudioCapture()) -> AppModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WorkflowProtocol.self]
        let keys = ServiceKeys(read: { self.fixtureKeys[$0] ?? "" }, contains: { self.fixtureKeys[$0] != nil })
        return AppModel(paths: AppPaths(root: root), api: APIClient(session: URLSession(configuration: config)), serviceKeys: keys, capture: capture)
    }
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate(), "The operation did not settle")
    }
    /// Whether a transcript's header says anything under the title. Its height tells, in every language.
    private func hasNotice(_ app: AppModel, _ id: UUID) throws -> Bool {
        func height(_ record: TranscriptRecord) -> CGFloat {
            NSHostingView(rootView: RecordHeader(model: app, record: record, compact: true).frame(width: 600)).fittingSize.height
        }
        let record = try XCTUnwrap(app.records.first { $0.id == id })
        return height(record) > height(TranscriptRecord(title: record.title, source: .file, language: "en", speechModel: "test"))
    }

    private func fileFixture() throws -> (AppModel, URL) {
        let root = temporaryRoot()
        let app = app(at: root)
        let file = root.appendingPathComponent("meeting.wav")
        try WaveEncoder.encode([Float](repeating: 0.05, count: 32_000)).write(to: file)
        app.settings.speechProvider = .compatible
        app.settings.speechBaseURL = "http://127.0.0.1:9/v1"
        app.settings.sourceLanguage = "en"
        app.settings.textBaseURL = "http://127.0.0.1:10/v1"
        app.settings.textModel = "test-model"
        app.settings.translate = true
        app.settings.targetLanguage = "zh"
        app.addFiles([file])
        return (app, file)
    }

    func testTranslationTermsAreOptInForOneSessionAndNeverTravelWithHistory() async throws {
        defer { WorkflowProtocol.handler = nil }
        let (app, file) = try fileFixture()
        app.settings.vocabulary = "PRIVATE-ASR-TERM"
        XCTAssertTrue(app.canIncludeTranslationTerms(live: false))
        app.useVocabularyForNextTranslation = true
        app.settings.textModel = "changed"
        XCTAssertFalse(app.useVocabularyForNextTranslation)
        app.useVocabularyForNextTranslation = true
        app.destination = .live
        XCTAssertFalse(app.useVocabularyForNextTranslation)
        app.destination = .files
        for consent in [true, false] {
            var sent = 0
            WorkflowProtocol.handler = { request in
                let body = String(decoding: request.encodedBody(), as: UTF8.self)
                if request.request.url?.path.hasSuffix("audio/transcriptions") == true {
                    XCTAssertTrue(body.contains("PRIVATE-ASR-TERM"))
                    request.replyJSON(["text": "An ordinary sentence."])
                } else {
                    sent += 1
                    XCTAssertEqual(body.contains("PRIVATE-ASR-TERM"), consent)
                    request.reply("普通的句子。")
                }
            }
            app.addFiles([file])
            app.useVocabularyForNextTranslation = consent
            app.startTranscription()
            try await waitUntil { !app.busy }
            XCTAssertEqual(sent, 1)
            XCTAssertFalse(app.useVocabularyForNextTranslation)
            XCTAssertEqual(app.settings.vocabulary, "PRIVATE-ASR-TERM")
        }
        app.useVocabularyForNextTranslation = true
        var historyCalls = 0
        WorkflowProtocol.handler = { request in
            historyCalls += 1
            XCTAssertFalse(String(decoding: request.encodedBody(), as: UTF8.self).contains("PRIVATE-ASR-TERM"))
            request.reply("历史补译。")
        }
        app.postProcess(try XCTUnwrap(app.records.first), summary: false)
        try await waitUntil { !app.busy }
        XCTAssertEqual(historyCalls, 1)
        XCTAssertEqual(app.records.first?.segments.first?.translation, "历史补译。")
    }

    func testPartialFileResultSurvivesClearAndRetriesOnlyItsMissingText() async throws {
        defer { WorkflowProtocol.handler = nil }
        let (app, file) = try fileFixture()
        app.settings.summarize = true
        var speechCalls = 0, textCalls = 0
        WorkflowProtocol.handler = { request in
            if request.request.url?.path.hasSuffix("audio/transcriptions") == true {
                speechCalls += 1
                request.replyJSON(["text": "A sentence. Another one. Done.", "segments": [
                    ["start": 0, "end": 0.6, "text": "A sentence."],
                    ["start": 0.6, "end": 1.4, "text": "Another one."],
                    ["start": 1.4, "end": 2, "text": "Done."]
                ]])
            } else {
                textCalls += 1
                if textCalls == 1 { request.reply("temporary", status: 502) }
                else if textCalls == 2 { request.reply("第二句。") }
                else { request.reply("rate limit", status: 429) }
            }
        }
        app.startTranscription()
        try await waitUntil { !app.busy }
        let record = try XCTUnwrap(app.records.first)
        XCTAssertEqual(record.status, .completed)
        XCTAssertEqual(record.textGaps, [.translation, .summary])
        XCTAssertEqual(app.queue.first?.gaps, record.textGaps)
        XCTAssertEqual(textCalls, 3, "A rate limit should also stop this file's automatic summary request")
        XCTAssertEqual(record.segments[0].translationError?.arguments, ["502"])
        XCTAssertEqual(record.segments[1].translation, "第二句。")
        XCTAssertEqual(record.segments[2].translationError?.arguments, ["429"])
        XCTAssertTrue(ExportNotes(record).contains([.translation, .summary]))
        app.clearCompletedQueue()
        XCTAssertEqual(app.queue.count, 1)
        try FileManager.default.removeItem(at: file)
        app.settings.targetLanguage = "fr"
        WorkflowProtocol.handler = { request in
            XCTAssertFalse(request.request.url?.path.hasSuffix("audio/transcriptions") == true)
            let body = String(decoding: request.encodedBody(), as: UTF8.self)
            textCalls += 1
            if body.contains("Summarize") { request.reply(#"{"title":"Summary title","summary":"Notes"}"#) }
            else {
                let last = body.components(separatedBy: "<source>").last ?? ""
                XCTAssertFalse(last.contains("Another one."))
                request.reply(last.contains("Done.") ? "第三句。" : "第一句。")
            }
        }
        app.retryTextTasks(record.id)
        try await waitUntil { !app.busy }
        XCTAssertEqual(speechCalls, 1)
        XCTAssertEqual(textCalls, 6)
        XCTAssertEqual(app.records.count, 1)
        XCTAssertEqual(app.records[0].targetLanguage, "zh")
        XCTAssertEqual(app.records[0].segments.map(\.translation), ["第一句。", "第二句。", "第三句。"])
        XCTAssertEqual(app.records[0].summary, "Notes")
        XCTAssertNil(app.records[0].error)
        XCTAssertTrue(try XCTUnwrap(app.store.load().records.first).textGaps.isEmpty)
        XCTAssertEqual(app.queue.first?.gaps, [])
        app.clearCompletedQueue()
        XCTAssertTrue(app.queue.isEmpty)
    }

    func testCancellationAfterEOFResumesOnlyUnfinishedTextAcrossRestarts() async throws {
        defer { WorkflowProtocol.handler = nil }
        let (app, file) = try fileFixture()
        app.settings.summarize = true
        let gate = ResponseGate()
        WorkflowProtocol.handler = { gate.receive($0) }
        app.startTranscription()
        try await waitUntil { gate.count == 1 }
        gate.last?.replyJSON(["text": "A sentence. Another one.", "segments": [
            ["start": 0, "end": 1, "text": "A sentence."], ["start": 1, "end": 2, "text": "Another one."]
        ]])
        try await waitUntil { gate.count == 2 }
        XCTAssertEqual(app.fileRun?.stage, .translating)
        app.cancel()
        try await waitUntil { !app.busy }
        XCTAssertEqual(app.queue.first?.status, .completed)
        XCTAssertEqual(app.queue.first?.gaps, [.translation, .summary])
        let loaded = self.app(at: app.paths.root)
        XCTAssertTrue(loaded.queue.isEmpty)
        let record = try XCTUnwrap(loaded.records.first)
        XCTAssertEqual(record.status, .completed)
        XCTAssertEqual(record.textGaps, [.translation, .summary])
        try FileManager.default.removeItem(at: file)
        loaded.retryTextTasks(record.id)
        try await waitUntil { gate.count == 3 }
        gate.last?.reply("第一句。")
        try await waitUntil { gate.count == 4 }
        loaded.cancel()
        try await waitUntil { !loaded.busy }

        let resumed = self.app(at: app.paths.root)
        let saved = try XCTUnwrap(resumed.records.first)
        XCTAssertEqual(saved.segments.map(\.translation), ["第一句。", nil])
        XCTAssertEqual(saved.textGaps, [.translation, .summary])
        var requests = 0
        WorkflowProtocol.handler = { request in
            requests += 1
            XCTAssertFalse(request.request.url?.path.hasSuffix("audio/transcriptions") == true)
            let body = String(decoding: request.encodedBody(), as: UTF8.self)
            request.reply(body.contains("Summarize") ? #"{"title":"Report","summary":"Complete"}"# : "第二句。")
        }
        resumed.retryTextTasks(saved.id)
        try await waitUntil { !resumed.busy }
        let completed = try XCTUnwrap(resumed.store.load().records.first)
        XCTAssertEqual(requests, 2)
        XCTAssertTrue(completed.textGaps.isEmpty)
        XCTAssertEqual(completed.summary, "Complete")
        XCTAssertEqual(completed.segments.map(\.translation), ["第一句。", "第二句。"])
    }

    func testLateRepliesReplaceUnpairedHistoryAtomicallyAndExportTheirSourceTimes() async throws {
        let root = temporaryRoot(), model = app(at: root)
        var settings = AppSettings()
        settings.speechProvider = .gemini
        settings.translate = true
        settings.summarize = false
        var record = TranscriptRecord(title: "Direct", source: .system, language: "zh", speechModel: settings.liveSpeechModel)
        record.targetLanguage = "en"
        record.preservesTranslationRanges = true
        model.records = [record]
        try model.store.save(record)
        var state = CloudSpeechState(provider: .gemini, direct: true)
        let samples = [Float](repeating: 0.04, count: 1600)
        state.accept(AudioChunk(samples: samples, start: 0))
        func save(_ updates: [CloudSpeechUpdate]) async throws {
            for change in updates {
                try await model.saveSpeechUpdate(change, recordID: record.id, configuration: settings, textKey: "")
            }
        }
        let sources = ["开门。", "关灯。", "穿好外套。", "拿好雨伞。", "上车。", "出发。"]
        let targets = ["Open the door!", "Turn off the lights!", "Put on your coat!", "Take the umbrella!", "Board!", "Leave!"]
        // Each response follows the *next* sentence by half a second.
        // Variable speech makes the wrong offset look much more regular.
        let ends = [14, 25, 48, 60, 84, 95]
        for i in sources.indices {
            state.accept(AudioChunk(samples: samples, start: Double(ends[i] - 1) / 10))
            try await save(state.receive(["serverContent": ["inputTranscription": ["text": sources[i]]]]))
            guard i > 0 else { continue }
            state.accept(AudioChunk(samples: samples, start: Double(ends[i] + 4) / 10))
            try await save(state.receive(["serverContent": ["outputTranscription": ["text": targets[i - 1]]]]))
            if i == 1 {
                // The first output ends after the second input. Neither
                // half of its completion signal can close the second one.
                try await save(state.receive(["serverContent": ["generationComplete": true]]))
                try await save(state.receive(["serverContent": ["turnComplete": true]]))
                XCTAssertFalse(state.directTailConfirmed)
            }
        }
        let open = try XCTUnwrap(model.store.load().records.first)
        let live = open.segments
        let speech = live.filter { !$0.text.isEmpty }
        XCTAssertEqual(speech.map { Int(($0.start * 10).rounded()) }, [0] + ends.dropLast())
        let cues = TranscriptExport.cues(open)
        let independent = TranscriptExport.render(open, as: .subtitles, language: .english)
        XCTAssertTrue(independent.contains("[Unpaired translation] Open the door!"))
        for (i, line) in speech.enumerated() {
            let cue = try XCTUnwrap(cues.first { $0.lines == [sources[i]] })
            XCTAssertEqual(cue.start, line.start, accuracy: 0.001)
            XCTAssertEqual(cue.end, Double(ends[i]) / 10, accuracy: 0.001)
        }
        XCTAssertEqual(live.map(\.text).joined(), sources.joined())
        XCTAssertEqual(live.compactMap(\.translation).joined(), targets.dropLast().joined())
        XCTAssertTrue(live.allSatisfy { $0.translationNeedsReview == true && ($0.text.isEmpty || !$0.hasTranslation) })

        // Two distinct replies after the last source resolve the phase.
        // The audio clock stays still during the final drain.
        state.finishing = true
        state.lastAudio = .now.advanced(by: .seconds(-2))
        try await save(state.receive(["serverContent": ["outputTranscription": ["text": targets.last!]]]))
        try await save(state.settleDirectOutput())
        try await model.finishRecord(record.id, configuration: settings, textKey: "")
        let reopened = app(at: root)
        let saved = try XCTUnwrap(reopened.records.first)
        XCTAssertEqual(saved.status, .completed)
        XCTAssertTrue(saved.textGaps.isEmpty)
        XCTAssertFalse(saved.needsAlignmentReview)
        XCTAssertEqual(saved.segments.map(\.text), sources)
        XCTAssertEqual(saved.segments.compactMap(\.translation), targets)
        XCTAssertEqual(saved.segments.map { Int(($0.end * 10).rounded()) }, ends)
        let result = await reopened.export([record.id], format: .subtitles, into: root)
        let srt = try String(contentsOf: XCTUnwrap(result.files.first), encoding: .utf8)
        let blocks = srt.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n\n")
        XCTAssertEqual(blocks.map { $0.components(separatedBy: "\n").dropFirst(2).joined(separator: "\n") },
                       sources.indices.map { sources[$0] + "\n" + targets[$0] })
        XCTAssertTrue(blocks.last?.contains("00:00:08,400 --> 00:00:09,500") == true)
    }

    func testRetryFillsOnlyAnActualOmissionAndCannotAppendToAMergedTranslation() async throws {
        defer { WorkflowProtocol.handler = nil }
        let root = temporaryRoot()
        var record = TranscriptRecord(title: "Ending", source: .system, language: "zh", speechModel: "live")
        record.targetLanguage = "en"
        record.status = .completed
        record.preservesTranslationRanges = true
        record.error = CloudSpeechSession.missingTranslation.message
        var merged = TranscriptSegment(start: 0, end: 3, text: "开门。关灯。")
        merged.translation = "Open the door and turn off the lights!"
        merged.translationTailForReview = "关灯。" // Older records can have this suggestion.
        var separate = TranscriptSegment(start: 3, end: 4, text: "等我。")
        separate.translationNeedsReview = true
        var independent = TranscriptSegment(start: 3, end: 4.5, text: "", estimated: true)
        independent.translation = "Wait for me!"
        independent.translationNeedsReview = true
        record.segments = [merged, separate, independent, TranscriptSegment(start: 4, end: 5, text: "上车。")]
        try app(at: root).store.save(record)
        let model = app(at: root)
        model.settings.textModel = "test-model"
        var inputs: [String] = []
        WorkflowProtocol.handler = { request in
            let body = try? JSONSerialization.jsonObject(with: request.encodedBody()) as? [String: Any]
            let messages = body?["messages"] as? [[String: Any]]
            inputs.append(messages?.last?["content"] as? String ?? "")
            if inputs.count == 1 { request.reply("", status: 400) }
            else { request.reply(inputs.count == 2 ? "Board!" : "Wait for me!") }
        }
        model.retryTextTasks(record.id)
        try await waitUntil { !model.busy }
        XCTAssertEqual(try model.store.load().records.first?.segments.first, merged)
        let retry = app(at: root)
        retry.settings.textModel = "test-model"
        retry.retryTextTasks(record.id)
        try await waitUntil { !retry.busy }
        retry.retryTextTasks(record.id)
        try await waitUntil { !retry.busy }
        let saved = try XCTUnwrap(app(at: root).records.first)
        XCTAssertEqual(inputs.count, 2)
        XCTAssertTrue(inputs.allSatisfy { $0.hasSuffix(LineTranslation.message("上车。")) })
        XCTAssertEqual(saved.segments.first, merged)
        XCTAssertEqual(saved.segments.last?.translation, "Board!")
        XCTAssertTrue(saved.retryableTextGaps.isEmpty)
        XCTAssertTrue(ExportNotes(saved).contains(.alignment))
        XCTAssertFalse(ExportNotes(saved).contains(.translation))
        XCTAssertNil(saved.error)
        retry.markTranslationReviewed(record.id)
        let checked = try XCTUnwrap(app(at: root).records.first)
        XCTAssertFalse(checked.needsAlignmentReview)
        XCTAssertEqual(checked.segments.compactMap(\.translation), [merged.translation!, "Wait for me!", "Board!"])
        XCTAssertNil(checked.segments[1].translation)
        XCTAssertTrue(checked.retryableTextGaps.isEmpty, "Acknowledgement alone cannot request an unpaired sentence")
        XCTAssertEqual(inputs.count, 2)
        retry.translateUnpaired(record.id, lineID: separate.id)
        try await waitUntil { !retry.busy }
        retry.translateUnpaired(record.id, lineID: separate.id)
        XCTAssertEqual(inputs.count, 3)
        XCTAssertTrue(inputs.last?.hasSuffix(LineTranslation.message("等我。")) == true)
        let filled = try XCTUnwrap(app(at: root).records.first)
        XCTAssertEqual(filled.segments.compactMap(\.translation), [merged.translation!, "Wait for me!", "Board!"])
    }

    func testLostConnectionKeepsOnlyMatchingLiveTranslationsAndOffersRealGaps() async throws {
        let root = temporaryRoot()
        let model = app(at: root)
        var record = TranscriptRecord(title: "Disconnect", source: .system, language: "zh", speechModel: "live")
        record.targetLanguage = "en"
        record.preservesTranslationRanges = true
        record.summaryRequested = true
        model.records = [record]
        var settings = AppSettings()
        settings.speechProvider = .gemini
        settings.translate = true
        var current = TranscriptSegment(start: 0, end: 3, text: "开门。关灯。")
        current.translation = "Open the door!"
        current.translationNeedsReview = true
        try await model.saveSegments([], partial: current, recordID: record.id, configuration: settings,
                                     textKey: "", directLine: .continuous(UUID()))
        let live = model.records[0]
        var older = live.committedSnapshot
        older.status = .failed
        older.retainInterruptedDirectOutput()
        XCTAssertNil(older.segments[0].translation)
        XCTAssertEqual(older.segments[0].recoveredTranslation, current.translation)
        XCTAssertTrue(older.retryableTextGaps.isEmpty)

        var lost = live
        lost.status = .failed
        lost.retainInterruptedDirectOutput()
        try model.store.save(lost)
        let reopened = try XCTUnwrap(app(at: root).records.first)
        XCTAssertEqual(reopened.status, .failed)
        XCTAssertTrue(reopened.needsAlignmentReview)
        XCTAssertTrue(reopened.retryableTextGaps.isEmpty)
        XCTAssertTrue(TranscriptExport.render(reopened, as: .subtitles).contains("开门。关灯。\nOpen the door!"))
        lost.segments.append(TranscriptSegment(start: 3, end: 5, text: "上车。"))
        XCTAssertEqual(lost.retryableTextGaps, .translation)
        XCTAssertEqual(lost.segments.filter(lost.canRetryTranslation).map(\.text), ["上车。"])
    }

    func testDirectSpeechHandoverCannotCommitAnUnconfirmedLineFromAnotherConnection() async throws {
        let app = app(at: temporaryRoot())
        var record = TranscriptRecord(title: "Handover", source: .system, language: "en", speechModel: "live")
        record.targetLanguage = "zh"
        app.records = [record]
        try app.store.save(record)
        let old = UUID(), new = UUID()
        var settings = AppSettings()
        settings.speechProvider = .gemini
        settings.translate = true
        var a = TranscriptSegment(start: 0, end: 4, text: "Before the hand")
        a.translation = "交接"
        var b = TranscriptSegment(start: 5, end: 7, text: "After")
        b.translation = "新连接草稿"
        try await app.saveSegments([], partial: a, recordID: record.id, configuration: settings, textKey: "", directLine: .continuous(old))
        try await app.saveSegments([], partial: b, recordID: record.id, configuration: settings, textKey: "", directLine: .continuous(new))
        XCTAssertNil(app.records[0].committedSnapshot.segments.first?.translation)
        a.text = "Before the hand-over."; a.translation = "交接之前。"
        try await app.saveSegments([], partial: a, recordID: record.id, configuration: settings, textKey: "", directLine: .continuous(old))
        try await app.saveSegments([a], recordID: record.id, configuration: settings, textKey: "", directLine: .continuous(old))
        let saved = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(saved.segments.map(\.id), [a.id, b.id])
        XCTAssertEqual(saved.segments.map(\.translation), ["交接之前。", nil])
        XCTAssertEqual(saved.segments.last?.recoveredTranslation, "新连接草稿")
        XCTAssertFalse(TranscriptExport.render(saved, as: .html).contains("新连接草稿"))
        b.text = "After the hand-over."; b.translation = "交接之后。"
        try await app.saveSegments([], partial: b, recordID: record.id, configuration: settings, textKey: "", directLine: .continuous(new))
        // Only advancing the same stream can settle its previous line before a clean close.
        var c = TranscriptSegment(start: 8, end: 9, text: "Next.")
        c.translation = "下一句。"
        try await app.saveSegments([], partial: c, recordID: record.id, configuration: settings, textKey: "", directLine: .continuous(new))
        try await waitUntil { (try? app.store.load().records.first?.segments.count) == 3 }
        let checkpoint = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(checkpoint.segments.map(\.translation), ["交接之前。", "交接之后。", nil])
        XCTAssertEqual(checkpoint.segments.last?.recoveredTranslation, c.translation)
        try await app.saveSegments([b, c], recordID: record.id, configuration: settings, textKey: "", directLine: .continuous(new))
        let final = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(final.segments.map(\.translation), ["交接之前。", "交接之后。", "下一句。"])
        XCTAssertTrue(final.segments.allSatisfy { $0.recoveredTranslation == nil })
    }

    func testRestoringANormalFileDurationDoesNotShowRecoveryAfterTheNextEdit() async throws {
        defer { WorkflowProtocol.handler = nil }
        enum Edit: CaseIterable { case rename, translate, retry, summarize }
        for edit in Edit.allCases {
            let root = temporaryRoot()
            let original = app(at: root)
            let file = root.appendingPathComponent("Meeting.wav")
            let audio = WaveEncoder.encode([Float](repeating: 0.05, count: 38_000))
            try audio.write(to: file)
            var record = TranscriptRecord(title: "Meeting", source: .file, language: "en", speechModel: "test")
            record.titleOrigin = nil
            record.sourcePath = file.path
            record.status = .completed
            record.segments = [TranscriptSegment(start: 0, end: 1, text: "First line.")]
            if edit == .retry { record.targetLanguage = "zh" }
            try original.store.save(record)
            let restoring = app(at: root)
            await restoring.restoreFileDurations()
            XCTAssertNil(restoring.error)
            XCTAssertNil(restoring.store.recoveryFolder(for: record.id))

            // The repair may have run in an earlier launch. An in-memory write stamp cannot explain it.
            let editor = app(at: root)
            let loaded = try XCTUnwrap(editor.records.first)
            XCTAssertEqual(loaded.recordingDuration, 2.375)
            XCTAssertNil(loaded.titleOrigin)
            editor.settings.textBaseURL = "http://127.0.0.1:10/v1"
            editor.settings.textModel = "test-model"
            let response = edit == .summarize ? #"{"title":"Auto","summary":"Brief notes."}"# : "第一行。"
            WorkflowProtocol.handler = { $0.reply(response) }
            switch edit {
            case .rename: editor.renameRecord(record.id, title: "Notes")
            case .translate: editor.postProcess(loaded, summary: false, into: "zh")
            case .retry: editor.retryTextTasks(record.id)
            case .summarize: editor.postProcess(loaded, summary: true)
            }
            try await waitUntil { !editor.busy }
            XCTAssertNil(editor.error)
            let reopened = app(at: root)
            let saved = try XCTUnwrap(reopened.records.first)
            switch edit {
            case .rename: XCTAssertEqual(saved.title, "Notes")
            case .translate, .retry: XCTAssertEqual(saved.segments.first?.translation, "第一行。")
            case .summarize:
                XCTAssertEqual(saved.summary, "Brief notes.")
                XCTAssertEqual(saved.title, "Meeting", "A legacy title must survive an automatic summary")
                XCTAssertNil(saved.titleOrigin)
            }
            XCTAssertEqual(saved.recordingDuration, 2.375)
            XCTAssertEqual(saved.fullText, record.fullText)
            XCTAssertNil(reopened.store.recoveryFolder(for: record.id), "\(edit)")
            XCTAssertEqual(try Data(contentsOf: file), audio)
        }
    }

    func testSummaryRenamesTheRecordingUntilTheUserChoosesATitle() async throws {
        defer { WorkflowProtocol.handler = nil }
        let app = app(at: temporaryRoot())
        app.settings.textModel = "test-model"
        app.settings.summarize = true
        var record = TranscriptRecord(title: "Original", source: .system, language: "en", speechModel: "test")
        record.titleOrigin = .generated
        record.hasRecording = true
        record.recordingFilename = AppPaths.recordingFilename(for: record)
        record.recordingDirectory = app.paths.recordings.path
        record.segments = [TranscriptSegment(start: 0, end: 1, text: "Notes")]
        try FileManager.default.createDirectory(at: app.paths.recordings, withIntermediateDirectories: true)
        try Data("synthetic".utf8).write(to: app.paths.recording(record))
        try app.store.save(record)
        app.records = [record]

        WorkflowProtocol.handler = { $0.reply(#"{"title":"Network lecture","summary":"First notes"}"#) }
        try await app.finishRecord(record.id, configuration: app.settings, textKey: "")
        let automatic = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(automatic.title, "Network lecture")
        XCTAssertTrue(app.paths.recording(automatic).lastPathComponent.hasPrefix("Network lecture · "))

        app.renameRecord(record.id, title: "My hand-picked title")
        let file = app.paths.recording(app.records[0])
        WorkflowProtocol.handler = { $0.reply(#"{"title":"AI title","summary":"New summary"}"#) }
        app.postProcess(app.records[0], summary: true)
        try await waitUntil { !app.busy }
        let saved = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(saved.titleOrigin, .manual)
        XCTAssertEqual(saved.title, "My hand-picked title")
        XCTAssertEqual(saved.summary, "New summary")
        XCTAssertEqual(app.paths.recording(saved), file)
        XCTAssertEqual(try Data(contentsOf: file), Data("synthetic".utf8))
    }

    /// No permission or audio device: release the last chunk only at
    /// the capture boundary, exactly where a premature cancel loses it.
    private final class TailCapture: LiveCapture {
        let recordedDuration: Double? = nil
        private let pair = AsyncThrowingStream<AudioChunk, Error>.makeStream()
        private var paused = false
        func start(source: AudioSource, chunkSeconds: Double, automaticChunks: Bool, adaptiveGain: Bool,
                   voiceProcessing: Bool, microphoneUID: String?, recordingURL: URL?, ended: @escaping @Sendable (Error) -> Void,
                   meter: @escaping @Sendable (Float, Double) -> Void) async throws -> AsyncThrowingStream<AudioChunk, Error> {
            XCTAssertNil(recordingURL)
            return pair.stream
        }
        func refreshMicrophone() {}
        func pause(_ value: Bool) { paused = value }
        func end(_ error: Error? = nil) {
            XCTAssertFalse(paused)
            pair.continuation.yield(AudioChunk(samples: [Float](repeating: 0.1, count: 40_000), start: 0))
            pair.continuation.finish(throwing: error)
        }
        func stop() async { end() }
    }

    func testLiveTailIsSavedAndOptionalTextRemainsRetryable() async throws {
        defer { WorkflowProtocol.handler = nil }
        let root = temporaryRoot(), capture = TailCapture()
        let app = app(at: root, capture: capture)
        app.source = .system
        app.settings.speechProvider = .compatible
        app.settings.speechBaseURL = "http://127.0.0.1:9/v1"
        app.settings.saveRecording = false
        app.settings.summarize = true
        app.settings.textModel = "fixture"
        var calls = 0
        WorkflowProtocol.handler = { request in
            calls += 1
            XCTAssertTrue(request.request.url?.path.hasSuffix("audio/transcriptions") == true)
            request.replyJSON(["text": "The missing tail."])
        }

        app.startLive()
        try await waitUntil { app.phase == .recording }
        app.togglePause()
        XCTAssertEqual(app.phase, .paused)
        app.togglePause()
        app.stopForQuit()
        try await waitUntil { !app.busy }
        let saved = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(saved.fullText, "The missing tail.")
        XCTAssertEqual(saved.status, .completed)
        XCTAssertEqual(saved.retryableTextGaps, .summary)
        XCTAssertNil(saved.hasRecording)
        XCTAssertNil(saved.gaps)
        XCTAssertNotNil(app.sessionSavedAt)

        let other = TailCapture()
        let second = self.app(at: root, capture: other)
        second.settings = app.settings
        second.startLive()
        try await waitUntil { second.phase == .recording }
        other.end(CaptureSourceInterruption(cause: AppError("Input disconnected.")))
        try await waitUntil { !second.busy }
        let interrupted = try XCTUnwrap(second.store.load().records.first { $0.id != saved.id })
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(interrupted.status, .completed)
        XCTAssertEqual(interrupted.fullText, saved.fullText)
        XCTAssertEqual(interrupted.gaps, [TranscriptGap(start: 2.5, end: 2.5, reason: .input)])
        XCTAssertEqual(interrupted.retryableTextGaps, .summary)
    }

    /// The app's own way from sound to transcript and recording, on generated sound: no device is opened.
    private final class GeneratedCapture: LiveCapture {
        private(set) var recordedDuration: Double?
        private(set) var sink: CaptureSink?
        func start(source: AudioSource, chunkSeconds: Double, automaticChunks: Bool, adaptiveGain: Bool,
                   voiceProcessing: Bool, microphoneUID: String?, recordingURL: URL?, ended: @escaping @Sendable (Error) -> Void,
                   meter: @escaping @Sendable (Float, Double) -> Void) async throws -> AsyncThrowingStream<AudioChunk, Error> {
            let sink = CaptureSink(chunkSeconds: chunkSeconds, automaticChunks: automaticChunks, recordingURL: recordingURL, ended: ended, meter: meter)
            self.sink = sink
            return sink.stream
        }
        /// Bursts with pauses between them, as speech has.
        func hear(seconds: Int) {
            let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
            for _ in 0..<seconds {
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
                buffer.frameLength = 16_000
                for index in 0..<16_000 { buffer.floatChannelData![0][index] = index < 9_600 ? 0.12 * sin(Float(index) * 0.16) : 0 }
                sink?.microphone(buffer)
            }
        }
        func refreshMicrophone() {}
        func pause(_ value: Bool) { sink?.setPaused(value) }
        func stop() async { if let duration = await sink?.finish() { recordedDuration = duration } }
    }

    func testARecordingThatEndsByItselfIsNotShownAsRunningWhileItsBacklogIsTranscribed() async throws {
        defer { WorkflowProtocol.handler = nil }
        let overrun = LocalizedText("Transcription could not keep up. Capture stopped and text was retained. Try a smaller model.")
        for (disconnects, waiting) in [(false, 16), (true, 3)] {
            let root = temporaryRoot(), capture = GeneratedCapture(), model = ResponseGate()
            let app = app(at: root, capture: capture)
            app.source = .system
            app.settings.speechProvider = .compatible
            app.settings.speechBaseURL = "http://127.0.0.1:9/v1"
            app.settings.liveChunkMode = .balanced
            // The model is stuck on the first four seconds while the rest piles up behind them.
            WorkflowProtocol.handler = { model.receive($0) }
            app.startLive()
            try await waitUntil { app.phase == .recording }
            capture.hear(seconds: 4)
            try await waitUntil { model.count == 1 }
            capture.hear(seconds: 4 * waiting)
            if disconnects { capture.sink?.microphoneChanged() } else { capture.hear(seconds: 8) }

            try await waitUntil { !app.isCapturing }
            XCTAssertEqual(app.phase, .finishing)
            XCTAssertEqual(app.status, LocalizedText("Finishing remaining audio…"))
            XCTAssertEqual(app.error, disconnects ? nil : overrun, "Told as soon as the recording has ended")
            XCTAssertEqual(model.count, 1, "The sound before it is still waiting")
            app.error = nil

            WorkflowProtocol.handler = { $0.replyJSON(["text": "One line."]) }
            model.last?.replyJSON(["text": "First line."])
            try await waitUntil { !app.busy }
            XCTAssertNil(app.error, "Told once")
            let saved = try XCTUnwrap(app.store.load().records.first)
            XCTAssertEqual(saved.segments.map(\.text), ["First line."] + Array(repeating: "One line.", count: waiting))
            XCTAssertEqual(saved.status, disconnects ? .completed : .failed)
            XCTAssertEqual(saved.error, disconnects ? nil : overrun)
            // The recording holds what was heard until it ended, the stretch that no longer fitted included.
            let length = Double(4 + 4 * waiting + (disconnects ? 0 : 4))
            XCTAssertEqual(saved.hasRecording, true)
            XCTAssertEqual(saved.recordingDuration ?? 0, length, accuracy: 0.01)
            let file = try AVAudioFile(forReading: app.paths.recording(saved))
            XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, length, accuracy: 0.2)
        }
    }

    func testACancelledOrFailedSessionSaysNothingAboutItsRecordingEnding() async throws {
        defer { WorkflowProtocol.handler = nil }
        for fails in [false, true] {
            let capture = GeneratedCapture(), model = ResponseGate()
            let app = app(at: temporaryRoot(), capture: capture)
            app.source = .system
            app.settings.speechProvider = .compatible
            app.settings.speechBaseURL = "http://127.0.0.1:9/v1"
            app.settings.liveChunkMode = .balanced
            app.settings.saveRecording = false
            WorkflowProtocol.handler = { model.receive($0) }
            app.startLive()
            try await waitUntil { app.phase == .recording }
            if fails {
                // The service gives up while the buffer is full and more has begun: only that is told.
                capture.hear(seconds: 4)
                try await waitUntil { model.count == 1 }
                capture.hear(seconds: 65)
                capture.sink?.queue.sync {}
                model.last?.replyJSON(["error": ["message": "Overloaded."]], status: 500)
                try await waitUntil { !app.busy }
                XCTAssertNotNil(app.error)
                XCTAssertEqual(app.error, app.records.first?.error)
                XCTAssertNotEqual(app.error, LocalizedText("Transcription could not keep up. Capture stopped and text was retained. Try a smaller model."))
            } else {
                capture.hear(seconds: 2)
                capture.sink?.queue.sync {}
                app.cancel()
                try await waitUntil { !app.busy }
                XCTAssertNil(app.error, "Cancel is no failure")
            }
        }
    }

    func testTimestampedDirectTranslationStaysRecoverableUntilTheWindowIsFinal() async throws {
        defer { WorkflowProtocol.handler = nil }
        WorkflowProtocol.handler = { _ in XCTFail("Direct translation must not call a text service") }
        var state = CloudSpeechState(provider: .compatible, direct: true)
        state.accept(AudioChunk(samples: Array(repeating: 0.1, count: 96_000), start: 0))
        let app = app(at: temporaryRoot())
        var record = TranscriptRecord(title: "Timed", source: .system, language: "en", speechModel: "direct")
        record.targetLanguage = "zh"; app.records = [record]
        var settings = AppSettings()
        settings.speechProvider = .compatible; settings.translate = true

        func deliver(_ updates: [CloudSpeechUpdate]) async throws {
            for update in updates {
                try await app.saveSpeechUpdate(update, recordID: record.id, configuration: settings, textKey: "")
            }
        }
        try await deliver(state.receive(["type": "session.input_transcript.delta", "elapsed_ms": 100.0, "delta": "One hundred."]))
        try await deliver(state.receive(["type": "session.output_transcript.delta", "elapsed_ms": 200.0, "delta": "一"]))
        try await deliver(state.receive(["type": "session.input_transcript.delta", "elapsed_ms": 5100.0, "delta": "Next."]))
        try app.store.save(app.records[0])
        let interrupted = try XCTUnwrap(app.store.load().records.first)
        XCTAssertNil(interrupted.segments.first?.translation)
        XCTAssertEqual(interrupted.segments.first?.recoveredTranslation, "一")
        XCTAssertTrue(interrupted.segments[0].needsTranslation)
        XCTAssertFalse(TranscriptExport.render(interrupted, as: .subtitles).contains("一"))
        try await deliver(state.receive(["type": "session.output_transcript.delta", "elapsed_ms": 5300.0, "delta": "下一句。"]))
        let late: [String: Any] = ["type": "session.output_transcript.delta", "event_id": "late", "elapsed_ms": 300.0, "delta": "百。"]
        try await deliver(state.receive(late))
        XCTAssertTrue(state.receive(late).isEmpty)
        XCTAssertTrue(app.records[0].committedSnapshot.segments.allSatisfy { $0.translation == nil })
        try await deliver(state.receive(["type": "session.closed"]))
        XCTAssertTrue(state.receive(["type": "session.closed"]).isEmpty)
        let final = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(final.segments.map(\.id), interrupted.segments.map(\.id))
        XCTAssertEqual(final.segments.map(\.text), ["One hundred.", "Next."])
        XCTAssertEqual(final.segments.map(\.translation), ["一百。", "下一句。"])
        XCTAssertTrue(final.segments.allSatisfy { $0.recoveredTranslation == nil })
        XCTAssertTrue(final.textGaps.isEmpty)
    }

    /// Simulate a volume refusing the next write, before and after the last ASR result is durable.
    func testWriteFailureAfterEOFNeverSchedulesASecondAudioUpload() async throws {
        defer { WorkflowProtocol.handler = nil }
        for committed in [false, true] {
            let (app, _) = try fileFixture()
            let gate = ResponseGate()
            WorkflowProtocol.handler = { gate.receive($0) }
            app.startTranscription()
            try await waitUntil { gate.count == 1 }
            let id = try XCTUnwrap(app.queue.first?.recordID)
            if committed {
                gate.last?.replyJSON(["text": "Saved sentence."])
                try await waitUntil { gate.count == 2 }
                XCTAssertEqual(try app.store.load().records.first?.status, .completed)
            }

            let original = app.paths.records
            let temporary = app.paths.root.appendingPathComponent("offline")
            let manager = FileManager.default
            try manager.moveItem(at: original, to: temporary)
            try Data("storage unavailable".utf8).write(to: original)
            if committed { gate.last?.reply("不会写入的译文。") }
            else { gate.last?.replyJSON(["text": "Not committed."]) }
            try await waitUntil { !app.busy }
            try manager.removeItem(at: original)
            try manager.moveItem(at: temporary, to: original)

            if !committed {
                XCTAssertEqual(app.queue.first?.status, .failed)
                XCTAssertNotEqual(app.records.first?.status, .completed)
                XCTAssertNotEqual(try app.store.load().records.first?.status, .completed)
                continue
            }
            XCTAssertEqual(app.queue.first?.status, .completed)
            XCTAssertEqual(app.queue.first?.recordID, id)
            XCTAssertEqual(app.queue.first?.gaps, [.translation])
            XCTAssertNotNil(app.error)
            XCTAssertEqual(try app.store.load().records.first?.fullText, "Saved sentence.")
            app.clearCompletedQueue()
            XCTAssertEqual(app.queue.count, 1)
            app.error = nil
            app.retryTextTasks(id)
            try await waitUntil { gate.count == 3 }
            XCTAssertFalse(gate.last?.request.url?.path.hasSuffix("audio/transcriptions") == true)
            gate.last?.reply("补充译文。")
            try await waitUntil { !app.busy }
            let result = try XCTUnwrap(app.store.load().records.first)
            XCTAssertEqual(result.status, .completed)
            XCTAssertEqual(result.segments.first?.translation, "补充译文。")
            XCTAssertEqual(app.queue.first?.isClearable, true)
            XCTAssertNil(app.error)
        }
    }

    func testLiveTranslationKeepsUpAndPreservesLatePunctuation() async throws {
        defer { WorkflowProtocol.handler = nil }
        let app = app(at: temporaryRoot())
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
        app.phase = .finishing
        var finished = false
        let finish = Task {
            try await app.finishRecord(record.id, configuration: finishingSettings, textKey: "")
            finished = true
        }
        try await waitUntil { app.status == LocalizedText("Translating…") }
        // The speech is complete and saved. Quitting now must leave lines to translate later, not an interrupted transcript.
        let saved = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(saved.status, .completed)
        XCTAssertEqual(saved.fullText, app.records.first?.fullText)
        XCTAssertEqual(saved.retryableTextGaps, .translation)
        XCTAssertFalse(finished, "Stop and Save must wait for pending translations")
        XCTAssertFalse(try hasNotice(app, record.id), "A translation on its way is not missing")
        backlog.reply("先完成的第二句", index: 1)
        try await waitUntil { app.records.first?.segments.contains(where: { $0.translation == "先完成的第二句" }) == true }
        XCTAssertFalse(finished, "A later translation must arrive while the first is still pending")
        backlog.reply("等待")
        try await finish.value
        XCTAssertEqual(app.pendingTranslations, 0)
        let final = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(final.status, .completed)
        XCTAssertEqual(final.segments, app.records.first?.segments)
        XCTAssertEqual(final.segments.suffix(11).map(\.translation),
                       ["等待", "先完成的第二句"] + Array(repeating: "已翻译", count: 8) + [nil],
                       "Only the line that found the queue full is left for later")
        for phase: SessionPhase in [.idle, .preparing] {
            app.phase = phase
            XCTAssertTrue(try hasNotice(app, record.id), "The missing line is said after the session, also while the next is prepared")
        }
    }

    func testInterimSpeechIsCheckpointedWithoutExportingADraftTranslation() async throws {
        defer { WorkflowProtocol.handler = nil }
        let app = app(at: temporaryRoot())
        let record = TranscriptRecord(title: "Draft", source: .microphone, language: "en", speechModel: "Apple SpeechTranscriber")
        app.records = [record]
        try app.store.save(record)
        var settings = AppSettings()
        settings.speechProvider = .appleSpeech
        settings.translate = true
        settings.textModel = "test-model"
        settings.cloudDirectTranslation = false
        WorkflowProtocol.handler = { $0.reply("初步译文") }
        var line = TranscriptSegment(start: 0, end: 2, text: "This is an early phrase")
        try await app.saveSegments([], partial: line, recordID: record.id, configuration: settings, textKey: "")
        XCTAssertEqual(try app.store.load().records.first?.segments.count, 0, "Do not rewrite the record for every delta")
        try await waitUntil { app.records[0].segments.first?.translationIsProvisional == true }
        try await waitUntil { (try? app.store.load().records.first?.segments.first?.text) == line.text }
        XCTAssertNil(try app.store.load().records.first?.segments.first?.translation)
        let final = ResponseGate()
        WorkflowProtocol.handler = { final.receive($0) }
        line.text += " followed by the final words."
        try await app.saveSegments([line], recordID: record.id, configuration: settings, textKey: "")
        try await waitUntil { final.count == 1 }
        let saved = try XCTUnwrap(app.store.load().records.first?.segments.first)
        XCTAssertEqual(saved.text, line.text, "Final speech must reach disk before its translation")
        XCTAssertNil(saved.translation)
        XCTAssertEqual(app.records[0].segments.first?.translation, "初步译文", "Keep feedback visible as the text grows")
        let snapshot = app.records[0]
        XCTAssertTrue(ExportNotes(snapshot).contains(.unconfirmed))
        let output = TranscriptExport.render(snapshot, as: .text)
        XCTAssertFalse(output.contains("初步译文"))
        XCTAssertTrue(output.contains("final words"))
        final.reply("完整译文")
        try await app.finishRecord(record.id, configuration: settings, textKey: "")
        XCTAssertEqual(app.records[0].segments[0].translation, "完整译文")
        XCTAssertNil(app.records[0].segments[0].translationIsProvisional)
        XCTAssertEqual(try app.store.load().records.first?.segments.first?.translation, "完整译文")
    }

    func testRevisedLiveTextCannotReceiveAnOlderTranslation() async throws {
        defer { WorkflowProtocol.handler = nil }
        let app = app(at: temporaryRoot())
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
        // A word boundary correction also invalidates an already saved translation.
        var revised = TranscriptSegment(start: 4, end: 6, text: "It is now here")
        WorkflowProtocol.handler = { $0.reply("原译文") }
        try await app.saveSegments([revised], recordID: record.id, configuration: settings, textKey: "")
        try await waitUntil { app.records[0].segments.last?.translation == "原译文" }
        WorkflowProtocol.handler = { $0.reply("更新后的译文") }
        revised.text = "It is nowhere"
        try await app.saveSegments([revised], recordID: record.id, configuration: settings, textKey: "")
        try await app.finishRecord(record.id, configuration: settings, textKey: "")
        XCTAssertEqual(try app.store.load().records.first?.segments.last?.translation, "更新后的译文")
    }

    func testRetranslationResumesPaidLinesAndPublishesOnlyOneLanguage() async throws {
        defer { WorkflowProtocol.handler = nil }
        let root = temporaryRoot()
        let app = app(at: root)
        var record = TranscriptRecord(title: "Saved", source: .file, language: "en", speechModel: "whisper")
        record.status = .interrupted
        record.targetLanguage = "zh"
        record.segments = (0..<5).map { i in
            var line = TranscriptSegment(start: Double(i), end: Double(i + 1), text: "Sentence \(i)")
            line.translation = "原译文 \(i)"
            return line
        }
        var orphan = TranscriptSegment(start: 5, end: 6, text: "")
        orphan.recoveredTranslation = "仅有译文。"
        record.segments.append(orphan)
        app.records = [record]
        try app.store.save(record)
        let saved = try XCTUnwrap(app.store.load().records.first)
        app.settings.sourceLanguage = "fr" // The record's English source overrides this setting.
        app.settings.targetLanguage = "fr"
        app.settings.textModel = "test-model"
        app.settings.textBaseURL = "https://translation.example/v1"
        fixtureKeys[app.settings.textEndpoint] = "fixture"

        let failed = ResponseGate()
        WorkflowProtocol.handler = { failed.receive($0) }
        app.postProcess(record, summary: false)
        try await waitUntil { failed.count == 4 }
        try failed.replyEcho(index: 2)
        try await waitUntil { failed.count == 5 }
        failed.last?.reply("limited", status: 429)
        try await waitUntil { !app.busy }
        XCTAssertNotNil(app.error)
        let checkpoint = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(checkpoint.targetLanguage, "zh")
        XCTAssertEqual(checkpoint.replacementLanguage, "fr")
        XCTAssertEqual(checkpoint.segments.compactMap(\.replacementTranslation).count, 1)
        XCTAssertEqual(TranscriptExport.render(checkpoint, as: .text), TranscriptExport.render(saved, as: .text))
        XCTAssertNotNil(checkpoint.retryMessage)

        app.error = nil
        let cancelled = ResponseGate()
        WorkflowProtocol.handler = { cancelled.receive($0) }
        app.postProcess(record, summary: false)
        try await waitUntil { cancelled.count == 4 }
        XCTAssertFalse(try hasNotice(app, record.id), "The bar of the running task already says how far it is")
        app.cancel()
        try await waitUntil { !app.busy }
        XCTAssertTrue(try hasNotice(app, record.id))
        XCTAssertNil(app.error)
        XCTAssertEqual(try app.store.load().records.first, checkpoint)

        let reopened = self.app(at: root)
        reopened.settings = app.settings
        let parallel = ResponseGate()
        WorkflowProtocol.handler = { parallel.receive($0) }
        reopened.retryTextTasks(record.id)
        try await waitUntil { parallel.count == 4 }
        for i in (0..<4).reversed() { try parallel.replyEcho(index: i) }
        try await waitUntil { !reopened.busy }
        XCTAssertEqual(parallel.count, 4)
        XCTAssertNil(reopened.error)
        let updated = try XCTUnwrap(reopened.store.load().records.first)
        XCTAssertNil(updated.replacementLanguage)
        XCTAssertNil(updated.retryMessage)
        XCTAssertEqual(updated.targetLanguage, "fr")
        XCTAssertEqual(updated.segments.dropLast().map(\.translation), record.segments.dropLast().map { "Translated: " + $0.text })
        XCTAssertEqual(updated.segments.last, orphan)
        XCTAssertFalse(TranscriptExport.render(updated, as: .text).contains("仅有译文。"))
        XCTAssertEqual(reopened.records.first?.segments, updated.segments)
    }

    func testRegeneratingSummaryOnlyClearsResolvedErrors() async throws {
        defer { WorkflowProtocol.handler = nil }
        let app = app(at: temporaryRoot())
        app.settings.textBaseURL = "http://127.0.0.1:9/v1"; app.settings.textModel = "test-model"
        WorkflowProtocol.handler = { $0.reply(#"{"title":"New title","summary":"Saved summary"}"#) }
        let failure = LocalizedText("The microphone changed or disconnected. Select a microphone and start a new recording.")
        let cloudWarning = LocalizedText("Cloud speech ended before all audio was confirmed. The received text was retained.")
        let summaryError = LocalizedText(error: AppError("Request failed."), context: "Summary failed: ")
        let renameError = LocalizedText(error: AppError("The recording is unavailable. Reconnect its drive before renaming."),
                                        context: "Recording could not be renamed: ")
        let cases: [(RecordStatus, LocalizedText, Bool, LocalizedText?)] = [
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
            XCTAssertTrue(try hasNotice(app, record.id))
            app.postProcess(record, summary: true)
            XCTAssertEqual(try hasNotice(app, record.id), error != summaryError, "Only the failure being retried is left out")
            try await waitUntil { !app.busy }
            let saved = try XCTUnwrap(app.store.load().records.first { $0.id == record.id })
            XCTAssertEqual(saved.status, status); XCTAssertEqual(saved.error, expected)
            XCTAssertEqual(saved.title, missingAudio ? "Original" : "New title")
            XCTAssertEqual(saved.summary, "Saved summary")
            XCTAssertEqual(app.error, missingAudio && status == .failed ? renameError : nil)
        }
    }

    func testFileQueueAdvancesFromSpeechToSilenceAndKeepsBothDurations() async throws {
        defer { WorkflowProtocol.handler = nil }
        let (app, audio) = try fileFixture()
        let silence = app.paths.root.appendingPathComponent("silence.wav")
        try WaveEncoder.encode([Float](repeating: 0, count: 16_000)).write(to: silence)
        app.addFiles([silence])
        let gate = ResponseGate()
        WorkflowProtocol.handler = { gate.receive($0) }
        app.startQueue()

        try await waitUntil { gate.count == 1 }
        let run = try XCTUnwrap(app.fileRun)
        XCTAssertEqual(run.stage, .transcribing)
        XCTAssertEqual(run.fileName, audio.lastPathComponent)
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

        try await waitUntil { gate.count == 3 }
        XCTAssertEqual(app.fileRun?.fileName, silence.lastPathComponent)
        gate.last?.replyJSON(["text": ""])
        try await waitUntil { !app.busy }
        XCTAssertNil(app.fileRun)
        XCTAssertEqual(app.queue.map(\.status), [.completed, .completed])
        let saved = try app.store.load().records
        XCTAssertEqual(saved.first { $0.id == run.recordID }?.segments.first?.translation, "文件里的一句话。")
        let silent = try XCTUnwrap(saved.first { $0.id == app.queue.last?.recordID })
        XCTAssertEqual(silent.status, .completed)
        XCTAssertTrue(silent.segments.isEmpty)
        XCTAssertEqual(silent.duration, 1, accuracy: 0.001)
        app.deleteRecord(run.recordID)
        let queued = try XCTUnwrap(app.queue.first)
        XCTAssertNil(queued.recordID, "The queue must stop offering to open a deleted transcript")
        XCTAssertEqual(queued.status, .completed); XCTAssertEqual(queued.url, audio)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertEqual(try app.store.load().records.map(\.id), [silent.id])
    }

    func testStoppingDuringTheSummaryKeepsTheFinishedTranscript() async throws {
        defer { WorkflowProtocol.handler = nil }
        for stoppedDuringSummary in [true, false] {
            let (app, _) = try fileFixture()
            app.settings.translate = false
            app.settings.summarize = true
            var earlier = TranscriptRecord(title: "Earlier", source: .microphone, language: "en", speechModel: "test")
            earlier.status = .completed; earlier.targetLanguage = "zh"
            earlier.segments = [TranscriptSegment(start: 0, end: 1, text: "Not translated.")]
            app.records = [earlier]; app.activeRecordID = earlier.id
            let gate = ResponseGate()
            WorkflowProtocol.handler = { gate.receive($0) }
            app.startQueue()
            try await waitUntil { gate.count == 1 }
            if stoppedDuringSummary {
                gate.last?.replyJSON(["text": "Every word of the file."])
                try await waitUntil { gate.count == 2 }
                XCTAssertEqual(app.fileRun?.stage, .summarizing)
                XCTAssertFalse(try hasNotice(app, XCTUnwrap(app.fileRun?.recordID)), "A summary on its way is not missing")
                XCTAssertTrue(try hasNotice(app, earlier.id), "Work on another transcript changes nothing here")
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
                XCTAssertTrue(try hasNotice(app, record.id))
                XCTAssertEqual(item.status, .completed)
            } else {
                XCTAssertEqual(record.status, .interrupted, "Stopped while transcribing, it is still marked as unfinished")
                XCTAssertEqual(item.status, .cancelled)
            }
        }
    }

    func testSpeechMenuSwitchesModelsAndFallsBackWithinTheSameEngine() throws {
        let root = temporaryRoot()
        let app = app(at: root)
        try app.paths.prepare()
        let tiny = app.paths.models.appendingPathComponent("ggml-tiny.bin")
        let base = app.paths.models.appendingPathComponent("ggml-base.bin")
        try Data([0]).write(to: tiny)
        try Data([0]).write(to: base)
        app.settings.speechProvider = .whisper
        app.settings.modelPath = root.appendingPathComponent("missing.bin").path
        XCTAssertFalse(app.canStart(live: true))
        XCTAssertEqual(app.blocker(live: true)?.action, .settings(.speech, .whisper))
        XCTAssertEqual(app.speechModelChoices.map(\.title), ["Tiny", "Base"])
        app.selectSpeech(SpeechChoice(engine: .whisper, model: tiny.path), live: false)
        XCTAssertTrue(app.canStart(live: true))
        app.deleteModel(at: tiny, of: .whisper)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tiny.path))
        XCTAssertEqual(app.speechChoice(live: false), SpeechChoice(engine: .whisper, model: base.path))
        XCTAssertEqual(app.speechTitle(live: false).model, "Base")
        app.deleteModel(at: base, of: .whisper)
        XCTAssertEqual(app.settings.modelPath, "")
        XCTAssertFalse(app.modelReady)
        let custom = root.appendingPathComponent("custom.bin")
        try Data([0]).write(to: custom)
        app.settings.modelPath = custom.path
        XCTAssertEqual(app.speechModelChoices.last?.id, custom.path, "A model chosen from disk stays selectable")
        app.settings.speechProvider = .compatible; app.settings.speechModelOverride = "my-model"
        XCTAssertEqual(app.speechModelChoices.last?.id, "my-model", "A model named for another server is listed and stays in use")
        app.selectedSpeechModel = "whisper-1"
        XCTAssertEqual(app.settings.effectiveSpeechModel, "whisper-1")
        XCTAssertNil(app.settings.speechModelOverride, "Choosing a listed model clears a custom name")
        let files = app.speechMenu(live: false)
        XCTAssertFalse(files.contains { $0.engine == .nemotron }, "Do not offer models that are not installed")
        let gemini = try XCTUnwrap(files.first { $0.engine == .gemini })
        XCTAssertEqual(gemini.models.first?.id, "gemini-transcribe-1")
        XCTAssertEqual(gemini.models.last?.title, "gemini-3.5-transcribe")
        app.selectSpeech(SpeechChoice(engine: .gemini, model: "gemini-3.5-transcribe"), live: false)
        XCTAssertEqual(app.settings.speechProvider, .gemini)
        XCTAssertEqual(app.settings.effectiveGeminiSpeechModel, "gemini-3.5-transcribe")

        app.settings.speechBaseURL = "https://api.openai.com/v1"
        let live = app.speechMenu(live: true)
        XCTAssertFalse(live.contains { $0.engine == .cohere })
        XCTAssertEqual(live.first { $0.engine == .compatible }?.models, [])
        XCTAssertEqual(live.first { $0.engine == .gemini }?.models.map(\.id), GeminiSpeechModels.liveTranscription)
        app.selectSpeech(SpeechChoice(engine: .compatible), live: true)
        XCTAssertEqual(app.speechChoice(live: true), SpeechChoice(engine: .compatible))
    }

    func testRemovingANemotronFolderSelectsTheRemainingInstallation() throws {
        let app = app(at: temporaryRoot())
        try app.paths.prepare()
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
        XCTAssertTrue(SpeechProvider.choices(live: false, current: .nemotron).contains(.cohere))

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

    func testStartChecksOnlyTheModelsAndKeysRequiredByThisSession() async throws {
        let root = temporaryRoot()
        let app = app(at: root)
        app.settings.speechProvider = .gemini
        fixtureKeys[app.settings.speechEndpoint] = nil
        await app.refreshSavedKeys()
        XCTAssertEqual(app.keyIssue(live: true)?.text.rendered(language: .english), "Add an API key for Gemini.")
        XCTAssertEqual(app.keyIssue(live: true)?.page, .speech)
        XCTAssertEqual(app.blocker(live: true)?.action, .settings(.speech, .gemini))
        XCTAssertFalse(app.canStart(live: true)); XCTAssertFalse(app.canStart(live: false))
        fixtureKeys[app.settings.speechEndpoint] = "test-key"
        await app.refreshSavedKeys()
        XCTAssertNil(app.keyIssue(live: true)); XCTAssertTrue(app.canStart(live: true))
        app.settings.summarize = true
        app.settings.textModel = ""
        XCTAssertFalse(app.canStart(live: true), "A summary needs a text model")
        app.settings.summarize = false
        app.settings.translate = true
        XCTAssertTrue(app.canStart(live: true), "Live direct translation only needs the speech service")
        XCTAssertFalse(app.canStart(live: false), "File translation needs a text model")
        app.settings.textBaseURL = "https://api.openai.com/v1"
        app.settings.textModel = "test-model"
        await app.refreshSavedKeys()
        XCTAssertEqual(app.keyIssue(live: false)?.page, .text)
        app.settings.textBaseURL = "http://127.0.0.1:11434/v1"
        await app.refreshSavedKeys()
        XCTAssertTrue(app.canStart(live: false))
        app.settings.textProvider = .apple
        app.settings.cloudDirectTranslation = false
        XCTAssertEqual(app.canStart(live: true), NativeAppleText.availabilityIssue == nil)
        XCTAssertEqual(app.textIssue(live: false), NativeAppleText.availabilityIssue)
        app.settings.translate = false
        XCTAssertTrue(app.canStart(live: true), "Unavailable text intelligence must not block transcription by itself")
    }

    func testStopAndSaveDoesNotWaitOutATextServiceThatStoppedAnswering() async throws {
        defer { WorkflowProtocol.handler = nil }
        let app = app(at: temporaryRoot())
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

    func testUnreadableSettingsLeaveHistoryVisibleAndAreBackedUpOnTheFirstSave() throws {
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
        app.error = nil
        app.settings.vocabulary = "kept"
        app.saveSettings()
        XCTAssertNil(app.error)
        let backups = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("settings.unreadable-") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(XCTUnwrap(backups.first))), broken)
        XCTAssertEqual(try store.loadSettings(), app.settings)
    }
}
