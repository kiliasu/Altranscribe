import XCTest
@testable import AltranscribeCore

/// A scripted Live API endpoint. It answers setup, activity ends and audio the way the real
/// services do, with knobs for the failures a long recording must survive. No network is used.
private final class FakeSpeechServer: @unchecked Sendable {
    struct Options {
        /// 1-based connection indexes whose handshake drops instead of completing.
        var failConnections: Set<Int> = []
        /// Connections that never answer an activity end.
        var silentConnections: Set<Int> = []
        /// Activities (1-based per connection) the service hears as noise: like the real service, it sends
        /// no event at all for them, not even a completion.
        var noiseTurns: Set<Int> = []
        var responseDelay: Duration = .zero
        var firstAudioSendDelay: Duration = .zero
        /// Connections that receive a GoAway with this timeLeft once their first audio frame arrives.
        var goAwayAfterAudio: [Int: String] = [:]
        /// The service refuses the connection with this HTTP status: nothing can be sent on it.
        var refusal: Int?
        /// Connections that go silent after setup: the socket stays open and no ping is ever answered.
        var unansweredPings: Set<Int> = []
        /// The service closes the connection at setup with this reason.
        var closeAtSetup: String?
        /// The connection fails on this side at setup, such as with no network.
        var failAtSetup: URLError?
        /// As the Live API does, the service closes a connection that was sent nothing for this long.
        var idleClose: Duration?
    }
    private let lock = NSLock()
    private let options: Options
    private var sockets: [FakeSocket] = []
    init(_ options: Options = Options()) { self.options = options }

    var factory: CloudSpeechSocketFactory { { [self] _ in self.open() as any CloudSpeechSocket } }
    var connectionCount: Int { lock.withLock { sockets.count } }
    var firstAudioSendDelay: Duration { options.firstAudioSendDelay }
    func socket(_ index: Int) -> FakeSocket { lock.withLock { sockets[index - 1] } }

    private func open() -> FakeSocket {
        lock.withLock {
            let socket = FakeSocket(index: sockets.count + 1, server: self)
            socket.refusal = options.refusal
            socket.answersPings = !options.unansweredPings.contains(socket.index)
            sockets.append(socket)
            return socket
        }
    }

    func handle(_ event: [String: Any], from socket: FakeSocket) {
        if let limit = options.idleClose {
            let received = socket.sentCount
            Task { try? await Task.sleep(for: limit); if socket.sentCount == received { socket.drop() } }
        }
        if event["type"] as? String == "session.update" {
            socket.push(["type": "session.updated"])
            return
        }
        if event["setup"] != nil {
            if options.failConnections.contains(socket.index) { socket.drop(); return }
            if let reason = options.closeAtSetup { socket.closeReason = reason; socket.drop(); return }
            if let error = options.failAtSetup { socket.failure = error; socket.drop(); return }
            socket.push(["setupComplete": [String: String]()])
            return
        }
        guard let input = event["realtimeInput"] as? [String: Any] else { return }
        if input["audio"] != nil, let timeLeft = options.goAwayAfterAudio[socket.index], socket.markGoAwaySent() {
            socket.push(["goAway": ["timeLeft": timeLeft]])
        }
        if input["activityEnd"] != nil {
            guard !options.silentConnections.contains(socket.index) else { return }
            let turn = socket.nextTurn()
            guard !options.noiseTurns.contains(turn) else { return }
            let respond = {
                socket.push(["serverContent": ["interimInputTranscription": ["text": "turn \(turn)"]]])
                socket.push(["serverContent": ["inputTranscription": ["text": "turn \(turn) on \(socket.index)"]]])
                socket.push(["serverContent": ["generationComplete": true]])
            }
            if options.responseDelay == .zero { respond() }
            else {
                let delay = options.responseDelay
                Task { try? await Task.sleep(for: delay); respond() }
            }
        }
    }
}

private final class FakeSocket: CloudSpeechSocket, @unchecked Sendable {
    let index: Int
    private weak var server: FakeSpeechServer?
    private let lock = NSLock()
    private var queue: [Data] = []
    private var waiter: CheckedContinuation<Data?, Error>?
    private var closed: Error?
    private var turns = 0, goAwaySent = false, audioStarted = false
    private var sent: [[String: Any]] = []
    var refusal: Int?
    var answersPings = true
    var httpStatus: Int? { refusal }
    var closeCode: Int?
    var closeReason: String?
    var failure: Error?
    var isClosed: Bool { lock.withLock { closed != nil } }

    init(index: Int, server: FakeSpeechServer) { self.index = index; self.server = server }
    func resume() {}
    func send(_ text: String) async throws {
        if refusal != nil { throw URLError(.badServerResponse) }
        if let failure { throw failure }
        if let closed = lock.withLock({ self.closed }) { throw closed }
        let event = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] ?? [:]
        if index == 1, (event["realtimeInput"] as? [String: Any])?["audio"] != nil {
            let first = lock.withLock { () -> Bool in
                if audioStarted { return false }
                audioStarted = true; return true
            }
            if first { try await Task.sleep(for: server?.firstAudioSendDelay ?? .zero) }
        }
        if let closed = lock.withLock({ self.closed }) { throw closed }
        lock.withLock { sent.append(event) }
        server?.handle(event, from: self)
    }
    func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !queue.isEmpty {
                let data = queue.removeFirst(); lock.unlock(); continuation.resume(returning: data)
            } else if let closed {
                lock.unlock(); continuation.resume(throwing: closed)
            } else { waiter = continuation; lock.unlock() }
        }
    }
    func ping() async throws {
        // A peer that went silent answers nothing until the socket is given up.
        while !answersPings {
            if let closed = lock.withLock({ self.closed }) { throw closed }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    func cancel() { close(with: CancellationError()) }
    /// The server dropped the connection.
    func drop() { close(with: URLError(.networkConnectionLost)) }

    func push(_ event: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: event)
        lock.lock()
        if let waiter { self.waiter = nil; lock.unlock(); waiter.resume(returning: data) }
        else { queue.append(data); lock.unlock() }
    }
    func nextTurn() -> Int { lock.withLock { () -> Int in turns += 1; return turns } }
    func markGoAwaySent() -> Bool {
        lock.withLock { () -> Bool in
            if goAwaySent { return false }
            goAwaySent = true; return true
        }
    }
    func count(_ key: String) -> Int {
        lock.withLock { sent.filter { ($0["realtimeInput"] as? [String: Any])?[key] != nil }.count }
    }
    var commitCount: Int { lock.withLock { sent.filter { $0["type"] as? String == "input_audio_buffer.commit" }.count } }
    var sentCount: Int { lock.withLock { sent.count } }
    private func close(with error: Error) {
        lock.lock(); closed = error; let waiter = self.waiter; self.waiter = nil; lock.unlock()
        waiter?.resume(throwing: error)
    }
}

