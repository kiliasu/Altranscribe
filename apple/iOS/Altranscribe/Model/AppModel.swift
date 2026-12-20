import AVFoundation
import FoundationModels
import Observation
import Synchronization
import AltranscribeCore

/// Writes and deletes transcripts in the order they were asked for: a late interim save never replaces a newer one, and
/// never brings back a transcript that was deleted.
private actor RecordWriter {
    let store: RecordStore
    private var revisions: [UUID: UInt64] = [:]
    private var deleted: Set<UUID> = []
    init(store: RecordStore) { self.store = store }
    func save(_ record: TranscriptRecord, revision: UInt64) throws {
        guard revision > revisions[record.id, default: 0], !deleted.contains(record.id) else { return }
        try store.save(record)
        revisions[record.id] = revision
    }
    func delete(_ id: UUID) throws {
        deleted.insert(id)
        try store.delete(id, permanently: true)
    }
}

/// The input level, read by the meter on screen at its own pace, so the level never passes through SwiftUI.
final class LevelMonitor: Sendable {
    private let value = Mutex<Float>(0)
    var level: Float { value.withLock { $0 } }
    func set(_ level: Float) { value.withLock { $0 = level } }
}

/// Something the user has to answer before going on.
enum AppAlert: Equatable {
    case microphone
    case problem(LocalizedText)
    var title: String {
        switch self {
        case .microphone: T("Allow microphone access in Settings.")
        case .problem(let text): T(text)
        }
    }
}

/// The app's state: settings, the library of transcripts, and the live session that adds to it.
@MainActor @Observable final class AppModel {
    enum Phase: Equatable { case idle, preparing, recording, paused, finishing }

    @ObservationIgnored let paths: AppPaths
    @ObservationIgnored private let store: RecordStore
    @ObservationIgnored private let writer: RecordWriter
    @ObservationIgnored let levels = LevelMonitor()

    var settings: AppSettings { didSet { if settings != oldValue { settingsChanged(from: oldValue) } } }
    /// Every transcript, newest first. The running one changes several times a second; views that only list
    /// transcripts follow `libraryRevision` instead.
    private(set) var records: [TranscriptRecord] = []
    /// Moves on when a transcript is added, removed, renamed or finished — not when a running one grows.
    private(set) var libraryRevision = 0
    private(set) var recordIDs: Set<UUID> = []
    private(set) var phase: Phase = .idle {
        didSet {
            activityChanged()
            if phase == .idle { finishing?.end(); finishing = nil }
        }
    }
    /// When the running clock started, moved on by every pause, and when it was paused.
    private(set) var clockStart: Date? { didSet { activityChanged() } }
    private(set) var clockPausedAt: Date? { didSet { activityChanged() } }
    @ObservationIgnored private let liveActivity = SessionLiveActivity()
    @ObservationIgnored private var activitySyncPending = false
    /// Background time for a session that was told to stop, until it is saved.
    @ObservationIgnored private var finishing: BackgroundHold?
    private(set) var activeRecordID: UUID?
    /// Counts sessions saved, for the feedback a saved one gives.
    private(set) var savedSessions = 0
    var alert: AppAlert?
    /// Whether a Gemini key is saved; nil until the first look.
    private(set) var hasGeminiKey: Bool?
    private(set) var appleSpeechStatus: AppleSpeechStatus = .checking
    /// The languages Apple Speech hears on this device, once known.
    private(set) var appleSpeechLanguages: Set<String>?

    @ObservationIgnored private var recorder: Recorder?
    @ObservationIgnored private var cloud: CloudSpeechSession?
    @ObservationIgnored private let appleSpeech = NativeAppleSpeech()
    @ObservationIgnored private var transcript = LiveTranscript(direct: false)
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var deferredSave: Task<Void, Never>?
    @ObservationIgnored private var revision: UInt64 = 0
    @ObservationIgnored private var discarding = false
    /// Set when an interruption paused the session, so its end resumes only what the interruption stopped.
    @ObservationIgnored private var pausedByInterruption = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private let api = APIClient()
    /// Whether the running session has lost its connection; it keeps recording and catches up when it is back.
    private(set) var isOffline = false
    /// A stretch a session heard without a connection, as the transcript shows it until its text is in.
    struct GapState: Equatable, Sendable {
        var start: Double
        /// Nil while the connection is still away.
        var end: Double?
        var filling = false
        var failed = false
    }
    /// The stretches each transcript is still missing.
    private(set) var gapStates: [UUID: [GapState]] = [:]
    /// Transcripts with audio heard offline that is still to be transcribed.
    var gapRecords: Set<UUID> { Set(gapStates.filter { !$0.value.isEmpty }.keys) }
    /// The newest transcript a session saved, for the page that shows it.
    private(set) var lastSavedID: UUID?
    /// Transcripts whose summary is being written, and those whose missing translations are being filled in.
    private(set) var summarizing: Set<UUID> = []
    private(set) var translating: Set<UUID> = []
    /// The running session's translator, when its lines go through the text service one by one.
    @ObservationIgnored private var translator: LineTranslator?
    /// Whether the running session translates as it listens.
    @ObservationIgnored private var sessionDirect = false
    /// Each transcript's lines are translated one after another: the newest task of its chain.
    @ObservationIgnored private var lineTranslations: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var queuedLines: Set<UUID> = []
    /// Transcripts thrown away while lines of theirs were still waiting.
    @ObservationIgnored private var abandonedTranslations: Set<UUID> = []
    @ObservationIgnored private var gaps: OfflineGaps?
    /// One keeper of missing audio per transcript, so two fills never work on the same stretch.
    @ObservationIgnored private var gapStores: [UUID: OfflineGaps] = [:]
    @ObservationIgnored private var fillingGaps: Set<UUID> = []
    /// The last few seconds sent to the service, so what it heard but never answered before the connection went is
    /// kept with the gap.
    @ObservationIgnored private var recentChunks: [AudioChunk] = []
    @ObservationIgnored private var flushRecent = false
    @ObservationIgnored private var reconnecting: Task<Void, Never>?
    @ObservationIgnored private var sessionKey = ""
    @ObservationIgnored private var sessionConfiguration: AppSettings?
    /// A failure that ends the session, raised away from the loop that reads the microphone.
    @ObservationIgnored private var sessionFailure: Error?

    var busy: Bool { phase != .idle }
    var isCapturing: Bool { phase == .recording || phase == .paused }
    var activeRecord: TranscriptRecord? { records.first { $0.id == activeRecordID } }
    /// How long the running session has listened, at this moment.
    var elapsedNow: Double {
        guard let clockStart else { return 0 }
        return (clockPausedAt ?? .now).timeIntervalSince(clockStart)
    }

