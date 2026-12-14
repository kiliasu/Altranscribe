import XCTest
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

    private func app(at root: URL) -> AppModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WorkflowProtocol.self]
        let keys = ServiceKeys(read: { self.fixtureKeys[$0] ?? "" }, contains: { self.fixtureKeys[$0] != nil })
        return AppModel(paths: AppPaths(root: root), api: APIClient(session: URLSession(configuration: config)), serviceKeys: keys)
    }
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate(), "The operation did not settle")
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
                request.replyJSON(["text": "A sentence. Another one.", "segments": [
                    ["start": 0, "end": 1, "text": "A sentence."], ["start": 1, "end": 2, "text": "Another one."]
                ]])
            } else {
                textCalls += 1
                if textCalls == 1 { request.reply("第一句。") }
                else { request.reply("rate limit", status: 429) }
            }
        }
        app.startTranscription()
        try await waitUntil { !app.busy }
        let record = try XCTUnwrap(app.records.first)
        XCTAssertEqual(record.status, .completed)
        XCTAssertEqual(record.textGaps, [.translation, .summary])
        XCTAssertEqual(app.queue.first?.gaps, record.textGaps)
        XCTAssertEqual(textCalls, 2, "A rate limit should also stop this file's automatic summary request")
        XCTAssertEqual(record.segments[0].translation, "第一句。")
        XCTAssertEqual(record.segments[1].translationError?.arguments, ["429"])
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
                XCTAssertTrue(body.contains("Another one."))
                request.reply("第二句。")
            }
        }
        app.retryTextTasks(record.id)
        try await waitUntil { !app.busy }
        XCTAssertEqual(speechCalls, 1)
        XCTAssertEqual(textCalls, 4)
        XCTAssertEqual(app.records.count, 1)
        XCTAssertEqual(app.records[0].targetLanguage, "zh")
        XCTAssertEqual(app.records[0].segments.map(\.translation), ["第一句。", "第二句。"])
        XCTAssertEqual(app.records[0].summary, "Notes")
        XCTAssertNil(app.records[0].error)
        XCTAssertTrue(try XCTUnwrap(app.store.load().records.first).textGaps.isEmpty)
        XCTAssertEqual(app.queue.first?.gaps, [])
        app.clearCompletedQueue()
        XCTAssertTrue(app.queue.isEmpty)
    }

    func testCancellationAfterAudioEOFLeavesOnlyTextToRetryIncludingAfterRestart() async throws {
        defer { WorkflowProtocol.handler = nil }
        let (app, file) = try fileFixture()
        app.settings.summarize = true
        let gate = ResponseGate()
        WorkflowProtocol.handler = { gate.receive($0) }
        app.startTranscription()
        try await waitUntil { gate.count == 1 }
        gate.last?.replyJSON(["text": "A complete recording."])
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
        WorkflowProtocol.handler = { request in
            XCTAssertFalse(request.request.url?.path.hasSuffix("audio/transcriptions") == true)
            let body = String(decoding: request.encodedBody(), as: UTF8.self)
            request.reply(body.contains("Summarize") ? #"{"title":"Report","summary":"Complete"}"# : "转写已完成。")
        }
        loaded.retryTextTasks(record.id)
        try await waitUntil { !loaded.busy }
        XCTAssertTrue(loaded.records[0].textGaps.isEmpty)
        XCTAssertEqual(loaded.records[0].summary, "Complete")
        XCTAssertEqual(loaded.records[0].segments[0].translation, "转写已完成。")
    }

    func testTextRecoveryCheckpointsSuccessBeforeCancellationAndDoesNotRepeatIt() async throws {
        defer { WorkflowProtocol.handler = nil }
        let app = app(at: temporaryRoot())
        app.settings.textModel = "fixture"
        var record = TranscriptRecord(title: "Missing", source: .file, language: "en", speechModel: "fixture")
        record.status = .completed
        record.targetLanguage = "zh"
        record.segments = (1...3).map { TranscriptSegment(start: Double($0), end: Double($0 + 1), text: "Sentence \($0).") }
        record.segments[0].translation = "已有译文。"
        app.records = [record]
        try app.store.save(record)
        let gate = ResponseGate()
        WorkflowProtocol.handler = { gate.receive($0) }
        app.retryTextTasks(record.id)
        try await waitUntil { gate.count == 1 }
        gate.reply("已补第二句。")
        try await waitUntil { gate.count == 2 }
        app.cancel()
        try await waitUntil { !app.busy }
        let saved = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(saved.segments.map(\.translation), ["已有译文。", "已补第二句。", nil])
        XCTAssertEqual(saved.textGaps, [.translation])
        var count = 0
        WorkflowProtocol.handler = { request in count += 1; request.reply("第三句。") }
        app.retryTextTasks(record.id)
        try await waitUntil { !app.busy }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(app.records[0].segments.map(\.translation), ["已有译文。", "已补第二句。", "第三句。"])
    }

    func testCleanDirectStopPublishesAnUnmarkedTailToHistoryAndExport() async throws {
        let root = temporaryRoot()
        let model = app(at: root)
        var settings = AppSettings()
        settings.speechProvider = .gemini
        settings.translate = true
        settings.summarize = false
        var record = TranscriptRecord(title: "Direct", source: .system, language: "zh", speechModel: settings.liveSpeechModel)
        record.targetLanguage = "en"
        model.records = [record]
        try model.store.save(record)
        var state = CloudSpeechState(provider: .gemini, direct: true)
        func receive(_ content: [String: Any]) async throws {
            for update in state.receive(["serverContent": content]) {
                try await model.saveSegments(update.finalized ? [update.segment] : [], partial: update.finalized ? nil : update.segment,
                                             recordID: record.id, configuration: settings, textKey: "", directLine: update.directLine)
            }
        }
        let source = ["开门。关灯。", "出发。", "停车。"]
        let translations = ["Open the door and turn off the light!", "Go! Now!", "Stop!"]
        // A two-to-one exchange followed by a one-to-two reply can be a
        // merge/split or a delay. Keep the disputed span as one bilingual unit.
        func groups(_ values: [String], through i: Int) -> [String] {
            [values.prefix(min(i + 1, 2)).joined()] + values.prefix(i + 1).dropFirst(2)
        }
        for i in source.indices {
            state.accept(AudioChunk(samples: [Float](repeating: 0.1, count: 16_000), start: Double(i)))
            try await receive(["inputTranscription": ["text": source[i]]])
            // The last translation and its receipt can share a packet. Keep
            // revisions to the earlier ID when that packet closes the new one.
            if i == source.count - 1 {
                try await receive(["outputTranscription": ["text": translations[i]], "generationComplete": true])
            } else {
                try await receive(["outputTranscription": ["text": translations[i]]])
                try await receive(["generationComplete": true])
            }
            try await receive(["turnComplete": true])
            let snapshot = try XCTUnwrap(model.store.load().records.first)
            XCTAssertEqual(snapshot.segments.map(\.text), groups(source, through: i))
            XCTAssertEqual(snapshot.segments.compactMap(\.translation), groups(translations, through: i))
        }

        let stable = model.records[0].segments.map(\.id)
        state.accept(AudioChunk(samples: [0.1], start: 4))
        try await receive(["inputTranscription": ["text": "在这里。"]])
        try await receive(["outputTranscription": ["text": "Here"]])
        let draft = model.records[0].committedSnapshot
        XCTAssertEqual(draft.segments.last?.recoveredTranslation, "Here")
        XCTAssertFalse(TranscriptExport.render(draft, as: .text).contains("Here"))
        for update in state.settleDirectOutput() {
            XCTAssertTrue(update.finalized)
            try await model.saveSegments([update.segment], recordID: record.id, configuration: settings,
                                         textKey: "", directLine: update.directLine)
        }
        try await model.finishRecord(record.id, configuration: settings, textKey: "")
        let reopened = app(at: root)
        let saved = try XCTUnwrap(reopened.records.first)
        XCTAssertEqual(saved.segments.map(\.text), groups(source, through: 2) + ["在这里。"])
        XCTAssertEqual(Array(saved.segments.dropLast().map(\.id)), stable)
        XCTAssertEqual(saved.segments.compactMap(\.translation), groups(translations, through: 2) + ["Here"])
        XCTAssertTrue(saved.segments.compactMap(\.recoveredTranslation).isEmpty)
        XCTAssertTrue(saved.textGaps.isEmpty)
        XCTAssertFalse(ExportNotes(saved).contains(.unconfirmed))
        for format in [ExportFormat.text, .subtitles] {
            let result = await reopened.export([record.id], format: format, into: root)
            XCTAssertTrue(result.failed.isEmpty)
            let exported = try String(contentsOf: XCTUnwrap(result.files.first), encoding: .utf8)
            for translation in translations + ["Here"] {
                XCTAssertEqual(exported.components(separatedBy: translation).count, 2, "\(format)")
            }
        }
    }

    func testAmbiguousEndingCanBeRetriedWithoutReplacingTheEarlierTranslation() async throws {
        defer { WorkflowProtocol.handler = nil }
        let root = temporaryRoot()
        var state = CloudSpeechState(provider: .gemini, direct: true)
        for source in ["开门。", "关灯。"] {
            _ = state.receive(["serverContent": ["inputTranscription": ["text": source]]])
        }
        _ = state.receive(["serverContent": ["outputTranscription": ["text": "Open the door!"]]])
        var record = TranscriptRecord(title: "Ending", source: .system, language: "zh", speechModel: "test")
        record.targetLanguage = "en"
        record.status = .completed
        record.segments = state.settleDirectOutput().map(\.segment)
        try app(at: root).store.save(record)

        let model = app(at: root)
        let reopened = try XCTUnwrap(model.records.first)
        let line = try XCTUnwrap(reopened.translationToReview)
        XCTAssertEqual(line.endingForReview, "关灯。")
        XCTAssertTrue(reopened.textGaps.isEmpty, "A combined translation must never be retried automatically.")
        XCTAssertTrue(ExportNotes(reopened).contains(.reviewEnding))
        model.settings.textModel = "test-model"
        var inputs: [String] = []
        WorkflowProtocol.handler = { request in
            let body = try? JSONSerialization.jsonObject(with: request.encodedBody()) as? [String: Any]
            let messages = body?["messages"] as? [[String: Any]]
            inputs.append(messages?.last?["content"] as? String ?? "")
            if inputs.count == 1 { request.reply("", status: 400) }
            else { request.reply("Turn off the light!") }
        }
        model.reviewTranslation(record.id, lineID: line.id, translate: true)
        try await waitUntil { !model.busy }
        XCTAssertNotNil(model.error)
        XCTAssertEqual(try model.store.load().records.first?.segments, reopened.segments)
        model.error = nil
        model.reviewTranslation(record.id, lineID: line.id, translate: true)
        try await waitUntil { !model.busy }
        let saved = try XCTUnwrap(app(at: root).records.first)
        XCTAssertEqual(inputs, Array(repeating: LineTranslation.message("关灯。"), count: 2))
        XCTAssertEqual(saved.segments.map(\.id), [line.id])
        XCTAssertEqual(saved.segments.first?.translation, "Open the door!\nTurn off the light!")
        XCTAssertNil(saved.translationToReview)
        XCTAssertFalse(ExportNotes(saved).contains(.reviewEnding))
    }

    func testTwoLateRepliesCanCorrectAnApparentInitialMergeOnTheSameIDs() async throws {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        var updates: [CloudSpeechUpdate] = []
        let samples = [Float](repeating: 0.04, count: 1600)
        state.accept(AudioChunk(samples: samples, start: 0))
        func send(_ frame: Int, _ input: String?, _ output: String? = nil, end: Bool = false) {
            state.accept(AudioChunk(samples: samples, start: Double(frame - 1) / 10))
            var content: [String: Any] = [:]
            if let input { content["inputTranscription"] = ["text": input] }
            if let output { content["outputTranscription"] = ["text": output] }
            if end { content["generationComplete"] = true }
            updates += state.receive(["serverContent": content])
        }
        func reopen(_ changes: [CloudSpeechUpdate]) async throws -> [TranscriptSegment] {
            let root = temporaryRoot(), record = TranscriptRecord(title: "Delay", source: .system, language: "zh", speechModel: "live")
            let model = app(at: root)
            model.records = [record]
            var settings = AppSettings()
            settings.speechProvider = .gemini
            settings.translate = true
            for update in changes {
                try await model.saveSpeechUpdate(update, recordID: record.id, configuration: settings, textKey: "")
            }
            return try XCTUnwrap(app(at: root).records.first).segments
        }
        // A three-second delay initially looks like AB translated together
        // after one second. Two independent replies follow the last source.
        send(18, "开门。")
        send(38, "关灯。")
        send(43, "穿好")
        send(48, nil, "Open the door!")
        send(58, "外套。")
        send(63, "拿好")
        send(68, nil, "Turn off the lights!")
        send(78, "雨伞。")
        let ids = state.directKeysInOrder.compactMap { state.lines[$0]?.id }
        send(88, nil, "Put on your coat!")
        let earlier = (state, updates)
        send(108, nil, "Take the umbrella!", end: true)
        let rows = try await reopen(updates + state.settleDirectOutput())
        XCTAssertEqual(rows.map(\.id), ids)
        XCTAssertEqual(rows.map(\.text), ["开门。关灯。", "穿好外套。", "拿好雨伞。"])
        XCTAssertEqual(rows.compactMap(\.translation), ["Open the door!Turn off the lights!", "Put on your coat!", "Take the umbrella!"])
        XCTAssertEqual(rows.map { Int(($0.start * 10).rounded()) }, [0, 38, 58])

        // With no matching cadence the last reply could also be a split.
        // Keep the whole bilingual span and retire the old rows atomically.
        (state, updates) = earlier
        send(111, nil, "Take the umbrella!", end: true)
        let grouped = try await reopen(updates + state.settleDirectOutput())
        XCTAssertEqual(grouped.map(\.id), Array(ids.prefix(1)))
        XCTAssertEqual(grouped.map(\.text), [rows.map(\.text).joined()])
        XCTAssertEqual(grouped.compactMap(\.translation), [rows.compactMap(\.translation).joined()])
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
        XCTAssertEqual(reopened.translationToReview?.endingForReview, "关灯。")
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
        try await app.saveSegments([b], recordID: record.id, configuration: settings, textKey: "", directLine: .continuous(new))
        let final = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(final.segments.map(\.translation), ["交接之前。", "交接之后。"])
        XCTAssertNil(final.segments.last?.recoveredTranslation)
    }

    func testRestoringANormalFileDurationDoesNotShowRecoveryAfterTheNextEdit() async throws {
        defer { WorkflowProtocol.handler = nil }
        enum Edit: CaseIterable { case rename, translate, retry, summarize }
        for edit in Edit.allCases {
            let root = temporaryRoot()
            let original = app(at: root)
            let file = root.appendingPathComponent("Meeting.wav")
            let audio = WaveEncoder.encode([Float](repeating: 0.05, count: 32_000))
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
            XCTAssertEqual(loaded.recordingDuration, 2)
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
            case .summarize: XCTAssertEqual(saved.summary, "Brief notes.")
            }
            XCTAssertEqual(saved.recordingDuration, 2)
            XCTAssertEqual(saved.fullText, record.fullText)
            XCTAssertNil(reopened.store.recoveryFolder(for: record.id), "\(edit)")
            XCTAssertEqual(try Data(contentsOf: file), audio)
        }
    }

    func testManualAndLegacyTitlesSurviveSummaryAndReloadWithTheirRecording() async throws {
        defer { WorkflowProtocol.handler = nil }
        for manual in [true, false] {
            let app = app(at: temporaryRoot())
            app.settings.textModel = "test-model"
            var record = TranscriptRecord(title: "Original", source: .system, language: "en", speechModel: "test")
            record.titleOrigin = manual ? .generated : nil
            record.status = .completed
            record.hasRecording = true
            record.recordingFilename = "Fixture.m4a"
            record.recordingDirectory = app.paths.recordings.path
            record.segments = [TranscriptSegment(start: 0, end: 1, text: "Notes")]
            try FileManager.default.createDirectory(at: app.paths.recordings, withIntermediateDirectories: true)
            try Data("synthetic".utf8).write(to: app.paths.recording(record))
            try app.store.save(record)
            app.records = [record]
            if manual { app.renameRecord(record.id, title: "My hand-picked title") }
            let before = try XCTUnwrap(app.store.load().records.first)
            let file = app.paths.recording(before)
            WorkflowProtocol.handler = { $0.reply(#"{"title":"AI title","summary":"New summary"}"#) }
            for _ in 0..<2 {
                app.postProcess(app.records[0], summary: true)
                try await waitUntil { !app.busy }
            }
            let saved = try XCTUnwrap(app.store.load().records.first)
            XCTAssertEqual(saved.titleOrigin, manual ? .manual : nil)
            XCTAssertEqual(saved.title, manual ? "My hand-picked title" : "Original")
            XCTAssertEqual(saved.summary, "New summary")
            XCTAssertEqual(app.paths.recording(saved), file)
            XCTAssertEqual(try Data(contentsOf: file), Data("synthetic".utf8))
        }
    }

    func testRetranslationKeepsARecoveredTranslationWithoutAnySourceText() async throws {
        defer { WorkflowProtocol.handler = nil }
        let app = app(at: temporaryRoot())
        app.settings.textModel = "test-model"
        var record = TranscriptRecord(title: "Recovery", source: .system, language: "en", speechModel: "test")
        record.status = .interrupted
        record.targetLanguage = "fr"
        record.segments = [TranscriptSegment(start: 0, end: 1, text: "Hello."), TranscriptSegment(start: 1, end: 2, text: "")]
        record.segments[1].recoveredTranslation = "Bonjour."
        app.records = [record]
        try app.store.save(record)
        var requests = 0
        WorkflowProtocol.handler = { request in requests += 1; request.reply("你好。") }
        app.postProcess(record, summary: false, into: "zh")
        try await waitUntil { !app.busy }
        let saved = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(saved.segments.map(\.translation), ["你好。", nil])
        XCTAssertEqual(saved.segments.last?.recoveredTranslation, "Bonjour.")
        XCTAssertFalse(TranscriptExport.render(saved, as: .text).contains("Bonjour."))
    }

    func testRecoverableSourceInterruptionTranscribesItsTailWithoutStartingASummary() async throws {
        defer { WorkflowProtocol.handler = nil }
        let app = app(at: temporaryRoot())
        var configuration = AppSettings()
        configuration.speechProvider = .compatible
        configuration.speechBaseURL = "http://127.0.0.1:9/v1"
        configuration.summarize = true; configuration.textModel = "fixture"
        let record = TranscriptRecord(title: "Tail", source: .microphone, language: "en", speechModel: "fixture")
        app.records = [record]; try app.store.save(record)
        var calls = 0
        WorkflowProtocol.handler = { request in
            calls += 1
            XCTAssertTrue(request.request.url?.path.hasSuffix("audio/transcriptions") == true)
            request.replyJSON(["text": "The missing tail."])
        }
        let cause = AppError("Input disconnected.")
        let chunks = AsyncThrowingStream<AudioChunk, Error> { stream in
            stream.yield(AudioChunk(samples: [Float](repeating: 0.1, count: 40_000), start: 0))
            stream.finish(throwing: CaptureSourceInterruption(cause: cause))
        }
        do {
            try await app.processLiveStream(chunks, recordID: record.id, configuration: configuration,
                                            keys: ("", ""), summaryLanguage: "en")
            XCTFail("A disconnected source must still be reported")
        } catch {
            XCTAssertEqual(error as? AppError, cause)
        }
        XCTAssertEqual(calls, 1)
        let saved = try XCTUnwrap(app.store.load().records.first)
        XCTAssertEqual(saved.fullText, "The missing tail.")
        XCTAssertNil(saved.summary)
        XCTAssertNotEqual(saved.status, .completed)
    }

    func testTimestampedDirectTranslationStaysRecoverableUntilTheWindowIsFinal() async throws {
        var state = CloudSpeechState(provider: .compatible, direct: true)
        state.accept(AudioChunk(samples: Array(repeating: 0.1, count: 96_000), start: 0))
        let app = app(at: temporaryRoot())
        var record = TranscriptRecord(title: "Timed", source: .system, language: "en", speechModel: "direct")
        record.targetLanguage = "zh"; app.records = [record]
        var settings = AppSettings()
        settings.speechProvider = .compatible; settings.translate = true

        func deliver(_ updates: [CloudSpeechUpdate]) async throws {
            for update in updates {
                try await app.saveSegments(update.finalized ? [update.segment] : [], partial: update.finalized ? nil : update.segment,
                    recordID: record.id, configuration: settings, textKey: "", directLine: update.directLine)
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
        for format in ExportFormat.allCases {
            XCTAssertFalse(TranscriptExport.render(app.records[0], as: format, language: .english).contains("一"))
        }
        try await deliver(state.receive(["type": "session.output_transcript.delta", "elapsed_ms": 5300.0, "delta": "下一句。"]))
        try await deliver(state.receive(["type": "session.output_transcript.delta", "elapsed_ms": 300.0, "delta": "百。"]))
        XCTAssertTrue(app.records[0].committedSnapshot.segments.allSatisfy { $0.translation == nil })
        try await deliver(state.receive(["type": "session.closed"]))
        let final = try XCTUnwrap(app.store.load().records.first)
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
        let snapshot = app.records[0]
        XCTAssertTrue(ExportNotes(snapshot).contains(.unconfirmed))
        for format in ExportFormat.allCases {
            let output = TranscriptExport.render(snapshot, as: format)
            XCTAssertFalse(output.contains("初步译文"))
            XCTAssertTrue(output.contains("final words"))
        }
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
        fixtureKeys[app.settings.textEndpoint] = "fixture"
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
        // This second fixture represents a new recording that has not been manually renamed.
        recorded.titleOrigin = .generated
        recorded.sourcePath = nil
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
        fixtureKeys[app.settings.speechEndpoint] = nil
        await app.refreshSavedKeys()
        XCTAssertEqual(app.keyIssue(live: true)?.text.rendered(language: .english), "Add an API key for Gemini.")
        XCTAssertEqual(app.keyIssue(live: true)?.page, .speech)
        XCTAssertEqual(app.blocker(live: true)?.action, .settings(.speech, .gemini))
        XCTAssertFalse(app.canStart(live: true)); XCTAssertFalse(app.canStart(live: false))
        fixtureKeys[app.settings.speechEndpoint] = "test-key"
        await app.refreshSavedKeys()
        XCTAssertNil(app.keyIssue(live: true)); XCTAssertTrue(app.canStart(live: true))
        // A summary needs the text service's key too; a local service needs none.
        app.settings.summarize = true; app.settings.textBaseURL = "https://api.openai.com/v1"; app.settings.textModel = "gpt-6.1-sol"
        fixtureKeys[app.settings.textEndpoint] = nil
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
            XCTAssertEqual(saved.segments[1].recoveredTranslation, "第二句。")
            XCTAssertFalse(TranscriptExport.render(saved, as: .text).contains("第二句。"))
            // A clean close then makes the last line final as well.
            try await app.saveSegments([first, second], recordID: record.id, configuration: settings, textKey: "")
            XCTAssertEqual(try app.store.load().records.first?.segments.map(\.translation), ["第一句。", "第二句。"])
            XCTAssertTrue(app.records[0].segments.allSatisfy { $0.recoveredTranslation == nil })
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