private final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [UUID: TranscriptSegment] = [:]
    private var failures: [AppError] = []
    private var finalized: Set<UUID> = []
    private var streams: Set<UUID> = []
    func accept(_ update: CloudSpeechUpdate) {
        lock.withLock {
            for id in update.supersededIDs { lines[id] = nil; finalized.remove(id) }
            for row in update.preceding { lines[row.id] = row; finalized.insert(row.id) }
            lines[update.segment.id] = update.segment
            if case .continuous(let id) = update.directLine { streams.insert(id) }
            if update.finalized { finalized.insert(update.segment.id) } else { finalized.remove(update.segment.id) }
        }
    }
    var finalizedCount: Int { lock.withLock { finalized.count } }
    var finalizedText: [String] { lock.withLock { finalized.compactMap { lines[$0]?.text }.sorted() } }
    var streamCount: Int { lock.withLock { streams.count } }
    func fail(_ error: AppError) { lock.withLock { failures.append(error) } }
    var text: String { lock.withLock { lines.values.sorted { $0.start < $1.start }.map(\.text).joined(separator: " ") } }
    var translation: String { lock.withLock { lines.values.sorted { $0.start < $1.start }.compactMap(\.translation).joined() } }
    var lineCount: Int { lock.withLock { lines.count } }
    var failureCount: Int { lock.withLock { failures.count } }
}

