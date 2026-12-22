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
        /// Activities (1-based per connection) the service hears as noise: it answers their end without any text.
        var noiseTurns: Set<Int> = []
        /// Activities whose first end the service misses, as the real one does now and then.
        var missedEnds: Set<Int> = []
        var responseDelay: Duration = .zero
        var firstAudioSendDelay: Duration = .zero
        /// Connections that receive a GoAway with this timeLeft once their first audio frame arrives.
        var goAwayAfterAudio: [Int: String] = [:]
        /// The service refuses the connection with this HTTP status: nothing can be sent on it.
        var refusal: Int?
        /// Connections that go silent after setup: the socket stays open and no ping is ever answered.
        var unansweredPings: Set<Int> = []
        /// What a ping takes to and fro on a slow network.
        var pingDelay: Duration = .zero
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
            socket.pingDelay = options.pingDelay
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
        if let audio = input["audio"] as? [String: Any] {
            if let timeLeft = options.goAwayAfterAudio[socket.index], socket.markGoAwaySent() { socket.push(["goAway": ["timeLeft": timeLeft]]) }
            socket.hear(voice: (audio["data"] as? String).flatMap { Data(base64Encoded: $0) }?.contains { $0 != 0 } == true)
        }
        // As the real service has it: an activity that starts before the one before was answered is ignored, with all
        // the sound that follows until one is accepted, and so is an end with nothing open.
        if input["activityStart"] != nil { socket.startActivity() }
        if input["activityEnd"] != nil, let turn = socket.endActivity(missing: options.missedEnds) {
            guard !options.silentConnections.contains(socket.index) else { return }
            let noise = options.noiseTurns.contains(turn)
            let respond = {
                if !noise {
                    socket.push(["serverContent": ["interimInputTranscription": ["text": "turn \(turn)"]]])
                    socket.push(["serverContent": ["inputTranscription": ["text": "turn \(turn) on \(socket.index)"]]])
                    socket.push(["serverContent": ["generationComplete": true]])
                }
                socket.answered()
                socket.push(["serverContent": [String: String](), "voiceActivity": ["type": "ACTIVITY_END"]])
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
    private var goAwaySent = false, audioStarted = false
    private enum Activity { case none, open, ended }
    private var activity = Activity.none, turns = 0, missed: Set<Int> = []
    private var unheard = 0
    /// Frames with a voice in them that fell outside every activity the service had accepted.
    var unheardVoice: Int { lock.withLock { unheard } }
    private var sent: [[String: Any]] = []
    var refusal: Int?
    var answersPings = true
    var pingDelay = Duration.zero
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
        if pingDelay > .zero { try await Task.sleep(for: pingDelay) }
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
    func startActivity() { lock.withLock { if activity == .none { activity = .open; turns += 1 } } }
    func hear(voice: Bool) { lock.withLock { if voice, activity != .open { unheard += 1 } } }
    func endActivity(missing: Set<Int>) -> Int? {
        lock.withLock { () -> Int? in
            guard activity == .open else { return nil }
            if missing.contains(turns), missed.insert(turns).inserted { return nil }
            activity = .ended
            return turns
        }
    }
    func answered() { lock.withLock { activity = .none } }
    func markGoAwaySent() -> Bool {
        lock.withLock { () -> Bool in
            if goAwaySent { return false }
            goAwaySent = true; return true
        }
    }
    func count(_ key: String) -> Int {
        lock.withLock { sent.filter { ($0["realtimeInput"] as? [String: Any])?[key] != nil }.count }
    }
    var voicedCount: Int {
        lock.withLock {
            sent.filter {
                let audio = ($0["realtimeInput"] as? [String: Any])?["audio"] as? [String: Any]
                return (audio?["data"] as? String).flatMap { Data(base64Encoded: $0) }?.contains { $0 != 0 } == true
            }.count
        }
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
    var ends: [Double] { lock.withLock { lines.values.map(\.end).sorted() } }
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
                         directFlush: Duration = .milliseconds(200), directLimit: Duration = .seconds(2),
                         lastAnswerLimit: Duration = .seconds(1), paceOfService: Double = 1_000) -> CloudSpeechSession {
        var tuning = CloudSpeechTuning()
        tuning.idleLimit = idleLimit; tuning.pausedLoss = pausedLoss; tuning.resumeLimit = resumeLimit
        tuning.answerLimit = .milliseconds(300); tuning.lastAnswerLimit = lastAnswerLimit; tuning.askAgainAfter = .milliseconds(120)
        tuning.directReportLag = .milliseconds(100); tuning.directLimit = directLimit
        tuning.directSettle = .milliseconds(200); tuning.directSegmentGap = .milliseconds(50)
        tuning.directFlush = directFlush
        // The tests give a session its sound as fast as it takes it.
        tuning.paceOfService = paceOfService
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

    func testNoiseAfterTheLastSentenceIsNeitherWaitedForNorAnError() async throws {
        // A sentence, then only noise, and Stop: the words are all there, so nothing is waited for or complained about.
        let server = FakeSpeechServer(.init(noiseTurns: [2, 3], responseDelay: .milliseconds(80))), capture = Capture()
        let speech = session(server, capture: capture)
        try await speech.start()
        var at = try await feed(speech, seconds: 1, voice: true, from: 0)
        at = try await feed(speech, seconds: 0.7, voice: false, from: at)
        for _ in 0..<2 {
            try await Task.sleep(for: .milliseconds(150))
            at = try await feed(speech, seconds: 0.2, voice: true, from: at)
            at = try await feed(speech, seconds: 0.7, voice: false, from: at)
        }
        try await Task.sleep(for: .milliseconds(150))
        try await feed(speech, seconds: 0.1, voice: true, from: at)
        let began = ContinuousClock.now
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        let warning = await speech.warning
        XCTAssertNil(warning)
        XCTAssertLessThan(began.duration(to: .now), .milliseconds(700))
        XCTAssertEqual(capture.finalizedText, ["turn 1 on 1", "turn 4 on 1"])
        XCTAssertEqual(capture.failureCount, 0)
        XCTAssertEqual(server.socket(1).unheardVoice, 0)
    }

    func testASentenceSaidWhileTheOneBeforeIsAnsweredIsHeardWhole() async throws {
        let server = FakeSpeechServer(.init(missedEnds: [2], responseDelay: .milliseconds(150))), capture = Capture()
        let speech = session(server, capture: capture)
        try await speech.start()
        var at = 0.0
        for _ in 0..<4 {
            // Speech goes on in the very moment the service is still at work on the end of the last sentence.
            at = try await feed(speech, seconds: 0.8, voice: true, from: at)
            at = try await feed(speech, seconds: 0.6, voice: false, from: at)
            at = try await feed(speech, seconds: 0.2, voice: true, from: at)
            for _ in 0..<5 {
                try await Task.sleep(for: .milliseconds(80))
                at = try await feed(speech, seconds: 0.1, voice: false, from: at)
            }
        }
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(server.socket(1).unheardVoice, 0, "Whatever is said must reach the service inside an activity")
        XCTAssertEqual(server.socket(1).voicedCount, 40)
        XCTAssertEqual(capture.text, "turn 1 on 1 turn 2 on 1 turn 3 on 1 turn 4 on 1 turn 5 on 1")
        XCTAssertGreaterThan(server.socket(1).count("activityEnd"), 5, "The end that was missed is said again")
    }

    func testWordsWithoutTheirFinalTextAreKeptAndSilenceFromTheServiceIsALostConnection() async throws {
        for shown in [true, false] {
            let server = FakeSpeechServer(.init(silentConnections: [1])), capture = Capture()
            let speech = session(server, capture: capture, recovery: .callerManaged, lastAnswerLimit: .milliseconds(300))
            try await speech.start()
            try await feed(speech, seconds: 1, voice: true, from: 0)
            if shown {
                server.socket(1).push(["serverContent": ["interimInputTranscription": ["text": "Good morning"]]])
                try await wait(for: { capture.lineCount == 1 })
            }
            do {
                let confirmed = try await speech.finish()
                XCTAssertTrue(shown); XCTAssertFalse(confirmed)
                let warning = await speech.warning
                XCTAssertNil(warning, "The words are there")
                XCTAssertEqual(capture.text, "Good morning")
            } catch let error as AppError {
                XCTAssertFalse(shown)
                XCTAssertEqual(error.message.key, "The cloud speech connection was lost. The received text was retained.",
                               "The caller hears the end again from its recording")
            }
        }
    }

    /// The service ignores what is said before it has answered the last end, so nothing is sent until then. When no
    /// answer comes at all, the connection is lost, and what waited goes out on the next one.
    func testAServiceThatStopsAnsweringIsLeftWithoutLosingWhatWaited() async throws {
        let server = FakeSpeechServer(.init(silentConnections: [1])), capture = Capture()
        let speech = session(server, capture: capture)
        try await speech.start()
        var at = try await feed(speech, seconds: 0.8, voice: true, from: 0)
        at = try await feed(speech, seconds: 0.6, voice: false, from: at)
        for _ in 0..<12 {
            at = try await feed(speech, seconds: 0.1, voice: true, from: at)
            try await Task.sleep(for: .milliseconds(50))
        }
        try await wait(for: { server.connectionCount == 2 && server.socket(2).voicedCount == 12 })
        XCTAssertEqual(server.socket(1).count("activityStart"), 1)
        XCTAssertEqual(server.socket(1).voicedCount, 8)
        let confirmed = try await speech.finish()
        XCTAssertFalse(confirmed, "The first sentence never got its text")
        XCTAssertEqual(capture.text, "turn 1 on 2")
        XCTAssertEqual(capture.failureCount, 0)
        let gaps = await speech.gaps
        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(try XCTUnwrap(gaps.first).start, 0, accuracy: 0.001)
        XCTAssertLessThan(try XCTUnwrap(gaps.first).end, 1.5, "What went out on the next connection is no gap")

        // The same at the end: what waits is not sent where nobody listens. The caller hears it from its recording.
        let silent = FakeSpeechServer(.init(silentConnections: [1])), lines = Capture()
        let ending = session(silent, capture: lines, recovery: .callerManaged, lastAnswerLimit: .milliseconds(200))
        try await ending.start()
        try await feed(ending, seconds: 0.8, voice: true, from: 0)
        try await feed(ending, seconds: 0.6, voice: false, from: 0.8)
        try await feed(ending, seconds: 0.3, voice: true, from: 1.4)
        do { _ = try await ending.finish(); XCTFail("The last words are not there") }
        catch let error as AppError { XCTAssertEqual(error.message.key, "The cloud speech connection was lost. The received text was retained.") }
        XCTAssertEqual(silent.socket(1).count("activityStart"), 1)
    }

    func testAnAnswerIsAskedForAgainAfterAPauseAndSoundThatWaitsIsNotLeftToAnOldConnection() async throws {
        // The service missed the end of the last sentence, and then the recording was paused for longer than an answer may take.
        let server = FakeSpeechServer(.init(missedEnds: [1])), capture = Capture()
        let speech = session(server, capture: capture)
        try await speech.start()
        try await feed(speech, seconds: 0.8, voice: true, from: 0)
        try await feed(speech, seconds: 0.6, voice: false, from: 0.8)
        try await Task.sleep(for: .milliseconds(500))
        try await feed(speech, seconds: 0.5, voice: true, from: 1.4)
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(server.connectionCount, 1)
        XCTAssertEqual(server.socket(1).unheardVoice, 0)
        XCTAssertEqual(capture.text, "turn 1 on 1 turn 2 on 1")

        // A new connection is ready while sound waits on one that never answers: the caller hears of the outage.
        let silent = FakeSpeechServer(.init(silentConnections: [1])), lines = Capture()
        let managed = session(silent, capture: lines, renewAfter: .milliseconds(50), renewBy: .seconds(5), recovery: .callerManaged)
        try await managed.start()
        try await feed(managed, seconds: 0.5, voice: true, from: 0)
        try await feed(managed, seconds: 0.6, voice: false, from: 0.5)
        try await feed(managed, seconds: 0.2, voice: true, from: 1.1)
        try await wait(for: { silent.connectionCount == 2 })
        var at = 1.3
        do {
            for _ in 0..<20 {
                at = try await feed(managed, seconds: 0.1, voice: false, from: at)
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTFail("Nobody hears the words that wait")
        } catch let error as AppError { XCTAssertEqual(error.message.key, "The cloud speech connection was lost. The received text was retained.") }
        XCTAssertEqual(lines.failureCount, 1)
        await managed.cancel()
    }

    /// What was kept through an outage goes to the service all at once, and its end is answered when it has worked through it.
    func testSoundThatCameAllAtOnceIsWaitedFor() async throws {
        // Two seconds of sound that take the service half a second, longer than an answer may take otherwise.
        let server = FakeSpeechServer(.init(responseDelay: .milliseconds(500))), capture = Capture()
        let speech = session(server, capture: capture, paceOfService: 4)
        try await speech.start()
        var at = try await feed(speech, seconds: 2, voice: true, from: 0)
        at = try await feed(speech, seconds: 0.6, voice: false, from: at)
        for _ in 0..<8 {
            at = try await feed(speech, seconds: 0.1, voice: true, from: at)
            try await Task.sleep(for: .milliseconds(80))
        }
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(server.connectionCount, 1)
        XCTAssertEqual(server.socket(1).unheardVoice, 0)
        XCTAssertEqual(capture.text, "turn 1 on 1 turn 2 on 1")

        // Stopped right after it.
        let last = FakeSpeechServer(.init(responseDelay: .milliseconds(500))), words = Capture()
        let ending = session(last, capture: words, lastAnswerLimit: .milliseconds(250), paceOfService: 4)
        try await ending.start()
        try await feed(ending, seconds: 2, voice: true, from: 0)
        let ended = try await ending.finish()
        XCTAssertTrue(ended)
        XCTAssertEqual(words.text, "turn 1 on 1")

        // A live translation reports on the pauses of what it was given long before its last sentence.
        let live = FakeSpeechServer(), lines = Capture()
        let translating = session(live, capture: lines, settings: translate4(), directFlush: .seconds(4), directLimit: .seconds(5), paceOfService: 4)
        try await translating.start()
        try await feed(translating, seconds: 4, voice: true, from: 0)
        let socket = live.socket(1), finishing = Task { try await translating.finish() }
        func report(_ source: String?, _ target: String?) {
            socket.push(["serverContent": ["inputTranscription": source.map { ["text": $0] } ?? [:]]])
            socket.push(["serverContent": ["outputTranscription": target.map { ["text": $0] } ?? [:]]])
        }
        try await Task.sleep(for: .milliseconds(100))
        report("Good morning.", "早安。")
        for _ in 0..<3 { try await Task.sleep(for: .milliseconds(150)); report(nil, nil) }
        XCTAssertEqual(lines.finalizedCount, 0, "It is still at work on what it was given")
        report("Welcome.", "欢迎。")
        for _ in 0..<5 { try await Task.sleep(for: .milliseconds(150)); report(nil, nil) }
        let whole = try await finishing.value
        XCTAssertTrue(whole)
        XCTAssertEqual(lines.text.replacingOccurrences(of: " ", with: ""), "Goodmorning.Welcome.")
        XCTAssertEqual(lines.translation, "早安。欢迎。")
    }

    /// The answer takes as long as the network does, and only then the service's own time. Interim words of a connection
    /// that answers nothing any more are not all of them.
    func testTheLastWordsAreWaitedForOnASlowNetwork() async throws {
        let server = FakeSpeechServer(.init(responseDelay: .milliseconds(450), pingDelay: .milliseconds(250))), capture = Capture()
        let speech = session(server, capture: capture, recovery: .callerManaged, lastAnswerLimit: .milliseconds(300))
        try await speech.start()
        try await feed(speech, seconds: 1, voice: true, from: 0)
        let confirmed = try await speech.finish()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(capture.text, "turn 1 on 1")

        let dead = FakeSpeechServer(.init(silentConnections: [1], unansweredPings: [1])), lines = Capture()
        let cut = session(dead, capture: lines, recovery: .callerManaged, lastAnswerLimit: .milliseconds(300))
        try await cut.start()
        try await feed(cut, seconds: 1, voice: true, from: 0)
        dead.socket(1).push(["serverContent": ["interimInputTranscription": ["text": "Good"]]])
        try await wait(for: { lines.lineCount == 1 })
        do { _ = try await cut.finish(); XCTFail("More words may have been said") }
        catch let error as AppError { XCTAssertEqual(error.message.key, "The cloud speech connection was lost. The received text was retained.") }
    }

    /// What was heard while the answer to the sentence before was on its way is not answered with it.
    func testAWordHeardBeforeAnAnswerIsMissedWhenItGetsNone() async throws {
        let server = FakeSpeechServer(.init(silentConnections: [1])), capture = Capture()
        let speech = session(server, capture: capture, lastAnswerLimit: .milliseconds(200))
        try await speech.start()
        try await feed(speech, seconds: 1, voice: true, from: 0)
        try await feed(speech, seconds: 0.6, voice: false, from: 1)
        try await feed(speech, seconds: 0.2, voice: true, from: 1.6)
        server.socket(1).push(["serverContent": ["inputTranscription": ["text": "Good morning."]]])
        server.socket(1).answered()
        server.socket(1).push(["serverContent": ["generationComplete": true]])
        try await wait(for: { capture.finalizedCount == 1 })
        XCTAssertEqual(try XCTUnwrap(capture.ends.first), 1.6, accuracy: 0.001)
        let confirmed = try await speech.finish()
        XCTAssertFalse(confirmed)
        let gaps = await speech.gaps
        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(try XCTUnwrap(gaps.first).start, 1.6, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(gaps.first).end, 1.8, accuracy: 0.001)
    }

    func testInterimTextDoesNotRepeatTheSentenceBefore() {
        var state = CloudSpeechState(provider: .gemini, direct: false)
        func interim(_ text: String) -> String? { state.receive(["serverContent": ["interimInputTranscription": ["text": text]]]).last?.segment.text }
        func answer(_ text: String) -> [CloudSpeechUpdate] { state.receive(["serverContent": ["inputTranscription": ["text": text]]]) }
        func final(_ text: String) -> [CloudSpeechUpdate] { state.endActivity(); return answer(text) }
        // As the service sent them: the new sentence's first texts begin with the end of the last one.
        XCTAssertEqual(interim("然后流进河里。"), "然后流进河里。")
        XCTAssertEqual(final("然后流进河里。").count, 1)
        state.startActivity()
        XCTAssertNil(interim(" 河里。"))
        XCTAssertEqual(interim(" 河里。有一部分"), "有一部分")
        XCTAssertEqual(final("有一部分渗到地下。").first?.segment.text, "有一部分渗到地下。")
        // The same answer once more is no second sentence, nor when it comes after the next one has begun.
        XCTAssertTrue(answer("有一部分渗到地下。").isEmpty)
        state.startActivity()
        XCTAssertTrue(answer("有一部分渗到地下。").isEmpty)
        XCTAssertEqual(interim(" 渗到地下。人们用它"), "人们用它")
        XCTAssertEqual(final("Some of it goes under the ground.").count, 1)
        state.startActivity()
        XCTAssertNil(interim(" under the ground."))
        XCTAssertEqual(interim(" under the ground. People use"), "People use")
        // Whole words only, and no single character by chance.
        XCTAssertEqual(CloudSpeechState.withoutRepeat(of: "Into the river.", in: "Rain falls"), "Rain falls")
        XCTAssertEqual(CloudSpeechState.withoutRepeat(of: "流进河里。", in: "里面有鱼"), "里面有鱼")
        // A short sentence with only noise after it stays one line; said twice, it is there twice.
        XCTAssertEqual(final("谢谢。").count, 1)
        state.startActivity()
        XCTAssertNil(interim("谢谢。"))
        XCTAssertFalse(state.showsInterim)
        XCTAssertEqual(final("谢谢。").first?.segment.text, "谢谢。")
    }

    func testLongSilenceDoesNotShortenSpeechAndStopWaitsForTheDelayedTail() async throws {
        let server = FakeSpeechServer(.init(responseDelay: .milliseconds(200))), capture = Capture()
        let speech = session(server, capture: capture)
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

    /// Live translation reports about once a second on both tracks, without words when there are none.
    func testATranslationIsDoneOnceTheServiceReportsNothingMoreOnBothTracks() async throws {
        func report(_ source: String? = nil, _ target: String? = nil) -> [[String: Any]] {
            [["serverContent": ["inputTranscription": source.map { ["languageCode": "en", "text": $0] } ?? ["languageCode": "en"]]],
             ["serverContent": ["outputTranscription": target.map { ["languageCode": "zh-Hans", "text": $0] } ?? ["languageCode": "zh-Hans"]]]]
        }
        // The last words come after the stop, and a report from before them says nothing yet.
        let server = FakeSpeechServer(), capture = Capture()
        let speech = session(server, capture: capture, settings: translate4(), directFlush: .seconds(4), directLimit: .seconds(5))
        try await speech.start()
        let socket = server.socket(1)
        try await feed(speech, seconds: 1, voice: true, from: 0)
        report("Good", "早").forEach(socket.push)
        try await wait(for: { capture.translation == "早" })
        try await feed(speech, seconds: 1, voice: true, from: 1)
        let began = ContinuousClock.now
        let finishing = Task { try await speech.finish() }
        // A slow network can hold up a report from before the last words until after they are due.
        try await Task.sleep(for: .milliseconds(200))
        report().forEach(socket.push)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(capture.finalizedCount, 0, "The first reports after the stop are about what was said before it")
        report(" morning,", "安，").forEach(socket.push)
        try await Task.sleep(for: .milliseconds(150))
        report(" everyone.", nil).forEach(socket.push)
        try await Task.sleep(for: .milliseconds(150))
        report(nil, "大家。").forEach(socket.push)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(capture.finalizedCount, 0, "Not before both tracks have nothing more")
        report().forEach(socket.push)
        let confirmed = try await finishing.value
        XCTAssertTrue(confirmed)
        XCTAssertLessThan(began.duration(to: .now), .seconds(2))
        XCTAssertEqual(capture.text, "Good morning, everyone.")
        XCTAssertEqual(capture.translation, "早安，大家。")
        XCTAssertEqual(capture.finalizedCount, 1)

        // Nothing but noise: its blank reports are enough.
        let quiet = FakeSpeechServer(), nothing = Capture()
        let empty = session(quiet, capture: nothing, settings: translate4(), directFlush: .seconds(4), directLimit: .seconds(5))
        try await empty.start()
        try await feed(empty, seconds: 1, voice: true, from: 0)
        let ending = Task { try await empty.finish() }
        try await Task.sleep(for: .milliseconds(300))
        let asked = ContinuousClock.now
        for _ in 0..<3 { quiet.socket(1).push(["serverContent": [String: String]()]) }
        _ = try await ending.value
        XCTAssertLessThan(asked.duration(to: .now), .seconds(1))
        let warning = await empty.warning
        XCTAssertNil(warning)
        XCTAssertEqual(nothing.lineCount, 0)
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
        tuning.pingInterval = .milliseconds(50); tuning.pongTimeout = .milliseconds(100)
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
        try await Task.sleep(for: .milliseconds(400))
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
        // Every frame went to one connection, and each was given silence to finish on.
        XCTAssertEqual((1...3).map { server.socket($0).voicedCount }, [5, 5, 5])
        XCTAssertGreaterThan((1...3).map { server.socket($0).count("audio") }.reduce(0, +), frames + 3)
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
        XCTAssertEqual(server.socket(6).voicedCount, 10)
        let cleanGaps = await speech.gaps
        XCTAssertTrue(cleanGaps.isEmpty, "No speech was lost during this reconnect")
        server.socket(6).push(["error": ["code": 503, "status": "UNAVAILABLE"]])
        try await Task.sleep(for: .milliseconds(50))
        try await feed(speech, seconds: 1, voice: true, from: 4)
        try await wait(for: { server.connectionCount == 7 && server.socket(7).voicedCount == 10 })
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
