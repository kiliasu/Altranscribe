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
        var allNoise = false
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
            guard !options.allNoise, !options.noiseTurns.contains(turn) else { return }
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
                         directFlush: Duration = .milliseconds(200)) -> CloudSpeechSession {
        var tuning = CloudSpeechTuning()
        tuning.idleLimit = idleLimit; tuning.pausedLoss = pausedLoss
        tuning.trailingSilenceFrames = 1
        tuning.directSettle = .milliseconds(200); tuning.directSegmentGap = .milliseconds(50)
        tuning.directFlush = directFlush
        return CloudSpeechSession(settings: settings ?? gemini(), key: "test-key", renewAfter: renewAfter, renewBy: renewBy,
                                  drainTimeout: drainTimeout, tuning: tuning, session: nil, makeSocket: server.factory,
                                  onUpdate: { capture.accept($0) }, onFailure: { capture.fail($0) })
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
            if ending == .stillRecording { try await wait(for: { capture.failureCount == 1 }) }
            do {
                let confirmed = try await (finish ?? Task { try await speech.finish() }).value
                XCTAssertEqual(ending, .confirmed)
                XCTAssertTrue(confirmed)
                XCTAssertEqual(capture.text, "Final words.")
                XCTAssertEqual(capture.failureCount, 0)
            } catch let error as AppError {
                XCTAssertNotEqual(ending, .confirmed, error.message.key)
                XCTAssertEqual(capture.failureCount, 1)
                XCTAssertEqual(error.message.key, ending == .rejected ? "HTTP %@. Rate limit or quota exceeded." :
                    "The cloud speech connection was lost. The received text was retained.")
            }
        }
    }

    func testCompletionCannotConfirmAnUnansweredActivity() {
        var state = CloudSpeechState(provider: .gemini, direct: false)
        let voice = AudioChunk(samples: Array(repeating: 0.1, count: 1600), start: 0)
        state.accept(voice); state.endActivity() // Noise: the service never answers this activity.
        XCTAssertEqual(state.pending, 0)
        XCTAssertTrue(state.awaitingOutput); XCTAssertFalse(state.turnHasText)
        state.accept(voice) // A short pause inside one activity must not count as another activity.
        state.accept(AudioChunk(samples: Array(repeating: 0, count: 6400), start: 0.1))
        state.accept(voice); state.endActivity()
        XCTAssertEqual(state.unansweredActivities, 2)
        _ = state.receive(["serverContent": ["interimInputTranscription": ["text": "hel"]]])
        XCTAssertTrue(state.turnHasText)
        _ = state.receive(["serverContent": ["inputTranscription": ["text": "hello"]]])
        _ = state.receive(["serverContent": ["generationComplete": true]])
        _ = state.receive(["serverContent": ["turnComplete": true]]) // The same turn's second signal.
        XCTAssertFalse(state.awaitingOutput); XCTAssertFalse(state.turnHasText)
        XCTAssertEqual(state.pending, 0)
        XCTAssertTrue(state.mayOweText, "The speech completion cannot confirm the unanswered activity")
    }

    func testDelayedFinalSpeechIsNotMistakenForNoise() async throws {
        let server = FakeSpeechServer(.init(responseDelay: .milliseconds(700))), capture = Capture()
        let speech = session(server, capture: capture, drainTimeout: .seconds(2))
        try await speech.start()
        try await feed(speech, seconds: 1, voice: true, from: 0)
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(capture.text, "turn 1 on 1", "A delayed final result must arrive before Stop reports success")
    }

    func testUnansweredActivitiesStopWithAnUnconfirmedWarning() async throws {
        let server = FakeSpeechServer(.init(allNoise: true)), capture = Capture()
        let speech = session(server, capture: capture, drainTimeout: .milliseconds(400))
        try await speech.start()
        var at = 0.0
        for _ in 0..<3 {
            at = try await feed(speech, seconds: 1, voice: true, from: at)
            at = try await feed(speech, seconds: 0.7, voice: false, from: at)
        }
        XCTAssertEqual(server.socket(1).count("activityEnd"), 3)
        let began = ContinuousClock.now
        let confirmed = try await speech.finish()
        XCTAssertFalse(confirmed)
        let warning = await speech.warning
        XCTAssertNotNil(warning)
        XCTAssertLessThan(began.duration(to: .now), .seconds(2), "Unanswered activities must still have a bounded stop")
        XCTAssertEqual(capture.failureCount, 0)
    }

    func testSpeechAroundUnansweredActivitiesIsRetained() async throws {
        // The first and the last spoken activity are noise the service never answers, as is the
        // silence-only activity the stop closes; only the speech between them is answered.
        let server = FakeSpeechServer(.init(noiseTurns: [1, 3, 4])), capture = Capture()
        let speech = session(server, capture: capture, drainTimeout: .milliseconds(400))
        try await speech.start()
        var at = 0.0
        for _ in 0..<3 {
            at = try await feed(speech, seconds: 1, voice: true, from: at)
            at = try await feed(speech, seconds: 0.7, voice: false, from: at)
        }
        let began = ContinuousClock.now
        let confirmed = try await speech.finish()
        XCTAssertFalse(confirmed)
        XCTAssertLessThan(began.duration(to: .now), .seconds(2))
        XCTAssertEqual(capture.text, "turn 2 on 1")
        XCTAssertEqual(capture.failureCount, 0)
    }

    func testContinuousSoundEndsActivitiesAtTheCap() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture)
        try await speech.start()
        try await feed(speech, seconds: 65, voice: true, from: 0)
        XCTAssertEqual(server.socket(1).count("activityEnd"), 2, "Continuous sound must still produce final text every 30 seconds")
        XCTAssertTrue(capture.text.contains("turn 2 on 1"), capture.text)
        await speech.cancel()
    }

    func testSilenceBeforeSpeechDoesNotEndTheActivityAtItsFirstSound() async throws {
        // The cap on an activity's length counts sound, not the silence that came before it.
        var state = CloudSpeechState(provider: .gemini, direct: false)
        for index in 0..<400 { state.accept(AudioChunk(samples: Array(repeating: 0, count: 1600), start: Double(index) / 10)) }
        state.accept(AudioChunk(samples: Array(repeating: 0.1, count: 1600), start: 40))
        XCTAssertFalse(state.activityShouldEnd, "Forty seconds of silence must not end the activity a tenth of a second into speech")
        for index in 1..<299 { state.accept(AudioChunk(samples: Array(repeating: 0.1, count: 1600), start: 40 + Double(index) / 10)) }
        XCTAssertFalse(state.activityShouldEnd)
        state.accept(AudioChunk(samples: Array(repeating: 0.1, count: 1600), start: 69.9))
        XCTAssertTrue(state.activityShouldEnd, "Thirty seconds of continuous sound still do")

        // As with the real service, the silent activity that follows the sentence gets no reply.
        var options = FakeSpeechServer.Options(); options.noiseTurns = [2]
        let server = FakeSpeechServer(options), capture = Capture()
        let speech = session(server, capture: capture)
        try await speech.start()
        var at = try await feed(speech, seconds: 35, voice: false, from: 0)
        at = try await feed(speech, seconds: 1, voice: true, from: at)
        XCTAssertEqual(server.socket(1).count("activityEnd"), 0, "The sentence that follows a long silence stays in one activity")
        try await feed(speech, seconds: 0.7, voice: false, from: at)
        XCTAssertEqual(server.socket(1).count("activityEnd"), 1)
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(capture.text, "turn 1 on 1")
    }

    func testDirectTranslationKeepsWhatArrivedWhenItsLastLineIsNeverCompleted() async throws {
        var settings = gemini(); settings.translate = true
        XCTAssertTrue(settings.usesDirectSpeechTranslation)
        // Sound that was never speech, then a sentence whose translation does not arrive before the stop.
        for heard in [false, true] {
            let server = FakeSpeechServer(), capture = Capture()
            var tuning = CloudSpeechTuning()
            tuning.trailingSilenceFrames = 1; tuning.directSettle = .milliseconds(100)
            let speech = CloudSpeechSession(settings: settings, key: "test-key", renewAfter: .seconds(600), renewBy: .seconds(630),
                                            drainTimeout: .milliseconds(600), tuning: tuning, session: nil, makeSocket: server.factory,
                                            onUpdate: { capture.accept($0) }, onFailure: { capture.fail($0) })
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

    func testARefusedKeyIsNamedInsteadOfALostConnection() async throws {
        for (status, key) in [(401, "HTTP %@. Check the API key and model access."), (403, "HTTP %@. Check the API key and model access."),
                              (429, "HTTP %@. Rate limit or quota exceeded.")] {
            var options = FakeSpeechServer.Options(); options.refusal = status
            let server = FakeSpeechServer(options), capture = Capture()
            let speech = session(server, capture: capture)
            do {
                try await speech.start()
                XCTFail("A refused connection must not start")
            } catch let error as AppError {
                XCTAssertEqual(error.message.key, key)
                XCTAssertEqual(error.message.arguments, [String(status)])
            }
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
        try await wait(for: { capture.failureCount == 1 }, timeout: .seconds(2))
        XCTAssertTrue(server.socket(1).isClosed, "The silent socket is closed, so nothing waits on it any longer")
        do {
            try await speech.accept(AudioChunk(samples: Array(repeating: 0.1, count: 1600), start: 0.2))
            XCTFail("The session has ended")
        } catch let error as AppError {
            XCTAssertEqual(error.message.key, "The cloud speech connection was lost. The received text was retained.")
        }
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

    func testGoAwayWithLittleTimeLeftSwitchesToTheReplacement() async throws {
        // Production budget: a 30-second notice against the default 20-second drain window.
        let server = FakeSpeechServer(.init(goAwayAfterAudio: [1: "30s"])), capture = Capture()
        let speech = session(server, capture: capture, drainTimeout: .seconds(20))
        try await speech.start()
        var at = try await feed(speech, seconds: 0.5, voice: true, from: 0)
        at = try await feed(speech, seconds: 0.7, voice: false, from: at)
        try await wait(for: { await speech.renewalCount == 1 })
        at = try await feed(speech, seconds: 1, voice: true, from: at)
        _ = try await feed(speech, seconds: 0.7, voice: false, from: at)
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(server.connectionCount, 2)
        XCTAssertEqual(capture.failureCount, 0, "A short GoAway budget must switch, not end the recording")
        XCTAssertTrue(capture.text.contains("on 1") && capture.text.contains("on 2"), capture.text)
    }

    func testRenewalRetriesAfterAFailedReplacementHandshake() async throws {
        let server = FakeSpeechServer(.init(failConnections: [2])), capture = Capture()
        let speech = session(server, capture: capture, renewAfter: .milliseconds(300), renewBy: .seconds(8))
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
        XCTAssertTrue(capture.text.contains("on 3"), capture.text)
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

    func testConversationResumesAfterAnOutputFirstAnswerAndAMergedExchange() {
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
        let live = rows(state)
        XCTAssertEqual(live.map(\.text), ["欢迎。", "关门了吗？", "关了。", "钥匙呢？带了。", "去哪儿？", "火车站。", "坐车吗？"])
        XCTAssertEqual(live.compactMap(\.translation),
                       ["Welcome!", "Is the door shut?", "Yes!", "The keys? I have them!", "Where to?", "The station!", "By bus?"])
        XCTAssertEqual(live.map { Int(($0.end * 10).rounded()) }, [10, 25, 47, 87, 107, 127, 147])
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
        do {
            try await feed(speech, seconds: 0.1, voice: true, from: 1)
            XCTFail("A failed upload must end the recording")
        } catch is AppError {}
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
        XCTAssertEqual(state.lines.count, 2)
    }

    func testTimestampedDirectWindowsReconcileLateDeltasAndCloseInTimeOrder() throws {
        var state = CloudSpeechState(provider: .compatible, direct: true)
        var ids: [UUID] = []
        for n in 0..<12 {
            state.accept(AudioChunk(samples: [0.1], start: Double(n * 5)))
            let item = try XCTUnwrap(state.receive(["type": "session.input_transcript.delta", "delta": "Source \(n).",
                                                    "elapsed_ms": Double(n * 5000 + 100)]).first)
            XCTAssertEqual(item.directLine, .timedWindow)
            ids.append(item.segment.id)
        }
        for n in ids.indices.reversed() {
            let delta: [String: Any] = ["type": "session.output_transcript.delta", "event_id": "out-\(n)",
                                        "delta": "第\(n)句。", "elapsed_ms": Double(n * 5000 + 200)]
            XCTAssertEqual(state.receive(delta).first?.segment.id, ids[n])
            XCTAssertTrue(state.receive(delta).isEmpty)
        }
        let closed = state.receive(["type": "session.closed"])
        XCTAssertEqual(closed.map(\.segment.id), ids)
        XCTAssertEqual(closed.compactMap(\.segment.translation), ids.indices.map { "第\($0)句。" })
        XCTAssertTrue(closed.allSatisfy(\.finalized))
        XCTAssertTrue(state.receive(["type": "session.closed"]).isEmpty)
    }

    // MARK: Long pauses. The Live API closes a session that was sent nothing for 120 seconds.

    func testALongPauseGivesUpTheConnectionAndTheNextAudioOpensANewOne() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, idleLimit: .milliseconds(300))
        try await speech.start()
        var at = try await feed(speech, seconds: 1, voice: true, from: 0)
        try await wait(for: { server.socket(1).isClosed })
        XCTAssertEqual(server.connectionCount, 1, "A paused recording must not hold or open a connection")
        XCTAssertEqual(capture.text, "turn 1 on 1", "The words before the pause are handed over first")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(server.connectionCount, 1)

        at = try await feed(speech, seconds: 1, voice: true, from: at)
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(server.connectionCount, 2)
        XCTAssertEqual(capture.text, "turn 1 on 1 turn 1 on 2")
        XCTAssertEqual(capture.failureCount, 0)
        let resumes = await speech.resumeCount, warning = await speech.warning
        XCTAssertEqual(resumes, 1); XCTAssertNil(warning)
    }

    func testAPauseThatEndsWithStopNeedsNoNewConnection() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, idleLimit: .milliseconds(200))
        try await speech.start()
        try await feed(speech, seconds: 1, voice: true, from: 0)
        try await wait(for: { server.socket(1).isClosed })
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(server.connectionCount, 1)
        XCTAssertEqual(capture.text, "turn 1 on 1")
    }

    func testResumingRetriesAFailedConnectionAndAQuietRoomIsNotAPause() async throws {
        let server = FakeSpeechServer(.init(failConnections: [2])), capture = Capture()
        let speech = session(server, capture: capture, idleLimit: .milliseconds(300))
        try await speech.start()
        // Silence is still audio that is sent, for longer than the limit.
        for step in 0..<10 {
            try await feed(speech, seconds: 0.1, voice: false, from: Double(step) / 10)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(server.socket(1).isClosed)
        try await wait(for: { server.socket(1).isClosed })
        try await feed(speech, seconds: 1, voice: true, from: 1)
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(server.connectionCount, 3)
        XCTAssertTrue(capture.text.hasSuffix("turn 1 on 3"), capture.text)
        XCTAssertEqual(capture.failureCount, 0)
    }

    func testDirectTranslationKeepsItsLinesAcrossALongPause() async throws {
        var settings = gemini(); settings.translate = true; settings.geminiLiveTranslationModel = "gemini-4-live-translate"
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, settings: settings, idleLimit: .milliseconds(400))
        try await speech.start()
        for index in 1...2 {
            try await feed(speech, seconds: 1, voice: true, from: Double(index))
            server.socket(index).push(["serverContent": ["inputTranscription": ["text": "Part \(index)."], "outputTranscription": ["text": "第\(index)部分。"]]])
            server.socket(index).push(["serverContent": ["generationComplete": true]])
            let expected = index
            try await wait(for: { capture.text.contains("Part \(expected).") })
            if index == 1 { try await wait(for: { server.socket(1).isClosed }) }
        }
        _ = try await speech.finish()
        XCTAssertEqual(server.connectionCount, 2)
        XCTAssertEqual(capture.text, "Part 1. Part 2.")
        XCTAssertEqual(capture.finalizedCount, 2)
        XCTAssertEqual(capture.failureCount, 0)
    }

    /// A Mac that slept through a pause finds the socket closed before the session could give it up itself.
    func testAConnectionClosedDuringAPauseDoesNotEndTheRecording() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, pausedLoss: .milliseconds(200))
        try await speech.start()
        try await feed(speech, seconds: 1, voice: true, from: 0)
        try await feed(speech, seconds: 0.7, voice: false, from: 1)
        try await wait(for: { capture.finalizedCount == 1 })
        try await Task.sleep(for: .milliseconds(300))
        server.socket(1).drop()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(capture.failureCount, 0)
        try await feed(speech, seconds: 1, voice: true, from: 2)
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(capture.text, "turn 1 on 1 turn 1 on 2")
        // Audio was being sent a moment ago: there a lost connection is still an error.
        let live = FakeSpeechServer(), other = Capture()
        let active = session(live, capture: other)
        try await active.start()
        try await feed(active, seconds: 1, voice: true, from: 0)
        live.socket(1).drop()
        try await wait(for: { other.failureCount == 1 })
        await active.cancel()
    }

    // MARK: Gemini 4 Live Translate: one session for up to 60 minutes, and nothing sent for 120 seconds closes it.

    private func translate4() -> AppSettings {
        var settings = gemini(); settings.translate = true; settings.geminiLiveTranslationModel = "gemini-4-live-translate"
        return settings
    }
    /// One sentence and its translation from the connection that carries the audio, once it has arrived.
    private func say(_ index: Int, on socket: Int, _ server: FakeSpeechServer, _ capture: Capture) async throws {
        server.socket(socket).push(["serverContent": ["inputTranscription": ["text": "Sentence \(index)."],
                                                      "outputTranscription": ["text": "第\(index)句。"]]])
        try await wait(for: { capture.text.contains("Sentence \(index).") })
    }

    func testTranslationRenewsBeforeTheSixtyMinuteLimit() async throws {
        let defaults = CloudSpeechSession(settings: translate4(), key: "test-key", onUpdate: { _ in })
        XCTAssertEqual(defaults.renewAfter, .seconds(3300)); XCTAssertEqual(defaults.renewBy, .seconds(3330))
        let preview = CloudSpeechSession(settings: gemini(), key: "test-key", onUpdate: { _ in })
        XCTAssertEqual(preview.renewBy, .seconds(570), "Other Live API connections end after 10 minutes")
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
            while index < 3 {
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

    func testTranslationMovesOnWhenTheServiceAnnouncesTheEnd() async throws {
        // The service says a session is ending about 50 seconds ahead, before the 60 minutes or for maintenance.
        let server = FakeSpeechServer(.init(goAwayAfterAudio: [1: "50s"])), capture = Capture()
        let speech = session(server, capture: capture, settings: translate4())
        try await speech.start()
        var at = try await feed(speech, seconds: 0.5, voice: true, from: 0)
        try await say(1, on: 1, server, capture)
        server.socket(1).push(["serverContent": ["generationComplete": true]])
        while true {
            let renewals = await speech.renewalCount
            if server.connectionCount >= 2, renewals >= 1 { break }
            at = try await feed(speech, seconds: 0.1, voice: false, from: at)
            try await Task.sleep(for: .milliseconds(30))
        }
        at = try await feed(speech, seconds: 0.5, voice: true, from: at)
        try await say(2, on: 2, server, capture)
        server.socket(2).push(["serverContent": ["generationComplete": true]])
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(capture.failureCount, 0)
        XCTAssertEqual(capture.text, "Sentence 1. Sentence 2."); XCTAssertEqual(capture.translation, "第1句。第2句。")
        XCTAssertEqual(capture.lineCount, 2); XCTAssertEqual(capture.finalizedCount, 2)
    }

    func testTranslationResumesAfterTheServiceClosedAPausedSession() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, settings: translate4(), pausedLoss: .milliseconds(200))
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
        XCTAssertEqual(warning?.message.key, "A renewed cloud connection ended before its final text was confirmed. Review the text around that point.")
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

    func testAModelTheKeyCannotUseIsNamed() async {
        let reason = "models/gemini-transcribe-live-1 is not found for API version v1beta, or is not supported for bidiGenerateContent."
        let message = await startFailure(.init(closeAtSetup: reason))
        XCTAssertEqual(message, "Choose another model; this API key can't use gemini-transcribe-live-1.")
        let translation = await startFailure(.init(closeAtSetup: "models/gemini-4-live-translate is not found."), settings: translate4())
        XCTAssertEqual(translation, "Choose another model; this API key can't use gemini-4-live-translate.")
    }

    func testARefusedKeyAndOtherReasonsAreSaidAsTheServiceGaveThem() async {
        let key = await startFailure(.init(closeAtSetup: "API key not valid. Please pass a valid API key."))
        XCTAssertEqual(key, "Check the API key in Settings; the service didn't accept it.")
        let other = await startFailure(.init(closeAtSetup: "Request contains an invalid argument."))
        XCTAssertEqual(other, "Start a new session to continue; the service ended this one (Request contains an invalid argument.).")
    }

    func testNoNetworkAtTheStartIsNotCalledALostConnection() async {
        let offline = await startFailure(.init(failAtSetup: URLError(.notConnectedToInternet)))
        XCTAssertEqual(offline, "Connect to the internet and try again.")
        let refused = await startFailure(.init(failConnections: [1]))
        XCTAssertEqual(refused, "Check your network and try again; the speech service couldn't be reached.")
    }

    func testGoingOfflineDuringASessionKeepsTheText() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture)
        try await speech.start()
        try await feed(speech, seconds: 1, voice: true, from: 0)
        try await feed(speech, seconds: 0.7, voice: false, from: 1)
        try await wait(for: { capture.finalizedCount == 1 })
        server.socket(1).failure = URLError(.networkConnectionLost)
        server.socket(1).drop()
        try await wait(for: { capture.failureCount == 1 })
        do { try await feed(speech, seconds: 0.1, voice: true, from: 2); XCTFail("The session has ended") }
        catch { XCTAssertEqual((error as? AppError)?.message.rendered(language: .english), "Reconnect and start a new session; the connection was lost.") }
        let offline = FakeSpeechServer(), other = Capture()
        let second = session(offline, capture: other)
        try await second.start()
        try await feed(second, seconds: 0.5, voice: true, from: 0)
        offline.socket(1).failure = URLError(.notConnectedToInternet)
        offline.socket(1).drop()
        try await wait(for: { other.failureCount == 1 })
        do { try await feed(second, seconds: 0.1, voice: true, from: 1); XCTFail("The session has ended") }
        catch { XCTAssertEqual((error as? AppError)?.message.rendered(language: .english), "Reconnect and start a new session; this Mac went offline.") }
        XCTAssertEqual(capture.text, "turn 1 on 1")
    }

    func testAnErrorEventSaysWhatTheServiceMeant() {
        var openAI = CloudSpeechState(provider: .compatible, direct: false, model: "gpt-live-transcribe")
        _ = openAI.receive(["type": "error", "error": ["type": "invalid_request_error", "code": "model_not_found",
                                                       "message": "The model `gpt-live-transcribe` does not exist or you do not have access to it."]])
        XCTAssertEqual(openAI.failure?.message.rendered(language: .english),
                       "Choose another model; this API key can't use gpt-live-transcribe.")
        var gemini = CloudSpeechState(provider: .gemini, direct: false, model: "gemini-transcribe-live-1")
        _ = gemini.receive(["error": ["code": 400, "message": "Invalid value at 'setup.input_audio_transcription.language_codes'"]])
        XCTAssertEqual(gemini.failure?.message.rendered(language: .english),
                       "Check the model, language and API key; the service refused the request.")
    }
}
