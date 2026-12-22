import Foundation

/// The socket surface the session depends on. Production uses URLSession WebSockets; tests
/// script connections so renewal, draining and failure handling run without paid services.
protocol CloudSpeechSocket: AnyObject, Sendable {
    func resume()
    func send(_ text: String) async throws
    /// The next message, or nil for a frame type the session ignores.
    func receive() async throws -> Data?
    func ping() async throws
    func cancel()
    var httpStatus: Int? { get }
    /// What the service said when it closed the connection, if anything.
    var closeReason: String? { get }
    var closeCode: Int? { get }
    /// Why the connection failed on this side, such as no network.
    var failure: Error? { get }
}

extension CloudSpeechSocket {
    var closeCode: Int? { nil }
}

typealias CloudSpeechSocketFactory = @Sendable (URLRequest) -> any CloudSpeechSocket

final class URLSessionSpeechSocket: CloudSpeechSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    init(_ task: URLSessionWebSocketTask) { self.task = task }
    func resume() { task.resume() }
    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func receive() async throws -> Data? {
        switch try await task.receive() {
        case .data(let value): return value
        case .string(let value): return Data(value.utf8)
        @unknown default: return nil
        }
    }
    func ping() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            task.sendPing { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
    func cancel() { task.cancel(with: .normalClosure, reason: nil) }
    var closeCode: Int? { task.closeCode.rawValue }
    var httpStatus: Int? { (task.response as? HTTPURLResponse)?.statusCode }
    var closeReason: String? { task.closeReason.flatMap { String(data: $0, encoding: .utf8) } }
    var failure: Error? { task.error }
}

/// Timings that tests shorten. The defaults are the validated production values.
struct CloudSpeechTuning: Sendable {
    /// How long the answer to the end of a Gemini activity may take, beyond the time a message takes to and fro, before
    /// its connection counts as lost, and at the end of a recording. It comes within half a second, for noise as for words.
    var answerLimit: Duration = .seconds(5)
    var lastAnswerLimit: Duration = .seconds(3)
    /// When an activity's end that got no answer is said once more, beyond that time too.
    var askAgainAfter: Duration = .milliseconds(500)
    /// How many seconds of sound Gemini works through in one. What was kept through an outage or a pause goes to it all at
    /// once, and an end that follows is answered only when it has come to it.
    var paceOfService = 2.0
    /// Gemini's live translation works through what it hears a second at a time, a little behind. So long after the last
    /// sound, and the time a message takes to and fro, a report without words says that there are none left.
    var directReportLag: Duration = .milliseconds(1400)
    /// How soon each tenth of a second of silence follows the one before at the end of a live translation. The service
    /// keeps up with sound that comes faster than it is spoken, so it is done sooner.
    var silencePace: Duration = .milliseconds(25)
    /// For a service that sends no such reports: how long a finished translation is waited for after its last text, and
    /// how long at least.
    var directSettle: Duration = .seconds(2)
    var directFlush: Duration = .seconds(5)
    /// How long words without any translation are waited for.
    var directLimit: Duration = .seconds(8)
    /// Quiet time after which a direct translation line is finished and the next sentence starts a new one.
    var directSegmentGap: Duration = .seconds(2)
    /// How often a connection is pinged, and how long its answer may take before it counts as lost. What went to a
    /// connection that died quietly is not sent again, so a session that keeps recording has to find out soon.
    var pingInterval: Duration = .seconds(3)
    var pongTimeout: Duration = .seconds(4)
    /// The Live API closes a session that has been sent nothing for 120 seconds, without notice, and pings
    /// do not count. A recording paused for this long gives up its connection first and opens a new one
    /// when sound returns.
    var idleLimit: Duration = .seconds(90)
    /// For a caller that manages its own outages: a connection lost after this long without audio belongs to a
    /// paused recording. Nothing was on its way, so it is no outage.
    var pausedLoss: Duration = .seconds(30)
    /// How long such a recording, once sound returns, keeps trying to connect before the caller hears of it. The
    /// capture stream holds its audio meanwhile.
    var resumeLimit: Duration = .seconds(40)
    /// Only audio never handed to a transport can be sent after reconnect.
    var unsentSampleLimit = 64 * 16_000
    var initialBackoff: Duration = .milliseconds(250)

    /// The timings a recording runs with. A caller that manages its own outages hears the unanswered stretch again
    /// from its recording: it loses nothing by waiting, and a slow answer over a mobile network is no outage.
    static func production(for recovery: CloudSpeechSession.RecoveryPolicy) -> Self {
        var tuning = Self()
        if recovery == .callerManaged { tuning.pingInterval = .seconds(15); tuning.pongTimeout = .seconds(10) }
        return tuning
    }
}