final class CloudSessionTests: XCTestCase {
    private func gemini() -> AppSettings {
        var settings = AppSettings(); settings.speechProvider = .gemini; settings.sourceLanguage = "en"
        return settings
    }
    private func session(_ server: FakeSpeechServer, capture: Capture,
                         renewAfter: Duration = .seconds(600), renewBy: Duration = .seconds(630),
                         drainTimeout: Duration = .seconds(5), settings: AppSettings? = nil,
                         idleLimit: Duration = .seconds(90), pausedLoss: Duration = .seconds(30),
                         resumeLimit: Duration = .seconds(40), recovery: CloudSpeechSession.RecoveryPolicy = .keepRecording,
                         directFlush: Duration = .milliseconds(200)) -> CloudSpeechSession {
        var tuning = CloudSpeechTuning()
        tuning.idleLimit = idleLimit; tuning.pausedLoss = pausedLoss; tuning.resumeLimit = resumeLimit
        tuning.trailingSilenceFrames = 1
        tuning.directSettle = .milliseconds(200); tuning.directSegmentGap = .milliseconds(50)
        tuning.directFlush = directFlush
        return CloudSpeechSession(settings: settings ?? gemini(), key: "test-key", renewAfter: renewAfter, renewBy: renewBy,
                                  drainTimeout: drainTimeout, tuning: tuning, session: nil, makeSocket: server.factory,
                                  recovery: recovery, onUpdate: { capture.accept($0) }, onFailure: { capture.fail($0) })
    }
    /// Feeds 100 ms frames of flat tone (above the local voice gate) or silence, as the capture pipeline does.
    @discardableResult
    private func feed(_ speech: CloudSpeechSession, seconds: Double, voice: Bool, from start: Double) async throws -> Double {
        var at = start
        for _ in 0..<Int((seconds * 10).rounded()) {
            try await speech.accept(AudioChunk(samples: Array(repeating: voice ? 0.1 : 0, count: 1600), start: at))
            at += 0.1
        }
        return at
    }
    private func wait(for condition: @escaping @Sendable () async -> Bool, timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { return XCTFail("The session did not reach the expected state in time") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testOpenAITranscriptionDisconnectAfterFinalCommit() async throws {
        enum Ending { case confirmed, missingFinal, rejected, stillRecording }
        for ending in [Ending.confirmed, .missingFinal, .rejected, .stillRecording] {
            let server = FakeSpeechServer(), capture = Capture()
            var settings = AppSettings(); settings.speechProvider = .compatible
            let speech = CloudSpeechSession(settings: settings, key: "test-key", renewAfter: nil, renewBy: nil,
                                            drainTimeout: .seconds(2), tuning: CloudSpeechTuning(), session: nil,
                                            makeSocket: server.factory, onUpdate: { update in
                                                if ending == .confirmed, update.finalized {
                                                    try await Task.sleep(for: .milliseconds(150))
                                                }
                                                capture.accept(update)
                                            },
                                            onFailure: { capture.fail($0) })
            try await speech.start()
            let socket = server.socket(1)
            var at = try await feed(speech, seconds: 1, voice: true, from: 0)
            // A previous success must never stand in for the final window's own confirmation.
            if ending == .missingFinal {
                try await speech.accept(AudioChunk(samples: Array(repeating: 0, count: 11_200), start: at))
                socket.push(["type": "input_audio_buffer.committed", "item_id": "first"])
                socket.push(["type": "conversation.item.input_audio_transcription.completed",
                             "item_id": "first", "transcript": "Earlier words."])
                try await wait(for: { capture.text == "Earlier words." })
                at = try await feed(speech, seconds: 1, voice: true, from: at + 0.7)
            }
            // Silence commits this window during recording. All other cases commit during Stop.
            if ending == .stillRecording {
                try await speech.accept(AudioChunk(samples: Array(repeating: 0, count: 11_200), start: at))
            }
            let finish = ending == .stillRecording ? nil : Task { try await speech.finish() }
            try await wait(for: { socket.commitCount == (ending == .missingFinal ? 2 : 1) })
            socket.push(["type": "input_audio_buffer.committed", "item_id": "last"])
            if ending == .confirmed || ending == .stillRecording {
                socket.push(["type": "conversation.item.input_audio_transcription.completed",
                             "item_id": "last", "transcript": "Final words."])
            }
            if ending == .rejected { socket.push(["type": "error", "error": ["code": "rate_limit_exceeded"]]) }
            socket.drop()
            if ending == .stillRecording {
                try await wait(for: { capture.text == "Final words." })
                try await Task.sleep(for: .milliseconds(50))
            }
            do {
                let confirmed = try await (finish ?? Task { try await speech.finish() }).value
                XCTAssertNotEqual(ending, .rejected)
                XCTAssertEqual(confirmed, ending != .missingFinal)
                let gaps = await speech.gaps
                XCTAssertEqual(gaps.isEmpty, ending != .missingFinal)
                if ending != .missingFinal { XCTAssertEqual(capture.text, "Final words.") }
                XCTAssertEqual(capture.failureCount, 0)
            } catch let error as AppError {
                XCTAssertEqual(ending, .rejected)
                XCTAssertEqual(capture.failureCount, 1)
                XCTAssertEqual(error.message.key, "HTTP %@. Rate limit or quota exceeded.")
            }
        }
    }

    func testARepeatedCompletionCannotClearAnEarlierUnansweredActivity() async throws {
        let server = FakeSpeechServer(.init(noiseTurns: [1, 3])), capture = Capture()
        let speech = session(server, capture: capture, drainTimeout: .milliseconds(400))
        try await speech.start()
        var at = try await feed(speech, seconds: 1, voice: true, from: 0)
        at = try await feed(speech, seconds: 0.7, voice: false, from: at)
        at = try await feed(speech, seconds: 1, voice: true, from: at)
        try await feed(speech, seconds: 0.7, voice: false, from: at)
        try await wait(for: { capture.finalizedCount == 1 })
        server.socket(1).push(["serverContent": ["turnComplete": true]])
        let began = ContinuousClock.now
        let confirmed = try await speech.finish()
        XCTAssertFalse(confirmed)
        let warning = await speech.warning
        XCTAssertNotNil(warning)
        XCTAssertLessThan(began.duration(to: .now), .seconds(2))
        XCTAssertEqual(capture.text, "turn 2 on 1")
        XCTAssertEqual(capture.failureCount, 0)
    }

    func testLongSilenceDoesNotShortenSpeechAndStopWaitsForTheDelayedTail() async throws {
        let server = FakeSpeechServer(.init(responseDelay: .milliseconds(700))), capture = Capture()
        let speech = session(server, capture: capture, drainTimeout: .seconds(2))
        try await speech.start()
        var at = try await feed(speech, seconds: 35, voice: false, from: 0)
        at = try await feed(speech, seconds: 29, voice: true, from: at)
        XCTAssertEqual(server.socket(1).count("activityEnd"), 0, "The activity cap counts speech, not initial silence")
        try await feed(speech, seconds: 2, voice: true, from: at)
        XCTAssertEqual(server.socket(1).count("activityEnd"), 1)
        try await wait(for: { capture.finalizedCount == 1 })
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(capture.text, "turn 1 on 1 turn 2 on 1")
    }

    func testDirectTranslationKeepsWhatArrivedWhenItsLastLineIsNeverCompleted() async throws {
        for heard in [false, true] {
            let server = FakeSpeechServer(), capture = Capture()
            let speech = session(server, capture: capture, drainTimeout: .milliseconds(600), settings: translate4())
            try await speech.start()
            try await feed(speech, seconds: 1, voice: true, from: 0)
            if heard {
                server.socket(1).push(["serverContent": ["inputTranscription": ["text": "A sentence without its translation."]]])
                try await wait(for: { capture.text == "A sentence without its translation." })
            }
            let confirmed = try await speech.finish()
            XCTAssertFalse(confirmed)
            let warning = await speech.warning
            XCTAssertEqual(warning != nil, heard, "Sound without text is not a missing translation")
            XCTAssertEqual(capture.failureCount, 0)
            XCTAssertEqual(capture.text, heard ? "A sentence without its translation." : "")
            XCTAssertEqual(capture.finalizedCount, 0, "The received words survive without claiming a missing confirmation")
        }
    }

    func testAConnectionThatStopsAnsweringIsGivenUp() async throws {
        var options = FakeSpeechServer.Options(); options.unansweredPings = [1]
        let server = FakeSpeechServer(options), capture = Capture()
        var tuning = CloudSpeechTuning()
        tuning.trailingSilenceFrames = 1; tuning.pingInterval = .milliseconds(50); tuning.pongTimeout = .milliseconds(100)
        let speech = CloudSpeechSession(settings: gemini(), key: "test-key", renewAfter: .seconds(600), renewBy: .seconds(630),
                                        drainTimeout: .seconds(5), tuning: tuning, session: nil, makeSocket: server.factory,
                                        onUpdate: { capture.accept($0) }, onFailure: { capture.fail($0) })
        try await speech.start()
        try await feed(speech, seconds: 0.2, voice: true, from: 0)
        try await wait(for: { server.socket(1).isClosed }, timeout: .seconds(2))
        try await feed(speech, seconds: 0.2, voice: true, from: 0.2)
        XCTAssertEqual(capture.failureCount, 0)
        try await wait(for: { server.connectionCount == 2 })
        await speech.cancel()

        // A connection that answers its pings is left alone.
        let healthy = FakeSpeechServer(), other = Capture()
        let steady = CloudSpeechSession(settings: gemini(), key: "test-key", renewAfter: .seconds(600), renewBy: .seconds(630),
                                        drainTimeout: .seconds(5), tuning: tuning, session: nil, makeSocket: healthy.factory,
                                        onUpdate: { other.accept($0) }, onFailure: { other.fail($0) })
        try await steady.start()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(other.failureCount, 0)
        XCTAssertFalse(healthy.socket(1).isClosed)
        await steady.cancel()
    }

    func testShortGoAwayRetriesAFailedReplacementWithoutDroppingTheFirstConnection() async throws {
        // The real 20-second drain still leaves time to retry one handshake on a 30-second notice.
        let server = FakeSpeechServer(.init(failConnections: [2], goAwayAfterAudio: [1: "30s"])), capture = Capture()
        let speech = session(server, capture: capture, drainTimeout: .seconds(20))
        try await speech.start()
        var at = try await feed(speech, seconds: 0.5, voice: true, from: 0)
        at = try await feed(speech, seconds: 0.7, voice: false, from: at)
        try await wait(for: { await speech.renewalCount == 1 }, timeout: .seconds(6))
        XCTAssertEqual(server.connectionCount, 3, "A dropped replacement is retried while the old connection has time left")
        at = try await feed(speech, seconds: 1, voice: true, from: at)
        _ = try await feed(speech, seconds: 0.7, voice: false, from: at)
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(capture.failureCount, 0)
        XCTAssertTrue(capture.text.contains("on 1") && capture.text.contains("on 3"), capture.text)
    }

    func testRenewalDrainsOnlyAfterTheInFlightAudioSend() async throws {
        for budget: Duration in [.seconds(2), .milliseconds(200)] {
            let server = FakeSpeechServer(.init(firstAudioSendDelay: .milliseconds(700))), capture = Capture()
            let speech = session(server, capture: capture, drainTimeout: budget)
            try await speech.start()
            let sending = Task { try await speech.accept(AudioChunk(samples: Array(repeating: 0.1, count: 1600), start: 0)) }
            try await wait(for: { server.socket(1).count("activityStart") == 1 })
            server.socket(1).push(["goAway": ["timeLeft": "0s"]])
            try await wait(for: { await speech.renewalCount == 1 })
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(server.socket(1).count("activityEnd"), 0, "The old stream must not end before its last audio send completes")
            try await sending.value
            try await feed(speech, seconds: 0.5, voice: true, from: 0.1)
            let confirmed = try await speech.finish()
            XCTAssertEqual(confirmed, budget == .seconds(2))
            if !confirmed { let warning = await speech.warning; XCTAssertNotNil(warning) }
            XCTAssertEqual(capture.failureCount, 0, "Even a timed-out retired send must not fail the new connection")
            XCTAssertTrue(capture.text.contains("on 2"), capture.text)
            if confirmed { XCTAssertTrue(capture.text.contains("on 1"), capture.text) }
        }
    }

    func testARetiringConnectionThatDiesLeavesANoteInsteadOfStopping() async throws {
        let server = FakeSpeechServer(.init(silentConnections: [1])), capture = Capture()
        let speech = session(server, capture: capture, renewAfter: .milliseconds(300), renewBy: .seconds(8), drainTimeout: .seconds(3))
        try await speech.start()
        var at = try await feed(speech, seconds: 0.8, voice: true, from: 0)
        at = try await feed(speech, seconds: 0.7, voice: false, from: at)
        try await wait(for: { await speech.renewalCount == 1 }, timeout: .seconds(6))
        server.socket(1).drop()
        at = try await feed(speech, seconds: 1, voice: true, from: at)
        _ = try await feed(speech, seconds: 0.7, voice: false, from: at)
        let confirmed = try await speech.finish()
        let warning = await speech.warning
        XCTAssertFalse(confirmed)
        XCTAssertNotNil(warning)
        XCTAssertEqual(capture.failureCount, 0, "Losing a retiring connection must not stop the recording")
        XCTAssertTrue(capture.text.contains("on 2"), capture.text)
    }

    // MARK: Direct translation. Neither stream acknowledges individual sentence boundaries.

    private func directEvent(_ source: String? = nil, _ translation: String? = nil, end: String? = nil) -> [String: Any] {
        var content: [String: Any] = [:]
        if let source { content["inputTranscription"] = ["text": source] }
        if let translation { content["outputTranscription"] = ["text": translation] }
        if let end { content[end] = true }
        return ["serverContent": content]
    }

    private func hear(_ state: inout CloudSpeechState, _ frame: Int, _ input: String? = nil, _ output: String? = nil) {
        state.accept(AudioChunk(samples: [Float](repeating: 0.1, count: 1600), start: Double(frame - 1) / 10))
        _ = state.receive(directEvent(input, output))
    }

    private func rows(_ state: CloudSpeechState) -> [TranscriptSegment] {
        state.directKeysInOrder.compactMap { state.lines[$0] }
    }

    func testConversationResumesAfterOutputFirstMergedAndUntranslatedSpeech() {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        hear(&state, 5, nil, "Welcome!")
        _ = state.receive(directEvent(end: "generationComplete"))
        hear(&state, 10, "欢迎。")
        hear(&state, 25, "关门了吗？")
        hear(&state, 30, nil, "Is the door shut?")
        hear(&state, 47, "关了。")
        hear(&state, 52, nil, "Yes!")
        // One answer covers both inputs. All later replies arrive in
        // pauses of identical duration, without completion events.
        hear(&state, 67, "钥匙呢？")
        hear(&state, 87, "带了。")
        hear(&state, 92, nil, "The keys? I have them!")
        hear(&state, 107, "去哪儿？")
        hear(&state, 112, nil, "Where to?")
        hear(&state, 127, "火车站。")
        hear(&state, 132, nil, "The station!")
        hear(&state, 147, "坐车吗？")
        hear(&state, 152, nil, "By bus?")
        // A backchannel receives no translation. Timing alone perfectly
        // fits a one-position shift: every reply is 2.8 s after its neighbour.
        hear(&state, 162, "嗯。")
        hear(&state, 182, "坐地铁。")
        hear(&state, 190, nil, "Take the subway!")
        hear(&state, 196, "买票了吗？")
        hear(&state, 210, nil, "Did you buy tickets?")
        hear(&state, 220, "刚买的。")
        hear(&state, 224, nil, "Just now!")
        hear(&state, 233, "哪一站？")
        hear(&state, 248, nil, "Which stop?")
        hear(&state, 256, "北门。")
        hear(&state, 261, nil, "North gate!")
        let live = rows(state)
        XCTAssertEqual(live.map(\.text), ["欢迎。", "关门了吗？", "关了。", "钥匙呢？带了。", "去哪儿？", "火车站。", "坐车吗？",
                                         "嗯。坐地铁。", "买票了吗？", "刚买的。", "哪一站？", "北门。"])
        XCTAssertEqual(live.compactMap(\.translation),
                       ["Welcome!", "Is the door shut?", "Yes!", "The keys? I have them!", "Where to?", "The station!", "By bus?",
                        "Take the subway!", "Did you buy tickets?", "Just now!", "Which stop?", "North gate!"])
        XCTAssertEqual(live.map { Int(($0.end * 10).rounded()) }, [10, 25, 47, 87, 107, 127, 147, 182, 196, 220, 233, 256])
        XCTAssertEqual(live.filter { $0.translationNeedsReview == true }.map(\.text), ["钥匙呢？带了。", "嗯。坐地铁。"])
        _ = state.settleDirectOutput()
        XCTAssertEqual(rows(state), live)
        XCTAssertFalse(state.directTailConfirmed)
    }

    func testShortInterjectionsAndLateEndsDoNotMoveAnAmountToTheNextSpeaker() {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        hear(&state, 10, "请确认这张收据上的价格。")
        hear(&state, 20, "到了？")
        hear(&state, 25, nil, "The price is 3.")
        hear(&state, 37, "还没呢。")
        hear(&state, 40, nil, "50 euros!")
        _ = state.receive(directEvent(end: "generationComplete"))
        XCTAssertFalse(state.directTailConfirmed)
        hear(&state, 43, "我会在")
        hear(&state, 47, "车站等你。")
        hear(&state, 57, "快来。")
        hear(&state, 57, nil, "Arrived?")
        _ = state.receive(directEvent(end: "turnComplete"))
        hear(&state, 67, nil, "Not yet!")
        _ = state.receive(directEvent(end: "turnComplete"))
        // A single 700 ms hiccup makes the wrong one-place shift
        // perfectly regular. The last reply disproves that alignment.
        hear(&state, 77, nil, "I'll wait at the station!")
        XCTAssertFalse(rows(state).contains { $0.text == "请确认这张收据上的价格。到了？" && $0.translationNeedsReview != true })
        hear(&state, 87, nil, "Hurry!")
        _ = state.settleDirectOutput()
        let saved = rows(state)
        XCTAssertEqual(saved.map(\.text), ["请确认这张收据上的价格。", "到了？", "还没呢。", "我会在车站等你。", "快来。"])
        XCTAssertEqual(saved.compactMap(\.translation),
                       ["The price is 3.50 euros!", "Arrived?", "Not yet!", "I'll wait at the station!", "Hurry!"])
        XCTAssertEqual(saved.map { Int(($0.end * 10).rounded()) }, [10, 20, 37, 47, 57])
        XCTAssertFalse(state.directTailConfirmed)
    }

    func testSplitReplyDoesNotLeaveItsSecondHalfOnTheNextInput() {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        hear(&state, 10, "开门关灯。")
        hear(&state, 15, nil, "Open the door!")
        hear(&state, 30, "上车。")
        hear(&state, 35, nil, "Turn off the lights!")
        hear(&state, 50, "停车。")
        hear(&state, 55, nil, "Board!")
        hear(&state, 60, nil, "Stop!")
        hear(&state, 80, "下车。")
        hear(&state, 85, nil, "Get off!")
        // A compact two-part answer at the ordinary response time
        // leaves the earlier subtitle intact.
        hear(&state, 100, "等我。")
        hear(&state, 105, nil, "Wait!")
        hear(&state, 107, nil, "For me!")
        hear(&state, 120, "来了。")
        hear(&state, 125, nil, "Coming!")
        _ = state.settleDirectOutput()
        let saved = rows(state)
        XCTAssertEqual(saved.map(\.text), ["开门关灯。上车。停车。", "下车。", "等我。", "来了。"])
        XCTAssertEqual(saved.compactMap(\.translation), ["Open the door!Turn off the lights!Board!Stop!", "Get off!", "Wait!For me!", "Coming!"])
        XCTAssertEqual(saved.first?.translationNeedsReview, true)
        XCTAssertNil(saved.last?.translationNeedsReview)
    }

    func testARegularLagWithoutACatchUpCannotBeDistinguishedFromAMerge() {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        hear(&state, 10, "早安。")
        hear(&state, 13, nil, "Good morning!")
        hear(&state, 30, "拿包。")
        hear(&state, 50, "穿鞋。")
        hear(&state, 53, nil, "Take the bag!")
        hear(&state, 70, "上车。")
        hear(&state, 73, nil, "Put your shoes on!")
        hear(&state, 90, "出发。")
        hear(&state, 93, nil, "Board!")
        _ = state.settleDirectOutput()
        let saved = rows(state)
        XCTAssertEqual(saved.first?.text, "早安。")
        XCTAssertEqual(saved.last?.text, "拿包。穿鞋。上车。出发。")
        XCTAssertEqual(saved.last?.translation, "Take the bag!Put your shoes on!Board!")
        XCTAssertEqual(saved.last?.translationNeedsReview, true)
        XCTAssertNil(saved.last?.translationTailForReview)

        // Splitting the first answer and omitting the last one makes
        // the track lengths equal again, with one input always ahead.
        state = CloudSpeechState(provider: .gemini, direct: true)
        hear(&state, 10, "拿包穿鞋。")
        hear(&state, 30, "上车。")
        hear(&state, 48, nil, "Take the bag!")
        hear(&state, 50, "出发。")
        hear(&state, 54, nil, "Put your shoes on!")
        hear(&state, 70, "停车。")
        hear(&state, 74, nil, "Board!")
        hear(&state, 90, "下车。")
        hear(&state, 94, nil, "Go!")
        hear(&state, 114, nil, "Stop!")
        _ = state.settleDirectOutput()
        let disputed = rows(state)
        XCTAssertEqual(disputed.map(\.text).joined(), "拿包穿鞋。上车。出发。停车。下车。")
        XCTAssertEqual(disputed.compactMap(\.translation).joined(), "Take the bag!Put your shoes on!Board!Go!Stop!")
        XCTAssertTrue(disputed.allSatisfy { $0.translationNeedsReview == true })
    }

    func testTranslationsThatCatchUpInAPauseAreMatchedInOrder() {
        let sources = ["The river rises here.", " It flows south.", " It passes four towns.", " The largest is the capital.",
                       " Farmers take the rest."]
        let replies = ["这条河发源于此。", "它向南流。", "它经过四个城镇。", "最大的是首都。", "其余的归农民。"]
        // Unbroken speech, each translation more than a sentence behind and not by the same time.
        var state = CloudSpeechState(provider: .gemini, direct: true)
        for (frame, input, output) in [(30, sources[0], nil), (60, sources[1], nil), (66, nil, replies[0]), (90, sources[2], nil),
                                       (101, nil, replies[1]), (120, sources[3], nil), (136, nil, replies[2]),
                                       (150, sources[4], nil), (156, nil, replies[3])] as [(Int, String?, String?)] {
            hear(&state, frame, input, output)
        }
        XCTAssertTrue(rows(state).allSatisfy { $0.translationNeedsReview == true })
        // The last one comes in the pause: each is nearest to its own sentence.
        hear(&state, 191, nil, replies[4])
        let matched = rows(state)
        XCTAssertEqual(matched.map(\.text), sources)
        XCTAssertEqual(matched.map(\.translation), replies)
        XCTAssertEqual(matched.map { Int(($0.end * 10).rounded()) }, [30, 60, 90, 120, 150])
        XCTAssertTrue(matched.allSatisfy { $0.translationNeedsReview == nil })
        // What follows the pause starts afresh and leaves them as they are.
        hear(&state, 240, " Talks begin in spring.")
        hear(&state, 280, nil, "谈判春天开始。")
        XCTAssertEqual(Array(rows(state).prefix(5)), matched)
        XCTAssertEqual(rows(state).last?.translation, "谈判春天开始。")
    }

    func testAnUnfinishedPhraseSpansAPauseButAnAnsweredSentenceKeepsItsOwnTime() {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        hear(&state, 10, "Hello", "你好")
        hear(&state, 32, ", friends.")
        state.lastText = .now.advanced(by: .seconds(-3))
        hear(&state, 60, "Goodbye.", "再见。")
        _ = state.settleDirectOutput()
        let saved = rows(state)
        XCTAssertEqual(saved.map(\.text), ["Hello, friends.", "Goodbye."])
        XCTAssertEqual(saved.compactMap(\.translation), ["你好", "再见。"])
        XCTAssertEqual(saved.last?.start ?? -1, 3.2, accuracy: 0.001)
    }

    func testUnpunctuatedDirectTranslationKeepsBoundedBilingualRows() {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        let input = String(repeating: "keep the conversation going ", count: 40)
        let output = String(repeating: "das Gespräch weiterführen ", count: 40)
        let changes = state.receive(["serverContent": ["inputTranscription": ["text": input],
                                                       "outputTranscription": ["text": output]]])
        XCTAssertEqual(changes.count, 1)
        guard var draft = changes.last?.segment else { return XCTFail("No bilingual row") }
        XCTAssertEqual(draft.text, input)
        XCTAssertEqual(draft.translation, output)
        draft.translationIsProvisional = true
        draft.recoveredTranslation = output
        for side in [input, output] {
            let paragraphs = draft.liveParagraphs(side).split(separator: "\n")
            XCTAssertGreaterThan(paragraphs.count, 2)
            XCTAssertTrue(paragraphs.allSatisfy { $0.count <= 240 })
            XCTAssertEqual(paragraphs.joined(separator: " ") + " ", side)
        }
        XCTAssertEqual(state.settleDirectOutput().count, 1)
    }

    func testSustainedAudioAfterAConfirmedLineStillAllowsSlowSpeech() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, drainTimeout: .seconds(2), settings: translate4(),
                             directFlush: .milliseconds(600))
        try await speech.start()
        try await feed(speech, seconds: 0.5, voice: true, from: 0)
        let socket = server.socket(1)
        socket.push(["serverContent": ["inputTranscription": ["text": "Yes."],
                                        "outputTranscription": ["text": "是。"], "generationComplete": true]])
        try await wait(for: { capture.finalizedCount == 1 })
        try await feed(speech, seconds: 0.5, voice: true, from: 0.5)
        let finishing = Task { try await speech.finish() }
        try await wait(for: { socket.count("audioStreamEnd") == 1 })
        try await Task.sleep(for: .milliseconds(700))
        socket.push(directEvent("No.", "不"))
        try await wait(for: { capture.translation == "是。不" })
        socket.push(directEvent(nil, "。"))
        let confirmed = try await finishing.value
        XCTAssertFalse(confirmed)
        let warning = await speech.warning
        XCTAssertNil(warning)
        XCTAssertEqual(capture.finalizedText, ["No.", "Yes."])
        XCTAssertEqual(capture.translation, "是。不。")
    }

