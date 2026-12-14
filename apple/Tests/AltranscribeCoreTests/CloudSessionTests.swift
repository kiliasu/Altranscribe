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
            lines[update.segment.id] = update.segment
            if case .continuous(let id) = update.directLine { streams.insert(id) }
            if update.finalized { finalized.insert(update.segment.id) }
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
            XCTAssertFalse(confirmed, "Nothing confirmed the end, and that is a note on the transcript, not a failed recording")
            let warning = await speech.warning
            XCTAssertNotNil(warning)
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

    func testDirectTranslationStartsANewLineAfterAPause() async throws {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        state.directSegmentGap = .milliseconds(50)
        state.accept(AudioChunk(samples: Array(repeating: 0.1, count: 1600), start: 0))
        let first = try XCTUnwrap(state.receive(["serverContent": ["inputTranscription": ["text": "Hello world"]]]).first)
        _ = state.receive(["serverContent": ["outputTranscription": ["text": "你好，世界"]]])
        try await Task.sleep(for: .milliseconds(100))
        // An unfinished sentence keeps growing on its line however long the pause.
        let same = try XCTUnwrap(state.receive(["serverContent": ["inputTranscription": ["text": ", friends."]]]).first)
        XCTAssertEqual(same.segment.id, first.segment.id)
        XCTAssertEqual(same.segment.text, "Hello world, friends.")
        try await Task.sleep(for: .milliseconds(100))
        state.accept(AudioChunk(samples: Array(repeating: 0.1, count: 1600), start: 1))
        let next = try XCTUnwrap(state.receive(["serverContent": ["inputTranscription": ["text": "Second sentence."]]]).first)
        XCTAssertNotEqual(next.segment.id, first.segment.id)
        XCTAssertEqual(next.segment.start, 1.1, accuracy: 0.001)
        XCTAssertEqual(next.segment.text, "Second sentence.")
        // Its translation joins the new line when it follows without a pause.
        let output = try XCTUnwrap(state.receive(["serverContent": ["outputTranscription": ["text": "第二句。"]]]).first)
        XCTAssertEqual(output.segment.id, next.segment.id)
        XCTAssertEqual(output.segment.translation, "第二句。")
        XCTAssertEqual(state.lines.count, 2)
    }

    // MARK: Direct translation. Neither stream acknowledges individual sentence boundaries.

    private func directEvent(_ source: String? = nil, _ translation: String? = nil, end: String? = nil) -> [String: Any] {
        var content: [String: Any] = [:]
        if let source { content["inputTranscription"] = ["text": source] }
        if let translation { content["outputTranscription"] = ["text": translation] }
        if let end { content[end] = true }
        return ["serverContent": content]
    }

    func testIndependentRangesAdvanceBeforeStopWithoutReceipts() throws {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        let source = ["开门。关灯。", "收伞。上车。", "停车。", "出发。", "到站。"]
        let target = ["Open and turn off the light!", "Fold the umbrella and board!", "Stop! Now!", "Go!", "Arrive!"]
        for i in source.indices {
            // The two transcriptions never share a packet or even a capture frame.
            state.accept(AudioChunk(samples: [0.1], start: Double(2 * i)))
            if i == 0 {
                // A merge can cover separate input packets too.
                _ = state.receive(directEvent("开门。"))
                _ = state.receive(directEvent("关灯。"))
            } else {
                _ = state.receive(directEvent(source[i]))
            }
            state.accept(AudioChunk(samples: [0.1], start: Double(2 * i + 1)))
            if i == 2 {
                _ = state.receive(directEvent(nil, "Stop!"))
                _ = state.receive(directEvent(nil, " Now!"))
            } else {
                _ = state.receive(directEvent(nil, target[i]))
            }
        }
        let live = state.directKeysInOrder.compactMap { state.lines[$0] }
        XCTAssertEqual(live.map(\.text), [source.prefix(3).joined(), source.suffix(2).joined()])
        XCTAssertEqual(live.compactMap(\.translation), [target.prefix(3).joined(), target.suffix(2).joined()])
        XCTAssertFalse(state.directTailConfirmed)
        let settled = state.settleDirectOutput()
        // The same packet counts can also mean that the last translation
        // is missing. Do not save unverified live cuts as independent pairs.
        XCTAssertEqual(settled.map(\.segment.text), [source.joined()])
        XCTAssertEqual(settled.map(\.segment.translation), [target.joined()])
        XCTAssertEqual(settled.first?.segment.translationTailForReview, source.last)
        XCTAssertEqual(settled.first?.segment.id, live.first?.id)
        XCTAssertTrue(settled.allSatisfy(\.finalized))
        XCTAssertTrue(state.settleDirectOutput().isEmpty)
        XCTAssertFalse(state.directTailConfirmed, "A local commit cannot invent a receipt")
    }

    func testAnOutputFirstMergeCanGrowOnItsOriginalID() throws {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        let merged = "Open and turn off the light!"
        let first = try XCTUnwrap(state.receive(directEvent(nil, merged)).first)
        _ = state.receive(directEvent("开门。"))
        _ = state.receive(directEvent("关"))
        _ = state.receive(directEvent("灯。"))
        let firstRange = state.receive(directEvent(end: "generationComplete"))
        _ = state.receive(directEvent(end: "turnComplete"))
        let next = state.receive(directEvent("出发。", "Go!", end: "generationComplete"))
        let rows = (firstRange + next).map(\.segment)
        XCTAssertEqual(rows.first?.id, first.segment.id)
        XCTAssertEqual(rows.map(\.text), ["开门。关灯。", "出发。"])
        XCTAssertEqual(rows.compactMap(\.translation), [merged, "Go!"])
        var draft = first.segment
        draft.translationIsProvisional = true
        draft.recoveredTranslation = merged
        XCTAssertEqual(draft.liveParagraphs("A cost of 3.50 USD. Next! Last!", limit: 2), "Next!\nLast!")
    }

    func testLateAndRepeatedEndsCannotSplitTheNextSentence() {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        _ = state.receive(directEvent("开门。"))
        _ = state.receive(directEvent(nil, "Open!"))
        _ = state.receive(directEvent("今"))
        let early = state.receive(directEvent(nil, "To", end: "generationComplete"))
        XCTAssertFalse(early.contains(where: \.finalized))
        _ = state.receive(directEvent(end: "turnComplete"))
        _ = state.receive(directEvent(end: "generationComplete"))
        _ = state.receive(directEvent("天下雨。", "day it rains!"))
        _ = state.receive(directEvent("明天呢？", "What"))
        _ = state.receive(directEvent(end: "generationComplete"))
        _ = state.receive(directEvent("再见。"))
        _ = state.receive(directEvent(nil, " about tomorrow?"))
        _ = state.receive(directEvent(nil, "Goodbye!"))
        let updates = state.settleDirectOutput()
        XCTAssertEqual(updates.map(\.segment.text), ["开门。", "今天下雨。", "明天呢？", "再见。"])
        XCTAssertEqual(updates.map(\.segment.translation), ["Open!", "Today it rains!", "What about tomorrow?", "Goodbye!"])
    }

    func testSourceAfterAnUnpunctuatedTargetRemainsEligibleForTranslation() {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        _ = state.receive(directEvent("开门。"))
        _ = state.receive(directEvent(nil, "Open"))
        _ = state.receive(directEvent("关灯。"))
        _ = state.receive(directEvent(nil, " the"))
        _ = state.receive(directEvent(nil, " door!"))
        _ = state.receive(directEvent(end: "generationComplete"))
        XCTAssertFalse(state.directPairAvailable)
        let updates = state.settleDirectOutput()
        XCTAssertEqual(updates.map(\.segment.text), ["开门。", "关灯。"])
        XCTAssertEqual(updates.map(\.segment.translation), ["Open the door!", nil])
        XCTAssertEqual(updates.map(\.finalized), [true, false])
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

    func testContinuousOverlapKeepsTheSameOrdersOnBothSidesOfEveryCut() {
        // For each four-second order, the final destination arrives after the
        // next order has started. Six translations arrive in two deltas, then
        // the provider sends whole sentences. A character cut can preserve
        // both complete texts and still put the items in the wrong rows.
        let terms = [("红苹果", "red apples", "东门", "east gate"), ("白茶", "white tea", "南站", "south station"),
                     ("蓝书包", "blue bags", "北桥", "north bridge"), ("黄雨伞", "yellow umbrellas", "西院", "west courtyard")]
        let orders = (0..<80).map { i in
            let item = terms[i % terms.count]
            return (source: "请把\(101 + i)号的\(item.0)送到\(item.2)。",
                    start: "Send order \(101 + i): \(item.1)", end: " to the \(item.3)!")
        }
        var state = CloudSpeechState(provider: .gemini, direct: true)
        var frame = 0
        let sound = [Float](repeating: 0.04, count: 1600)
        func advance(to next: Int) {
            while frame < next {
                state.accept(AudioChunk(samples: sound, start: Double(frame) / 10))
                frame += 1
            }
        }
        func check(_ rows: [TranscriptSegment], missingLast: Bool) {
            var next = 0
            for row in rows {
                var source = row.text[...], expected = ""
                while next < orders.count, source.hasPrefix(orders[next].source) {
                    source = source.dropFirst(orders[next].source.count)
                    if !missingLast || next < orders.count - 1 {
                        expected += orders[next].start + orders[next].end
                    }
                    next += 1
                }
                guard source.isEmpty, !expected.isEmpty, row.translation == expected else {
                    return XCTFail("A cut split an order or assigned a different destination near order \(101 + next)")
                }
            }
            XCTAssertEqual(next, orders.count)
            XCTAssertEqual(rows.last?.translationTailForReview, missingLast ? orders.last?.source : nil)
        }

        _ = state.receive(directEvent(orders[0].source))
        for (i, order) in orders.enumerated() {
            advance(to: i * 40 + 20)
            if i < 6 { _ = state.receive(directEvent(nil, order.start)) }
            advance(to: i * 40 + 40)
            let following = i + 1 < orders.count ? orders[i + 1].source : nil
            // A joint packet may contain the next source and the previous tail.
            if i == 2 {
                _ = state.receive(directEvent(following, order.end))
                continue
            }
            if let following { _ = state.receive(directEvent(following)) }
            advance(to: i * 40 + 45)
            if i == orders.count - 1 {
                // Stopping before the final reply must not commit disputed
                // offsets or let a numerically even last block hide the gap.
                var early = state
                check(early.settleDirectOutput().map(\.segment), missingLast: true)
            }
            _ = state.receive(directEvent(nil, (i < 6 ? "" : order.start) + order.end))
        }
        XCTAssertGreaterThan(state.lines.count, 1, "Resolved ranges should advance during capture")
        check(state.settleDirectOutput().map(\.segment), missingLast: false)
    }

    func testInterleavedSpeechKeepsAnInitialMergeAndReleasesTimedPrefixesBeforeStop() throws {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        let source = [("打开", "门。"), ("关上", "灯。"), ("穿好", "外套。"), ("拿好", "雨伞。"), ("赶上", "火车。")]
        let output = ["Open the door and turn off the lights!", "Put on your coat!", "Take the umbrella! Hold tight!", "Catch the train!"]
        var released: [TranscriptSegment] = []
        func send(_ frame: Int, input: String? = nil, translation: String? = nil) {
            state.accept(AudioChunk(samples: [Float](repeating: 0.04, count: 1600), start: Double(frame - 1) / 10))
            let deltas = state.receive(directEvent(input, translation))
            released += deltas.filter(\.finalized).map(\.segment)
        }

        // Normal speech can advance the row ID before any provider receipt.
        send(1, input: "起床。")
        send(2, translation: "Wake up!")
        send(3, input: "洗脸。")
        send(4, translation: "Wash your face!")
        // Each translation arrives a second after its source closes, while
        // the next sentence is still being dictated. No end signals.
        for i in source.indices {
            // The coat translation begins before the next source opens and
            // finishes afterwards. Its two deltas still belong together.
            if i == 3 { send(4 + i * 20 + 1, translation: "Put on ") }
            send(4 + i * 20 + 3, input: source[i].0)
            if i >= 2 { send(4 + i * 20 + 8, translation: i == 3 ? "your coat!" : output[i - 2]) }
            send(4 + i * 20 + 18, input: source[i].1)
        }
        let expected = ["起床。", "洗脸。", "打开门。关上灯。", "穿好外套。", "拿好雨伞。"]
        XCTAssertEqual(released.map(\.text), expected)
        XCTAssertEqual(released.compactMap(\.translation), ["Wake up!", "Wash your face!"] + output.dropLast())
        XCTAssertEqual(released.map { Int(($0.end * 10).rounded()) }, [2, 4, 42, 62, 82])
        let pending = try XCTUnwrap(state.lines[state.directKey])
        XCTAssertEqual(pending.text, "赶上火车。")
        XCTAssertNil(pending.translation)
        XCTAssertFalse(state.directTailConfirmed)
        send(112, translation: output.last)
        released += state.settleDirectOutput().map(\.segment)
        XCTAssertEqual(released.map(\.text), expected + [pending.text])
        XCTAssertEqual(released.compactMap(\.translation), ["Wake up!", "Wash your face!"] + output)
        XCTAssertEqual(released.last?.id, pending.id)
        XCTAssertTrue(released.allSatisfy { $0.translationTailForReview == nil })
    }

    func testEndAfterBothInputsCannotSealTheFirstTranslationOverTheSecond() throws {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        let first = try XCTUnwrap(state.receive(directEvent("开门。")).first)
        _ = state.receive(directEvent("关灯。"))
        _ = state.receive(directEvent(nil, "Open!"))
        _ = state.receive(directEvent(end: "generationComplete"))
        _ = state.receive(directEvent(end: "turnComplete"))
        XCTAssertFalse(state.directTailConfirmed)
        _ = state.receive(directEvent(nil, "Lights off!"))
        XCTAssertTrue(state.directPairAvailable)
        _ = state.settleDirectOutput()
        let saved = state.directKeysInOrder.compactMap { state.lines[$0] }
        XCTAssertEqual(saved.first?.id, first.segment.id)
        XCTAssertEqual(saved.map(\.text), ["开门。", "关灯。"])
        XCTAssertEqual(saved.map(\.translation), ["Open!", "Lights off!"])
    }


    func testAnOutputOneSentenceBehindCannotBeAttachedToItsNeighbour() {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        let source = ["开门。", "关灯。", "出发。", "停车。", "下车。", "到家。", "休息。"]
        let target = ["Open!", "Lights off!", "Go!", "Stop!", "Get out!", "Home!", "Rest!"]
        // The first two inputs can share a packet. A generation end doesn't
        // identify its source, and the next joint packet holds C with b.
        _ = state.receive(directEvent(source[0] + source[1]))
        _ = state.receive(directEvent(nil, target[0], end: "generationComplete"))
        _ = state.receive(directEvent(source[2], target[1]))
        // The delay briefly grows to two sentences. Two successive replies
        // still leave one outstanding and must not release the disputed cut.
        _ = state.receive(directEvent(source[3]))
        _ = state.receive(directEvent(source[4]))
        _ = state.receive(directEvent(nil, target[2]))
        _ = state.receive(directEvent(nil, target[3]))
        _ = state.receive(directEvent(source[5]))
        _ = state.receive(directEvent(nil, target[4]))
        _ = state.receive(directEvent(source[6], target[5]))
        let ids = state.directKeysInOrder.compactMap { state.lines[$0]?.id }
        XCTAssertGreaterThan(ids.count, 1)
        _ = state.receive(directEvent(nil, target[6]))
        let rows = state.directKeysInOrder.compactMap { state.lines[$0] }
        XCTAssertEqual(rows.map(\.id), ids)
        XCTAssertEqual(state.settleDirectOutput().map(\.segment), rows)
        XCTAssertEqual(rows.map(\.text).joined(), source.joined())
        XCTAssertEqual(rows.compactMap(\.translation).joined(), target.joined())
        for row in rows {
            for (input, output) in zip(source, target) {
                XCTAssertEqual(row.text.contains(input), row.translation?.contains(output), "\(row.text) vs \(output)")
            }
        }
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
        socket.push(["serverContent": ["inputTranscription": ["text": "No."],
                                        "outputTranscription": ["text": "不。"], "generationComplete": true]])
        let confirmed = try await finishing.value
        XCTAssertTrue(confirmed)
        XCTAssertEqual(capture.finalizedText, ["No.", "Yes."])
        XCTAssertEqual(capture.translation, "是。不。")
    }

    func testSealingAPreviousPairCannotSwallowNewInputOrMoveADecimal() throws {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        _ = state.receive(["serverContent": ["inputTranscription": ["text": "前句。"],
                                            "outputTranscription": ["text": "Earlier!"]]])
        _ = state.receive(["serverContent": ["inputTranscription": ["text": "价格。"]]])
        _ = state.receive(["serverContent": ["generationComplete": true]])
        XCTAssertFalse(state.directTailConfirmed)
        _ = state.receive(["serverContent": ["outputTranscription": ["text": "It costs 3"]]])
        _ = state.receive(["serverContent": ["generationComplete": true]])
        XCTAssertTrue(state.directOutputAcknowledged)
        XCTAssertFalse(state.directTailConfirmed, "Keep a possible decimal open despite the end signal")

        state.accept(AudioChunk(samples: [0.1], start: 0))
        _ = state.receive(["serverContent": ["inputTranscription": ["text": "下一项。"],
                                            "outputTranscription": ["text": "Next is 3"]]])
        state.accept(AudioChunk(samples: Array(repeating: 0, count: 11_200), start: 0.1))
        state.accept(AudioChunk(samples: [0.1], start: 0.8))
        _ = state.receive(["serverContent": ["outputTranscription": ["text": ".50!"]]])
        let rows = state.directKeysInOrder.compactMap { state.lines[$0] }
        XCTAssertEqual(rows.map(\.text), ["前句。", "价格。", "下一项。"])
        XCTAssertEqual(rows.compactMap(\.translation), ["Earlier!", "It costs 3", "Next is 3.50!"])
        XCTAssertFalse(state.directTailConfirmed)
    }

    func testTurnEndCannotConfirmAPairThatArrivedAfterThePreviousGeneration() {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        state.accept(AudioChunk(samples: [0.1], start: 0))
        _ = state.receive(["serverContent": ["inputTranscription": ["text": "One."], "outputTranscription": ["text": "一。"]]])
        state.accept(AudioChunk(samples: Array(repeating: 0, count: 11_200), start: 0.1))
        state.accept(AudioChunk(samples: [0.1], start: 0.8))
        _ = state.receive(["serverContent": ["generationComplete": true]])
        _ = state.receive(["serverContent": ["inputTranscription": ["text": "Two."], "outputTranscription": ["text": "二。"]]])
        XCTAssertTrue(state.receive(["serverContent": ["turnComplete": true]]).isEmpty)
        XCTAssertFalse(state.directTailConfirmed)
        _ = state.receive(["serverContent": ["generationComplete": true]])
        XCTAssertTrue(state.directTailConfirmed)
    }

    func testCompletionBelongsToTheTranslationEvenWhenInputIsLate() throws {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        state.accept(AudioChunk(samples: [0.1], start: 0))
        let first = try XCTUnwrap(state.receive(["serverContent": ["outputTranscription": ["text": "Hello!"]]]).first)
        _ = state.receive(["serverContent": ["generationComplete": true]])
        _ = state.receive(["serverContent": ["turnComplete": true]])
        XCTAssertFalse(state.directTailConfirmed)
        let partial = state.receive(["serverContent": ["inputTranscription": ["text": "你"]]])
        XCTAssertFalse(partial.contains(where: \.finalized))
        var stopping = state
        let unpunctuated = stopping.settleDirectOutput()
        XCTAssertEqual(unpunctuated.map(\.segment.text), ["你"])
        XCTAssertEqual(unpunctuated.map(\.segment.translation), ["Hello!"])
        let changes = state.receive(["serverContent": ["inputTranscription": ["text": "好。"]]])
        XCTAssertEqual(changes.last?.segment.text, "你好。")
        XCTAssertTrue(state.directTailConfirmed)
        XCTAssertEqual(changes.filter(\.finalized).map(\.segment.id), [first.segment.id])
        // A new unpunctuated range must not replace a sealed one or inherit its acknowledgement.
        let second = try XCTUnwrap(state.receive(["serverContent": ["inputTranscription": ["text": "再见"]]]).last)
        XCTAssertNotEqual(second.segment.id, first.segment.id)
        XCTAssertNil(second.segment.translation)
        XCTAssertFalse(state.directTailConfirmed)
        let interrupted = state.receive(["serverContent": ["outputTranscription": ["text": "Bye"],
                                                         "turnComplete": true, "interrupted": true]])
        XCTAssertFalse(interrupted.contains(where: \.finalized))
        XCTAssertFalse(state.directTailConfirmed)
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

    func testLateTranslationSettlesOnStopWithoutAReceipt() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, settings: translate4(), directFlush: .milliseconds(600))
        try await speech.start()
        try await feed(speech, seconds: 0.3, voice: true, from: 0)
        let socket = server.socket(1)
        socket.push(directEvent("First.", "第"))
        try await wait(for: { capture.translation == "第" })
        let finishing = Task { try await speech.finish() }
        try await wait(for: { socket.count("audioStreamEnd") == 1 })
        try await Task.sleep(for: .milliseconds(320))
        socket.push(directEvent(nil, "一句。"))
        let confirmed = try await finishing.value
        XCTAssertFalse(confirmed)
        let warning = await speech.warning
        XCTAssertNil(warning)
        XCTAssertEqual(capture.finalizedText, ["First."])
        XCTAssertEqual(capture.translation, "第一句。")
        XCTAssertEqual(capture.failureCount, 0)
    }

    func testFreshVoiceDoesNotInheritTheLastDirectConfirmation() {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        state.accept(AudioChunk(samples: [0.1], start: 0))
        _ = state.receive(["serverContent": ["inputTranscription": ["text": "Earlier."],
                                            "outputTranscription": ["text": "上一句"], "generationComplete": true]])
        XCTAssertTrue(state.directOutputAcknowledged)
        state.accept(AudioChunk(samples: [0], start: 1))
        XCTAssertTrue(state.directOutputAcknowledged, "Silence cannot undo a receipt")
        state.accept(AudioChunk(samples: [0.1], start: 2))
        _ = state.receive(["serverContent": ["turnComplete": true]])
        XCTAssertTrue(state.awaitingOutput)
        XCTAssertFalse(state.directTailConfirmed, "The preceding generation's second signal cannot confirm new speech")
        _ = state.receive(["serverContent": ["inputTranscription": ["text": " Next."], "generationComplete": true]])
        XCTAssertFalse(state.directTailConfirmed, "Earlier output on the same line is not the new translation")
        _ = state.receive(["serverContent": ["outputTranscription": ["text": "。下一句。"], "turnComplete": true]])
        XCTAssertFalse(state.directTailConfirmed, "The old generation's turn end may accompany new text")
        let saved = state.settleDirectOutput()
        XCTAssertEqual(saved.map(\.segment.text), ["Earlier.", " Next."])
        XCTAssertEqual(saved.map(\.segment.translation), ["上一句。", "下一句。"])
    }

    func testFirstDelayedCompletionCannotAcknowledgeSpeechAfterSilenceOrPause() {
        for paused in [false, true] {
            var state = CloudSpeechState(provider: .gemini, direct: true)
            state.accept(AudioChunk(samples: [0.1], start: 0))
            _ = state.receive(["serverContent": ["inputTranscription": ["text": "Earlier."],
                                                "outputTranscription": ["text": "上句。"]]])
            XCTAssertTrue(state.directPairAvailable)
            if paused {
                state.lastAudio = .now.advanced(by: .seconds(-3))
            } else {
                state.accept(AudioChunk(samples: Array(repeating: 0, count: 11_200), start: 0.1))
            }
            state.accept(AudioChunk(samples: [0.1], start: 0.8))
            _ = state.receive(["serverContent": ["generationComplete": true]])
            XCTAssertTrue(state.awaitingOutput)
            XCTAssertFalse(state.directTailConfirmed)
            XCTAssertTrue(state.directPairAvailable, "Resumed audio cannot erase already received text")
            _ = state.receive(["serverContent": ["inputTranscription": ["text": " Next."], "turnComplete": true]])
            XCTAssertFalse(state.directTailConfirmed)
            _ = state.receive(["serverContent": ["outputTranscription": ["text": "下一句。"], "generationComplete": true]])
            XCTAssertTrue(state.directTailConfirmed)
            XCTAssertEqual(state.lines.count, 2)
        }
    }

    func testContiguousAudioFramesKeepProgressForTheSameTranslation() {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        state.accept(AudioChunk(samples: [0.1], start: 0))
        _ = state.receive(["serverContent": ["inputTranscription": ["text": "One sentence."]]])
        state.accept(AudioChunk(samples: Array(repeating: 0, count: 1_600), start: 0.1))
        state.accept(AudioChunk(samples: [0.1], start: 0.2))
        _ = state.receive(["serverContent": ["outputTranscription": ["text": "一句。"], "turnComplete": true]])
        XCTAssertTrue(state.directTailConfirmed)
    }

    func testDirectTranslationWaitsForTheFractionAfterADecimalPoint() {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        let pending = state.receive(["serverContent": ["inputTranscription": ["text": "The price is 3.50. Next."],
                                                      "outputTranscription": ["text": "价格是3."]]])
        XCTAssertEqual(pending.count, 1)
        let revised = state.receive(["serverContent": ["outputTranscription": ["text": "50元。下一项。"]]])
        XCTAssertEqual(revised.first?.segment.id, pending.first?.segment.id)
        XCTAssertEqual(revised.map(\.segment.text), ["The price is 3.50.", " Next."])
        XCTAssertEqual(revised.compactMap(\.segment.translation), ["价格是3.50元。", "下一项。"])
    }

    func testLongDeltaPauseCannotSplitAnAmountBetweenDirectLines() throws {
        for tail in ["价格是3", "价格是3."] {
            var state = CloudSpeechState(provider: .gemini, direct: true)
            let first = try XCTUnwrap(state.receive(["serverContent": [
                "inputTranscription": ["text": "The price is 3.50 dollars."],
                "outputTranscription": ["text": tail]
            ]]).first)
            state.lastText = .now.advanced(by: .seconds(-3))
            let next = state.receive(["serverContent": ["inputTranscription": ["text": "Next."]]])
            XCTAssertEqual(next.map(\.segment.id), [first.segment.id])
            let remainder = tail.hasSuffix(".") ? "50元。下一项。" : ".50元。下一项。"
            let complete = state.receive(["serverContent": ["outputTranscription": ["text": remainder]]])
            XCTAssertEqual(complete.first?.segment.id, first.segment.id)
            XCTAssertEqual(complete.map(\.segment.text), ["The price is 3.50 dollars.", "Next."])
            XCTAssertEqual(complete.compactMap(\.segment.translation), ["价格是3.50元。", "下一项。"])
        }
    }

    func testContinuousTranslationDoesNotNeedAPauseOrTurnEvents() throws {
        for signals in [false, true] {
            var state = CloudSpeechState(provider: .gemini, direct: true)
            state.directSegmentGap = .seconds(60)
            var ids = Set<UUID>()
            for n in 0..<15 {
                state.accept(AudioChunk(samples: Array(repeating: 0.1, count: 1600), start: Double(n) / 10))
                let changes = state.receive(["serverContent": [
                    "inputTranscription": ["text": "Sentence \(n)."], "outputTranscription": ["text": "第\(n)句。"]
                ]])
                let last = try XCTUnwrap(changes.last)
                XCTAssertEqual(last.segment.text, "Sentence \(n).")
                XCTAssertEqual(last.segment.translation, "第\(n)句。")
                XCTAssertTrue(ids.insert(last.segment.id).inserted)
                XCTAssertFalse(last.finalized)
                if signals {
                    _ = state.receive(["serverContent": ["generationComplete": true]])
                    _ = state.receive(["serverContent": ["turnComplete": true]])
                }
            }
            XCTAssertEqual(state.lines.count, 15)
        }
    }

    func testLateDirectTranslationRevisesItsOriginalIDAndRetainsTheNextSentence() throws {
        for provider in [SpeechProvider.gemini, .compatible] {
            var state = CloudSpeechState(provider: provider, direct: true)
            state.accept(AudioChunk(samples: Array(repeating: 0.1, count: 16_000), start: 0))
            func send(_ text: String, input: Bool) -> [CloudSpeechUpdate] {
                if provider == .gemini {
                    return state.receive(["serverContent": [input ? "inputTranscription" : "outputTranscription": ["text": text]]])
                }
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
            let aligned = provider == .gemini ? state.receive(["serverContent": ["generationComplete": true]])
                                              : state.receive(["type": "session.closed"])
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
    }

    func testDirectTranslationKeepsOutputFirstAndBatchedDeltasInOrder() throws {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        state.accept(AudioChunk(samples: Array(repeating: 0.1, count: 32_000), start: 2))
        let first = try XCTUnwrap(state.receive(["serverContent": [
            "outputTranscription": ["text": "甲。乙。丙。"]
        ]]).first)
        let changes = state.receive(["serverContent": ["inputTranscription": ["text": "One. Two. Three."]]])
        XCTAssertEqual(changes.first?.segment.id, first.segment.id)
        XCTAssertEqual(changes.map(\.segment.text).joined(), "One. Two. Three.")
        XCTAssertEqual(changes.compactMap(\.segment.translation), ["甲。", "乙。", "丙。"])
        XCTAssertEqual(Set(changes.map(\.segment.id)).count, 3)
        XCTAssertEqual(changes.first?.segment.start, 2)
        XCTAssertEqual(changes.last?.segment.end, 4)
        for (a, b) in zip(changes, changes.dropFirst()) {
            XCTAssertEqual(a.segment.end, b.segment.start)
        }
    }

    func testLeadingSilenceAndAPauseDoNotSplitShortSpeechOrStrandEarlyOutput() throws {
        var state = CloudSpeechState(provider: .gemini, direct: true)
        state.accept(AudioChunk(samples: [0], start: 0))
        state.accept(AudioChunk(samples: [0.1], start: 60))
        let first = state.receive(["serverContent": [
            "inputTranscription": ["text": "The U.S. team met."],
            "outputTranscription": ["text": "美国团队开会了。然后离开。"]
        ]])
        XCTAssertEqual(first.count, 1)
        state.lastText = .now.advanced(by: .seconds(-3))
        let next = state.receive(["serverContent": ["inputTranscription": ["text": "Then they left."]]])
        XCTAssertEqual(next.first?.segment.id, first.first?.segment.id)
        XCTAssertEqual(next.map(\.segment.text), ["The U.S. team met.", "Then they left."])
        XCTAssertEqual(next.compactMap(\.segment.translation), ["美国团队开会了。", "然后离开。"])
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

    func testDirectTranslationDropKeepsBilingualPrefixAndUnconfirmedTail() async throws {
        for interrupted in [false, true] {
            let server = FakeSpeechServer(), capture = Capture()
            let speech = session(server, capture: capture, settings: translate4())
            try await speech.start()
            try await feed(speech, seconds: 0.3, voice: true, from: 0)
            server.socket(1).push(["serverContent": [
                "inputTranscription": ["text": "First."], "outputTranscription": ["text": "第一句。"]
            ]])
            try await wait(for: { capture.translation == "第一句。" })
            try await feed(speech, seconds: 0.3, voice: true, from: 0.3)
            server.socket(1).push(["serverContent": [
                "inputTranscription": ["text": "Next"], "outputTranscription": ["text": "第二"], "interrupted": interrupted
            ]])
            if !interrupted {
                try await wait(for: { capture.translation == "第一句。第二" })
                server.socket(1).drop()
            }
            try await wait(for: { capture.failureCount == 1 })
            XCTAssertEqual(capture.text, "First. Next")
            XCTAssertEqual(capture.translation, "第一句。第二")
            XCTAssertEqual(capture.lineCount, 2)
            XCTAssertEqual(capture.finalizedCount, 0, "A drop must not impersonate a clean close")
            await speech.cancel()
        }
    }

    func testDirectTranslationDrainsTheLateTailExactlyOnceAfterContinuousSpeech() async throws {
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, settings: translate4())
        try await speech.start()
        try await feed(speech, seconds: 1, voice: true, from: 0)
        server.socket(1).push(["serverContent": [
            "inputTranscription": ["text": "First.Next."], "outputTranscription": ["text": "第一句。"]
        ]])
        try await wait(for: { capture.text == "First.Next." && capture.translation == "第一句。" })
        XCTAssertEqual(capture.lineCount, 1)
        XCTAssertEqual(capture.finalizedCount, 0)
        let finishing = Task { try await speech.finish() }
        try await wait(for: { server.socket(1).count("audioStreamEnd") == 1 })
        server.socket(1).push(["serverContent": ["outputTranscription": ["text": "第二句。"], "generationComplete": true]])
        let confirmed = try await finishing.value
        XCTAssertTrue(confirmed)
        XCTAssertEqual(capture.text, "First. Next.")
        XCTAssertEqual(capture.translation, "第一句。第二句。")
        XCTAssertEqual(capture.lineCount, 2)
        XCTAssertEqual(capture.finalizedCount, 2)
        XCTAssertEqual(capture.failureCount, 0)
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
        XCTAssertEqual(capture.lineCount, 2); XCTAssertEqual(capture.finalizedText, ["Sentence 2."])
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