/// One recording across socket lifetimes. Each frame goes to exactly one connection;
/// retiring connections only drain. No automatic replay of paid inference requests.
public actor CloudSpeechSession {
    public enum RecoveryPolicy: Sendable {
        /// Surface the first drop to a caller that manages its own offline recording. A pause is no drop: the
        /// session gives up its connection and opens another one by itself, whatever the policy.
        case callerManaged
        /// Keep consuming capture during an outage, up to a bounded unsent window.
        case keepRecording

        public static var platformDefault: Self {
            #if os(iOS)
            .callerManaged
            #else
            .keepRecording
            #endif
        }
    }

    private final class Connection {
        let id = UUID(), socket: any CloudSpeechSocket
        let created = ContinuousClock.now
        /// When the service last received audio or a turn signal, or finished the setup.
        var lastInput = ContinuousClock.now
        var state: CloudSpeechState
        var pendingSpeech: Double?, lastSpeechEnd: Double?
        var waitingForCommit: SuspendingClock.Instant?
        var delivering = 0
        var sending = false, activityOpen = false
        /// Sound that waits for the answer to the last activity before the next one can start.
        var held: [AudioChunk] = []
        /// When the end of the last activity was said last.
        var asked = ContinuousClock.now
        /// About what a message takes to and fro: how long the setup took, then the latest ping.
        var trip = Duration.zero
        /// When the service will have worked through the sound it was given.
        private var caughtUp = ContinuousClock.now
        private let paceOfService: Double
        /// How long that takes from now.
        var behind: Duration { max(.zero, ContinuousClock.now.duration(to: caughtUp)) }
        func gave(_ seconds: Double) { caughtUp = max(caughtUp, .now).advanced(by: .seconds(seconds / paceOfService)) }
        /// Set when the socket ended or the service rejected it. Fatal only for the live connection.
        var lost: AppError?
        var reader: Task<Void, Never>?, ping: Task<Void, Never>?
        var transcriptionAcknowledged: Bool { state.windowDuration == 0 && state.pending == 0 && state.commits.isEmpty }
        init(socket: any CloudSpeechSocket, settings: AppSettings, tuning: CloudSpeechTuning) {
            self.socket = socket
            paceOfService = tuning.paceOfService
            state = CloudSpeechState(provider: settings.speechProvider, direct: settings.usesDirectSpeechTranslation,
                                     model: settings.liveSpeechModel)
            state.directSegmentGap = tuning.directSegmentGap
        }
        func close() { reader?.cancel(); ping?.cancel(); socket.cancel() }
    }

    public static let missingTranslation = AppError("The translation service did not confirm the final output. Review the last sentence.")
    private static let renewalFailure = AppError("The cloud speech session could not be renewed before expiry. The received text was retained.")
    private static let connectionLost = AppError("The cloud speech connection was lost. The received text was retained.")
    /// Retry transport failures only. A rejected request or failed transcript
    /// write must still reach the recorder.
    private static let transient: Set<String> = [
        connectionLost.message.key, "This Mac went offline. The received text was retained.",
        "Could not connect to the cloud speech service. Check the network and try again.",
        "This Mac is not connected to the internet. Check the network and try again.",
        "The cloud speech connection did not become ready."]

    private let settings: AppSettings, key: String
    private let session: URLSession?
    private let makeSocket: CloudSpeechSocketFactory
    private let tuning: CloudSpeechTuning
    private let onUpdate: @Sendable (CloudSpeechUpdate) async throws -> Void
    private let onFailure: @Sendable (AppError) -> Void
    private let onRecovery: @Sendable (Bool) -> Void
    nonisolated let renewAfter: Duration, renewBy: Duration, drainTimeout: Duration
    private var connections: [UUID: Connection] = [:]
    #if DEBUG
    private var serverTrace: GeminiServerTrace?
    #endif
    private var active: UUID?, candidate: UUID?
    private enum DrainResult { case confirmed, received, incomplete }
    private var retiring: [UUID: Task<DrainResult, Error>] = [:]
    private var renewTimer: Task<Void, Never>?, replacement: Task<Void, Never>?, idleWatch: Task<Void, Never>?
    /// A pause or a broken transport releases the socket, not the capture stream.
    private var parked = false
    private let recoveryPolicy: RecoveryPolicy
    private var recovery: Task<Void, Never>?
    private var unsent: [AudioChunk] = []
    private var sampleCount = 0
    private var offline = false
    private var backoff = Duration.zero
    public private(set) var offlineAtStop = false
    public private(set) var gaps: [TranscriptGap] = []
    private var replacing: UUID?
    private var renewalDeadline: ContinuousClock.Instant?
    private var failure: AppError?
    private var stopping = false, cancelled = false, allConfirmed = true
    public private(set) var renewalCount = 0
    /// How many times a connection was opened again after a pause or a drop.
    public private(set) var resumeCount = 0
    /// A gap in the live or a retiring connection that needs review.
    public private(set) var warning: AppError?

    public init(settings: AppSettings, key: String,
                renewAfter: Duration? = nil, renewBy: Duration? = nil, drainTimeout: Duration = .seconds(20),
                recovery: RecoveryPolicy = .platformDefault,
                onUpdate: @escaping @Sendable (CloudSpeechUpdate) async throws -> Void,
                onFailure: @escaping @Sendable (AppError) -> Void = { _ in },
                onRecovery: @escaping @Sendable (Bool) -> Void = { _ in }) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30; config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        self.init(settings: settings, key: key, renewAfter: renewAfter, renewBy: renewBy, drainTimeout: drainTimeout,
                  tuning: .production(for: recovery), session: session,
                  makeSocket: { URLSessionSpeechSocket(session.webSocketTask(with: $0)) },
                  recovery: recovery, onUpdate: onUpdate, onFailure: onFailure, onRecovery: onRecovery)
    }

    init(settings: AppSettings, key: String, renewAfter: Duration?, renewBy: Duration?, drainTimeout: Duration,
         tuning: CloudSpeechTuning, session: URLSession?, makeSocket: @escaping CloudSpeechSocketFactory,
         recovery: RecoveryPolicy = .platformDefault,
         onUpdate: @escaping @Sendable (CloudSpeechUpdate) async throws -> Void,
         onFailure: @escaping @Sendable (AppError) -> Void,
         onRecovery: @escaping @Sendable (Bool) -> Void = { _ in }) {
        self.recoveryPolicy = recovery
        self.onRecovery = onRecovery
        self.settings = settings; self.key = key; self.onUpdate = onUpdate; self.onFailure = onFailure
        let renewal = settings.speechProvider == .gemini ? GeminiSpeechModels.renewal(of: settings.liveSpeechModel)
                                                         : (after: .seconds(3300), by: .seconds(3330))
        self.renewAfter = renewAfter ?? renewal.after
        self.renewBy = renewBy ?? renewal.by
        self.drainTimeout = drainTimeout; self.tuning = tuning
        self.session = session; self.makeSocket = makeSocket
    }
    deinit { session?.invalidateAndCancel() }

    public func start() async throws {
        guard settings.usesCloudLive, !key.isEmpty else { throw AppError("Save an API key for the speech service.") }
        #if DEBUG
        serverTrace = GeminiServerTrace.take(for: settings)
        #endif
        do {
            let id = try await connect()
            try check()
            active = id; scheduleRenewal()
            handleExpiry(id) // A GoAway that arrived during setup.
            watchForIdleness()
        } catch { cancel(); throw error }
    }

    private func connect() async throws -> UUID {
        try check()
        let setup = try settings.cloudSetup()
        var request: URLRequest
        if settings.speechProvider == .gemini {
            request = URLRequest(url: URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!)
            // Google's native SDK uses a header; avoid credentials in CFNetwork diagnostic URLs.
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        } else {
            let endpoint = settings.usesDirectSpeechTranslation ?
                "wss://api.openai.com/v1/realtime/translations?model=gpt-realtime-translate" :
                "wss://api.openai.com/v1/realtime?intent=transcription"
            request = URLRequest(url: URL(string: endpoint)!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let socket = makeSocket(request)
        let connection = Connection(socket: socket, settings: settings, tuning: tuning), id = connection.id
        connections[id] = connection
        if active != nil || parked { candidate = id }
        // Include the setup send in the handshake budget. A black-holed
        // network can otherwise block a send well past the capture buffer.
        let deadline = SuspendingClock.now.advanced(by: .seconds(12))
        let watchdog = Task {
            try await SuspendingClock().sleep(until: deadline)
            if !Task.isCancelled { socket.cancel() }
        }
        defer { watchdog.cancel() }
        socket.resume()
        connection.reader = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    guard let data = try await socket.receive() else { continue }
                    await self?.receive(data, from: id)
                }
            } catch { await self?.disconnected(id) }
        }
        do {
            try await send(setup, to: id)
            let sent = ContinuousClock.now
            while !connection.state.ready {
                try check()
                if let lost = connection.lost { throw lost }
                guard SuspendingClock.now < deadline else { throw AppError("The cloud speech connection did not become ready.") }
                try await Task.sleep(for: .milliseconds(50))
            }
            try check()
            if let lost = connection.lost { throw lost }
            guard connections[id] != nil, !stopping else { throw CancellationError() }
            connection.trip = sent.duration(to: .now)
            connection.lastInput = .now
            let patience = tuning.pongTimeout, interval = tuning.pingInterval
            connection.ping = Task { [weak self] in
                while !Task.isCancelled {
                    guard (try? await Task.sleep(for: interval)) != nil else { return }
                    // A network path that died with the interface still up never fails a send: the
                    // socket just stops answering. Without a limit the session would sit on it until
                    // the system gives up, minutes later, with the recording apparently still running.
                    let asked = ContinuousClock.now
                    guard await Self.answers(socket, within: patience) else {
                        if !Task.isCancelled { socket.cancel(); await self?.disconnected(id) }
                        return
                    }
                    await self?.note(trip: asked.duration(to: .now), of: id)
                }
            }
            return id
        } catch {
            connection.close(); connections.removeValue(forKey: id)
            if candidate == id { candidate = nil }
            throw error
        }
    }

    public func accept(_ chunk: AudioChunk) async throws {
        try check()
        guard !stopping, !chunk.samples.isEmpty else { return }
        // On wake the next input can run before either the timer or the
        // workspace notification. Never send it down an expired connection.
        if let id = active, let current = connections[id], isIdle(current, for: tuning.idleLimit) {
            park(id, alive: true)
        }
        if offlineAtStop { noteUnsent(chunk); return }
        if parked || recovery != nil {
            guard recoveryPolicy == .callerManaged else { enqueue(chunk); return }
            try await resume()
        }
        try await forward(chunk)
    }

    private func forward(_ chunk: AudioChunk) async throws {
        guard let id = active, let connection = connections[id] else { throw Self.connectionLost }
        connection.sending = true
        defer { connection.sending = false }
        // While the recording is paused nobody asks for an answer that is still to come: its time starts again with the sound.
        if let ended = connection.state.activityEnded, connection.state.lastAudio.duration(to: .now) >= tuning.askAgainAfter {
            connection.state.activityEnded = max(ended, .now)
        }
        connection.state.accept(chunk)
        if connection.state.quiet == 0, connection.state.hasVoice {
            if connection.pendingSpeech == nil { connection.pendingSpeech = chunk.start }
            connection.lastSpeechEnd = chunk.start + chunk.duration
        }
        do {
            if settings.speechProvider == .gemini && !settings.usesDirectSpeechTranslation && !connection.activityOpen {
                connection.held.append(chunk)
                if let ended = connection.state.activityEnded {
                    // Asked again and again without an answer, the service is as good as gone.
                    guard ended.duration(to: .now) < tuning.answerLimit + connection.trip else { throw Self.connectionLost }
                    try await askAgain(connection)
                    return
                }
                try await startActivity(connection)
                if connection.state.activityShouldEnd { try await endActivity(id) }
                return
            }
            var samples = chunk.samples
            if settings.speechProvider == .compatible {
                // The capture stream is 16 kHz; OpenAI Realtime requires 24 kHz PCM16.
                samples = (0..<Int((Double(samples.count) * 1.5).rounded())).map { index in
                    let position = Double(index) / 1.5, lower = Int(position)
                    let left = chunk.samples[min(lower, chunk.samples.count - 1)]
                    let right = chunk.samples[min(lower + 1, chunk.samples.count - 1)]
                    return left + (right - left) * Float(position - Double(lower))
                }
            }
            try await sendAudio(Data(WaveEncoder.encode(samples).dropFirst(44)), to: id)
            if settings.speechProvider == .compatible && !settings.usesDirectSpeechTranslation && connection.state.windowShouldCommit {
                try await commit(id)
            } else if settings.speechProvider == .gemini && !settings.usesDirectSpeechTranslation && connection.state.activityShouldEnd {
                try await endActivity(id)
            }
            if id == active, chunk.start - (connection.state.first ?? chunk.start) >= 3 {
                backoff = .zero
            }
        } catch let error as AppError {
            // A send may fail before the reader notices the same outage.
            // Delivery of this frame is uncertain. Never send it twice.
            if id == active {
                guard recoveryPolicy == .keepRecording, Self.transient.contains(error.message.key) else {
                    reject(id, with: error)
                    throw error
                }
                loseTransport(id, error: error)
            }
        }
        try check()
    }

    private func note(trip: Duration, of id: UUID) { connections[id]?.trip = trip }

    /// Whether a ping is answered in time. Decided once, by the pong or by the clock.
    private static func answers(_ socket: any CloudSpeechSocket, within limit: Duration) async -> Bool {
        final class Answer: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Bool, Never>?
            init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
            func give(_ value: Bool) {
                let waiting = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                    defer { continuation = nil }
                    return continuation
                }
                waiting?.resume(returning: value)
            }
        }
        return await withCheckedContinuation { continuation in
            let answer = Answer(continuation)
            Task { answer.give((try? await socket.ping()) != nil) }
            Task { try? await Task.sleep(for: limit); answer.give(false) }
        }
    }

    private func sendAudio(_ pcm: Data, to id: UUID) async throws {
        let event: [String: Any]
        if settings.speechProvider == .gemini {
            event = ["realtimeInput": ["audio": ["data": pcm.base64EncodedString(), "mimeType": "audio/pcm;rate=16000"]]]
            connections[id]?.gave(Double(pcm.count) / 32_000)
        } else {
            event = ["type": settings.usesDirectSpeechTranslation ? "session.input_audio_buffer.append" : "input_audio_buffer.append",
                     "audio": pcm.base64EncodedString()]
        }
        try await send(event, to: id)
    }

    private func commit(_ id: UUID) async throws {
        guard let connection = connections[id], connection.state.windowDuration > 0 else { return }
        let padding = Int(ceil((0.1 - connection.state.windowDuration) * 24000))
        if padding > 0 { try await sendAudio(Data(repeating: 0, count: padding * 2), to: id) }
        connection.state.commit()
        try await send(["type": "input_audio_buffer.commit"], to: id)
        if let error = connection.state.failure { reject(id, with: error); throw error }
    }

    /// The service ignores an activity that starts before the one before it was answered, with all that is said in it.
    /// So each waits for that answer, and what was heard meanwhile goes out with it.
    private func startActivity(_ connection: Connection) async throws {
        connection.activityOpen = true
        connection.state.startActivity()
        try await send(["realtimeInput": ["activityStart": [String: String]()]], to: connection.id)
        while !connection.held.isEmpty {
            let chunk = connection.held.removeFirst()
            try await sendAudio(Data(WaveEncoder.encode(chunk.samples).dropFirst(44)), to: connection.id)
        }
    }

    /// Now and then the service misses an activity's end, when it comes while the service is at work on its sound, and
    /// takes all that follows for one long activity. Told once more, after a little more to hear, it answers.
    private func askAgain(_ connection: Connection) async throws {
        guard connection.asked.duration(to: .now) >= tuning.askAgainAfter + connection.trip else { return }
        connection.asked = .now
        try await sendAudio(Data(repeating: 0, count: 6400), to: connection.id)
        try await send(["realtimeInput": ["activityEnd": [String: String]()]], to: connection.id)
    }

    private func endActivity(_ id: UUID) async throws {
        guard let connection = connections[id], connection.activityOpen else { return }
        connection.activityOpen = false
        // The time for the answer runs from when the service comes to it.
        connection.asked = .now.advanced(by: connection.behind)
        connection.state.endActivity(at: connection.asked)
        try await send(["realtimeInput": ["activityEnd": [String: String]()]], to: id)
    }

    private func send(_ event: [String: Any], to id: UUID) async throws {
        try check()
        guard let connection = connections[id] else { throw Self.connectionLost }
        if let lost = connection.lost { throw lost }
        let data = try JSONSerialization.data(withJSONObject: event)
        do {
            try await connection.socket.send(String(decoding: data, as: UTF8.self))
            connection.lastInput = .now
        }
        catch {
            if Task.isCancelled || cancelled { throw CancellationError() }
            let problem = ended(connection.socket, ready: connection.state.ready)
            // A failed live send may reach the recorder before the
            // receive loop notices the disconnect. Drain sends are
            // handled at the same boundary in drain(_:).
            if id == active && !connection.state.finishing && !Self.transient.contains(problem.message.key) {
                try await publishTail(of: connection)
            }
            throw problem
        }
    }

    /// Why a socket ended: what the service answered when it refused the connection or closed it, such as a
    /// key it does not accept or a model it does not offer; no network; or else a lost connection, which
    /// before the session was ready means one that never came about.
    private func ended(_ socket: any CloudSpeechSocket, ready: Bool) -> AppError {
        switch socket.httpStatus {
        case 429: return AppError("HTTP %@. Rate limit or quota exceeded.", "429")
        case 401: return AppError("HTTP %@. Check the API key and model access.", "401")
        case 403: return AppError("HTTP %@. Check the API key and model access.", "403")
        case let status? where (400..<500).contains(status) && status != 408:
            return AppError("The cloud speech service rejected the request. Check the model, language and credentials.")
        default: break
        }
        if let reason = socket.closeReason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            let problem = ServiceProblem(reason: reason)
            if problem.refusedKey { return AppError("The service did not accept the API key. Check it in Settings.") }
            if problem.unavailableModel {
                return AppError("The service does not offer %@ to this API key. Choose another model in Settings.", settings.liveSpeechModel)
            }
            let lower = reason.lowercased()
            if ["quota", "resource_exhausted", "resource exhausted", "rate limit", "too many requests"].contains(where: lower.contains) {
                return AppError("HTTP %@. Rate limit or quota exceeded.", "429")
            }
            if let code = socket.closeCode, [1001, 1011, 1012, 1013].contains(code),
               !["permission", "invalid argument", "unauthorized", "forbidden"].contains(where: lower.contains) {
                return Self.connectionLost
            }
            return AppError("The cloud speech service closed the connection: %@", reason)
        }
        if let code = socket.closeCode, [1002, 1003, 1007, 1008, 1009].contains(code) {
            return AppError("The cloud speech service rejected the request. Check the model, language and credentials.")
        }
        if let code = (socket.failure as? URLError)?.code, ServiceProblem.offline.contains(code) {
            return ready ? AppError("This Mac went offline. The received text was retained.")
                         : AppError("This Mac is not connected to the internet. Check the network and try again.")
        }
        return ready ? Self.connectionLost : AppError("Could not connect to the cloud speech service. Check the network and try again.")
    }

    /// Transport failure on a retired socket is recoverable. Failure to
    /// save an update is fatal even when a new socket is already active.
    private func deliver(_ updates: [CloudSpeechUpdate]) async throws {
        do {
            for update in updates { try await onUpdate(update) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let problem = error as? AppError ?? AppError(LocalizedText(error: error))
            fail(problem)
            throw problem
        }
    }

    private func receive(_ data: Data, from id: UUID) async {
        guard !cancelled, let connection = connections[id], connection.lost == nil else { return }
        connection.delivering += 1
        defer { connection.delivering -= 1 }
        let now = ContinuousClock.now
        #if DEBUG
        serverTrace?.append(data, from: id, state: connection.state, at: now, excluding: key)
        #endif
        do {
            let updates = try connection.state.receivePacket(data, now: now)
            if connection.state.pending < 4 { connection.waitingForCommit = nil }
            // A provider receipt alone says nothing about the audio covered.
            // Only an actual transcription advances the review boundary.
            if !updates.isEmpty, let pending = connection.pendingSpeech {
                let state = connection.state
                let covered: Double?
                if state.direct {
                    // A missing translation has its own retry state. Do
                    // not label recognized speech itself as a network gap.
                    covered = updates.flatMap { $0.preceding + [$0.segment] }
                        .filter { !$0.text.isEmpty }.map(\.end).max()
                } else {
                    covered = updates.filter(\.finalized).map { $0.segment.end }.max()
                }
                if let covered, covered > pending {
                    connection.pendingSpeech = covered + 0.001 >= (connection.lastSpeechEnd ?? 0) ? nil : covered
                }
            }
            // A final packet can carry both the last usable deltas and an interruption. Deliver
            // its text before stopping capture so the saved interruption includes what arrived.
            if id == active || retiring[id] != nil {
                try await deliver(updates)
            }
            if let error = connection.state.failure {
                if !recoverTransport(connection, from: error) { reject(id, with: error) }
                return
            }
            handleExpiry(id)
        } catch is CancellationError { }
        catch { reject(id, with: error as? AppError ?? AppError("The API returned an invalid response.")) }
    }

    /// A connection that ended or was rejected is fatal only while it carries the live audio.
    /// A retiring connection ends unconfirmed; a replacement that failed is reconnected by the renewal.
    private func reject(_ id: UUID, with error: AppError) {
        guard let connection = connections[id] else { return }
        connection.lost = error
        if id == active { fail(error) }
    }

    private func handleExpiry(_ id: UUID) {
        guard let connection = connections[id], let remaining = connection.state.expiringIn,
              !stopping, retiring[id] == nil, let active else { return }
        connection.state.expiringIn = nil
        if id == active {
            // Switch as soon as a replacement is ready while leaving the drain its budget. A late
            // notice still gets a best-effort switch instead of ending the recording outright.
            let budget = Duration.seconds(remaining) - drainTimeout - .seconds(4)
            requestRenewal(for: id, deadline: .now.advanced(by: max(budget, .zero)))
        } else {
            // A replacement that is already expiring must not go live; the renewal reconnects.
            connection.lost = Self.renewalFailure
        }
    }

    private func disconnected(_ id: UUID) async {
        guard !cancelled, let connection = connections[id], connection.lost == nil else { return }
        let state = connection.state
        if state.closed || (state.finishing && (state.direct ? state.directTailConfirmed : state.generationComplete)) { return }
        let status = connection.socket.httpStatus
        if status != 429, status != 401, status != 403 {
            // The socket can close just after the last OpenAI transcript arrives, before drain polls again.
            if state.finishing, state.provider == .compatible, !state.direct, !connection.sending,
               !state.completed.isEmpty, connection.transcriptionAcknowledged { return }
        }
        // Lost while the recording is paused: the next sound opens another connection.
        if recoveryPolicy == .callerManaged, id == active, status == nil || status == 101,
           isIdle(connection, for: tuning.pausedLoss) {
            park(id, alive: false)
            return
        }
        let problem = ended(connection.socket, ready: state.ready)
        if recoverTransport(connection, from: problem) { return }
        if id == active {
            do { try await publishTail(of: connection) }
            catch { return } // deliver reports a write failure to the session.
        }
        reject(id, with: problem)
    }

    // MARK: Resuming capture

    // A temporary outage may arrive in a server message before the socket closes.
    private func recoverTransport(_ connection: Connection, from error: AppError) -> Bool {
        guard recoveryPolicy == .keepRecording, Self.transient.contains(error.message.key) else { return false }
        if connection.id == active, !stopping { loseTransport(connection.id, error: error) }
        else { connection.lost = error }
        return true
    }

    private func loseTransport(_ id: UUID, error: AppError) {
        guard id == active, let connection = connections[id], !stopping else { return }
        connection.lost = error
        offline = true
        // What waited for its activity was never sent: it goes out on the next connection.
        if let first = connection.held.first {
            unsent.insert(contentsOf: connection.held, at: 0)
            sampleCount += connection.held.reduce(0) { $0 + $1.samples.count }
            connection.held = []
            if let start = connection.pendingSpeech, start >= first.start { connection.pendingSpeech = nil }
            connection.lastSpeechEnd = connection.lastSpeechEnd.map { min($0, first.start) }
        }
        notePending(connection)
        park(id, alive: false)
    }

    /// An interruption is a review range, not an invented line of text.
    /// Keep independent outages and coalesce adjacent dropped frames.
    private func noteGap(_ start: Double, _ end: Double) {
        guard end > start else { return }
        allConfirmed = false
        var lower = start, upper = end
        let i = gaps.firstIndex { $0.end + 0.001 >= start } ?? gaps.endIndex
        while i < gaps.count, gaps[i].start <= upper + 0.001 {
            let old = gaps.remove(at: i)
            lower = min(lower, old.start)
            upper = max(upper, old.end)
        }
        gaps.insert(TranscriptGap(start: lower, end: upper, reason: .connection), at: i)
        if warning == nil {
            warning = AppError("Connection interrupted near %@. Check the transcript.", timestamp(lower))
        }
    }

    private func notePending(_ connection: Connection) {
        if let start = connection.pendingSpeech, let end = connection.lastSpeechEnd { noteGap(start, end) }
    }

    private func noteUnsent(_ chunk: AudioChunk) {
        if CloudSpeechState.hasSignal(chunk) { noteGap(chunk.start, chunk.start + chunk.duration) }
    }

    /// Signal the user boundary before the capture sink flushes. Do not
    /// discard a healthy connection's last words.
    public func stopWaitingForConnection() {
        if offline || (parked && recovery != nil) { endOffline() }
    }

    /// Sleep during a drain must not wait for a socket that will only
    /// respond after wake. A recording still in progress can simply park.
    public func prepareForSleep(finishing: Bool = false) {
        guard !cancelled, failure == nil else { return }
        if finishing || stopping {
            endOffline()
        } else if let active {
            park(active, alive: true)
        }
    }

    private func endOffline() {
        offlineAtStop = true
        recovery?.cancel(); recovery = nil
        for chunk in unsent { noteUnsent(chunk) }
        unsent.removeAll(); sampleCount = 0
        for connection in connections.values {
            if connection.lost == nil { connection.lost = Self.connectionLost }
            connection.socket.cancel()
        }
    }

    private func isIdle(_ connection: Connection, for limit: Duration) -> Bool {
        settings.speechProvider == .gemini && !connection.sending && connection.lastInput.duration(to: .now) >= limit
    }

    private func watchForIdleness() {
        guard settings.speechProvider == .gemini else { return }
        idleWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let next = await self?.parkIfIdle() else { return }
                guard (try? await ContinuousClock().sleep(until: next)) != nil else { return }
            }
        }
    }

    /// Gives up the connection of a recording that has been paused for long. Returns when to look again.
    private func parkIfIdle() -> ContinuousClock.Instant? {
        guard !stopping, !cancelled, failure == nil else { return nil }
        guard let active, let connection = connections[active] else { return .now.advanced(by: tuning.idleLimit) }
        guard isIdle(connection, for: tuning.idleLimit) else {
            return max(connection.lastInput.advanced(by: tuning.idleLimit), .now.advanced(by: .milliseconds(20)))
        }
        park(active, alive: true)
        return .now.advanced(by: tuning.idleLimit)
    }

    /// Ends the live connection without ending the recording. One that is still open hands over its last words first.
    private func park(_ id: UUID, alive: Bool) {
        guard id == active, let connection = connections[id] else { return }
        active = nil; parked = true
        renewTimer?.cancel(); renewalDeadline = nil
        replacement?.cancel(); replacement = nil; replacing = nil
        if let candidate { close(candidate); self.candidate = nil }
        if alive { backoff = .zero }
        guard connection.state.first != nil else { close(id); return }
        if alive { retiring[id] = Task { try await drain(id) } }
        else {
            retiring[id] = Task {
                defer { close(id) }
                while connection.delivering > 0 {
                    try check()
                    try await Task.sleep(for: .milliseconds(20))
                }
                try await publishTail(of: connection)
                return resultAfterLoss(connection)
            }
        }
        Task { [weak self] in await self?.finishRetiring(id) }
    }

    /// Opens a connection for the sound after a pause while its caller waits. One that can't be had in time is an
    /// outage, the caller's to manage from this sound on.
    private func resume() async throws {
        let limit = ContinuousClock.now.advanced(by: tuning.resumeLimit)
        while true {
            do {
                let id = try await connect()
                try check()
                active = id; candidate = nil; parked = false; resumeCount += 1
                scheduleRenewal()
                handleExpiry(id)
                return
            } catch let error as AppError {
                guard Self.transient.contains(error.message.key), ContinuousClock.now.advanced(by: .seconds(1)) < limit else {
                    fail(error)
                    throw error
                }
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func resultAfterLoss(_ connection: Connection) -> DrainResult {
        notePending(connection)
        if connection.pendingSpeech != nil { return .received }
        if connection.state.direct {
            return connection.state.directTailConfirmed ? .confirmed : .received
        }
        return connection.state.provider == .compatible && !connection.transcriptionAcknowledged ? .received : .confirmed
    }

    // Recovery owns the queue until it is empty. Dequeue *before* sending:
    // a failed send may have already reached the provider. The recorder
    // remains free to drain, stop or record locally while setup is pending.
    private func enqueue(_ chunk: AudioChunk) {
        unsent.append(chunk)
        sampleCount += chunk.samples.count
        while sampleCount > tuning.unsentSampleLimit {
            noteUnsent(takeNext())
        }
        guard recovery == nil else { return }
        onRecovery(true)
        recovery = Task { [weak self] in await self?.recover() }
    }

    private func takeNext() -> AudioChunk {
        let chunk = unsent.removeFirst()
        sampleCount -= chunk.samples.count
        return chunk
    }

    private func recover() async {
        defer { recovery = nil; onRecovery(false) }
        do {
            while !unsent.isEmpty {
                try check()
                guard !stopping, !offlineAtStop else { return }
                if parked {
                    if backoff > .zero { try await Task.sleep(for: backoff, clock: .suspending) }
                    backoff = backoff == .zero ? tuning.initialBackoff : min(.seconds(6), backoff * 2)
                    do {
                        let id = try await connect()
                        try check()
                        guard !stopping, !offlineAtStop else { close(id); return }
                        active = id; candidate = nil; parked = false; offline = false
                        resumeCount += 1
                        scheduleRenewal()
                        handleExpiry(id)
                    } catch let error as AppError where Self.transient.contains(error.message.key) {
                        offline = true
                        continue
                    }
                }
                // The live input can be much slower than a buffered catch-up.
                // Leave room in OpenAI's outstanding commit window instead
                // of sending a minute of pauses as one burst of requests.
                if let id = active, let connection = connections[id],
                   connection.state.provider == .compatible, connection.state.pending >= 4 {
                    if let since = connection.waitingForCommit, since.duration(to: .now) >= drainTimeout {
                        loseTransport(id, error: Self.connectionLost)
                    } else {
                        if connection.waitingForCommit == nil { connection.waitingForCommit = .now }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    continue
                }
                try await forward(takeNext())
            }
        } catch is CancellationError { }
        catch {
            if !cancelled, !offlineAtStop, !stopping {
                fail(error as? AppError ?? Self.connectionLost)
            }
        }
    }

    private func scheduleRenewal() {
        renewTimer?.cancel(); renewalDeadline = nil
        guard !stopping, let active, let connection = connections[active] else { return }
        let prepareAt = connection.created.advanced(by: renewAfter)
        let switchBy = connection.created.advanced(by: renewBy)
        renewTimer = Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: prepareAt)
                await self?.requestRenewal(for: active, deadline: switchBy)
            } catch { }
        }
    }

    private func requestRenewal(for owner: UUID, deadline: ContinuousClock.Instant) {
        guard active == owner, !stopping, !cancelled, failure == nil, let current = connections[owner] else { return }
        if isIdle(current, for: tuning.idleLimit) { park(owner, alive: true); return }
        renewalDeadline = min(renewalDeadline ?? deadline, deadline)
        guard replacement == nil else { return }
        replacing = owner
        replacement = Task { [weak self] in await self?.replaceConnection(for: owner) }
    }

    private func replaceConnection(for owner: UUID) async {
        defer {
            if replacing == owner { replacement = nil; replacing = nil }
        }
        do {
            try check()
            guard owner == active else { return }
            var next = try await connectWithRetry()
            // Switch at a quiet boundary with no sound waiting for its turn, or at the deadline whatever the audio is
            // doing. A frame still being sent stays with the old connection; later frames go to the new one.
            while true {
                try check()
                if stopping { close(next); return }
                if let lost = connections[next]?.lost {
                    close(next)
                    guard Self.transient.contains(lost.message.key) || lost == Self.renewalFailure else { throw lost }
                    guard ContinuousClock.now.advanced(by: .seconds(1)) < (renewalDeadline ?? .now) else { throw lost }
                    try await Task.sleep(for: .seconds(1))
                    next = try await connectWithRetry()
                    continue
                }
                guard owner == active, let previous = connections[owner] else { close(next); return }
                let waits = previous.sending || previous.held.contains(where: CloudSpeechState.hasSignal)
                if (!waits && previous.state.quietBoundary) || ContinuousClock.now >= (renewalDeadline ?? .now) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard let previous = active else { close(next); return }
            active = next; candidate = nil; renewalCount += 1
            retiring[previous] = Task { try await drain(previous) }
            scheduleRenewal()
            Task { [weak self] in await self?.finishRetiring(previous) }
        } catch is CancellationError { }
        catch {
            guard owner == active, !stopping, !cancelled, !Task.isCancelled else { return }
            let problem = error as? AppError ?? Self.renewalFailure
            if recoveryPolicy == .keepRecording, Self.transient.contains(problem.message.key) || problem == Self.renewalFailure {
                // Keep capturing while a fresh connection is negotiated.
                park(owner, alive: true)
            } else { fail(problem) }
        }
    }

    /// Opening the replacement is not a paid inference request, so a transient failure is retried
    /// while the old connection still has time left. Rejected credentials are not retried.
    private func connectWithRetry() async throws -> UUID {
        while true {
            do { return try await connect() }
            catch let error as AppError where Self.transient.contains(error.message.key) &&
                    ContinuousClock.now.advanced(by: .seconds(1)) < (renewalDeadline ?? .now) {
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func finishRetiring(_ id: UUID) async {
        guard let task = retiring[id] else { return }
        do { record(try await task.value, retiring: true) }
        catch is CancellationError { }
        catch { record(.incomplete, retiring: true) }
        retiring.removeValue(forKey: id)
    }

    /// A clean drain with received text can succeed without a provider receipt.
    /// Only an actual gap or interruption calls for a warning, including at renewal.
    private func record(_ result: DrainResult, retiring: Bool) {
        if result != .confirmed { allConfirmed = false }
        guard result == .incomplete, warning == nil else { return }
        if retiring {
            warning = AppError("A renewed cloud connection ended before its final text was confirmed. Review the text around that point.")
        } else if settings.usesDirectSpeechTranslation {
            warning = Self.missingTranslation
        } else {
            warning = AppError("Cloud speech ended before all audio was confirmed. The received text was retained.")
        }
    }

    /// Returns whether the provider confirmed every connection. Use `warning` to
    /// distinguish an incomplete result from a locally settled translation.
    public func finish() async throws -> Bool {
        if recovery != nil, active != nil {
            // Setup succeeded. Give the local queue a short chance to empty,
            // without ever waiting out a new connection or its retry delay.
            let deadline = SuspendingClock.now.advanced(by: .milliseconds(400))
            while recovery != nil, active != nil, !offlineAtStop, SuspendingClock.now < deadline {
                try check()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        if offline || recovery != nil { endOffline() }
        stopping = true; renewTimer?.cancel(); replacement?.cancel(); idleWatch?.cancel()
        if let candidate { close(candidate); self.candidate = nil }
        defer { cancel() }
        try check()
        if let active { record(try await drain(active), retiring: false) }
        for task in retiring.values {
            do { record(try await task.value, retiring: true) }
            catch is CancellationError { throw CancellationError() }
            catch { record(.incomplete, retiring: true) }
        }
        try check()
        return allConfirmed
    }

    private func publishTail(of connection: Connection, drained: Bool = false) async throws {
        guard connection.state.provider == .gemini, connection.state.direct else { return }
        // A reader, a failed send and a drain can all observe the same
        // closing socket. Serialize the last save before reporting failure.
        while connection.delivering > 0 {
            try check()
            try await Task.sleep(for: .milliseconds(20))
        }
        connection.delivering += 1
        defer { connection.delivering -= 1 }
        try await deliver(connection.state.settleDirectOutput(drained: drained))
    }

    private func drain(_ id: UUID) async throws -> DrainResult {
        guard let connection = connections[id] else { throw CancellationError() }
        defer { close(id) }
        do {
            let result = try await finishConnection(connection)
            if recoveryPolicy == .keepRecording, result == .incomplete,
               (!connection.state.direct || id != active) {
                notePending(connection)
                if id != active { return .received }
            }
            return result
        } catch {
            if !cancelled, failure == nil, !(error is CancellationError) {
                try await publishTail(of: connection)
                if recoveryPolicy == .keepRecording, let problem = error as? AppError,
                   Self.transient.contains(problem.message.key) {
                    if stopping, id == active { offlineAtStop = true }
                    return resultAfterLoss(connection)
                }
            }
            throw error
        }
    }

    private func finishConnection(_ connection: Connection) async throws -> DrainResult {
        let id = connection.id
        if let lost = connection.lost { throw lost }
        connection.state.finishing = true
        if !connection.state.direct { connection.state.generationComplete = false }
        let sendDeadline = ContinuousClock.now.advanced(by: drainTimeout)
        while connection.sending {
            try check()
            if let lost = connection.lost { throw lost }
            guard ContinuousClock.now < sendDeadline else { throw Self.connectionLost }
            try await Task.sleep(for: .milliseconds(20))
        }
        if settings.speechProvider == .gemini {
            guard connection.state.first != nil else { return .confirmed }
            return settings.usesDirectSpeechTranslation ? try await finishTranslation(connection) : try await finishTranscription(connection)
        }
        if settings.speechProvider == .compatible {
            if settings.usesDirectSpeechTranslation { try await send(["type": "session.close"], to: id) }
            else { try await commit(id) }
        }
        let deadline = ContinuousClock.now.advanced(by: drainTimeout)
        while true {
            try check()
            if let lost = connection.lost { throw lost }
            let state = connection.state
            if connection.delivering > 0 {
                // The final event is not saved until the consumer finishes its update.
            } else if settings.speechProvider == .compatible {
                if settings.usesDirectSpeechTranslation ? state.closed : connection.transcriptionAcknowledged { return .confirmed }
            }
            guard ContinuousClock.now < deadline else {
                // Keep accepted text even if a healthy-looking connection
                // never delivers the final event. Wait for an in-flight save.
                if recoveryPolicy == .keepRecording {
                    while connection.delivering > 0 {
                        try check()
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    return .incomplete
                }
                throw AppError("Cloud speech ended before all audio was confirmed. The received text was retained.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The last words come with the answer to their activity's end, soon after the service has heard of it. On a slow
    /// network that can be a while, so the time for it runs from when a ping sent after the end has come back.
    private func finishTranscription(_ connection: Connection) async throws -> DrainResult {
        func answered() async throws -> Bool {
            guard connection.delivering > 0 || connection.state.activityEnded != nil else { return true }
            let reached = await Self.answers(connection.socket, within: tuning.lastAnswerLimit)
            try check()
            if let lost = connection.lost { throw lost }
            guard reached else { throw Self.connectionLost }
            let deadline = max(.now, connection.asked).advanced(by: tuning.lastAnswerLimit)
            while connection.delivering > 0 || connection.state.activityEnded != nil {
                try check()
                if let lost = connection.lost { throw lost }
                if connection.delivering == 0 {
                    if ContinuousClock.now >= deadline { return false }
                    try await askAgain(connection)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            return true
        }
        if connection.activityOpen {
            guard connection.state.windowHasVoice || connection.state.showsInterim else { return .confirmed }
            try await endActivity(connection.id)
        }
        var complete = try await answered()
        if connection.held.contains(where: CloudSpeechState.hasSignal) {
            guard complete else { throw Self.connectionLost }
            try await startActivity(connection)
            try await endActivity(connection.id)
            complete = try await answered()
        }
        if complete { return .confirmed }
        // Without its final text, what was heard last is kept as it stands on the screen. With nothing there of a sound,
        // the service is as good as gone.
        guard connection.state.showsInterim else { throw Self.connectionLost }
        return .received
    }

    /// Live translation gives its last words only while it hears on, so silence follows them until it reports that there
    /// are none left.
    private func finishTranslation(_ connection: Connection) async throws -> DrainResult {
        let id = connection.id, stopped = ContinuousClock.now, behind = connection.behind, asked = stopped.advanced(by: behind)
        let trip = Task { await Self.answers(connection.socket, within: tuning.directSettle) ? stopped.duration(to: .now) : nil }
        defer { trip.cancel() }
        Task {
            guard let trip = await trip.value else { return }
            connection.state.heardOutAfter = connection.state.lastVoice.advanced(by: tuning.directReportLag + behind + trip)
        }
        while true {
            try check()
            if let lost = connection.lost { throw lost }
            let state = connection.state, now = ContinuousClock.now
            if connection.delivering == 0 {
                let quiet = max(asked, state.lastText).duration(to: now), waited = asked.duration(to: now)
                let settled = quiet >= tuning.directSettle && waited >= tuning.directFlush
                if state.directHeardOut || (quiet >= tuning.directSettle && state.directTailConfirmed) ||
                    (settled && (state.lines.isEmpty || state.directPairAvailable)) || waited >= tuning.directLimit {
                    // Sound without either text is no missing translation.
                    if state.lines.isEmpty { return .received }
                    let paired = state.directPairAvailable
                    try await publishTail(of: connection, drained: paired)
                    guard paired else { return .incomplete }
                    return state.directHeardOut || state.directOutputAcknowledged ? .confirmed : .received
                }
            }
            try await sendAudio(Data(repeating: 0, count: 3200), to: id)
            try await Task.sleep(for: tuning.silencePace)
        }
    }

    private func check() throws {
        try Task.checkCancellation()
        if cancelled { throw CancellationError() }
        if let failure { throw failure }
    }
    private func fail(_ error: AppError) {
        guard failure == nil, !cancelled else { return }
        if recoveryPolicy == .keepRecording {
            // A terminal refusal can follow a successful reconnect. The
            // caller still needs to locate speech left without a result.
            if let active, let connection = connections[active] { notePending(connection) }
            for chunk in unsent { noteUnsent(chunk) }
        }
        failure = error; renewTimer?.cancel(); replacement?.cancel(); idleWatch?.cancel(); onFailure(error)
    }
    private func close(_ id: UUID) { connections.removeValue(forKey: id)?.close() }
    public func cancel() {
        #if DEBUG
        serverTrace?.close()
        serverTrace = nil
        #endif
        cancelled = true; renewTimer?.cancel(); replacement?.cancel(); idleWatch?.cancel()
        recovery?.cancel(); recovery = nil
        unsent.removeAll(); sampleCount = 0
        for connection in connections.values { connection.close() }
        connections.removeAll()
        for task in retiring.values { task.cancel() }
        retiring.removeAll()
    }
}