    func testSoundAfterATranslationDoesNotSpendTheMissingTextBudget() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, drainTimeout: .seconds(2), settings: translate4())
        try await speech.start()
        try await feed(speech, seconds: 0.3, voice: true, from: 0)
        let socket = server.socket(1)
        socket.push(directEvent("First.", "第一句。", end: "generationComplete"))
        try await wait(for: { capture.finalizedCount == 1 })
        try await feed(speech, seconds: 0.2, voice: true, from: 0.3)
        socket.push(directEvent(end: "turnComplete"))
        let start = ContinuousClock.now
        let confirmed = try await speech.finish()
        XCTAssertLessThan(start.duration(to: .now), .seconds(1.5))
        XCTAssertTrue(confirmed)
        let warning = await speech.warning
        XCTAssertNil(warning)
        XCTAssertEqual(capture.finalizedText, ["First."])
        XCTAssertEqual(capture.translation, "第一句。")
    }

    func testSendFailureStillSeparatesAMissingReplyFromTheMergedParagraph() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, settings: translate4())
        try await speech.start()
        let socket = server.socket(1)
        try await feed(speech, seconds: 0.5, voice: true, from: 0)
        socket.push(directEvent("开门。"))
        socket.push(directEvent("关灯。", "Open and turn off the lights!"))
        try await wait(for: { capture.translation == "Open and turn off the lights!" })
        try await feed(speech, seconds: 0.5, voice: true, from: 0.5)
        socket.push(directEvent("上车。"))
        try await wait(for: { capture.text.contains("上车。") })
        socket.failure = URLError(.networkConnectionLost)
        socket.closeCode = 1011
        socket.closeReason = "Internal server error."
        try await feed(speech, seconds: 0.1, voice: true, from: 1)
        try await feed(speech, seconds: 0.2, voice: true, from: 1.1)
        try await wait(for: { capture.finalizedCount == 1 && server.connectionCount == 2 && server.socket(2).count("audio") == 2 })
        let gaps = await speech.gaps
        XCTAssertEqual(gaps.map(\.reason), [.connection])
        XCTAssertEqual(try XCTUnwrap(gaps.first).start, 1.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(gaps.first).end, 1.1, accuracy: 0.001)
        XCTAssertEqual(capture.text, "开门。关灯。 上车。")
        XCTAssertEqual(capture.finalizedText, ["开门。关灯。"])
        XCTAssertEqual(capture.translation, "Open and turn off the lights!")
        await speech.cancel()
    }

    func testInterruptedPacketRetainsTheTextButCannotReportSuccess() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, settings: translate4())
        try await speech.start()
        try await feed(speech, seconds: 0.3, voice: true, from: 0)
        server.socket(1).push(directEvent("First.", "第一句。"))
        try await wait(for: { capture.translation == "第一句。" })
        try await feed(speech, seconds: 0.3, voice: true, from: 0.3)
        server.socket(1).push(directEvent("Next", "第二", end: "interrupted"))
        try await wait(for: { capture.failureCount == 1 })
        XCTAssertEqual(capture.text, "First. Next")
        XCTAssertEqual(capture.translation, "第一句。第二")
        XCTAssertEqual(capture.lineCount, 2)
        await speech.cancel()
    }

    func testUntimedContinuousDeltasAlsoReconcileOnSessionClose() {
        var state = CloudSpeechState(provider: .compatible, direct: true)
        let source = ["开门。关灯。", "出发。", "停车。"]
        let target = ["Open and turn off the light!", "Leave!", "Stop!"]
        for index in source.indices {
            state.accept(AudioChunk(samples: [0.1], start: Double(index)))
            _ = state.receive(["type": "session.input_transcript.delta", "delta": source[index]])
            state.accept(AudioChunk(samples: [0.1], start: Double(index) + 0.2))
            _ = state.receive(["type": "session.output_transcript.delta", "delta": target[index]])
        }
        let final = state.receive(["type": "session.closed"])
        XCTAssertEqual(final.map(\.segment.text), source)
        XCTAssertEqual(final.compactMap(\.segment.translation), target)
        XCTAssertTrue(final.allSatisfy(\.finalized))
    }

    func testLateOpenAITranslationRevisesItsOriginalIDAndRetainsTheNextSentence() throws {
        var state = CloudSpeechState(provider: .compatible, direct: true)
        state.accept(AudioChunk(samples: Array(repeating: 0.1, count: 16_000), start: 0))
        func send(_ text: String, input: Bool) -> [CloudSpeechUpdate] {
            return state.receive(["type": input ? "session.input_transcript.delta" : "session.output_transcript.delta", "delta": text])
        }
        let first = try XCTUnwrap(send("The price is 3.50.", input: true).first)
        _ = send(" ", input: false)
        state.lastText = .now.advanced(by: .seconds(-3))
        let ahead = try XCTUnwrap(send("Next.", input: true).first)
        XCTAssertEqual(ahead.segment.id, first.segment.id)
        XCTAssertNil(ahead.segment.translation, "Whitespace cannot settle an untranslated sentence")
        _ = send("价格是", input: false)
        state.lastText = .now.advanced(by: .seconds(-3))
        let caughtUp = send("三元五角。", input: false)
        // The first translation might cover both sentences. Do not release a false
        // one-to-one prefix until there is a second translation to support the cut.
        XCTAssertEqual(caughtUp.count, 1)
        XCTAssertEqual(caughtUp.first?.segment.id, first.segment.id)
        XCTAssertEqual(caughtUp.first?.segment.text, "The price is 3.50.Next.")
        XCTAssertEqual(caughtUp.first?.segment.translation, "价格是三元五角。")
        let following = send("下一项。", input: false)
        XCTAssertEqual(following.first?.segment.id, first.segment.id)
        XCTAssertEqual(following.compactMap(\.segment.translation).joined(), "价格是三元五角。下一项。")
        let aligned = state.receive(["type": "session.closed"])
        XCTAssertTrue(aligned.allSatisfy(\.finalized))
        XCTAssertEqual(aligned.count, 2)
        XCTAssertEqual(aligned.first?.segment.id, first.segment.id)
        XCTAssertEqual(aligned.first?.segment.text, "The price is 3.50.")
        XCTAssertEqual(aligned.first?.segment.translation, "价格是三元五角。")
        let second = try XCTUnwrap(aligned.last)
        XCTAssertNotEqual(second.segment.id, first.segment.id)
        XCTAssertEqual(second.segment.text, "Next.")
        XCTAssertEqual(second.segment.translation, "下一项。")
    }

    // MARK: Long pauses. The Live API closes a session that was sent nothing for 120 seconds.

    func testSilenceKeepsTheSessionOpenButPausesReleaseItUntilSpeechResumes() async throws {
        let server = FakeSpeechServer(.init(failConnections: [2])), capture = Capture()
        let speech = session(server, capture: capture, idleLimit: .milliseconds(300))
        try await speech.start()
        // Silence is still audio that is sent, for longer than the limit.
        for step in 0..<10 {
            try await feed(speech, seconds: 0.1, voice: false, from: Double(step) / 10)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(server.socket(1).isClosed)
        try await feed(speech, seconds: 1, voice: true, from: 1)
        try await wait(for: { server.socket(1).isClosed })
        XCTAssertEqual(capture.text, "turn 1 on 1")
        XCTAssertEqual(server.connectionCount, 1)

        // The second socket fails setup. Stop while paused after a successful retry.
        try await feed(speech, seconds: 1, voice: true, from: 2)
        try await wait(for: { server.connectionCount == 3 && server.socket(3).isClosed })
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(capture.text, "turn 1 on 1 turn 1 on 3")
        XCTAssertEqual(server.connectionCount, 3)
        XCTAssertEqual(capture.failureCount, 0)
    }

    /// The iPhone app records an outage itself: every failure it hears of shows the offline mark and opens another
    /// session. A pause is no outage, however long it lasts.
    func testALongPauseIsNoOutageToACallerThatManagesItsOwn() async throws {
        let server = FakeSpeechServer(.init(failConnections: [2], idleClose: .seconds(1.2))), capture = Capture()
        let speech = session(server, capture: capture, idleLimit: .milliseconds(200), recovery: .callerManaged)
        try await speech.start()
        try await feed(speech, seconds: 1, voice: true, from: 0)
        try await Task.sleep(for: .seconds(2.5))
        XCTAssertEqual(capture.failureCount, 0)
        XCTAssertEqual(server.connectionCount, 1, "Nothing is opened while the pause lasts")
        XCTAssertEqual(capture.text, "turn 1 on 1", "The words before the pause were waited for")

        // The first handshake after the pause fails; the next one carries the recording on.
        try await feed(speech, seconds: 1, voice: true, from: 1)
        XCTAssertEqual(server.connectionCount, 3)
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        let warning = await speech.warning
        XCTAssertNil(warning)
        XCTAssertEqual(capture.text, "turn 1 on 1 turn 1 on 3")
        XCTAssertEqual(capture.failureCount, 0)

        // The same when the network goes during a pause, before the connection was given up.
        let other = FakeSpeechServer(), heard = Capture()
        let paused = session(other, capture: heard, pausedLoss: .milliseconds(100), recovery: .callerManaged)
        try await paused.start()
        var at = try await feed(paused, seconds: 1, voice: true, from: 0)
        at = try await feed(paused, seconds: 0.7, voice: false, from: at)
        try await wait(for: { heard.finalizedCount == 1 })
        try await Task.sleep(for: .milliseconds(200))
        other.socket(1).drop()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(heard.failureCount, 0)
        try await feed(paused, seconds: 1, voice: true, from: at)
        let complete = try await paused.finish()
        XCTAssertTrue(complete)
        XCTAssertEqual(heard.text, "turn 1 on 1 turn 1 on 2")
        XCTAssertEqual(heard.failureCount, 0)
    }

    func testAnOutageAfterAPauseStillReachesTheCallerThatManagesItsOwn() async throws {
        // No network when sound returns: once it has been tried for, the caller hears of it and keeps that sound.
        let offline = FakeSpeechServer(.init(failConnections: [2])), capture = Capture()
        let speech = session(offline, capture: capture, idleLimit: .milliseconds(200), resumeLimit: .zero, recovery: .callerManaged)
        try await speech.start()
        try await feed(speech, seconds: 0.5, voice: true, from: 0)
        try await wait(for: { offline.socket(1).isClosed })
        XCTAssertEqual(capture.failureCount, 0)
        do {
            try await feed(speech, seconds: 0.1, voice: true, from: 0.5)
            XCTFail("No connection was opened for this sound")
        } catch let error as AppError {
            XCTAssertEqual(error.message.key, "Could not connect to the cloud speech service. Check the network and try again.")
        }
        XCTAssertEqual(capture.failureCount, 1)

        // Back from a pause, a connection lost while it is sent sound is an outage at once.
        let server = FakeSpeechServer(), owner = Capture()
        let resumed = session(server, capture: owner, idleLimit: .milliseconds(500), recovery: .callerManaged)
        try await resumed.start()
        try await feed(resumed, seconds: 0.5, voice: true, from: 0)
        try await wait(for: { server.socket(1).isClosed })
        try await feed(resumed, seconds: 0.5, voice: true, from: 0.5)
        let second = try XCTUnwrap(server.connectionCount == 2 ? server.socket(2) : nil)
        second.drop()
        try await wait(for: { owner.failureCount == 1 })
        XCTAssertEqual(server.connectionCount, 2)
        await resumed.cancel()
    }

    // MARK: Gemini 4 Live Translate: one session for up to 60 minutes, and nothing sent for 120 seconds closes it.

    private func translate4() -> AppSettings {
        var settings = gemini(); settings.translate = true; settings.geminiLiveTranslationModel = "gemini-4-live-translate"
        return settings
    }
    /// One sentence and its translation from the connection that carries the audio, once it has arrived.
    private func say(_ index: Int, on socket: Int, _ server: FakeSpeechServer, _ capture: Capture) async throws {
        try await wait(for: { server.connectionCount >= socket && server.socket(socket).count("audio") > 0 })
        server.socket(socket).push(["serverContent": ["inputTranscription": ["text": "Sentence \(index)."],
                                                      "outputTranscription": ["text": "第\(index)句。"]]])
        try await wait(for: { capture.text.contains("Sentence \(index).") })
    }

    func testTranslationMovesToNewConnectionsWithoutLosingOrRepeatingText() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, renewAfter: .milliseconds(400), renewBy: .milliseconds(900), settings: translate4())
        try await speech.start()
        var at = 0.0, frames = 0
        for index in 1...3 {
            at = try await feed(speech, seconds: 0.5, voice: true, from: at); frames += 5
            try await say(index, on: index, server, capture)
            // A pause after the sentence is where the session moves to the next connection.
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while index < 3 {
                guard ContinuousClock.now < deadline else { return XCTFail("No live handover after sentence \(index)") }
                let renewals = await speech.renewalCount
                if server.connectionCount > index, renewals >= index { break }
                at = try await feed(speech, seconds: 0.1, voice: false, from: at); frames += 1
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        let confirmed = try await speech.finish()
        XCTAssertFalse(confirmed, "All three drains settled locally without provider receipts")
        let warning = await speech.warning
        XCTAssertNil(warning)
        XCTAssertEqual(capture.failureCount, 0)
        XCTAssertEqual(capture.text, "Sentence 1. Sentence 2. Sentence 3.")
        XCTAssertEqual(capture.translation, "第1句。第2句。第3句。")
        XCTAssertEqual(capture.lineCount, 3); XCTAssertEqual(capture.finalizedCount, 3)
        XCTAssertEqual(capture.streamCount, 3)
        XCTAssertEqual(server.connectionCount, 3)
        // Every frame went to one connection, and each connection was ended with its own trailing silence.
        XCTAssertEqual((1...3).map { server.socket($0).count("audio") }.reduce(0, +), frames + 3)
        XCTAssertEqual((1...3).map { server.socket($0).count("audioStreamEnd") }, [1, 1, 1])
    }

    func testConfirmedTranslationSurvivesGoAwayThenAnIdlePause() async throws {
        // The service says a session is ending about 50 seconds ahead, before the 60 minutes or for maintenance.
        let server = FakeSpeechServer(.init(goAwayAfterAudio: [1: "50s"])), capture = Capture()
        let speech = session(server, capture: capture, settings: translate4(), idleLimit: .milliseconds(600))
        try await speech.start()
        var at = try await feed(speech, seconds: 0.5, voice: true, from: 0)
        try await say(1, on: 1, server, capture)
        server.socket(1).push(["serverContent": ["generationComplete": true]])
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            guard ContinuousClock.now < deadline else { return XCTFail("No replacement after GoAway") }
            let renewals = await speech.renewalCount
            if server.connectionCount >= 2, renewals >= 1 { break }
            at = try await feed(speech, seconds: 0.1, voice: false, from: at)
            try await Task.sleep(for: .milliseconds(30))
        }
        _ = try await feed(speech, seconds: 0.5, voice: true, from: at)
        try await say(2, on: 2, server, capture)
        server.socket(2).push(["serverContent": ["generationComplete": true]])
        await speech.prepareForSleep()
        try await wait(for: { server.socket(2).isClosed })
        XCTAssertEqual(server.connectionCount, 2)
        try await feed(speech, seconds: 0.5, voice: true, from: at + 30)
        try await say(3, on: 3, server, capture)
        server.socket(3).push(["serverContent": ["generationComplete": true]])
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(capture.failureCount, 0)
        XCTAssertEqual(capture.text, "Sentence 1. Sentence 2. Sentence 3.")
        XCTAssertEqual(capture.translation, "第1句。第2句。第3句。")
        XCTAssertEqual(capture.finalizedCount, 3)
    }

    func testTranslationResumesAfterTheServiceClosedAPausedSession() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, settings: translate4())
        try await speech.start()
        try await feed(speech, seconds: 0.5, voice: true, from: 0)
        try await say(1, on: 1, server, capture)
        // Nothing is sent while the recording is paused, and the service closes the session.
        try await Task.sleep(for: .milliseconds(300))
        server.socket(1).drop()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(capture.failureCount, 0)
        try await feed(speech, seconds: 0.5, voice: true, from: 30)
        try await say(2, on: 2, server, capture)
        server.socket(2).push(["serverContent": ["generationComplete": true]])
        let confirmed = try await speech.finish()
        let warning = await speech.warning
        XCTAssertFalse(confirmed, "The replacement cannot confirm what its predecessor left unconfirmed")
        XCTAssertNil(warning, "Received bilingual content needs no gap notice just because a receipt is absent")
        XCTAssertEqual(capture.failureCount, 0)
        XCTAssertEqual(capture.text, "Sentence 1. Sentence 2."); XCTAssertEqual(capture.translation, "第1句。第2句。")
        XCTAssertEqual(capture.lineCount, 2); XCTAssertEqual(capture.finalizedText, ["Sentence 1.", "Sentence 2."])
        XCTAssertEqual(capture.streamCount, 2)
        XCTAssertEqual(server.connectionCount, 2)
    }

    // MARK: Why a session could not start, or stopped

    private func startFailure(_ options: FakeSpeechServer.Options, settings: AppSettings? = nil) async -> String? {
        let server = FakeSpeechServer(options), capture = Capture()
        let speech = session(server, capture: capture, settings: settings)
        do { try await speech.start(); await speech.cancel(); return nil }
        catch { return (error as? AppError)?.message.rendered(language: .english) }
    }

    func testSetupDistinguishesAccessFailuresFromServiceClosures() async {
        let denied = await startFailure(.init(refusal: 403))
        XCTAssertTrue(denied?.contains("403") == true)
        let translation = await startFailure(.init(closeAtSetup: "models/gemini-4-live-translate is not found."), settings: translate4())
        XCTAssertEqual(translation, "Choose another model; this API key can’t use gemini-4-live-translate.")
        let key = await startFailure(.init(closeAtSetup: "API key not valid. Please pass a valid API key."))
        XCTAssertEqual(key, "Check the API key in Settings; the service didn’t accept it.")
        let other = await startFailure(.init(closeAtSetup: "Request contains an invalid argument."))
        XCTAssertEqual(other, "Start a new session to continue; the service ended this one (Request contains an invalid argument.).")
    }

    func testNoNetworkAtTheStartIsNotCalledALostConnection() async {
        let offline = await startFailure(.init(failAtSetup: URLError(.notConnectedToInternet)))
        XCTAssertEqual(offline, "Connect to the internet and try again.")
        let refused = await startFailure(.init(failConnections: [1]))
        XCTAssertEqual(refused, "Check your network and try again; the speech service couldn’t be reached.")
    }

    func testGoingOfflineDuringASessionKeepsTheText() async throws {
        let server = FakeSpeechServer(.init(failConnections: [2, 3, 4, 5])), capture = Capture()
        let speech = session(server, capture: capture)
        try await speech.start()
        try await feed(speech, seconds: 1, voice: true, from: 0)
        try await feed(speech, seconds: 0.7, voice: false, from: 1)
        try await wait(for: { capture.finalizedCount == 1 })
        server.socket(1).failure = URLError(.notConnectedToInternet)
        server.socket(1).drop()
        try await Task.sleep(for: .milliseconds(50))
        try await feed(speech, seconds: 1, voice: true, from: 2)
        try await feed(speech, seconds: 0.7, voice: false, from: 3)
        try await wait(for: { capture.finalizedCount == 2 })
        XCTAssertEqual(capture.failureCount, 0)
        XCTAssertEqual(capture.text, "turn 1 on 1 turn 1 on 6")
        XCTAssertEqual(server.socket(6).count("audio"), 17)
        let cleanGaps = await speech.gaps
        XCTAssertTrue(cleanGaps.isEmpty, "No speech was lost during this reconnect")
        server.socket(6).push(["error": ["code": 503, "status": "UNAVAILABLE"]])
        try await Task.sleep(for: .milliseconds(50))
        try await feed(speech, seconds: 1, voice: true, from: 4)
        try await wait(for: { server.connectionCount == 7 && server.socket(7).count("audio") == 10 })
        server.socket(7).refusal = 429
        server.socket(7).drop()
        try await wait(for: { capture.failureCount == 1 })
        XCTAssertEqual(server.connectionCount, 7, "A quota refusal must stop recovery")
        let refused = await speech.gaps
        XCTAssertEqual(refused.count, 1)
        let gap = try XCTUnwrap(refused.first)
        XCTAssertEqual(gap.start, 4, accuracy: 0.001)
        XCTAssertEqual(gap.end, 5, accuracy: 0.001)
        await speech.cancel()

        // A caller maintaining its own offline interval must learn of
        // the first lost connection, even without another audio callback.
        let external = FakeSpeechServer(), owner = Capture()
        let managed = session(external, capture: owner, recovery: .callerManaged)
        try await managed.start()
        external.socket(1).drop()
        try await wait(for: { owner.failureCount == 1 })
        XCTAssertEqual(external.connectionCount, 1)
        await managed.cancel()
    }

    func testOnlyACallerThatHearsTheOutageAgainWaitsForASlowNetwork() {
        let managed = CloudSpeechTuning.production(for: .callerManaged), recording = CloudSpeechTuning.production(for: .keepRecording)
        XCTAssertEqual([managed.pingInterval, managed.pongTimeout], [.seconds(15), .seconds(10)])
        XCTAssertEqual([recording.pingInterval, recording.pongTimeout], [.seconds(3), .seconds(4)])
    }

    func testAnErrorEventSaysWhatTheServiceMeant() {
        var openAI = CloudSpeechState(provider: .compatible, direct: false, model: "gpt-live-transcribe")
        _ = openAI.receive(["type": "error", "error": ["type": "invalid_request_error", "code": "model_not_found",
                                                       "message": "The model `gpt-live-transcribe` does not exist or you do not have access to it."]])
        XCTAssertEqual(openAI.failure?.message.rendered(language: .english),
                       "Choose another model; this API key can’t use gpt-live-transcribe.")
        var gemini = CloudSpeechState(provider: .gemini, direct: false, model: "gemini-transcribe-live-1")
        _ = gemini.receive(["error": ["code": 400, "message": "Invalid value at 'setup.input_audio_transcription.language_codes'"]])
        XCTAssertEqual(gemini.failure?.message.rendered(language: .english),
                       "Check the model, language and API key; the service refused the request.")
        _ = gemini.receive(["error": ["code": 400, "message": "API key not valid. Please pass a valid API key."]])
        XCTAssertEqual(gemini.failure?.message.rendered(language: .english), "Check the API key in Settings; the service didn’t accept it.")
    }

    func testOpenAIsOwnFailuresPassAndOnlyAnInvalidRequestRefuses() {
        let lost = "The cloud speech connection was lost. The received text was retained."
        var server = CloudSpeechState(provider: .compatible, direct: false, model: "gpt-live-transcribe")
        _ = server.receive(["type": "error", "error": ["type": "server_error", "message": "The server had an error while processing your request."]])
        XCTAssertEqual(server.failure?.message.key, lost)
        var line = CloudSpeechState(provider: .compatible, direct: false, model: "gpt-live-transcribe")
        _ = line.receive(["type": "conversation.item.input_audio_transcription.failed", "item_id": "item_1", "content_index": 0,
                          "error": ["type": "transcription_error", "message": "Audio could not be transcribed."]])
        XCTAssertEqual(line.failure?.message.key, lost)
        var invalid = CloudSpeechState(provider: .compatible, direct: false, model: "gpt-live-transcribe")
        _ = invalid.receive(["type": "error", "error": ["type": "invalid_request_error", "message": "Invalid value for 'language'."]])
        XCTAssertEqual(invalid.failure?.message.key, "The cloud speech service rejected the request. Check the model, language and credentials.")
    }
}