    init(paths: AppPaths = AppModel.defaultPaths) {
        KeychainStore.service = "app.altranscribe.ios.api"
        self.paths = paths
        store = RecordStore(paths: paths)
        writer = RecordWriter(store: store)
        settings = Self.adapted((try? store.loadSettings()) ?? AppSettings())
        try? paths.prepare()
        records = (try? store.load().records) ?? []
        #if DEBUG
        seedSampleLibrary()
        if let target = UserDefaults.standard.string(forKey: "AltranscribeDemoTranslate") {
            settings.speechProvider = .gemini
            translationTarget = target.isEmpty || target == "off" ? nil : target
        }
        if UserDefaults.standard.object(forKey: "AltranscribeDemoSummary") != nil {
            settings.summarize = UserDefaults.standard.bool(forKey: "AltranscribeDemoSummary")
        }
        #endif
        keepRecordingsInPlace()
        libraryChanged()
        findGaps()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init) == .began
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init)
            MainActor.assumeIsolated { self?.interrupted(began: began, resume: options?.contains(.shouldResume) == true) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mediaServicesReset() }
        })
        saveSettingsIfNeeded()
    }

    /// Transcripts in the app's own storage; recordings in Documents, where the Files app shows them.
    static var defaultPaths: AppPaths {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return AppPaths(recordings: documents.appendingPathComponent("Recordings", isDirectory: true))
    }

    /// The engines a phone or tablet has: Gemini in the cloud, and Apple's speech recognition on the device.
    static let engines: [SpeechProvider] = [.gemini, .appleSpeech]

    /// Settings made on another platform or by an earlier version, brought to what this app offers. A first launch
    /// uses Apple Speech, which works without a key, where the device has it.
    private static func adapted(_ saved: AppSettings) -> AppSettings {
        var settings = saved
        if !engines.contains(settings.speechProvider) { settings.speechProvider = .appleSpeech }
        if settings.textProvider != .gemini && settings.textProvider != .apple {
            settings.textProvider = .gemini
            settings.textModel = TextModelPresets.gemini.first ?? ""
            settings.textModelOverride = nil
        }
        if settings.textProvider == .apple, SystemLanguageModel.default.availability == .unavailable(.deviceNotEligible) {
            settings.textProvider = .gemini
        }
        if settings.textProvider == .gemini && settings.effectiveTextModel.isEmpty { settings.textModel = TextModelPresets.gemini.first ?? "" }
        settings.recordingDirectory = nil
        settings.liveSource = .microphone
        settings.appleSpeechLocaleID = appleLocale(for: settings)
        return settings
    }

    /// A recording is found by its name in the recordings folder. The folder's full path changes when the app is
    /// updated or restored, so it is never kept.
    private func keepRecordingsInPlace() {
        for index in records.indices where records[index].recordingDirectory != nil || records[index].recordingPreviousPath != nil {
            records[index].recordingDirectory = nil
            records[index].recordingPreviousPath = nil
            try? store.save(records[index])
        }
    }

    private func libraryChanged() {
        libraryRevision += 1
        recordIDs = Set(records.map(\.id))
    }

    @ObservationIgnored private var savedSettings: AppSettings?
    private func saveSettingsIfNeeded() {
        guard savedSettings != settings else { return }
        do { try store.saveSettings(settings); savedSettings = settings } catch { alert = .problem(LocalizedText(error: error)) }
    }

    private func settingsChanged(from old: AppSettings) {
        let locale = Self.appleLocale(for: settings)
        if settings.appleSpeechLocaleID != locale { settings.appleSpeechLocaleID = locale; return }
        saveSettingsIfNeeded()
        if old.appleSpeechLocale != settings.appleSpeechLocale || (old.speechProvider != settings.speechProvider && settings.speechProvider == .appleSpeech) {
            Task { await refreshAppleSpeech() }
        }
    }

    // MARK: Languages

    /// The languages a session can be in, as the Language picker lists them. Apple Speech hears one language it is
    /// told, among those the device has.
    var languageChoices: [(String, String)] {
        let all = AppSettings.languages
        guard settings.speechProvider == .appleSpeech else { return all }
        return all.filter { code, _ in
            code != "auto" && (appleSpeechLanguages.map { known in known.contains { $0 == code || $0.hasPrefix(code + "-") } } ?? true)
        }
    }

    /// The language a session translates into, or nil for none. Only Gemini translates while it listens.
    var translationTarget: String? {
        get { settings.translate ? settings.targetLanguage : nil }
        set {
            if let newValue { settings.targetLanguage = newValue; settings.translate = true } else { settings.translate = false }
        }
    }

    /// The newest words of the running session, for the bar that stands in for it: the translation when translating.
    var latestLine: String {
        guard let record = activeRecord, let last = record.segments.last else { return "" }
        guard record.targetLanguage != nil else { return last.text }
        if sessionDirect { return last.translation.flatMap { $0.isEmpty ? nil : $0 } ?? last.text }
        // Lines translated one by one: the newest translated line, so the bar doesn't change language with every word.
        return record.segments.last { $0.translation?.isEmpty == false }?.translation ?? last.text
    }

    /// The languages the next session hears and gives, as the dock names them.
    var pairLabel: (from: String, to: String?) {
        let spoken = spokenLanguage
        let from = !choosesSpokenLanguage || spoken == "auto" ? T("Auto") : Self.languageName(spoken)
        return (from, translationTarget.map(Self.languageName))
    }

    /// A language as the pickers name it, in the interface's language.
    static func languageName(_ code: String) -> String {
        AppSettings.languages.first { $0.0 == code }?.1 ?? code
    }

    /// Turns translation on into a language, or off. Gemini translates as it listens; Apple Speech's lines are
    /// translated one by one through the text service.
    func translate(to target: String?) { translationTarget = target }

    /// Whether this session translates as it listens, with Gemini's live translation model.
    var translatesDirectly: Bool { translationTarget != nil && settings.speechProvider == .gemini }

    /// The engines and models the Speech Model menu offers for the next session.
    var speechChoices: [SpeechChoice] {
        let gemini = translatesDirectly ? GeminiSpeechModels.liveTranslation : GeminiSpeechModels.liveTranscription
        return (offersAppleSpeech ? [.appleSpeech] : []) + gemini.map(SpeechChoice.gemini)
    }

    var speechChoice: SpeechChoice {
        get { settings.speechProvider == .appleSpeech ? .appleSpeech : .gemini(settings.liveSpeechModel(direct: translatesDirectly)) }
        set {
            switch newValue {
            case .appleSpeech: chooseEngine(.appleSpeech)
            case .gemini(let id):
                UserDefaults.standard.set(true, forKey: Self.engineChosenKey)
                settings.speechProvider = .gemini
                if GeminiSpeechModels.liveTranslation.contains(id) {
                    settings.geminiLiveTranslationModel = id == GeminiSpeechModels.liveTranslation[0] ? nil : id
                } else {
                    settings.geminiLiveModel = id == GeminiSpeechModels.liveTranscription[0] ? nil : id
                }
            }
        }
    }

    /// Whether the spoken language is chosen: direct translation hears any language by itself.
    var choosesSpokenLanguage: Bool { !translatesDirectly }

    /// Whether the session's engine takes names and terms it should know.
    var takesVocabulary: Bool { !translatesDirectly }

    /// The languages a session can translate into.
    var translationChoices: [(String, String)] { AppSettings.languages.filter { $0.0 != "auto" } }

    /// The spoken language as the picker shows it; Apple Speech, which can't detect one, takes the device's.
    var spokenLanguage: String {
        get { settings.speechProvider == .appleSpeech ? Self.appleLanguage(for: settings) : settings.spokenLanguage }
        set { settings.sourceLanguage = newValue }
    }

    private static let appleLocales = ["zh": "zh-CN", "en": "en-US", "ja": "ja-JP", "ko": "ko-KR", "es": "es-ES", "fr": "fr-FR",
                                       "de": "de-DE", "pt": "pt-BR", "it": "it-IT", "ru": "ru-RU", "ar": "ar-SA", "hi": "hi-IN"]

    static func appleLanguage(for settings: AppSettings) -> String {
        if settings.sourceLanguage != "auto", appleLocales[settings.sourceLanguage] != nil { return settings.sourceLanguage }
        let device = Locale.current.language.languageCode?.identifier ?? "en"
        return appleLocales[device] != nil ? device : "en"
    }

    static func appleLocale(for settings: AppSettings) -> String { appleLocale(forLanguage: appleLanguage(for: settings)) }
    static func appleLocale(forLanguage code: String) -> String { appleLocales[code] ?? "en-US" }

    // MARK: Keys and engines

    private static let engineChosenKey = "speechEngineChosen"
    var geminiEndpoint: String { settings.speechEndpoint(for: .gemini) }

    func refreshKeys() async {
        hasGeminiKey = try? await KeychainStore.contains(endpoint: geminiEndpoint)
    }

    /// Saves the Gemini key. The first key also makes Gemini the engine, unless one was chosen before.
    func saveGeminiKey(_ key: String) async -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }
        do {
            try await KeychainStore.save(key, endpoint: geminiEndpoint)
            await refreshKeys()
            if !UserDefaults.standard.bool(forKey: Self.engineChosenKey) { settings.speechProvider = .gemini }
            return true
        } catch {
            alert = .problem(LocalizedText(error: error))
            return false
        }
    }

    func removeGeminiKey() async {
        do { try await KeychainStore.save("", endpoint: geminiEndpoint) } catch { alert = .problem(LocalizedText(error: error)) }
        await refreshKeys()
    }

    func refreshAppleSpeech() async {
        appleSpeechStatus = await NativeAppleSpeech.status(locale: settings.appleSpeechLocale)
        if appleSpeechStatus == .unavailable {
            // A device without Apple Speech transcribes online.
            if settings.speechProvider == .appleSpeech { settings.speechProvider = .gemini }
        } else if appleSpeechLanguages == nil {
            appleSpeechLanguages = Set(await NativeAppleSpeech.supportedLocales())
        }
    }

    /// Whether this device has Apple Speech at all.
    var offersAppleSpeech: Bool { appleSpeechStatus != .unavailable }

    /// The user's choice of engine, which a saved key no longer overrides.
    func chooseEngine(_ provider: SpeechProvider, geminiModel: String? = nil) {
        UserDefaults.standard.set(true, forKey: Self.engineChosenKey)
        settings.speechProvider = provider
        if provider == .gemini { settings.geminiLiveModel = geminiModel == GeminiSpeechModels.liveTranscription[0] ? nil : geminiModel }
    }

    /// Whether the chosen engine needs a key that isn't saved.
    var needsKey: Bool {
        #if DEBUG
        if Self.demo { return false }
        #endif
        guard hasGeminiKey == false else { return false }
        // Gemini hears the session, or translates its lines and writes its summary as the text service.
        return settings.speechProvider == .gemini || (usesTextService && settings.textProvider == .gemini)
    }

    /// Whether the text service is Gemini and has no key to call it with.
    var needsTextKey: Bool {
        #if DEBUG
        if Self.demo { return false }
        #endif
        return settings.textProvider == .gemini && hasGeminiKey != true
    }

    /// What to do once the Gemini key asked for is saved.
    enum KeyFollowUp: Equatable { case none, start, summarize(UUID), translate(UUID) }

    /// A request for the key sheet, kept until the screen takes it, so one made before the screen exists — by the
    /// App Shortcut, on a launch out of sight — still shows.
    private(set) var keyRequest: KeyFollowUp?
    func requestKey(then followUp: KeyFollowUp = .none) { keyRequest = followUp }
    func takeKeyRequest() -> KeyFollowUp? {
        defer { keyRequest = nil }
        return keyRequest
    }

    /// Whether a session can start with the app out of sight: nothing to type, allow or download first. Keys and
    /// Apple Speech must have been looked at.
    var canStartUnseen: Bool {
        let gemini = settings.speechProvider == .gemini || (usesTextService && settings.textProvider == .gemini)
        if gemini && hasGeminiKey != true { return false }
        if settings.speechProvider == .appleSpeech && appleSpeechStatus != .installed { return false }
        return AVAudioApplication.shared.recordPermission == .granted
    }

    /// A pause or a resume moves the clock and the phase together: the Live Activity takes them once, as they end up.
    private func activityChanged() {
        guard !activitySyncPending else { return }
        activitySyncPending = true
        Task { @MainActor [weak self] in
            self?.activitySyncPending = false
            self?.syncActivity()
        }
    }

    /// The Live Activity follows the session: up while it listens or pauses, gone once it stops.
    private func syncActivity() {
        switch phase {
        case .recording, .paused:
            if let clockStart { liveActivity.show(clockStart: clockStart, pausedAt: phase == .paused ? clockPausedAt ?? .now : nil) }
        case .finishing, .idle:
            liveActivity.end()
        case .preparing:
            break
        }
    }

    /// Whether the next session needs the text service: lines to translate one by one, or a summary to write.
    var usesTextService: Bool { (translationTarget != nil && !translatesDirectly) || settings.summarize }

    /// Whether Apple Intelligence can be the text service on this device.
    var offersAppleIntelligence: Bool { NativeAppleText.availabilityIssue == nil }

    // MARK: Live sessions

    func start() {
        guard !busy else { return }
        var configuration = settings
        // Gemini translates as it listens; Apple Speech's lines go through the text service.
        configuration.cloudDirectTranslation = configuration.speechProvider == .gemini ? nil : false
        phase = .preparing
        discarding = false
        pausedByInterruption = false
        isOffline = false
        sessionFailure = nil
        lastSavedID = nil
        recentChunks = []
        translator = nil
        sessionDirect = configuration.usesDirectSpeechTranslation
        transcript = LiveTranscript(direct: configuration.usesDirectSpeechTranslation)
        work = Task { [self] in await run(configuration) }
    }

    private func run(_ configuration: AppSettings) async {
        #if DEBUG
        if Self.demo { await runDemo(configuration); return }
        #endif
        var recordID: UUID?, capturing = false
        do {
            guard await Self.microphoneAllowed() else {
                alert = .microphone
                phase = .idle; work = nil
                return
            }
            let key = configuration.speechProvider == .gemini ? try await KeychainStore.read(endpoint: geminiEndpoint) : ""
            if configuration.speechProvider == .appleSpeech { try await prepareAppleSpeech(configuration.appleSpeechLocale) }
            if configuration.translate && !configuration.usesDirectSpeechTranslation {
                let textKey = configuration.textProvider == .gemini ? try await KeychainStore.read(endpoint: configuration.textEndpoint) : ""
                translator = LineTranslator(configuration: configuration, key: textKey)
            }
            try Task.checkCancellation()
            let id = try createRecord(configuration: configuration)
            recordID = id
            if configuration.speechProvider == .gemini {
                sessionKey = key
                sessionConfiguration = configuration
                gaps = gapStore(id)
                let session = cloudSession(configuration, key: key, id: id)
                cloud = session
                try await session.start()
            } else {
                try await appleSpeech.load(locale: configuration.appleSpeechLocale)
                try await appleSpeech.startLive(vocabulary: configuration.vocabulary, onUpdate: { [weak self] update in
                    await self?.apply(update.finalized, partial: update.partial, to: id, provider: .appleSpeech)
                }, onFailure: { [weak self] in await self?.recorder?.stop() })
            }
            try Task.checkCancellation()
            let recorder = Recorder()
            self.recorder = recorder
            let url = records.first { $0.id == id }.flatMap { $0.hasRecording == true ? paths.recording($0) : nil }
            let levels = self.levels
            let chunks = try recorder.start(chunkSeconds: configuration.liveChunkSeconds, recording: url,
                                            reducesNoise: configuration.microphoneVoiceProcessing == true) { progress in
                levels.set(progress.level)
            }
            capturing = true
            clockStart = .now; clockPausedAt = nil
            phase = .recording
            for try await chunk in chunks {
                if configuration.speechProvider == .gemini { try await feedCloud(chunk, id: id) } else { try await appleSpeech.acceptLive(chunk) }
            }
            phase = .finishing
            reconnecting?.cancel(); reconnecting = nil
            if let sessionFailure { throw sessionFailure }
            if let cloud {
                do {
                    _ = try await cloud.finish()
                    if let warning = await cloud.warning, let index = index(of: id) { records[index].error = warning.message }
                } catch let error as AppError where error.isNetworkFailure {
                    // The connection went at the very end: what was heard is kept, and what wasn't confirmed is a gap.
                }
            } else if configuration.speechProvider == .appleSpeech {
                try await appleSpeech.finishLive()
            }
            try Task.checkCancellation()
            if let translator {
                await awaitTranslations(of: id, using: translator)
                try Task.checkCancellation()
            }
            await finish(id, duration: recorder.duration)
            if configuration.summarize {
                let hold = BackgroundHold("Summary")
                Task {
                    await self.summarize(id, settings: configuration)
                    hold.end()
                }
            }
        } catch is CancellationError {
            if let recordID, capturing, !discarding { await complete(recordID, status: .interrupted, duration: recorder?.duration) }
        } catch {
            if let recordID, capturing, !discarding {
                let hasText = records.first { $0.id == recordID }?.segments.isEmpty == false
                await complete(recordID, status: hasText ? .interrupted : .failed, error: error, duration: recorder?.duration)
            } else if !discarding {
                alert = .problem(LocalizedText(error: error))
            }
        }
        recorder?.stop(); recorder = nil
        reconnecting?.cancel(); reconnecting = nil
        await cloud?.cancel(); cloud = nil
        await appleSpeech.unload()
        isOffline = false
        if let recordID, capturing, !discarding, let gaps {
            // However the session ended, a stretch heard offline is kept and its text fetched when the service has it,
            // including the last seconds sent just before the connection went, if no chunk came after them.
            if flushRecent {
                flushRecent = false
                let heard = records.first { $0.id == recordID }?.segments.last?.end ?? 0
                for kept in recentChunks where kept.start >= heard { try? await keepOffline(kept, id: recordID) }
                recentChunks = []
            }
            let closed = await gaps.close()
            closeGapState(recordID, at: closed?.end)
            if await !gaps.isEmpty { Task { await self.transcribeGaps(of: recordID) } }
        }
        if let recordID, !capturing || discarding {
            // Nothing was heard, or the session was thrown away: no transcript is left in the library.
            await gaps?.discard()
            gapStores[recordID] = nil
            await remove(recordID)
        } else if let recordID, let index = index(of: recordID), records[index].hasRecording == true {
            records[index].hasRecording = FileManager.default.fileExists(atPath: paths.recording(records[index]).path) ? true : nil
            await persist(index)
        }
        gaps = nil; sessionConfiguration = nil; sessionKey = ""
        translator = nil
        activeRecordID = nil
        phase = .idle; levels.set(0); clockStart = nil; clockPausedAt = nil; work = nil
        libraryChanged()
        if appleSpeechStatus != .installed { await refreshAppleSpeech() }
    }

    // MARK: Losing the connection

    private func cloudSession(_ configuration: AppSettings, key: String, id: UUID) -> CloudSpeechSession {
        CloudSpeechSession(settings: configuration, key: key, onUpdate: { [weak self] update in
            await self?.apply(update, to: id, provider: .gemini)
        }, onFailure: { [weak self] error in
            Task { @MainActor in self?.cloudFailed(error, id: id) }
        })
    }

    /// A lost connection only pauses transcription; a refused key or model ends the session.
    private func cloudFailed(_ error: AppError, id: UUID) {
        guard isCapturing else { return }
        if error.isNetworkFailure {
            goOffline(id: id)
        } else {
            sessionFailure = error
            recorder?.stop()
        }
    }

    private func feedCloud(_ chunk: AudioChunk, id: UUID) async throws {
        if let cloud, !isOffline {
            do {
                try await cloud.accept(chunk)
                recentChunks.append(chunk)
                if let first = recentChunks.first, chunk.start - first.start > 5 { recentChunks.removeFirst() }
                return
            } catch let error as AppError where error.isNetworkFailure {
                goOffline(id: id)
            }
        }
        if flushRecent {
            // What was sent after the last words that came back is heard again from the file.
            flushRecent = false
            let heard = records.first { $0.id == id }?.segments.last?.end ?? 0
            for kept in recentChunks where kept.start >= heard && kept.start < chunk.start { try await keepOffline(kept, id: id) }
            recentChunks = []
        }
        try await keepOffline(chunk, id: id)
    }

    /// Keeps a chunk the service didn't hear; the stretch's row starts at its first chunk.
    private func keepOffline(_ chunk: AudioChunk, id: UUID) async throws {
        if gapStates[id]?.last.map({ $0.end != nil }) ?? true { gapStates[id, default: []].append(GapState(start: chunk.start)) }
        try await gaps?.append(chunk)
    }

    private func gapStore(_ id: UUID) -> OfflineGaps {
        if let store = gapStores[id] { return store }
        let store = OfflineGaps(folder: OfflineGaps.folder(for: id, paths: paths))
        gapStores[id] = store
        return store
    }

    private func goOffline(id: UUID) {
        guard !isOffline else { return }
        isOffline = true
        flushRecent = true
        let lost = cloud
        cloud = nil
        Task { await lost?.cancel() }
        reconnecting?.cancel()
        reconnecting = Task { [weak self] in await self?.reconnect(id: id) }
    }

    /// Tries a new connection every two seconds; once one opens, live text goes on from there and the stretch
    /// heard meanwhile is transcribed from its audio.
    private func reconnect(id: UUID) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, isCapturing, let configuration = sessionConfiguration else { return }
            let session = cloudSession(configuration, key: sessionKey, id: id)
            do {
                try await session.start()
            } catch {
                await session.cancel()
                if let error = error as? AppError, !error.isNetworkFailure {
                    sessionFailure = error
                    recorder?.stop()
                    return
                }
                continue
            }
            guard !Task.isCancelled, isCapturing else { await session.cancel(); return }
            cloud = session
            isOffline = false
            let closed = await gaps?.close()
            closeGapState(id, at: closed?.end)
            if let gaps, closed != nil {
                Task { await self.transcribeGaps(of: id, from: gaps) }
            }
            return
        }
    }

    /// Transcribes, with the file model, the audio a session heard without a connection, and puts the text in place.
    /// What can't be done now — still offline — stays for the next try.
    func transcribeGaps(of id: UUID, from given: OfflineGaps? = nil) async {
        guard !fillingGaps.contains(id) else { return }
        fillingGaps.insert(id)
        defer { fillingGaps.remove(id) }
        let store = given ?? gapStore(id)
        guard recordIDs.contains(id) else { await store.discard(); gapStores[id] = nil; return }
        var configuration = sessionConfiguration ?? settings
        configuration.speechProvider = .gemini
        // A stretch that closes while another is being filled is taken on the next pass.
        while true {
            let pending = await store.gaps
            guard !pending.isEmpty else { break }
            guard let key = try? await KeychainStore.read(endpoint: geminiEndpoint), !key.isEmpty else { markGaps(id, failed: pending); return }
            for gap in pending {
                setGap(id, start: gap.start, end: gap.end, filling: true, failed: false)
                do {
                    let samples = try await store.samples(of: gap)
                    var segments: [TranscriptSegment] = []
                    let part = 300 * 16_000
                    var offset = 0
                    while offset < samples.count {
                        let chunk = AudioChunk(samples: Array(samples[offset..<min(samples.count, offset + part)]),
                                               start: gap.start + Double(offset) / 16_000)
                        segments += try await api.transcribe(chunk, settings: configuration, key: key)
                        offset += part
                    }
                    guard let index = index(of: id) else { await store.discard(); gapStores[id] = nil; return }
                    let target = records[index].targetLanguage
                    records[index].segments.append(contentsOf: segments)
                    records[index].segments.sort { $0.start < $1.start }
                    await persist(index)
                    await store.remove(gap)
                    gapStates[id]?.removeAll { $0.start == gap.start }
                    // A translated session's missing stretch gets its translation too.
                    if let target { await translate(segments.map(\.id), in: id, target: target) }
                } catch {
                    setGap(id, start: gap.start, end: gap.end, filling: false, failed: true)
                    return
                }
            }
        }
        if gapStates[id]?.isEmpty == true { gapStates[id] = nil }
    }

    private func closeGapState(_ id: UUID, at end: Double?) {
        guard var states = gapStates[id], let last = states.indices.last, states[last].end == nil else { return }
        states[last].end = end ?? elapsedNow
        gapStates[id] = states
    }

    private func setGap(_ id: UUID, start: Double, end: Double, filling: Bool, failed: Bool) {
        var states = gapStates[id] ?? []
        if let index = states.firstIndex(where: { $0.start == start }) {
            states[index] = GapState(start: start, end: end, filling: filling, failed: failed)
        } else {
            states.append(GapState(start: start, end: end, filling: filling, failed: failed))
            states.sort { $0.start < $1.start }
        }
        gapStates[id] = states
    }

    private func markGaps(_ id: UUID, failed gaps: [OfflineGaps.Gap]) {
        for gap in gaps { setGap(id, start: gap.start, end: gap.end, filling: false, failed: true) }
    }

    /// Transcripts left with audio to transcribe when the app last stopped.
    private func findGaps() {
        let folder = paths.root.appendingPathComponent("Gaps", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        // Audio kept for a transcript that no longer exists goes.
        for name in names where UUID(uuidString: name).map({ !recordIDs.contains($0) }) ?? true {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        for id in names.compactMap(UUID.init(uuidString:)) where recordIDs.contains(id) {
            let file = OfflineGaps.folder(for: id, paths: paths).appendingPathComponent("gaps.json")
            guard let data = try? Data(contentsOf: file),
                  let gaps = try? JSONDecoder().decode([OfflineGaps.Gap].self, from: data), !gaps.isEmpty else { continue }
            gapStates[id] = gaps.map { GapState(start: $0.start, end: $0.end, failed: true) }
        }
    }

    /// Tries again for every transcript still missing a stretch, as when the app comes back to the front.
    func retryGaps() {
        for id in gapRecords where id != activeRecordID { Task { await transcribeGaps(of: id) } }
    }

    /// Apple Speech hears a language once its model is on the device; the first session in a language fetches it.
    private func prepareAppleSpeech(_ locale: String) async throws {
        var status = await NativeAppleSpeech.status(locale: locale)
        if status == .downloadRequired || status == .downloading {
            appleSpeechStatus = .downloading
            try await NativeAppleSpeech.install(locale: locale)
            status = await NativeAppleSpeech.status(locale: locale)
        }
        appleSpeechStatus = status
        switch status {
        case .installed: return
        case .unsupported: throw AppError("This language is not supported by Apple SpeechTranscriber.")
        default: throw AppError("Apple SpeechTranscriber is unavailable on this Mac.")
        }
    }

    /// Pause or Resume, as the user asks for it.
    func togglePause() {
        guard isCapturing else { return }
        pausedByInterruption = false
        setPaused(phase == .recording)
    }

    private func setPaused(_ pause: Bool) {
        guard isCapturing, pause != (phase == .paused) else { return }
        if !pause {
            // Anything that stopped the engine meanwhile — a call, a change of route — is undone first.
            do { try recorder?.resume() } catch {
                alert = .problem(LocalizedText(error: error))
                return
            }
        }
        recorder?.pause(pause)
        levels.set(0)
        if pause {
            clockPausedAt = .now
            phase = .paused
        } else {
            if let start = clockStart, let paused = clockPausedAt { clockStart = start.addingTimeInterval(Date.now.timeIntervalSince(paused)) }
            clockPausedAt = nil
            phase = .recording
        }
    }

    func stop() {
        guard isCapturing else { return }
        finishing = finishing ?? BackgroundHold("Finish transcript")
        if let paused = clockPausedAt, let start = clockStart { clockStart = start.addingTimeInterval(Date.now.timeIntervalSince(paused)) }
        clockPausedAt = .now
        phase = .finishing
        recorder?.stop()
    }

    /// Stops a start that hasn't begun listening yet.
    func cancelStart() {
        guard phase == .preparing else { return }
        work?.cancel()
    }

    /// Ends the running session and throws its transcript away.
    func discard() {
        guard busy else { return }
        finishing = finishing ?? BackgroundHold("Discard transcript")
        if let id = activeRecordID {
            abandonedTranslations.insert(id)
            lineTranslations[id]?.cancel()
        }
        discarding = true
        work?.cancel()
        recorder?.stop()
    }

    private func interrupted(began: Bool, resume: Bool) {
        guard isCapturing else { return }
        if began {
            recorder?.interrupt()
            if phase == .recording {
                pausedByInterruption = true
                setPaused(true)
            }
        } else if resume && pausedByInterruption {
            pausedByInterruption = false
            setPaused(false)
        }
    }

    /// The system's audio was restarted: the session stays paused until the user resumes it.
    private func mediaServicesReset() {
        guard isCapturing else { return }
        recorder?.mediaReset()
        pausedByInterruption = false
        setPaused(true)
    }

    private static func microphoneAllowed() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }

    /// A new session's transcript, named the way Voice Memos names a new recording; its date is beside it everywhere.
    private func createRecord(configuration: AppSettings) throws -> UUID {
        let source = AudioSource.microphone
        let model = configuration.speechProvider == .gemini ? configuration.liveSpeechModel
                                                          : AppSettings.appleSpeechModelPrefix + " · " + configuration.appleSpeechLocale
        let language = configuration.speechProvider == .appleSpeech ? Self.appleLanguage(for: configuration) : configuration.recognitionLanguage
        var record = TranscriptRecord(title: newTitle(), source: source, language: language, speechModel: model)
        if configuration.usesDirectSpeechTranslation { record.preservesTranslationRanges = true }
        record.targetLanguage = configuration.translate ? configuration.targetLanguage : nil
        record.hasRecording = configuration.keepsRecording ? true : nil
        if record.hasRecording == true { record.recordingFilename = AppPaths.recordingFilename(for: record) }
        try store.save(record)
        records.insert(record, at: 0)
        activeRecordID = record.id
        libraryChanged()
        return record.id
    }

    /// "New Recording", then "New Recording 2" and on, the first number no transcript has.
    /// "New Recording", numbered past the ones there are — counted as shown, so one named in either language counts.
    private func newTitle() -> String {
        let base = T("New Recording")
        let taken = Set(records.map(\.shownTitle))
        guard taken.contains(base) else { return base }
        var number = 2
        while taken.contains("\(base) \(number)") { number += 1 }
        return "\(base) \(number)"
    }

    private func index(of id: UUID) -> Int? { records.firstIndex { $0.id == id } }

    private func apply(_ update: CloudSpeechUpdate, to id: UUID, provider: SpeechProvider) async {
        guard let index = index(of: id) else { return }
        let save = transcript.apply(update, to: &records[index], provider: provider)
        await store(save, at: index)
    }

    private func apply(_ segments: [TranscriptSegment], partial: TranscriptSegment?, to id: UUID, provider: SpeechProvider) async {
        guard let index = index(of: id) else { return }
        let save = transcript.apply(segments, partial: partial, to: &records[index], provider: provider)
        await store(save, at: index)
        if let translator, id == activeRecordID { queueTranslations(in: id, using: translator) }
    }

    // MARK: Translating lines and writing summaries

    @MainActor private final class Flag { var isSet = false }

    /// What a transcript's lines are translated with: the settings and key of the moment they were asked for, kept
    /// with the lines so a later session's choices never reach them.
    struct LineTranslator: Sendable {
        let configuration: AppSettings
        let key: String
    }

    /// Sends each finished line — and any line whose words changed since it was translated — to the text service. At
    /// the end of a session every line counts as finished, and lines that failed get one more try.
    private func queueTranslations(in id: UUID, using translator: LineTranslator, final: Bool = false) {
        guard let index = index(of: id) else { return }
        var retries = 0
        for segment in records[index].segments where (final || segment.id != transcript.partialID) && !queuedLines.contains(segment.id) {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let current = segment.translationSource == segment.text
            guard !text.isEmpty, segment.translation == nil || !current else { continue }
            if segment.translationError != nil && current {
                // A line that failed waits for its words to change rather than going out with every update; at the end
                // a few get one more try, and Complete Translation takes the rest.
                guard final, retries < Self.retriesAtEnd else { continue }
                retries += 1
            }
            queuedLines.insert(segment.id)
            let previous = lineTranslations[id]
            lineTranslations[id] = Task { [weak self] in
                // Cancelling the newest line cancels the whole chain, down to the request in flight.
                await withTaskCancellationHandler {
                    await previous?.value
                } onCancel: {
                    previous?.cancel()
                }
                await self?.translateLine(segment.id, in: id, using: translator)
            }
        }
    }

    private static let retriesAtEnd = 5

    /// Gives a session's last lines a few seconds; whatever is still out lands on the transcript when it comes.
    private func awaitTranslations(of id: UUID, using translator: LineTranslator) async {
        queueTranslations(in: id, using: translator, final: true)
        guard let pending = lineTranslations[id] else { return }
        let landed = Flag()
        Task { @MainActor in
            await pending.value
            landed.isSet = true
        }
        // At most eight seconds, and no longer than the session lasts if it is discarded meanwhile.
        for _ in 0..<80 where !landed.isSet && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
    }

    private func translateLine(_ segmentID: UUID, in id: UUID, using translator: LineTranslator) async {
        defer { queuedLines.remove(segmentID) }
        guard !Task.isCancelled, !abandonedTranslations.contains(id), let index = index(of: id),
              let line = records[index].segments.firstIndex(where: { $0.id == segmentID }) else { return }
        let text = records[index].segments[line].text
        let context = records[index].segments[max(0, line - 3)..<line].map(\.text).joined(separator: "\n")
        let result: Result<String, Error>
        do {
            result = .success(try await api.translate(text, sourceLanguage: records[index].language, context: context,
                                                      settings: translator.configuration, key: translator.key,
                                                      vocabulary: translator.configuration.vocabularyTerms))
        } catch is CancellationError {
            return
        } catch {
            result = .failure(error)
        }
        guard !abandonedTranslations.contains(id), let index = self.index(of: id),
              let line = records[index].segments.firstIndex(where: { $0.id == segmentID }) else { return }
        switch result {
        case .success(let translation):
            records[index].segments[line].translation = translation
            records[index].segments[line].translationError = nil
        case .failure(let error):
            records[index].segments[line].translationError = LocalizedText(error: error)
        }
        records[index].segments[line].translationSource = text
        await persist(index)
    }

    /// Translates the lines of a translated transcript that have none: lines filled in after the connection came back,
    /// or lines whose translation failed. Without a key the lines wait; Complete Translation asks for it.
    func completeTranslation(_ id: UUID) async {
        guard let index = index(of: id), let target = records[index].targetLanguage, id != activeRecordID,
              !translating.contains(id) else { return }
        let missing = records[index].segments.filter { $0.translation?.isEmpty != false && $0.text.contains { !$0.isWhitespace } }
        await translate(missing.map(\.id), in: id, target: target)
    }

    /// Whether a translated transcript has lines without a translation.
    func missesTranslations(_ record: TranscriptRecord) -> Bool {
        record.targetLanguage != nil && record.segments.contains { $0.translation?.isEmpty != false && $0.text.contains { !$0.isWhitespace } }
    }

    private func translate(_ lines: [UUID], in id: UUID, target: String) async {
        guard !lines.isEmpty, !translating.contains(id) else { return }
        translating.insert(id)
        defer { translating.remove(id) }
        let hold = BackgroundHold("Translation")
        defer { hold.end() }
        var configuration = settings
        configuration.targetLanguage = target
        configuration.translate = true
        guard let key = configuration.textProvider == .gemini ? try? await KeychainStore.read(endpoint: configuration.textEndpoint) : ""
        else { return }
        let translator = LineTranslator(configuration: configuration, key: key)
        for line in lines { await translateLine(line, in: id, using: translator) }
    }

    /// Writes a transcript's summary and, unless its title was chosen by hand, a title from it.
    func summarize(_ id: UUID, settings given: AppSettings? = nil) async {
        guard let index = index(of: id), !records[index].segments.isEmpty, !summarizing.contains(id) else { return }
        summarizing.insert(id)
        defer { summarizing.remove(id) }
        let hold = BackgroundHold("Summary")
        defer { hold.end() }
        #if DEBUG
        if Self.demo { await demoSummary(id); return }
        #endif
        let configuration = given ?? settings
        let language = InterfaceLanguage.current.speechCode
        let failed = "Summary failed: "
        do {
            let key = configuration.textProvider == .gemini ? try await KeychainStore.read(endpoint: configuration.textEndpoint) : ""
            let result = try await api.summarize(records[index].fullText, language: language, settings: configuration, key: key)
            guard let index = self.index(of: id) else { return }
            var updated = records[index]
            updated.summary = result.summary
            updated.summaryLanguage = language
            if updated.error?.context == failed { updated.error = nil }
            // Only a title the app chose gives way; one typed by hand, or from before titles were told apart, stays.
            if updated.titleOrigin == .generated, let title = result.title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty {
                updated = renamed(updated, to: title, origin: .generated) ?? updated
            }
            records[index] = updated
            // Through the writer, after anything it already holds for this transcript, so the newest one wins.
            await persist(index)
            libraryChanged()
        } catch is CancellationError {
        } catch {
            guard let index = self.index(of: id) else { return }
            let problem = LocalizedText(error: error, context: failed)
            if records[index].error == nil || records[index].error?.context == failed {
                records[index].error = problem
                await persist(index)
            } else {
                // The transcript already shows a problem of its own; this one is said once.
                alert = .problem(problem)
            }
        }
    }

    private func store(_ save: LiveTranscript.Save, at index: Int) async {
        switch save {
        case .none: return
        case .now: await persist(index)
        case .soon:
            let id = records[index].id
            guard deferredSave == nil else { return }
            deferredSave = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.deferredSave = nil
                if let index = self.index(of: id) { await self.persist(index) }
            }
        }
    }

    private func persist(_ index: Int) async {
        deferredSave?.cancel(); deferredSave = nil
        let snapshot = records[index].committedSnapshot
        revision += 1
        do { try await writer.save(snapshot, revision: revision) } catch { alert = .problem(LocalizedText(error: error)) }
    }

    private func complete(_ id: UUID, status: RecordStatus, error: Error? = nil, duration: Double?) async {
        guard let index = index(of: id) else { return }
        records[index] = records[index].committedSnapshot
        if records[index].status != .completed { records[index].status = status }
        if let error { records[index].error = LocalizedText(error: error) }
        if let duration, duration > 0 { records[index].recordingDuration = duration }
        await persist(index)
        lastSavedID = id
    }

    /// The end of a session: the transcript is complete.
    private func finish(_ id: UUID, duration: Double) async {
        guard let index = index(of: id) else { return }
        records[index] = records[index].committedSnapshot
        records[index].status = .completed
        if duration > 0 { records[index].recordingDuration = duration }
        await persist(index)
        lastSavedID = id
        savedSessions += 1
    }

    // MARK: The library

    func delete(_ id: UUID) {
        guard id != activeRecordID else { return }
        Task { await remove(id) }
    }

    private func remove(_ id: UUID) async {
        records.removeAll { $0.id == id }
        libraryChanged()
        gapStates[id] = nil
        if let store = gapStores.removeValue(forKey: id) { await store.discard() }
        fillingGaps.remove(id)
        try? FileManager.default.removeItem(at: OfflineGaps.folder(for: id, paths: paths))
        do { try await writer.delete(id) } catch { alert = .problem(LocalizedText(error: error)) }
    }

    /// A record under a new title, with its recording found by name as always.
    private func renamed(_ record: TranscriptRecord, to title: String, origin: TitleOrigin) -> TranscriptRecord? {
        var record = record
        if record.hasRecording == true, !FileManager.default.fileExists(atPath: paths.recording(record).path) { record.hasRecording = nil }
        guard var renamed = try? store.rename(record, title: title, origin: origin) else { return nil }
        if renamed.recordingDirectory != nil || renamed.recordingPreviousPath != nil {
            renamed.recordingDirectory = nil
            renamed.recordingPreviousPath = nil
            try? store.save(renamed)
        }
        return renamed
    }

    func rename(_ id: UUID, title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = index(of: id), !title.isEmpty, title != records[index].title else { return }
        var record = records[index]
        // A recording removed in the Files app leaves the transcript to rename on its own.
        if record.hasRecording == true, !FileManager.default.fileExists(atPath: paths.recording(record).path) { record.hasRecording = nil }
        do {
            var renamed = try store.rename(record, title: title)
            if renamed.recordingDirectory != nil || renamed.recordingPreviousPath != nil {
                renamed.recordingDirectory = nil
                renamed.recordingPreviousPath = nil
                try store.save(renamed)
            }
            records[index] = renamed
            libraryChanged()
            // After anything the writer already holds for this transcript, so the new name is what stays on disk.
            Task { if let index = self.index(of: id) { await self.persist(index) } }
        } catch { alert = .problem(LocalizedText(error: error)) }
    }
}
#if DEBUG
/// Sample content for screenshots and checks in the simulator, which has no Apple Speech and must never use a real key:
/// the solar-panel lecture the other platforms' pictures show, and a made-up library. Debug builds only.
extension AppModel {
    static var demo: Bool { UserDefaults.standard.bool(forKey: "AltranscribeDemo") }

    private static let lecture: [(Double, Double, String, String)] = [
        (0.0, 1.7, "Good morning, everyone.", "大家早上好。"),
        (2.4, 7.6, "Today we will look at how solar panels turn sunlight into electricity.", "今天我们将探讨太阳能电池板如何将阳光转化为电能。"),
        (9.1, 15.2, "Each panel is made of many small cells, and every cell contains a thin layer of silicon.",
         "每个电池板都由许多小单元组成，每个单元都包含一层薄薄的硅。"),
        (16.3, 22.1, "When sunlight hits the silicon, it knocks electrons loose and creates an electric current.",
         "当阳光照射到硅上时，它会使电子脱离并产生电流。"),
        (23.2, 29.4, "An inverter then changes this direct current into the alternating current we use at home.",
         "然后，逆变器将这种直流电转换为我们在家里使用的交流电。"),
        (30.6, 35.8, "Next week, we will look at how batteries store this energy.", "下周，我们将探讨电池如何储存这些电能。"),
    ]

    fileprivate func runDemo(_ configuration: AppSettings) async {
        guard let id = try? createRecord(configuration: configuration) else { phase = .idle; return }
        try? await Task.sleep(for: .milliseconds(700))
        clockStart = .now; clockPausedAt = nil
        phase = .recording
        let levels = self.levels
        let meter = Task.detached {
            var step = 0.0
            while !Task.isCancelled {
                step += 0.35
                levels.set(Float(0.45 + 0.35 * sin(step) * sin(step * 0.37)))
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        let offline = UserDefaults.standard.bool(forKey: "AltranscribeDemoOffline")
        lines: for (index, (start, end, text, translation)) in Self.lecture.enumerated() {
            while elapsedNow < start || phase == .paused {
                if phase == .finishing || phase == .idle || discarding { break lines }
                try? await Task.sleep(for: .milliseconds(100))
            }
            if offline && index == 3 {
                // The connection goes for one sentence; its text arrives later from the recording.
                isOffline = true
                gapStates[id] = [GapState(start: start)]
                while elapsedNow < Self.lecture[4].0 - 0.5 {
                    if phase == .finishing || phase == .idle || discarding { break lines }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                isOffline = false
                closeGapState(id, at: end)
                setGap(id, start: start, end: end, filling: true, failed: false)
                Task { [self] in
                    try? await Task.sleep(for: .seconds(3))
                    var segment = TranscriptSegment(start: start, end: end, text: text)
                    if configuration.translate { segment.translation = translation }
                    if let index = self.index(of: id) {
                        records[index].segments.append(segment)
                        records[index].segments.sort { $0.start < $1.start }
                        await persist(index)
                    }
                    gapStates[id] = nil
                }
                continue
            }
            let words = text.split(separator: " ")
            var segment = TranscriptSegment(start: start, end: start, text: "")
            let step = (end - start) / Double(words.count)
            for count in 1...words.count {
                while phase == .paused { try? await Task.sleep(for: .milliseconds(100)) }
                if phase == .finishing || phase == .idle || discarding { break lines }
                segment.text = words.prefix(count).joined(separator: " ")
                segment.end = start + step * Double(count)
                await apply([], partial: segment, to: id, provider: .appleSpeech)
                try? await Task.sleep(for: .seconds(step))
            }
            if configuration.translate { segment.translation = translation }
            await apply([segment], partial: nil, to: id, provider: .appleSpeech)
        }
        while (phase == .recording || phase == .paused) && !discarding { try? await Task.sleep(for: .milliseconds(100)) }
        meter.cancel()
        if discarding {
            await remove(id)
        } else {
            await finish(id, duration: elapsedNow)
            if configuration.summarize { Task { await self.summarize(id, settings: configuration) } }
        }
        activeRecordID = nil
        phase = .idle; levels.set(0); clockStart = nil; clockPausedAt = nil; work = nil
        libraryChanged()
    }

    /// The lecture's summary and title, as a text model would write them.
    fileprivate func demoSummary(_ id: UUID) async {
        try? await Task.sleep(for: .seconds(2))
        guard let index = index(of: id) else { return }
        let zh = InterfaceLanguage.current == .simplifiedChinese
        var updated = records[index]
        updated.summary = zh
            ? "- 太阳能板由许多小单元组成，每个单元含一层薄薄的硅。\n- 阳光使硅中的电子脱离，产生直流电。\n- 逆变器把直流电转换为家用的交流电。\n- 下周讲电池如何储存这些电能。"
            : "- Solar panels are made of many small cells, each with a thin layer of silicon.\n- Sunlight knocks electrons loose in the silicon and creates a direct current.\n- An inverter turns it into the alternating current used at home.\n- Next week: how batteries store this energy."
        updated.summaryLanguage = zh ? "zh" : "en"
        if (updated.titleOrigin ?? .generated) == .generated {
            updated = renamed(updated, to: zh ? "太阳能板发电原理简介" : "How Solar Panels Generate Electricity", origin: .generated) ?? updated
        }
        records[index] = updated
        await persist(index)
        libraryChanged()
    }

    /// A library to look at, written once into an empty store.
    fileprivate func seedSampleLibrary() {
        guard UserDefaults.standard.bool(forKey: "AltranscribeSampleLibrary"), records.isEmpty else { return }
        let zh = InterfaceLanguage.current == .simplifiedChinese
        let now = Date.now
        func day(_ ago: Int, _ hour: Int, _ minute: Int) -> Date {
            // Today's sample is from earlier in the hour, whatever the time is.
            if ago == 0 { return now.addingTimeInterval(-Double(minute) * 60) }
            let base = Calendar.current.date(byAdding: .day, value: -ago, to: now) ?? now
            return Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: base) ?? base
        }
        let library: [(Int, Int, Int, Double, String, String)] = [
            (0, 0, 40, 36.4, "How Solar Panels Generate Electricity", "太阳能板发电原理简介"),
            (1, 14, 30, 31 * 60 + 8, "Weekly team sync", "每周团队例会"),
            (1, 10, 5, 52 * 60 + 41, "Linear algebra: eigenvalues", "线性代数：特征值"),
            (2, 16, 20, 44 * 60 + 10, "Podcast: the story of the transistor", "播客：晶体管的故事"),
            (4, 11, 0, 74 * 60 + 3, "Thermodynamics lecture 7", "热力学 第 7 讲"),
            (5, 15, 45, 18 * 60 + 26, "Design review notes", "设计评审记录"),
            (10, 9, 30, 36 * 60 + 52, "User interview: onboarding", "用户访谈：新手引导"),
            (45, 13, 0, 61 * 60 + 15, "Guest lecture: urban planning", "客座讲座：城市规划"),
        ]
        for (index, item) in library.enumerated() {
            var record = TranscriptRecord(title: zh ? item.5 : item.4, source: .microphone, language: "en", speechModel: "gemini-transcribe-live-1")
            record.createdAt = day(item.0, item.1, item.2)
            record.status = index == 3 ? .interrupted : .completed
            record.recordingDuration = item.3
            if index == 0 {
                record.segments = Self.lecture.map { line in
                    var segment = TranscriptSegment(start: line.0, end: line.1, text: line.2)
                    segment.translation = line.3
                    return segment
                }
                record.targetLanguage = "zh"
            } else {
                record.segments = [TranscriptSegment(start: 0, end: 4, text: "…"), TranscriptSegment(start: item.3 - 4, end: item.3, text: "…")]
            }
            try? store.save(record)
        }
        records = (try? store.load().records) ?? []
    }
}
#endif
