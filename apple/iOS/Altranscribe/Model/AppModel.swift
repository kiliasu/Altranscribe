import AVFoundation
import FoundationModels
import Network
import Observation
import Synchronization
import UIKit
import UniformTypeIdentifiers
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
    /// Moves a transcript's file to `file`, out of the library, after the saves asked for before it; later ones are let go.
    func setAside(_ id: UUID, to file: URL) throws {
        let manager = FileManager.default
        try manager.moveItem(at: store.paths.records.appendingPathComponent("\(id).json"), to: file)
        deleted.insert(id)
    }
    /// Takes a transcript set aside back into the library, its saves written again.
    func takeBack(_ id: UUID, from file: URL) throws {
        try FileManager.default.moveItem(at: file, to: store.paths.records.appendingPathComponent("\(id).json"))
        deleted.remove(id)
    }
    /// A transcript under a new title, its recording renamed with it; off the main thread, since a long transcript is
    /// written out more than once on the way.
    func rename(_ record: TranscriptRecord, title: String, origin: TitleOrigin) throws -> TranscriptRecord {
        guard !deleted.contains(record.id) else { return record }
        var renamed = try store.rename(record, title: title, origin: origin)
        // The recording is found by its name in the Recordings folder, whose full path changes with each update.
        if renamed.recordingDirectory != nil || renamed.recordingPreviousPath != nil {
            renamed.recordingDirectory = nil
            renamed.recordingPreviousPath = nil
            try store.save(renamed)
        }
        return renamed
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
    /// What only Settings can mend: the microphone, the local network.
    var opensSettings: Bool {
        switch self {
        case .microphone: true
        case .problem(let text): text.key == Self.localNetwork
        }
    }
    /// The sentence for a server on the local network the system keeps the app from.
    static let localNetwork = "Allow Local Network access in Settings."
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
    /// The services with a key saved, once the Keychain has been looked at.
    private(set) var savedKeys: Set<KeyService> = []
    private(set) var keysLooked = false
    /// Whether the server of one's own has a key saved: it may not want one.
    private(set) var customKeySaved = false
    private(set) var appleSpeechStatus: AppleSpeechStatus = .checking
    /// The languages Apple Speech hears on this device, once known.
    private(set) var appleSpeechLanguages: Set<String>?

    @ObservationIgnored private var recorder: Recorder?
    @ObservationIgnored private var cloud: CloudSpeechSession?
    @ObservationIgnored private let appleSpeech = NativeAppleSpeech()
    @ObservationIgnored private var transcript = LiveTranscript(direct: nil)
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var deferredSave: Task<Void, Never>?
    @ObservationIgnored private var revision: UInt64 = 0
    @ObservationIgnored private var discarding = false
    /// Set when an interruption paused the session, so its end resumes only what the interruption stopped.
    @ObservationIgnored private var pausedByInterruption = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    /// For each transcript, the last of the changes to its files — a rename, its audio being kept — waiting their turn.
    @ObservationIgnored private var fileChanges: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let api: APIClient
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
    /// Transcripts being translated into another language, and how many of their lines are back.
    private(set) var retranslating: [UUID: LineProgress] = [:]
    /// The running session's translator, when its lines go through the text service one by one.
    @ObservationIgnored private var translator: LineTranslator?
    /// Whether the running session translates as it listens.
    @ObservationIgnored private var sessionDirect = false
    /// Who does the running session's work, as it was started: Settings may choose others meanwhile. It stays when the
    /// session ends, for its page to close with.
    private(set) var sessionChain: ModelChain?
    /// Each transcript's lines are translated one after another: the newest task of its chain.
    @ObservationIgnored private var lineTranslations: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var queuedLines: Set<UUID> = []
    /// Transcripts thrown away while lines of theirs were still waiting.
    @ObservationIgnored private var abandonedTranslations: Set<UUID> = []
    /// Whether the running session's lines can't reach the text service just now.
    private(set) var translationOffline = false
    /// When the running session's connection opened, how long its last reconnection waited, and how many connections in
    /// a row the service turned down soon after they opened.
    @ObservationIgnored private var connectedAt: ContinuousClock.Instant?
    @ObservationIgnored private var reconnectWait: Double = 2
    @ObservationIgnored private var rejections = 0
    /// Transcripts whose failed lines are being tried again in the background.
    private var retryingTranslations: Set<UUID> = []
    /// The key the text service last accepted, so it is looked at once, not before every session.
    @ObservationIgnored private var acceptedTextKey: String?
    @ObservationIgnored private let network = NWPathMonitor()
    @ObservationIgnored private var online = true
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

    init(paths: AppPaths = AppModel.defaultPaths, api: APIClient = APIClient(keylessServers: true)) {
        KeychainStore.service = "app.altranscribe.ios.api"
        self.paths = paths
        self.api = api
        store = RecordStore(paths: paths)
        writer = RecordWriter(store: store)
        // Decided once: settings an earlier version saved keep their Summary as it was; a new install's follows the text
        // model until it is chosen.
        if UserDefaults.standard.object(forKey: Self.summaryDefaultDecidedKey) == nil {
            if FileManager.default.fileExists(atPath: paths.settings.path) { UserDefaults.standard.set(true, forKey: Self.summaryChosenKey) }
            UserDefaults.standard.set(true, forKey: Self.summaryDefaultDecidedKey)
        }
        let saved = (try? store.loadSettings()) ?? AppSettings()
        // Before the saved addresses are read back: whether a Tailscale number may be one of them.
        APIEndpoint.tailscaleHTTP = saved.allowsTailscaleHTTP == true
        settings = Self.adapted(saved)
        try? paths.prepare()
        #if DEBUG
        DebugMetrics.note("model init")
        #endif
        let loaded = try? store.load()
        records = loaded?.records ?? []
        #if DEBUG
        DebugMetrics.note("loaded \(records.count) transcripts, \(records.reduce(0) { $0 + $1.segments.count }) lines")
        #endif
        // Audio, gaps and copies that belong to no transcript are cleared only when every transcript was read: one
        // that couldn't be read this time may be back at the next launch, and its audio with it.
        let readAll = loaded?.unreadable == 0
        #if DEBUG
        seedSampleLibrary()
        if let target = UserDefaults.standard.string(forKey: "AltranscribeDemoTranslate") {
            settings.speechProvider = .gemini
            translationTarget = target.isEmpty || target == "off" ? nil : target
        }
        // Screenshots: the language listened for chosen by hand.
        if let heard = UserDefaults.standard.string(forKey: "AltranscribeDemoLanguage") { settings.sourceLanguage = heard }
        seedDemoFiles()
        if UserDefaults.standard.object(forKey: "AltranscribeDemoSummary") != nil {
            settings.summarize = UserDefaults.standard.bool(forKey: "AltranscribeDemoSummary")
        }
        #endif
        refreshPermissions()
        keepRecordingsInPlace()
        libraryChanged()
        completeSetAsides()
        findGaps(sweeping: readAll)
        requeueFiles(sweeping: readAll)
        recoverRecordings(sweeping: readAll)
        keepShownTranslations()
        purgeRecentlyDeleted()
        network.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.connectionChanged(online) }
        }
        network.start(queue: DispatchQueue(label: "app.altranscribe.network", qos: .utility))
        #if DEBUG
        followDemoNetwork()
        #endif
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
        observers.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.terminating() }
        })
        saveSettingsIfNeeded()
    }

    /// Transcripts in the app's own storage; recordings in Documents, where the Files app shows them.
    static var defaultPaths: AppPaths {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return AppPaths(recordings: documents.appendingPathComponent("Recordings", isDirectory: true))
    }

    /// Set once the person picks a text model, after which it no longer follows the keys saved.
    static let textModelChosenKey = "textModelPicked"

    /// The engines a phone or tablet has: OpenAI and Gemini online, and Apple's speech recognition on the device.
    static let engines: [SpeechProvider] = [.compatible, .gemini, .appleSpeech]

    /// Settings made on another platform or by an earlier version, brought to what this app offers. A first launch
    /// uses Apple Speech, which works without a key, where the device has it.
    private static func adapted(_ saved: AppSettings) -> AppSettings {
        var settings = saved
        if !engines.contains(settings.speechProvider) { settings.speechProvider = .appleSpeech }
        // OpenAI is the one server speech goes to besides Gemini.
        settings.speechBaseURL = TextService.openAIAddress
        if settings.textService == .ollama { settings.switchTextService(to: .gemini) }
        if settings.textProvider == .apple, SystemLanguageModel.default.availability == .unavailable(.deviceNotEligible) {
            settings.switchTextService(to: .gemini)
        }
        if settings.textProvider != .apple && settings.textService != .custom && settings.effectiveTextModel.isEmpty {
            settings.textModel = settings.textModelPresets.first ?? ""
        }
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
        do { try store.saveSettings(settings); savedSettings = settings } catch { alert = .problem(Self.storageProblem(error)) }
    }

    private func settingsChanged(from old: AppSettings) {
        APIEndpoint.tailscaleHTTP = settings.allowsTailscaleHTTP == true
        if old.textService != settings.textService || old.effectiveTextModel != settings.effectiveTextModel
            || old.textBaseURL != settings.textBaseURL {
            followTextModel()
        }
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
    nonisolated static func languageName(_ code: String) -> String {
        AppSettings.languages.first { $0.0 == code }?.1 ?? code
    }

    /// Turns translation on into a language, or off. OpenAI and Gemini translate as they listen, unless the LLM is
    /// chosen to; Apple Speech's lines are translated one by one by the LLM.
    func translate(to target: String?) { translationTarget = target }

    /// Whether this session translates as it listens, with OpenAI's or Gemini's live translation model.
    var translatesDirectly: Bool { settings.usesDirectSpeechTranslation }

    /// Whether the next session's speech model translates as it listens, or the LLM does, line by line.
    var translatesWithEngine: Bool {
        get { settings.cloudDirectTranslation ?? true }
        set { settings.cloudDirectTranslation = newValue ? nil : false }
    }

    /// Whether the speech model can translate as it listens: OpenAI's and Gemini's can, Apple Speech's can't.
    var speechModelTranslates: Bool { settings.usesCloudLive }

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
    /// A language in the device's own region when Apple Speech has it there — English as spoken in Britain, Spanish
    /// in Mexico — and otherwise in the region it is most spoken in. Chinese stays in the characters the app writes.
    static func appleLocale(forLanguage code: String) -> String {
        if code != "zh", let region = Locale.current.region?.identifier, offeredAppleLocales.contains(code + "-" + region) {
            return code + "-" + region
        }
        return appleLocales[code] ?? "en-US"
    }
    /// The device region's locales Apple Speech is to use here, once asked.
    private static var offeredAppleLocales: Set<String> = []

    // MARK: Keys and engines

    /// Where a server of one's own is, kept while another text model is in use.
    var customAddress: String {
        (settings.textService == .custom ? settings.textBaseURL : settings.customTextBaseURL ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func hasKey(_ service: KeyService) -> Bool { savedKeys.contains(service) }

    func refreshKeys() async {
        let waitedForText = keysLooked && needsTextKey
        defer {
            // The LLM's key just saved: lines that waited for it go out.
            if waitedForText, !needsTextKey { retryFailedTranslations() }
        }
        var saved = Set<KeyService>()
        for service in KeyService.allCases where (try? await KeychainStore.contains(endpoint: service.endpoint)) == true {
            saved.insert(service)
        }
        let custom = customAddress
        let customSaved = custom.isEmpty ? false : (try? await KeychainStore.contains(endpoint: custom)) == true
        customKeySaved = customSaved
        savedKeys = saved
        keysLooked = true
        followKeys()
        followTextModel()
    }

    /// Set once Summary is turned on or off by hand; until then it follows whether a text model can write one.
    private static let summaryChosenKey = "summaryPicked"
    private static let summaryDefaultDecidedKey = "summaryDefaultDecided"

    /// Summary as the session menu turns it: a choice from then on.
    var summaryOn: Bool {
        get { settings.summarize }
        set {
            UserDefaults.standard.set(true, forKey: Self.summaryChosenKey)
            settings.summarize = newValue
        }
    }

    /// Until Summary is chosen it is on whenever a text model can write one — a service whose key is saved, a server of
    /// one's own with a model, Apple Intelligence ready — and off otherwise. Translation starts off either way.
    private func followTextModel() {
        #if DEBUG
        if Self.demo { return }
        #endif
        guard keysLooked, !UserDefaults.standard.bool(forKey: Self.summaryChosenKey) else { return }
        let usable = switch settings.textService {
        case .appleIntelligence: offersAppleIntelligence
        case .custom, .ollama: !customAddress.isEmpty && !settings.effectiveTextModel.isEmpty
        default: !needsTextKey && !settings.effectiveTextModel.isEmpty
        }
        if settings.summarize != usable { settings.summarize = usable }
    }

    /// Until a text model is picked it follows the keys: one of a service whose key is saved, never Apple Intelligence.
    private func followKeys() {
        guard !UserDefaults.standard.bool(forKey: Self.textModelChosenKey),
              let service = KeyService.defaultText(saved: savedKeys, speech: settings.speechProvider,
                                                   current: KeyService.of(text: settings)) else { return }
        settings.switchTextService(to: service.textService)
    }

    /// Saves a service's key, for both the speech model and the LLM it may be. It changes neither: each is chosen in
    /// Settings, and until the LLM is it follows the keys.
    func saveKey(_ key: String, for service: KeyService) async -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }
        do {
            try await KeychainStore.save(key, endpoint: service.endpoint)
            await refreshKeys()
            return true
        } catch {
            alert = .problem(LocalizedText(error: error))
            return false
        }
    }

    func removeKey(for service: KeyService) async {
        do { try await KeychainStore.save("", endpoint: service.endpoint) } catch { alert = .problem(LocalizedText(error: error)) }
        await refreshKeys()
    }

    /// The key of a server of one's own, for one that asks for it; an empty one removes it.
    func saveCustomKey(_ key: String) async {
        let address = customAddress
        guard !address.isEmpty else { return }
        do { try await KeychainStore.save(key.trimmingCharacters(in: .whitespacesAndNewlines), endpoint: address) } catch {
            alert = .problem(LocalizedText(error: error))
        }
        await refreshKeys()
    }

    /// The settings a session starts with: OpenAI and Gemini translate as they listen, or through the text model as
    /// chosen; Apple Speech's lines go through the text model.
    var sessionSettings: AppSettings { settings }

    /// The speech model's service when its key isn't saved: the one key a session or a file can't do without. The
    /// LLM's is asked for where it is needed — a line to translate, a summary — and its absence said in the language
    /// menu beforehand.
    func missingSpeechKey(_ configuration: AppSettings) -> KeyService? {
        Self.missingSpeechKey(configuration, saved: savedKeys)
    }

    static func missingSpeechKey(_ configuration: AppSettings, saved: Set<KeyService>) -> KeyService? {
        KeyService.of(speech: configuration.speechProvider).flatMap { saved.contains($0) ? nil : $0 }
    }

    /// Whether the key sheet lets the person choose the service: it asks for the text model's key, and no text model
    /// was picked yet.
    func offersTextChoice(for followUp: KeyFollowUp) -> Bool {
        switch followUp {
        case .addKey, .chooseEngine: return false
        default:
            return !UserDefaults.standard.bool(forKey: Self.textModelChosenKey)
                && keyToAsk(for: followUp) != KeyService.of(speech: settings.speechProvider)
        }
    }

    /// The text model chosen by its service, as the key sheet offers it: the service's first model, from now on picked.
    func pickTextService(_ service: KeyService) {
        UserDefaults.standard.set(true, forKey: Self.textModelChosenKey)
        if KeyService.of(text: settings) != service { settings.switchTextService(to: service.textService) }
    }

    /// The key the key sheet asks for, for what is to follow it.
    func keyToAsk(for followUp: KeyFollowUp) -> KeyService {
        switch followUp {
        case .summarize, .translate, .translateInto: return KeyService.of(text: settings) ?? .gemini
        case .pickFiles, .pickPhotos, .importFiles: return missingSpeechKey(pickSettings) ?? .gemini
        case .none, .start: return missingSpeechKey(sessionSettings) ?? KeyService.of(text: settings) ?? .gemini
        case .addKey(let service): return service
        case .chooseEngine(let provider): return KeyService.of(speech: provider) ?? .gemini
        }
    }

    func refreshAppleSpeech() async {
        appleSpeechStatus = await NativeAppleSpeech.status(locale: settings.appleSpeechLocale)
        if appleSpeechStatus == .unavailable {
            // A device without Apple Speech transcribes online, with a service whose key is saved.
            if settings.speechProvider == .appleSpeech {
                settings.speechProvider = KeyService.allCases.first { savedKeys.contains($0) && $0.speechProvider != nil }?.speechProvider ?? .gemini
            }
        } else if appleSpeechLanguages == nil {
            let offered = Set(await NativeAppleSpeech.supportedLocales())
            appleSpeechLanguages = offered
            // A language goes to the device's region where Apple Speech has it there — unless only its usual locale is
            // on the device already, so no session waits for a download it didn't need.
            var regional: Set<String> = []
            if let region = Locale.current.region?.identifier {
                for (code, usual) in Self.appleLocales where code != "zh" && offered.contains(code + "-" + region) && usual != code + "-" + region {
                    let local = code + "-" + region
                    let localReady = await NativeAppleSpeech.status(locale: local) == .installed
                    let usualReady = await NativeAppleSpeech.status(locale: usual) == .installed
                    if localReady || !usualReady { regional.insert(local) }
                }
            }
            Self.offeredAppleLocales = regional
            // The device's region may have a voice of its own: the session's locale follows it.
            let locale = Self.appleLocale(for: settings)
            if settings.appleSpeechLocaleID != locale { settings.appleSpeechLocaleID = locale }
        }
    }

    /// Whether this device has Apple Speech at all.
    var offersAppleSpeech: Bool { appleSpeechStatus != .unavailable }

    /// The speech model chosen in Settings; each service keeps the models chosen for it.
    func chooseEngine(_ provider: SpeechProvider) {
        settings.speechProvider = provider
    }

    /// The speech models a session can run on here, as Settings and the language menu offer them: OpenAI and Gemini
    /// online, then Apple Speech where the device has it — still listed while it is the one chosen.
    var speechEngines: [SpeechProvider] {
        Self.engines.filter { $0 != .appleSpeech || offersAppleSpeech || settings.speechProvider == .appleSpeech }
    }

    /// The speech model picked from the language menu: one whose key isn't saved asks for it first, and is chosen once
    /// the key is; without one, the one before stays.
    func pick(engine provider: SpeechProvider) {
        guard provider != settings.speechProvider else { return }
        if keysLooked, let service = KeyService.of(speech: provider), !savedKeys.contains(service) {
            requestKey(then: .chooseEngine(provider))
        } else {
            chooseEngine(provider)
        }
    }

    /// What would stop the next session or leave it short, as the language menu says it and mends it.
    enum SetupIssue: Hashable {
        case key(KeyService)
        case microphone
        case appleSpeech(String)

        /// The thing to do about it, in words.
        var action: String {
            switch self {
            case .key(let service): T("Add %@ API Key…", service.title)
            case .microphone: T("Allow Microphone…")
            case .appleSpeech(let code): T("Download %@", AppModel.languageName(code))
            }
        }
    }

    /// The speech model's key, the microphone, Apple Speech's language not on the device yet, and the LLM's key when a
    /// translation or the summary needs it: in that order, each once. None while the keys haven't been looked at.
    var setupIssues: [SetupIssue] {
        #if DEBUG
        if Self.demo { return [] }
        #endif
        guard keysLooked else { return [] }
        var issues: [SetupIssue] = []
        if let speech = missingSpeechKey(sessionSettings) { issues.append(.key(speech)) }
        if microphoneDenied { issues.append(.microphone) }
        if settings.speechProvider == .appleSpeech, appleSpeechStatus == .downloadRequired {
            issues.append(.appleSpeech(Self.appleLanguage(for: settings)))
        }
        if sessionSettings.needsTextModel(live: true), let text = KeyService.of(text: sessionSettings),
           !savedKeys.contains(text), !issues.contains(.key(text)) {
            issues.append(.key(text))
        }
        return issues
    }

    func fix(_ issue: SetupIssue) {
        switch issue {
        case .key(let service):
            requestKey(then: .addKey(service))
        case .microphone:
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        case .appleSpeech:
            let locale = settings.appleSpeechLocale
            appleSpeechStatus = .downloading
            Task {
                do { try await NativeAppleSpeech.install(locale: locale) } catch {
                    if !(error is CancellationError) { alert = .problem(LocalizedText(error: error)) }
                }
                await refreshAppleSpeech()
            }
        }
    }

    /// Whether the microphone was turned down, as Settings has it; looked at on launch and each time the app comes back.
    private(set) var microphoneDenied = false
    func refreshPermissions() {
        let denied = AVAudioApplication.shared.recordPermission == .denied
        if microphoneDenied != denied { microphoneDenied = denied }
    }

    /// Whether a session needs a key that isn't saved before it can start: its speech model's.
    var needsKey: Bool {
        #if DEBUG
        if Self.demo { return false }
        #endif
        return keysLooked && missingSpeechKey(sessionSettings) != nil
    }

    /// Whether the text model is a service's with no key saved to call it with.
    var needsTextKey: Bool {
        #if DEBUG
        if Self.demo { return false }
        #endif
        return KeyService.of(text: settings).map { !savedKeys.contains($0) } ?? false
    }

    /// What to do once the key asked for is saved.
    enum KeyFollowUp: Equatable {
        case none, start, pickFiles, pickPhotos, importFiles([URL]), summarize(UUID), translate(UUID), translateInto(UUID, String)
        /// A key the language menu asked for, and the speech model picked there that needs one.
        case addKey(KeyService), chooseEngine(SpeechProvider)
    }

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
        if !keysLooked || missingSpeechKey(sessionSettings) != nil { return false }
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
        var configuration = sessionSettings
        // Listening and translating at once, OpenAI and Gemini hear any language: the Language choice, hidden then,
        // doesn't apply to the session, nor to the stretches transcribed after a lost connection.
        if configuration.usesDirectSpeechTranslation { configuration.sourceLanguage = "auto" }
        phase = .preparing
        discarding = false
        pausedByInterruption = false
        isOffline = false
        sessionFailure = nil
        lastSavedID = nil
        recentChunks = []
        flushRecent = false
        translator = nil
        translationOffline = false
        sessionDirect = configuration.usesDirectSpeechTranslation
        sessionChain = ModelChain(configuration)
        transcript = LiveTranscript(direct: configuration.usesDirectSpeechTranslation ? configuration.liveSpeechModel : nil)
        work = Task { [self] in await run(configuration) }
    }

    private func run(_ configuration: AppSettings) async {
        #if DEBUG
        if Self.demo { await runDemo(configuration); return }
        #endif
        var recordID: UUID?, capturing = false
        // The model that translates lines, being made ready; a summary to write once the session's audio is in place.
        var preparing: Task<Void, Never>?, summary: AppSettings?
        do {
            guard await Self.microphoneAllowed() else {
                alert = .microphone
                phase = .idle; work = nil
                return
            }
            let key = configuration.usesCloudLive ? try await KeychainStore.read(endpoint: configuration.speechEndpoint) : ""
            if configuration.speechProvider == .appleSpeech { try await prepareAppleSpeech(configuration.appleSpeechLocale) }
            try Task.checkCancellation()
            let id = try createRecord(configuration: configuration)
            recordID = id
            // The microphone first, so nothing said while the services answer is lost: what it hears waits in the
            // recorder's stream until the engine takes it.
            let recorder = Recorder()
            self.recorder = recorder
            let url = records.first { $0.id == id }.flatMap { $0.hasRecording == true ? RecordingFile.working(id, paths: paths) : nil }
            let levels = self.levels
            let chunks = try recorder.start(chunkSeconds: configuration.liveChunkSeconds, recording: url,
                                            reducesNoise: configuration.microphoneVoiceProcessing == true) { progress in
                levels.set(progress.level)
            }
            capturing = true
            clockStart = .now; clockPausedAt = nil
            phase = .recording
            #if DEBUG
            DebugMetrics.watch { [weak self] in
                guard let self, let record = self.activeRecord else { return nil }
                return "recording \(Int(self.elapsedNow)) s, \(record.segments.count) lines"
            }
            #endif
            if configuration.translate && !configuration.usesDirectSpeechTranslation {
                // The model that translates the lines is asked once the session listens; lines heard meanwhile go out as
                // soon as it answers. A refusal is said, and the session goes on untranslated.
                preparing = Task { await self.prepareTranslator(configuration, for: id) }
            }
            if configuration.usesCloudLive {
                sessionKey = key
                sessionConfiguration = configuration
                gaps = gapStore(id)
                let session = cloudSession(configuration, key: key, id: id)
                rejections = 0
                reconnectWait = 2
                do {
                    try await session.start()
                    cloud = session
                    connectedAt = .now
                } catch let error as AppError where !error.isNetworkFailure {
                    // Turned down rather than out of reach — the key, the model, the request: nothing is kept, and the
                    // reason is said.
                    await session.cancel()
                    capturing = false
                    throw error
                } catch is CancellationError {
                    await session.cancel()
                    throw CancellationError()
                } catch {
                    // No connection yet: the session listens offline and connects when it can.
                    await session.cancel()
                    startOffline(id: id)
                }
            } else {
                try await appleSpeech.load(locale: configuration.appleSpeechLocale)
                try await appleSpeech.startLive(vocabulary: configuration.vocabulary, onUpdate: { [weak self] update in
                    await self?.apply(update.finalized, partial: update.partial, to: id, provider: .appleSpeech)
                }, onFailure: { [weak self] in await self?.recorder?.stop() })
            }
            try Task.checkCancellation()
            for try await chunk in chunks {
                if configuration.usesCloudLive { try await feedCloud(chunk, id: id) } else { try await appleSpeech.acceptLive(chunk) }
            }
            phase = .finishing
            reconnecting?.cancel(); reconnecting = nil
            // The audio is kept before anything else is waited for, so a title written later names the file there.
            await keepRecording(id)
            if let sessionFailure { throw sessionFailure }
            if let cloud {
                do {
                    let confirmed = try await cloud.finish()
                    let warning = await cloud.warning
                    if let warning, let index = index(of: id) { records[index].error = warning.message }
                    // The service left the end incomplete — not merely unacknowledged, as a settled reply can be: what it
                    // showed is kept, and what it didn't answer is a gap.
                    if !confirmed && warning != nil { breakOff(id) }
                } catch let error as AppError where error.isNetworkFailure
                            || error.message.key == "Cloud speech ended before all audio was confirmed. The received text was retained." {
                    // The connection went at the very end, or the end was never confirmed: the same.
                    breakOff(id)
                }
            } else if configuration.speechProvider == .appleSpeech {
                try await appleSpeech.finishLive()
            }
            try Task.checkCancellation()
            // A session stopped within seconds still gets the translator it was making ready.
            await preparing?.value
            try Task.checkCancellation()
            if let translator, !waitsForScreen(translator.configuration) {
                await awaitTranslations(of: id, using: translator)
                try Task.checkCancellation()
            }
            await finish(id, duration: recorder.duration)
            if translator != nil { retryTranslations(of: id) }
            if configuration.summarize { summary = configuration }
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
                for kept in recentChunks where kept.start + kept.duration > heard { try? await keepOffline(kept, id: recordID) }
                recentChunks = []
            }
            let closed = await gaps.close()
            closeGapState(recordID, at: closed?.end)
            if await !gaps.isEmpty { Task { await self.transcribeGaps(of: recordID) } }
        }
        // Once any stretch heard offline is known: the summary waits for its text.
        if let recordID, let summary, !discarding {
            let hold = BackgroundHold("Summary")
            Task {
                await self.summarize(recordID, settings: summary, automatic: true)
                hold.end()
            }
        }
        if let recordID, !capturing || discarding {
            // Nothing was heard, or the session was thrown away: no transcript is left in the library.
            await gaps?.discard()
            gapStores[recordID] = nil
            await remove(recordID)
        } else if let recordID {
            await keepRecording(recordID)
            if let index = index(of: recordID), records[index].hasRecording == true {
                records[index].hasRecording = FileManager.default.fileExists(atPath: paths.recording(records[index]).path) ? true : nil
                await persist(index)
            }
        }
        gaps = nil; sessionConfiguration = nil; sessionKey = ""
        translator = nil
        activeRecordID = nil
        phase = .idle; levels.set(0); clockStart = nil; clockPausedAt = nil; work = nil
        libraryChanged()
        if appleSpeechStatus != .installed { await refreshAppleSpeech() }
    }

    // MARK: The recording

    /// A change to a transcript's files, after the ones asked for before it and from the transcript as they left it:
    /// two renames close together never both start from the old name, and a recording is never named by a stale copy.
    private func inOrder<Value: Sendable>(for id: UUID, _ change: @escaping @MainActor () async -> Value) async -> Value {
        let previous = fileChanges[id]
        let task = Task { @MainActor () -> Value in
            await previous?.value
            return await change()
        }
        let link = Task { @MainActor in _ = await task.value }
        fileChanges[id] = link
        let value = await task.value
        if fileChanges[id] == link { fileChanges[id] = nil }
        return value
    }

    /// A session's audio, from the stream it was written in as it was heard, into the transcript's recording in the
    /// Recordings folder, under the transcript's name as it is now. Should that fail, the stream stays where it is and
    /// the next launch tries again.
    private func keepRecording(_ id: UUID) async {
        await inOrder(for: id) { await self.keepRecordingNow(id) }
    }

    private func keepRecordingNow(_ id: UUID) async {
        let manager = FileManager.default
        let working = RecordingFile.working(id, paths: paths)
        guard manager.fileExists(atPath: working.path), index(of: id) != nil else { return }
        // A stream has no index: its samples are counted by reading it through, once, away from the screen's thread.
        let heard = await Task.detached { RecordingFile.frames(working) }.value
        guard let index = index(of: id) else { return }
        guard heard > 0 else {
            // Stopped before its first second: there is nothing to keep.
            try? manager.removeItem(at: working)
            records[index].hasRecording = nil
            await persist(index)
            return
        }
        var record = records[index]
        record.recordingDirectory = nil
        record.recordingPreviousPath = nil
        record.recordingFilename = AppPaths.recordingFilename(for: record)
        let target = paths.recording(record)
        do { try await RecordingFile.remux(working, to: target) } catch { return }
        guard let index = self.index(of: id) else {
            // Deleted meanwhile: nothing of it stays.
            try? manager.removeItem(at: target)
            return
        }
        // The stream goes once the M4A holds all of its sound, measured in samples rather than bytes, which silence makes
        // few; a copy cut short is kept as the recording meanwhile, and made again from the stream at the next launch.
        if RecordingFile.frames(target) >= heard * 98 / 100 { try? manager.removeItem(at: working) }
        // A session the system ended never wrote its length: the audio kept says how long it ran.
        if (records[index].recordingDuration ?? 0) <= 0, let seconds = RecordingFile.seconds(target) {
            records[index].recordingDuration = seconds
        }
        records[index].hasRecording = true
        records[index].recordingFilename = record.recordingFilename
        records[index].recordingDirectory = nil
        records[index].recordingPreviousPath = nil
        await persist(index)
        // The row shows the length the audio gave it.
        libraryChanged()
    }

    /// Lines a direct translation showed that never settled — the app was ended before the stream closed — keep the
    /// translation that was shown.
    private func keepShownTranslations() {
        for index in records.indices where records[index].preservesTranslationRanges == true {
            var changed = false
            for line in records[index].segments.indices {
                let segment = records[index].segments[line]
                guard !segment.hasTranslation, let shown = segment.recoveredTranslation,
                      shown.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
                records[index].segments[line].translation = shown
                records[index].segments[line].recoveredTranslation = nil
                records[index].segments[line].translationIsProvisional = nil
                records[index].segments[line].translationSource = nil
                changed = true
            }
            if changed { try? store.save(records[index]) }
        }
    }

    /// Sessions the system ended before they stopped left their audio as it was heard: it becomes their recording.
    private func recoverRecordings(sweeping: Bool) {
        let folder = RecordingFile.working(UUID(), paths: paths).deletingLastPathComponent()
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            guard file.pathExtension == "aac", let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  recordIDs.contains(id) else {
                // Audio of no transcript, or an M4A left half made.
                if sweeping { try? FileManager.default.removeItem(at: file) }
                continue
            }
            Task { await keepRecording(id) }
        }
    }

    /// Swiped away while recording: the audio is closed and the newest text written before the app goes. The next
    /// launch makes the audio the transcript's recording.
    private func terminating() {
        recorder?.stop()
        liveActivity.endBeforeQuitting()
        guard let id = activeRecordID, let index = index(of: id) else { return }
        // A direct translation the stream would have settled at its close is kept as shown.
        LiveTranscript.settle(&records[index])
        try? store.save(records[index])
    }

    // MARK: Losing the connection

    private func cloudSession(_ configuration: AppSettings, key: String, id: UUID) -> CloudSpeechSession {
        let provider = configuration.speechProvider
        return CloudSpeechSession(settings: configuration, key: key, onUpdate: { [weak self] update in
            await self?.apply(update, to: id, provider: provider)
        }, onFailure: { [weak self] error in
            Task { @MainActor in self?.cloudFailed(error, id: id) }
        })
    }

    /// Nothing the service does stops the microphone. A lost or failing connection is tried again; a key or model it
    /// turned down stops live transcription until Settings change, while the recording goes on, its words to be
    /// filled in from the audio.
    private func cloudFailed(_ error: AppError, id: UUID) {
        // Said once: the connection that failed is gone already when the same failure comes again from what it was
        // sending.
        guard isCapturing, !isOffline else { return }
        // A request turned down again and again, on connections that each lasted only moments: said, and no longer
        // tried, as a refused key is.
        let brief = connectedAt.map { $0.duration(to: .now) < .seconds(60) } ?? false
        rejections = error.message.key == Self.rejected && brief ? rejections + 1 : 0
        if error.refusesSession || rejections >= 3 {
            goOffline(id: id, reconnects: false)
            alert = .problem(LocalizedText(error: error))
        } else {
            goOffline(id: id, after: brief ? min(30, max(2, reconnectWait * 2)) : 2)
        }
    }

    private static let rejected = "The cloud speech service rejected the request. Check the model, language and credentials."

    private func feedCloud(_ chunk: AudioChunk, id: UUID) async throws {
        if let cloud, !isOffline {
            do {
                try await cloud.accept(chunk)
                recentChunks.append(chunk)
                // What was sent is kept until the words it holds have settled, a minute at most, so a connection that
                // goes quietly loses none of it.
                let settled = records.first { $0.id == id }.map { transcript.settledEnd(of: $0) } ?? 0
                recentChunks.removeAll { $0.start + $0.duration <= settled || chunk.start - $0.start > 60 }
                return
            } catch is CancellationError where !Task.isCancelled {
                // The connection was replaced under it, the session itself goes on.
                goOffline(id: id)
            } catch let error as AppError {
                // While the last chunks drain after Stop the session is no longer capturing: offline all the same, so
                // what was sent unanswered goes into the stretch before them.
                if isCapturing { cloudFailed(error, id: id) } else { goOffline(id: id, reconnects: false) }
            }
        }
        if flushRecent {
            // What was sent after the last words that settled is heard again from the file.
            flushRecent = false
            let heard = records.first { $0.id == id }?.segments.last?.end ?? 0
            for kept in recentChunks where kept.start + kept.duration > heard && kept.start < chunk.start {
                try await keepOffline(kept, id: id)
            }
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

    /// `after`: the first new try's wait — longer when the connection that went had lasted only moments, so one that
    /// keeps failing as it opens isn't opened again and again.
    private func goOffline(id: UUID, reconnects: Bool = true, after wait: Double = 2) {
        guard !isOffline else {
            if !reconnects { reconnecting?.cancel(); reconnecting = nil }
            return
        }
        isOffline = true
        connectedAt = nil
        breakOff(id)
        let lost = cloud
        cloud = nil
        Task { await lost?.cancel() }
        reconnecting?.cancel()
        reconnecting = reconnects ? Task { [weak self] in await self?.reconnect(id: id, first: wait) } : nil
    }

    /// No connection to begin with: what is heard is kept for the file model while a connection is tried.
    private func startOffline(id: UUID) {
        isOffline = true
        reconnecting?.cancel()
        reconnecting = Task { [weak self] in await self?.reconnect(id: id) }
    }

    /// The stream ends where its words settled: a shown direct translation is kept, the line still being heard goes,
    /// and what was sent after the settled words is heard again from the audio.
    private func breakOff(_ id: UUID) {
        flushRecent = true
        guard let index = index(of: id) else { return }
        transcript.breakOff(in: &records[index])
        Task { if let index = self.index(of: id) { await self.persist(index) } }
    }

    /// Tries a new connection, two seconds after the last went and then less and less often, up to every half minute,
    /// so a weak network isn't kept busy; with no network at all nothing is tried until it is back. Once one opens,
    /// live text goes on from there and the stretch heard meanwhile is transcribed from its audio.
    private func reconnect(id: UUID, first wait: Double = 2) async {
        var wait = wait
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(wait))
            reconnectWait = wait
            wait = min(30, max(2, wait * 2))
            guard !Task.isCancelled, isCapturing, let configuration = sessionConfiguration else { return }
            guard online else { continue }
            let session = cloudSession(configuration, key: sessionKey, id: id)
            do {
                try await session.start()
            } catch {
                await session.cancel()
                // Turned down as it opened — the key, the model, or the request itself: no more tries; the recording
                // goes on, its words filled in once Settings change.
                if let error = error as? AppError, error.refusesSession || error.message.key == Self.rejected {
                    alert = .problem(LocalizedText(error: error))
                    return
                }
                continue
            }
            guard !Task.isCancelled, isCapturing else { await session.cancel(); return }
            // Back before anything was heard offline — paused meanwhile: what was sent unanswered is still kept.
            if flushRecent {
                flushRecent = false
                let heard = records.first { $0.id == id }?.segments.last?.end ?? 0
                for kept in recentChunks where kept.start + kept.duration > heard { try? await keepOffline(kept, id: id) }
                recentChunks = []
            }
            cloud = session
            isOffline = false
            connectedAt = .now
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
        guard let at = index(of: id) else { return }
        // With the transcript's own engine's file model, in its own language — the session's settings are gone once
        // it ends — and translated after, line by line, into its own target.
        var configuration = fileConfiguration(for: records[at])
        configuration.translate = false
        configuration.summarize = false
        // A stretch that closes while another is being filled is taken on the next pass.
        while true {
            let pending = await store.gaps
            guard !pending.isEmpty else { break }
            guard let key = try? await KeychainStore.read(endpoint: configuration.speechEndpoint), !key.isEmpty else {
                markGaps(id, failed: pending)
                resumeSummary(id)
                return
            }
            for gap in pending {
                setGap(id, start: gap.start, end: gap.end, filling: true, failed: false)
                do {
                    let total = await store.sampleCount(of: gap)
                    var segments: [TranscriptSegment] = []
                    let part = 300 * 16_000
                    var offset = 0
                    while offset < total {
                        let samples = try await store.samples(of: gap, from: offset, count: part)
                        guard !samples.isEmpty else { break }
                        let chunk = AudioChunk(samples: samples, start: gap.start + Double(offset) / 16_000)
                        segments += Self.sentenceLines(try await api.transcribe(chunk, settings: configuration, key: key))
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
                    // What could be filled is in: a summary waiting for it goes ahead.
                    resumeSummary(id)
                    return
                }
            }
        }
        if gapStates[id]?.isEmpty == true { gapStates[id] = nil }
        // Every stretch is in the text: a summary waiting for them is written now.
        resumeSummary(id)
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
    private func findGaps(sweeping: Bool) {
        let folder = paths.root.appendingPathComponent("Gaps", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        // Audio kept for a transcript that no longer exists goes.
        if sweeping {
            for name in names where UUID(uuidString: name).map({ !recordIDs.contains($0) }) ?? true {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
        for id in names.compactMap(UUID.init(uuidString:)) where recordIDs.contains(id) {
            let gaps = OfflineGaps.recorded(in: OfflineGaps.folder(for: id, paths: paths)).gaps
            guard !gaps.isEmpty else { continue }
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
    func pause() { if phase == .recording { togglePause() } }
    func resume() { if phase == .paused { togglePause() } }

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
            saveNow()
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
        // Stopped by the person: should the system end the app while the last words are still coming in, the
        // transcript is kept as complete rather than as interrupted.
        if let id = activeRecordID, let index = index(of: id), !records[index].segments.isEmpty {
            records[index].status = .completed
            Task { if let index = self.index(of: id) { await self.persist(index) } }
        }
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
        let model = configuration.usesCloudLive ? configuration.liveSpeechModel
                                                : AppSettings.appleSpeechModelPrefix + " · " + configuration.appleSpeechLocale
        let language = configuration.speechProvider == .appleSpeech ? Self.appleLanguage(for: configuration) : configuration.recognitionLanguage
        var record = TranscriptRecord(title: newTitle(), source: source, language: language, speechModel: model)
        if configuration.usesDirectSpeechTranslation { record.preservesTranslationRanges = true }
        record.targetLanguage = configuration.translate ? configuration.targetLanguage : nil
        record.summaryRequested = configuration.summarize ? true : nil
        record.hasRecording = configuration.keepsRecording ? true : nil
        if record.hasRecording == true { record.recordingFilename = AppPaths.recordingFilename(for: record) }
        try store.save(record)
        records.insert(record, at: 0)
        activeRecordID = record.id
        libraryChanged()
        return record.id
    }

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
        // An online engine that only listens, its lines translated by the text model as Apple Speech's are.
        if let translator, id == activeRecordID, !waitsForScreen(translator.configuration) {
            queueTranslations(in: id, using: translator)
        }
    }

    private func apply(_ segments: [TranscriptSegment], partial: TranscriptSegment?, to id: UUID, provider: SpeechProvider) async {
        guard let index = index(of: id) else { return }
        let save = transcript.apply(segments, partial: partial, to: &records[index], provider: provider)
        await store(save, at: index)
        if let translator, id == activeRecordID, !waitsForScreen(translator.configuration) {
            queueTranslations(in: id, using: translator)
        }
    }

    // MARK: Translating lines and writing summaries

    /// Out of sight the system holds Apple Intelligence to a few requests and then refuses: what it would do waits
    /// for the app to be in front again.
    private func waitsForScreen(_ configuration: AppSettings) -> Bool {
        configuration.textProvider == .apple && UIApplication.shared.applicationState == .background
    }

    /// The app is in front again: the running session's lines that waited for it go out, and every transcript's
    /// missing translations and summaries are tried.
    private func catchUpText() {
        if let translator, let id = activeRecordID { queueTranslations(in: id, using: translator) }
        retryFailedTranslations()
        resumeSummaries()
    }

    @MainActor private final class Flag { var isSet = false }

    /// What a transcript's lines are translated with: the settings and key of the moment they were asked for, kept
    /// with the lines so a later session's choices never reach them.
    struct LineTranslator: Sendable {
        let configuration: AppSettings
        let key: String
    }

    /// Sends each finished line — and any line whose words changed since it was translated — to the text service. At
    /// the end of a session every line counts as finished, and lines that failed get one more try.
    /// The model that translates a session's lines, made ready once the session listens. A refusal is said; the session
    /// goes on, and Translate the Rest fills its lines in later.
    private func prepareTranslator(_ configuration: AppSettings, for id: UUID) async {
        do {
            try await checkTextService(configuration)
            let textKey = try await Self.textKey(configuration)
            guard id == activeRecordID, phase != .idle else { return }
            let translator = LineTranslator(configuration: configuration, key: textKey)
            self.translator = translator
            if !waitsForScreen(configuration) { queueTranslations(in: id, using: translator) }
        } catch is CancellationError {
        } catch {
            guard id == activeRecordID else { return }
            alert = .problem(LocalizedText(error: error))
            // The session goes on without a translation, and its page no longer names who would have made one.
            var listening = configuration
            listening.translate = false
            sessionChain = ModelChain(listening)
        }
    }

    private func queueTranslations(in id: UUID, using translator: LineTranslator, final: Bool = false) {
        guard let index = index(of: id) else { return }
        let segments = records[index].segments
        func isDue(_ segment: TranscriptSegment) -> Bool {
            guard (final || segment.id != transcript.partialID) && !queuedLines.contains(segment.id) else { return false }
            let current = segment.translationSource == segment.text
            return segment.text.contains { !$0.isWhitespace } && (segment.translation == nil || !current)
        }
        var due: [TranscriptSegment] = []
        if final {
            due = segments.filter(isDue)
        } else {
            // While the session runs only its newest lines change: the look from the end stops after a stretch of lines
            // with nothing to do, so a long session isn't gone through with every word. At its end every line is.
            var idle = 0
            for segment in segments.reversed() where idle < 24 {
                if isDue(segment) { due.append(segment); idle = 0 } else { idle += 1 }
            }
            due.reverse()
        }
        var retries = 0
        for segment in due {
            if segment.translationError != nil && segment.translationSource == segment.text {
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

    private func translateLine(_ segmentID: UUID, in id: UUID, using translator: LineTranslator, persists: Bool = true) async {
        defer { queuedLines.remove(segmentID) }
        // Left as it is, without a failure: it goes out when the app is in front.
        guard !waitsForScreen(translator.configuration) else { return }
        // A late part may join the line while it is out; then it goes again, with its words as they are now.
        for _ in 0..<3 {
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
            if case .success = result, records[index].segments[line].text != text { continue }
            switch result {
            case .success(let translation):
                records[index].translated(by: translator.configuration.effectiveTextModel)
                records[index].segments[line].translation = translation
                records[index].segments[line].translationError = nil
                if id == activeRecordID { translationOffline = false }
            case .failure(let error):
                records[index].segments[line].translationError = LocalizedText(error: error)
                if id == activeRecordID, Self.passes(error) == false { translationOffline = true }
            }
            records[index].segments[line].translationSource = text
            if persists { await persist(index) }
            // A line coming in after its session, outside a batch: the library's triangle follows it.
            if id != activeRecordID, !translating.contains(id) { libraryChanged() }
            return
        }
    }

    /// How long a busy service, or one that limits requests by the minute, is waited for before a translation into
    /// another language gives up: as long as the background retries wait, in all.
    private static let busyWaits: [Double] = [5, 15, 30, 60]

    /// A service that took too long to answer: worth a few more tries, not as many as a lost connection.
    private nonisolated static func timedOut(_ error: Error) -> Bool {
        (error as? AppError)?.message.key == "The service timed out. The request was not retried; try again later or choose another model."
    }

    /// Failures of one line's content alone — the model gave no translation of it, declined it, or ran out of room —
    /// which the next line doesn't share.
    private static let lineFailures: Set<String> = [
        "The text model did not return a translation of this line. The original text was saved; translate it again from Library.",
        "Apple's on-device model declined this content. Choose another text service to process it.",
        "The model output was truncated. Use a larger output limit or shorter input.",
    ]

    /// Whether a finished transcript can be translated into a language now: not while it is heard, read from its file
    /// or being translated.
    func canTranslate(_ id: UUID) -> Bool {
        // A retry that is only waiting for its turn holds nothing: it lets the transcript go when it finds it in
        // another language, or going into one.
        id != activeRecordID && fileJobs[id] == nil && !translating.contains(id)
    }

    /// Translations into another language under way, each in a task of its own: Cancel ends one at once, the request
    /// it is waiting on with it.
    private var translationTasks: [UUID: Task<Void, Never>] = [:]

    /// Translates a finished transcript into another language, in a task Cancel can end.
    func translate(_ id: UUID, into target: String) {
        guard translationTasks[id] == nil, canTranslate(id) else { return }
        translationTasks[id] = Task { [weak self] in
            await self?.runTranslation(id, into: target)
            self?.translationTasks[id] = nil
        }
    }

    /// Ends a translation into another language at once — one waiting for the connection, say; the translation the
    /// transcript had stays.
    func stopTranslation(_ id: UUID) {
        translationTasks[id]?.cancel()
    }

    /// Translates a finished transcript into another language: every line with words again through the LLM, and only
    /// once all of them are back do they take the place of the translation it had — which stays as it was when the
    /// LLM turns it down. A connection that goes is waited for, and the lines go on from where they were. A line that
    /// came back as a translation alone goes when its words stand beside it, translated there now; with no words heard
    /// to translate again, it keeps the one it has.
    private func runTranslation(_ id: UUID, into target: String) async {
        guard canTranslate(id), let index = index(of: id), records[index].targetLanguage != target,
              records[index].segments.contains(where: { $0.text.contains { !$0.isWhitespace } }) else { return }
        // Taken from the start, so a retry waking meanwhile leaves it alone.
        translating.insert(id)
        defer { translating.remove(id); retranslating[id] = nil; libraryChanged() }
        // The LLM is asked first: without a connection, or turned down, nothing is sent.
        var configuration = settings
        configuration.targetLanguage = target
        configuration.translate = true
        if configuration.textProvider != .apple && !online {
            alert = .problem(LocalizedText("Connect to the internet and try again."))
            return
        }
        do { try await checkTextService(configuration) } catch {
            // Cancelled while the LLM was asked: nothing to say.
            if !Task.isCancelled { alert = .problem(LocalizedText(error: error)) }
            return
        }
        guard !Task.isCancelled, let key = try? await Self.textKey(configuration), KeyService.of(text: configuration) == nil || !key.isEmpty,
              id != activeRecordID, fileJobs[id] == nil, let index = self.index(of: id) else { return }
        let segments = records[index].segments
        let language = records[index].language
        let lines = segments.indices.filter { segments[$0].text.contains { !$0.isWhitespace } }
        retranslating[id] = LineProgress(done: 0, total: lines.count)
        let hold = BackgroundHold("Translation")
        defer { hold.end() }
        var translated: [UUID: (source: String, translation: String)] = [:]
        var refused: [UUID: (source: String, error: LocalizedText)] = [:]
        // Gone on with: not cancelled, not deleted.
        func goesOn() -> Bool { !Task.isCancelled && self.index(of: id) != nil }
        // A wait before another try, a second at a time, so Stop is heard during it.
        func pause(_ seconds: Int) async {
            for _ in 0..<seconds where goesOn() { try? await Task.sleep(for: .seconds(1)) }
        }
        for (done, line) in lines.enumerated() {
            let text = segments[line].text
            // The lines heard before it, as a line of a session is sent.
            let context = segments[max(0, line - 3)..<line].map(\.text).joined(separator: "\n")
            // Each failure counted on its own, for this line: a busy service, a dropped request, one too slow.
            var busy = 0, dropped = 0, slow = 0
            while true {
                // Apple Intelligence is turned away out of sight: the lines wait until the app is in front.
                while waitsForScreen(configuration), goesOn() { try? await Task.sleep(for: .seconds(1)) }
                guard goesOn() else { return }
                do {
                    let translation = try await api.translate(text, sourceLanguage: language, context: context,
                                                              settings: configuration, key: key,
                                                              vocabulary: configuration.vocabularyTerms)
                    translated[segments[line].id] = (text, translation)
                    break
                } catch is CancellationError {
                    return
                } catch {
                    // Cancelled, or deleted, while the request was out: nothing more is said.
                    guard goesOn() else { return }
                    let passing = Self.passes(error)
                    // Without a connection the line waits for one, uncounted, and the lines go on from it: what came
                    // back before isn't lost.
                    if passing == false, !online, configuration.textProvider != .apple {
                        retranslating[id]?.waitsForNetwork = true
                        while !online, goesOn() { try? await Task.sleep(for: .seconds(1)) }
                        retranslating[id]?.waitsForNetwork = false
                        continue
                    }
                    // A busy service, or a limit by the minute, is waited out.
                    if passing == true {
                        busy += 1
                        if busy <= Self.busyWaits.count {
                            await pause(Int(Self.busyWaits[busy - 1]))
                            continue
                        }
                    }
                    // A dropped request is tried again where it is, as a file's part is: a lost connection for a few
                    // minutes, a service that took too long three times.
                    if passing == false, Self.timedOut(error) {
                        slow += 1
                        if slow <= 3 {
                            await pause(min(10, 2 * slow))
                            continue
                        }
                    } else if passing == false {
                        dropped += 1
                        // Kept off the local network by the system: no wait mends that.
                        if dropped == 1, await localNetworkDenied(configuration) {
                            // Cancelled while the system was asked: nothing to say.
                            if goesOn() { alert = .problem(LocalizedText(AppAlert.localNetwork)) }
                            return
                        }
                        if dropped <= 30 {
                            await pause(min(10, 2 * dropped))
                            continue
                        }
                    }
                    // This line alone the model can't translate: it is said under the title, the others go on.
                    if let problem = error as? AppError, Self.lineFailures.contains(problem.message.key) {
                        refused[segments[line].id] = (text, LocalizedText(error: error))
                        break
                    }
                    // Turned down — the key, the model, the quota — or tried out: the translation it has stays.
                    alert = .problem(LocalizedText(error: error))
                    return
                }
            }
            retranslating[id] = LineProgress(done: done + 1, total: lines.count)
        }
        guard goesOn() else { return }
        // Fewer lines came back than were turned down: not worth what it had.
        guard translated.count > refused.count else {
            if let first = refused.values.first { alert = .problem(first.error) }
            return
        }
        guard let index = self.index(of: id) else { return }
        records[index].targetLanguage = target
        records[index].translationModel = configuration.effectiveTextModel
        let detached = records[index].detachedTranslations
        records[index].segments.removeAll { detached.contains($0.id) }
        // Translated as it was heard, its lines kept the passages they came in; now each line is translated alone.
        records[index].preservesTranslationRanges = nil
        for line in records[index].segments.indices where records[index].segments[line].text.contains(where: { !$0.isWhitespace }) {
            let segment = records[index].segments[line]
            // A line whose words changed meanwhile is left for Complete Translation; one the model turned down says why.
            let translation = translated[segment.id].flatMap { $0.source == segment.text ? $0.translation : nil }
            let failure = refused[segment.id].flatMap { $0.source == segment.text ? $0.error : nil }
            records[index].segments[line].translation = translation
            records[index].segments[line].translationSource = translation == nil && failure == nil ? nil : segment.text
            records[index].segments[line].translationError = failure
            records[index].segments[line].translationIsProvisional = nil
            records[index].segments[line].recoveredTranslation = nil
            records[index].segments[line].translationTailForReview = nil
            records[index].segments[line].translationNeedsReview = nil
        }
        await persist(index)
    }

    /// Translates the lines of a translated transcript that have none: lines filled in after the connection came back,
    /// or lines whose translation failed. Without a key the lines wait; Complete Translation asks for it.
    func completeTranslation(_ id: UUID) async {
        guard let index = index(of: id), let target = records[index].targetLanguage, id != activeRecordID,
              !translating.contains(id) else { return }
        await translate(records[index].segments.filter(\.lacksTranslation).map(\.id), in: id, target: target)
    }

    /// Asks the text service once whether it will answer: Apple Intelligence must be turned on and ready; a Gemini key
    /// must be accepted. A lost connection lets the session start — its lines are tried again later — but a refused key
    /// or model stops it here, with the reason.
    private func checkTextService(_ configuration: AppSettings) async throws {
        if configuration.textProvider == .apple {
            if let issue = NativeAppleText.availabilityIssue { throw AppError(issue) }
            let source = configuration.speechProvider == .appleSpeech ? Self.appleLanguage(for: configuration)
                                                                      : configuration.recognitionLanguage
            for code in [source, configuration.targetLanguage] where code != "auto" {
                guard SystemLanguageModel.default.supportsLocale(Locale(identifier: code)) else {
                    throw AppError("Apple Intelligence doesn't support %@; choose another language or text model.",
                                   Self.languageName(code))
                }
            }
            return
        }
        if configuration.effectiveTextModel.isEmpty { throw AppError("Enter a text model name in Settings.") }
        let key = try await Self.textKey(configuration)
        if KeyService.of(text: configuration) != nil, key.isEmpty { throw AppError("Save an API key for the text service.") }
        guard key + configuration.textEndpoint != acceptedTextKey else { return }
        let api = self.api
        do {
            _ = try await withThrowingTaskGroup(of: [String].self) { group in
                group.addTask {
                    try await api.models(endpoint: configuration.textEndpoint, provider: configuration.textProvider, key: key,
                                         workspace: configuration.anthropicWorkspaceID)
                }
                group.addTask { try await Task.sleep(for: .seconds(3)); throw CancellationError() }
                defer { group.cancelAll() }
                return try await group.next() ?? []
            }
            acceptedTextKey = key + configuration.textEndpoint
        } catch is CancellationError {
            // Too slow to tell: the session goes ahead.
        } catch {
            if Self.passes(error) == false, await localNetworkDenied(configuration) { throw AppError(AppAlert.localNetwork) }
            if Self.passes(error) != nil { return }
            throw error
        }
    }

    /// The models a server of one's own lists, for its Model menu: nil when it can't be asked within a few seconds, or
    /// lists none.
    func customServerModels() async -> [String]? {
        let configuration = settings
        guard configuration.textService == .custom, (try? APIEndpoint(configuration.textEndpoint)) != nil,
              let key = try? await Self.textKey(configuration) else { return nil }
        let names = await listedModels(endpoint: configuration.textEndpoint, provider: .compatible, key: key)
        return names?.isEmpty == false ? names : nil
    }

    /// The models a service lists that write text, for the LLM's Model menu after the app's own; none while its key
    /// isn't saved or it can't be asked within a few seconds.
    func serviceTextModels(of service: KeyService) async -> [String] {
        guard let key = try? await KeychainStore.read(endpoint: service.endpoint), !key.isEmpty else { return [] }
        let provider: TextProvider = switch service {
        case .openAI: .compatible
        case .anthropic: .anthropic
        case .gemini: .gemini
        }
        return service.writingModels(among: await listedModels(endpoint: service.endpoint, provider: provider, key: key) ?? [])
    }

    /// What a server lists as its models; nil when it can't be asked within a few seconds.
    private func listedModels(endpoint: String, provider: TextProvider, key: String) async -> [String]? {
        let api = self.api
        return try? await withThrowingTaskGroup(of: [String].self) { group in
            group.addTask { try await api.models(endpoint: endpoint, provider: provider, key: key) }
            group.addTask { try await Task.sleep(for: .seconds(5)); throw CancellationError() }
            defer { group.cancelAll() }
            return try await group.next() ?? []
        }
    }

    /// Lines of a transcript that should have a translation and have none.
    private func untranslatedLines(_ id: UUID) -> [UUID] {
        guard let index = index(of: id), records[index].targetLanguage != nil else { return [] }
        return records[index].segments.filter(\.lacksTranslation).map(\.id)
    }

    /// Tries a transcript's untranslated lines again in the background, sooner then less often, for as long as the
    /// failures are the connection's or a busy service's; a refused key stops it at once. What is left shows in the
    /// library with the triangle.
    private func retryTranslations(of id: UUID) {
        guard !retryingTranslations.contains(id), !untranslatedLines(id).isEmpty else { return }
        retryingTranslations.insert(id)
        Task { [weak self] in
            defer { self?.retryingTranslations.remove(id) }
            for wait in [5, 15, 30, 60, 120, 300] {
                try? await Task.sleep(for: .seconds(wait))
                guard let self, self.online || self.settings.textProvider == .apple, !self.waitsForScreen(self.settings),
                      let index = self.index(of: id), let target = self.records[index].targetLanguage else { return }
                // Lines not tried yet first, those that failed after them: one that keeps failing doesn't hold the rest.
                let lines = self.untranslatedLines(id).sorted { first, second in
                    self.failedBefore(first, in: id) < self.failedBefore(second, in: id)
                }
                guard !lines.isEmpty else { return }
                guard self.fileJobs[id] == nil else { return }
                await self.inTurn {
                    // As it is by its turn: it may have gone into another language, or be going, while it waited.
                    guard !self.translating.contains(id), let index = self.index(of: id),
                          self.records[index].targetLanguage == target else { return }
                    let lines = lines.filter(self.untranslatedLines(id).contains)
                    await self.translate(lines, in: id, target: target, stopOnFailure: true)
                }
                guard let index = self.index(of: id) else { return }
                // A failure no retry can mend — a refused key, a missing model — is left for Complete Translation.
                let failures = self.records[index].segments.compactMap(\.translationError)
                if failures.contains(where: { Self.passes(AppError($0)) == nil }) { return }
            }
        }
    }

    /// Whether a line already failed to translate: 1 if so, for ordering.
    private func failedBefore(_ line: UUID, in id: UUID) -> Int {
        guard let index = index(of: id) else { return 0 }
        return records[index].segments.first { $0.id == line }?.translationError == nil ? 0 : 1
    }

    /// Runs work after the retries before it, one at a time.
    private func inTurn(_ work: @escaping @MainActor () async -> Void) async {
        let previous = retryTurn
        let turn = Task { @MainActor in
            await previous?.value
            await work()
        }
        retryTurn = turn
        await turn.value
    }

    /// The connection came back: what waited for it goes on — lines to translate, stretches heard offline, files.
    private func connectionChanged(_ online: Bool) {
        let returned = online && !self.online
        self.online = online
        guard returned else { return }
        if isOffline, isCapturing, let id = activeRecordID {
            // The running session tries at once rather than at its next turn.
            reconnecting?.cancel()
            reconnecting = Task { [weak self] in await self?.reconnect(id: id, first: 0) }
        }
        retryFailedTranslations()
        resumeSummaries()
        retryGaps()
        requeueOfflineFiles()
    }

    /// Every transcript with lines still untranslated is tried again — lines that failed for a while, and lines that
    /// waited for the app to be in front: when the connection comes back, and when the app becomes active.
    func retryFailedTranslations() {
        guard !needsTextKey else { return }
        for record in records where record.id != activeRecordID && fileJobs[record.id] == nil && record.targetLanguage != nil {
            let missing = record.segments.filter(\.lacksTranslation)
            let failures = missing.compactMap(\.translationError)
            // Lines never sent — they waited for the app, or the session ended first — go out for a whole transcript
            // translated line by line; one cut short, or translated as it was heard, sends again only what failed for a
            // while. Lines stopped by hand, or refused by a key or a model, wait for Complete Translation.
            let neverSent = record.status == .completed && record.preservesTranslationRanges != true
            // Lines that waited for the LLM's key go out now that it is saved.
            guard !missing.isEmpty, neverSent || !failures.isEmpty,
                  !failures.contains(where: { $0.key != Self.missingTextKey && Self.passes(AppError($0)) == nil }) else { continue }
            retryTranslations(of: record.id)
        }
    }

    /// Whether a transcript's lines are going out to be translated, or waiting to be tried again: what failed among them
    /// isn't shown as failed yet.
    func sendsTranslations(_ id: UUID) -> Bool { translating.contains(id) || retryingTranslations.contains(id) }

    /// Whether lines of a transcript failed to translate and are still without one: what the library's triangle and
    /// the page's "Some lines weren't translated" both say, once nothing is being sent for them.
    nonisolated static func failedTranslation(_ record: TranscriptRecord) -> Bool {
        record.targetLanguage != nil && record.segments.contains { $0.translationError != nil && $0.translation?.isEmpty != false }
    }

    /// Whether a translated transcript has lines without a translation: what the library's triangle and the page's
    /// "Some lines weren't translated" both say.
    nonisolated static func missesTranslations(_ record: TranscriptRecord) -> Bool {
        record.targetLanguage != nil && record.segments.contains(where: \.lacksTranslation)
    }

    /// A cloud model's passages, one line for each sentence: a part comes back as one passage of minutes, which would
    /// read, be searched and be translated as a single line. Each sentence gets its share of the time by length; lines
    /// that come with times of their own stay as they are.
    nonisolated static func sentenceLines(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        segments.flatMap { segment -> [TranscriptSegment] in
            guard segment.estimated, segment.end > segment.start else { return [segment] }
            let lines = TimedText.sentences(of: segment.text, range: segment.start...segment.end)
            return lines.isEmpty ? [segment] : lines
        }
    }

    /// `stopOnFailure`: a retry ends its round at the first line the service turns down — busy or not — and the rest
    /// wait for the next round, later, rather than all going out into the same refusal.
    private func translate(_ lines: [UUID], in id: UUID, target: String, using base: AppSettings? = nil,
                           stopOnRefusal: Bool = false, stopOnFailure: Bool = false,
                           progress: ((Int, Int) -> Void)? = nil) async {
        guard !lines.isEmpty, !translating.contains(id) else { return }
        translating.insert(id)
        // The library's triangle follows what is still missing.
        defer { translating.remove(id); libraryChanged() }
        let hold = BackgroundHold("Translation")
        defer { hold.end() }
        var configuration = base ?? settings
        configuration.targetLanguage = target
        configuration.translate = true
        // Nothing goes out without the LLM's key, or when its server's address can't be read: each line says why, for
        // the page's row and the library's triangle, and waits for the key or Complete Translation.
        let key: String
        do { key = try await Self.textKey(configuration) } catch {
            await markUntranslated(lines, in: id, LocalizedText(error: error))
            return
        }
        if KeyService.of(text: configuration) != nil, key.isEmpty {
            await markUntranslated(lines, in: id, LocalizedText(Self.missingTextKey))
            return
        }
        // With the key at last, what lines said about its absence no longer holds: they are simply on their way.
        if let index = index(of: id) {
            let listed = Set(lines)
            for line in records[index].segments.indices where listed.contains(records[index].segments[line].id)
                && records[index].segments[line].translationError?.key == Self.missingTextKey {
                records[index].segments[line].translationError = nil
            }
        }
        let translator = LineTranslator(configuration: configuration, key: key)
        // Written every few lines and at the end: a long transcript isn't written out again for each line.
        var unsaved = 0
        for (done, line) in lines.enumerated() {
            if Task.isCancelled { break }
            await translateLine(line, in: id, using: translator, persists: false)
            unsaved += 1
            if unsaved >= 10, let index = index(of: id) { await persist(index); unsaved = 0 }
            progress?(done + 1, lines.count)
            if stopOnRefusal || stopOnFailure, let index = index(of: id),
               let error = records[index].segments.first(where: { $0.id == line })?.translationError,
               stopOnFailure || Self.passes(AppError(error)) == nil {
                // The service refuses, or asks for a pause: the other lines would only be turned down too.
                break
            }
        }
        if unsaved > 0, let index = index(of: id) { await persist(index) }
    }

    /// What a line says when it waits for the LLM's key.
    nonisolated static let missingTextKey = "Save an API key for the text service."

    /// Lines that were to be translated and couldn't be sent: each still without a translation says why.
    private func markUntranslated(_ lines: [UUID], in id: UUID, _ reason: LocalizedText) async {
        guard let index = index(of: id) else { return }
        let waiting = Set(lines)
        var changed = false
        for line in records[index].segments.indices where waiting.contains(records[index].segments[line].id) {
            let segment = records[index].segments[line]
            guard segment.translation?.isEmpty != false, segment.text.contains(where: { !$0.isWhitespace }),
                  segment.translationError != reason else { continue }
            records[index].segments[line].translationError = reason
            records[index].segments[line].translationSource = segment.text
            changed = true
        }
        if changed { await persist(index) }
    }

    /// Writes a transcript's summary and, unless its title was chosen by hand, a title from it. One the app asks for by
    /// itself waits for a better moment rather than failing: out of sight with Apple Intelligence, or when the
    /// connection or a busy model lets it down, it is written when the app is in front or the connection is back.
    func summarize(_ id: UUID, settings given: AppSettings? = nil, automatic: Bool = false) async {
        if automatic, waitsForScreen(given ?? settings) { return }
        // Stretches heard offline are on their way into the text: the summary waits for them, and is written once they
        // are in, or have failed.
        if automatic, gapsPending(id) { return }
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
        let text = records[index].fullText
        do {
            let key = try await Self.textKey(configuration)
            let result = try await api.summarize(text, language: language, settings: configuration, key: key)
            guard let at = self.index(of: id) else { return }
            records[at].summary = result.summary
            records[at].summaryLanguage = language
            if records[at].error?.context == failed { records[at].error = nil }
            // Only a title the app chose gives way; one typed by hand, or from before titles were told apart, stays.
            if records[at].titleOrigin == .generated, let title = result.title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty {
                await renameGenerated(id, to: title)
            }
            guard let index = self.index(of: id) else { return }
            summaryTries[id] = nil
            // Through the writer, after anything it already holds for this transcript, so the newest one wins.
            await persist(index)
            libraryChanged()
        } catch is CancellationError {
        } catch {
            guard self.index(of: id) != nil else { return }
            if automatic, waitsForScreen(configuration) { return }
            // Kept off the local network by the system: said once, with Settings beside it; one the app asked for by
            // itself stops waiting, so the next return to the app doesn't say it again.
            if Self.passes(error) == false, await localNetworkDenied(configuration) {
                summaryTries[id] = nil
                if automatic, let index = self.index(of: id) {
                    records[index].summaryRequested = nil
                    await persist(index)
                }
                alert = .problem(LocalizedText(AppAlert.localNetwork))
                return
            }
            guard let index = self.index(of: id) else { return }
            // Asked for by the app itself, a connection or a busy model gets three tries — the next one soon while
            // the app is in front, or when it comes back — before the summary is shown as failed.
            if automatic, Self.passes(error) != nil {
                let tries = (summaryTries[id] ?? 0) + 1
                summaryTries[id] = tries
                if tries < 3 {
                    if UIApplication.shared.applicationState == .active { resumeSummary(id, after: .seconds(30 * tries)) }
                    return
                }
            }
            summaryTries[id] = nil
            let problem = LocalizedText(error: error, context: failed)
            // Given up on, it no longer waits: Summarize in More writes it when the person wants.
            if automatic { records[index].summaryRequested = nil }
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
        // A long transcript takes a while to write out: past a few hundred lines it is written every few seconds, and
        // at once when the session pauses, stops or leaves the screen. The audio keeps every second regardless.
        let long = records[index].segments.count > 300
        switch save {
        case .none: return
        case .now where !long: await persist(index)
        case .now, .soon:
            let id = records[index].id
            guard deferredSave == nil else { return }
            deferredSave = Task { [weak self] in
                try? await Task.sleep(for: .seconds(long ? 4 : 1))
                guard let self, !Task.isCancelled else { return }
                self.deferredSave = nil
                if let index = self.index(of: id) { await self.persist(index) }
            }
        }
    }

    /// A save of the running session that was put off is made now: it paused, or the app left the screen.
    func saveNow() {
        guard deferredSave != nil, let id = activeRecordID else { return }
        Task { if let index = self.index(of: id) { await self.persist(index) } }
    }

    private func persist(_ index: Int) async {
        // Only the running session's own save replaces the one it put off; another transcript's leaves it waiting.
        if records[index].id == activeRecordID { deferredSave?.cancel(); deferredSave = nil }
        let snapshot = records[index].committedSnapshot
        revision += 1
        do { try await writer.save(snapshot, revision: revision) } catch { alert = .problem(Self.storageProblem(error)) }
    }

    /// A write the disk refused, said as what to do: the system's message names a file and no remedy.
    private static func storageProblem(_ error: Error) -> LocalizedText {
        error is AppError ? LocalizedText(error: error) : LocalizedText("Free up space, then try again.")
    }

    private func complete(_ id: UUID, status: RecordStatus, error: Error? = nil, duration: Double?) async {
        guard let index = index(of: id) else { return }
        // A translation shown as it was heard is kept as it was shown.
        LiveTranscript.settle(&records[index])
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

    // MARK: Files

    /// A picked file on its way to a transcript; its row shows under In Progress from the moment it is picked.
    struct FileJob: Equatable {
        var progress: Double = 0
        var running = false
        /// Still being copied into the app; it can't be transcribed yet.
        var copying = false
        /// Its length couldn't be read, so how far it is can't be told.
        var indeterminate = false
    }

    /// The files waiting or being transcribed, by transcript, in the order they were picked.
    private(set) var fileJobs: [UUID: FileJob] = [:]
    private(set) var fileOrder: [UUID] = []
    /// The choices a file was picked with, while it is in the queue; a resumed file rebuilds them from its transcript.
    @ObservationIgnored private var fileSettings: [UUID: AppSettings] = [:]
    @ObservationIgnored private var fileWork: Task<Void, Never>?
    @ObservationIgnored private var currentFile: (id: UUID, task: Task<FileOutcome, Never>)?
    @ObservationIgnored private var copies: [UUID: Task<Void, Never>] = [:]
    /// The newest copy in line: files come in one at a time.
    @ObservationIgnored private var copyChain: Task<Void, Never>?
    /// How many times the app tried by itself to write each summary, this time the app is open.
    @ObservationIgnored private var summaryTries: [UUID: Int] = [:]
    /// The retries' turns: one transcript's lines at a time, so a library coming back online doesn't send everything at
    /// once.
    @ObservationIgnored private var retryTurn: Task<Void, Never>?
    @ObservationIgnored private let fileSpeech = NativeAppleSpeech()
    @ObservationIgnored private let fileProcessing = FileProcessing()
    /// How far each job got, so one stopped by a lost connection or by the system carries on from there.
    @ObservationIgnored private var transcribedUntil: [UUID: Double] = [:]
    @ObservationIgnored private var fileAttempts: [UUID: Int] = [:]
    /// The kind of the last failure tried again, so a service error after a run of lost connections gets its own tries.
    @ObservationIgnored private var fileRetryKind: [UUID: Bool] = [:]
    /// The system took the queue's background time while the app was away: it waits for the app to be active.
    @ObservationIgnored private var filesHeld = false
    /// Files stopped by hand while running.
    @ObservationIgnored private var cancelledFiles: Set<UUID> = []
    /// Files finished in this run of the queue and how many it has had, for the system's progress.
    @ObservationIgnored private var runFinished = 0
    @ObservationIgnored private var runTotal = 0

    /// Where picked files are kept while they are transcribed, out of the Files app's sight.
    var imports: URL { paths.root.appendingPathComponent("Imports", isDirectory: true) }

    /// Whether importing needs a key first: the speech model's, for its file model.
    var needsFileKey: Bool {
        #if DEBUG
        if Self.demo { return false }
        #endif
        return keysLooked && missingSpeechKey(pickSettings) != nil
    }

    /// The settings files are picked with: transcribed by the file model, then translated line by line. While an
    /// online engine translates, the Language choice is hidden and a file is heard in whatever language it is in.
    var pickSettings: AppSettings {
        var configuration = settings
        // Only a session translated as it is heard leaves the language to be detected; the LLM's way keeps the one
        // chosen. Asked before the file's own way — line by line — is set.
        if configuration.usesDirectSpeechTranslation { configuration.sourceLanguage = "auto" }
        configuration.cloudDirectTranslation = false
        return configuration
    }

    /// Whether a text model on the local network failed to answer because the system keeps the app off that network:
    /// it fails the way any server out of reach does, so a connection is asked.
    private func localNetworkDenied(_ configuration: AppSettings) async -> Bool {
        guard let endpoint = try? APIEndpoint(configuration.textEndpoint), endpoint.isPrivate, !endpoint.isLoopback,
              let host = endpoint.base.host else { return false }
        return await LocalNetwork.denied(host: host, port: endpoint.base.port ?? (endpoint.base.scheme == "https" ? 443 : 80))
    }

    /// The key of a configuration's text model: none for Apple Intelligence, perhaps none for a server of one's own.
    private static func textKey(_ configuration: AppSettings) async throws -> String {
        configuration.textProvider == .apple ? "" : try await KeychainStore.read(endpoint: configuration.textEndpoint)
    }

    /// Files handed over from outside — opened in the app, dropped on it: the key sheet first when they'd need it.
    func offerFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if needsFileKey { requestKey(then: .importFiles(urls)) } else { Task { await importFiles(urls) } }
    }

    /// Queues picked files, each a transcript from now on, with the session choices of the moment: language,
    /// Translate To, Summary, Vocabulary. Each is copied into the app first, its row already showing.
    func importFiles(_ urls: [URL]) async {
        await importFiles(urls.map(ImportSource.url))
    }

    /// Where a file comes from: one already on the device, or one fetched in its turn — a video from Photos, which may
    /// first have to come down from iCloud. A fetched one shows a title of its own until its name is known.
    enum ImportSource: Sendable {
        case url(URL)
        case fetched(title: String, extension: String, fetch: @Sendable () async throws -> URL)
    }

    func importFiles(_ sources: [ImportSource]) async {
        let configuration = pickSettings
        #if DEBUG
        let checks = !Self.demo
        #else
        let checks = true
        #endif
        // The model that will translate the files' lines has to answer before they go in — unless its key isn't saved
        // yet: the files go in all the same, their lines waiting for it, as the language menu already says.
        if checks && configuration.translate && !needsTextKey {
            do { try await checkTextService(configuration) } catch {
                alert = .problem(LocalizedText(error: error))
                for case .url(let url) in sources { Self.releaseHandedOver(url) }
                return
            }
        }
        for source in sources {
            let title: String, ext: String
            switch source {
            case .url(let url):
                guard let found = Self.mediaExtension(of: url) else {
                    alert = .problem(LocalizedText("Choose another file; this one couldn't be opened."))
                    Self.releaseHandedOver(url)
                    continue
                }
                title = url.deletingPathExtension().lastPathComponent
                ext = found
            case .fetched(let placeholder, let fetchedExtension, _):
                title = placeholder
                ext = fetchedExtension
            }
            let id = UUID()
            let language = configuration.speechProvider == .appleSpeech ? Self.appleLanguage(for: configuration)
                                                                        : configuration.recognitionLanguage
            var record = TranscriptRecord(title: title, source: .file, language: language, speechModel: Self.fileModel(configuration))
            record.id = id
            record.sourcePath = id.uuidString + "." + ext
            record.targetLanguage = configuration.translate ? configuration.targetLanguage : nil
            record.summaryRequested = configuration.summarize ? true : nil
            records.insert(record, at: 0)
            fileJobs[id] = FileJob(copying: true)
            fileOrder.append(id)
            fileSettings[id] = configuration
            if let index = index(of: id) { await persist(index) }
            let previous = copyChain
            let task = Task { [weak self] in
                // One file comes in at a time, under the app's background time.
                await previous?.value
                guard let self else { return }
                let hold = BackgroundHold("Import")
                defer { hold.end() }
                var handedOver: URL?
                let brought: Result<BroughtFile, Error>
                if self.fileJobs[id] == nil {
                    brought = .failure(CancellationError())
                } else {
                    do {
                        let url: URL
                        switch source {
                        case .url(let given): url = given
                        case .fetched(_, _, let fetch):
                            url = try await fetch()
                            // Its own name, now that it is known.
                            if let index = self.index(of: id) {
                                self.records[index].title = url.deletingPathExtension().lastPathComponent
                            }
                        }
                        handedOver = url
                        brought = await Self.bringIn(url, id: id, extension: ext, into: self.imports)
                    } catch {
                        brought = .failure(error)
                    }
                }
                self.copies[id] = nil
                // Whatever the system or a drop lent goes, kept or not.
                if let handedOver { Self.releaseHandedOver(handedOver) }
                guard self.fileJobs[id] != nil else {
                    // Cancelled before or while it came in.
                    if case .success(let file) = brought { try? FileManager.default.removeItem(at: self.imports.appendingPathComponent(file.name)) }
                    self.endIdleProcessing()
                    return
                }
                switch brought {
                case .success(let file):
                    if let index = self.index(of: id) {
                        self.records[index].sourcePath = file.name
                        self.records[index].recordedAt = file.made
                        await self.persist(index)
                    }
                    self.fileJobs[id]?.copying = false
                    self.libraryChanged()
                    self.runFiles()
                case .failure(let error):
                    self.dropFileJob(id)
                    await self.remove(id)
                    self.endIdleProcessing()
                    if error is CancellationError { return }
                    let full = (error as NSError).code == NSFileWriteOutOfSpaceError
                    self.alert = .problem(full ? LocalizedText("Free up space, then try again.")
                                               : (error as? AppError)?.message ?? LocalizedText("Choose another file; this one couldn't be opened."))
                }
            }
            copies[id] = task
            copyChain = task
        }
        if !fileOrder.isEmpty, let first = fileOrder.first, let index = index(of: first) {
            // The system's continued processing covers the files from the moment they are handed over.
            fileProcessing.expired = { [weak self] in self?.filesExpired() }
            fileProcessing.begin(title: T("Transcribing"), subtitle: records[index].shownTitle)
        }
        libraryChanged()
    }

    /// With nothing left to bring in or transcribe, the system's progress for the queue is taken down.
    private func endIdleProcessing() {
        if fileOrder.isEmpty && fileWork == nil { fileProcessing.finish(success: false) }
    }

    /// The file's extension when it is sound or video, read from its type where the name doesn't say; nil otherwise —
    /// folders included.
    private nonisolated static func mediaExtension(of url: URL) -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey])
        guard values?.isDirectory != true else { return nil }
        let type = values?.contentType ?? UTType(filenameExtension: url.pathExtension)
        guard let type, type.conforms(to: .audiovisualContent) else { return nil }
        return url.pathExtension.isEmpty ? (type.preferredFilenameExtension ?? "m4a") : url.pathExtension
    }

    private static func fileModel(_ configuration: AppSettings) -> String {
        switch configuration.speechProvider {
        case .gemini: configuration.effectiveGeminiSpeechModel
        case .compatible: configuration.speechModel
        default: AppSettings.appleSpeechModelPrefix + " · " + configuration.appleSpeechLocale
        }
    }

    /// The choices a transcript's file was picked with, read back from the transcript: its engine and model, its
    /// language, what it translates into, whether it wants a summary.
    private func fileConfiguration(for record: TranscriptRecord) -> AppSettings {
        var configuration = settings
        configuration.cloudDirectTranslation = false
        if record.speechModel.hasPrefix(AppSettings.appleSpeechModelPrefix) {
            configuration.speechProvider = .appleSpeech
            if let locale = record.speechModel.components(separatedBy: " · ").last, locale != record.speechModel {
                configuration.appleSpeechLocaleID = locale
            }
        } else if record.speechModel.hasPrefix("gemini") {
            configuration.speechProvider = .gemini
            if GeminiSpeechModels.file.contains(record.speechModel) {
                configuration.geminiFileModel = record.speechModel == GeminiSpeechModels.file[0] ? nil : record.speechModel
            }
        } else {
            // OpenAI's: a file with the model it was transcribed with, a live session's stretches with the file model.
            configuration.speechProvider = .compatible
            configuration.speechBaseURL = TextService.openAIAddress
            if OpenAITranscriptionModel(rawValue: record.speechModel) != nil { configuration.speechModel = record.speechModel }
        }
        configuration.sourceLanguage = record.language
        configuration.translate = record.targetLanguage != nil
        if let target = record.targetLanguage { configuration.targetLanguage = target }
        configuration.summarize = record.summaryRequested == true
        return configuration
    }

    /// A file brought into the app: its name in Imports, and the day it was made, when the file says.
    struct BroughtFile: Sendable {
        let name: String
        let made: Date?
    }

    /// The picked file, made the app's own while it can be read: a file from Files or iCloud is only lent for a moment,
    /// and one not downloaded yet comes down first. Of a video only its sound is kept. Everything is written under a
    /// working name and takes its own once whole, so one cut short by a closed app is never taken for the file.
    private nonisolated static func bringIn(_ url: URL, id: UUID, extension ext: String, into folder: URL) async
        -> Result<BroughtFile, Error> {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var excluded = folder
            try? excluded.setResourceValues(values)
        } catch {
            return .failure(error)
        }
        let dropped = isDropped(url)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let made = await madeDate(of: url)
        let video = UTType(filenameExtension: ext).map { $0.conforms(to: .movie) || ($0.conforms(to: .audiovisualContent) && !$0.conforms(to: .audio)) } ?? false
        do {
            if video {
                let name = id.uuidString + ".m4a"
                let target = folder.appendingPathComponent(name)
                do {
                    try await exportSound(of: url, to: target)
                } catch {
                    // Not on the device yet, or not readable where it is: copy it in first, then take its sound. A
                    // video with no sound, or a stop, is not worth copying.
                    guard !dropped, !(error is AppError), !(error is CancellationError) else { throw error }
                    let copy = folder.appendingPathComponent(id.uuidString + "." + ext)
                    try coordinatedCopy(url, to: copy)
                    defer { try? manager.removeItem(at: copy) }
                    try await exportSound(of: copy, to: target)
                }
                if dropped { try? manager.removeItem(at: url.deletingLastPathComponent()) }
                return .success(BroughtFile(name: name, made: made))
            }
            let name = id.uuidString + "." + ext
            let target = folder.appendingPathComponent(name)
            if dropped {
                try manager.moveItem(at: url, to: target)
                try? manager.removeItem(at: url.deletingLastPathComponent())
            } else {
                try coordinatedCopy(url, to: target)
            }
            return .success(BroughtFile(name: name, made: made))
        } catch {
            return .failure(error)
        }
    }

    /// Copies a file once it can be read — downloaded first if it lives in iCloud — through a working name.
    private nonisolated static func coordinatedCopy(_ url: URL, to target: URL) throws {
        let manager = FileManager.default
        let working = target.appendingPathExtension("partial")
        var result: Result<Void, Error> = .failure(CocoaError(.fileReadUnknown))
        var failure: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &failure) { readable in
            do {
                try? manager.removeItem(at: working)
                try manager.copyItem(at: readable, to: working)
                try manager.moveItem(at: working, to: target)
                result = .success(())
            } catch {
                try? manager.removeItem(at: working)
                result = .failure(error)
            }
        }
        if let failure { throw failure }
        try result.get()
    }

    /// A video's sound as an M4A file, through a working name.
    private nonisolated static func exportSound(of url: URL, to target: URL) async throws {
        let asset = AVURLAsset(url: url)
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else { throw AppError("This file has no readable audio track.") }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw AppError("This file has no readable audio track.")
        }
        let working = target.deletingPathExtension().appendingPathExtension("partial.m4a")
        try? FileManager.default.removeItem(at: working)
        do {
            try await session.export(to: working, as: .m4a)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: working, to: target)
        } catch {
            try? FileManager.default.removeItem(at: working)
            throw error
        }
    }

    /// When the recording was made: the media's own date if it has one, else the file's creation date.
    private nonisolated static func madeDate(of url: URL) async -> Date? {
        let plausible = { (date: Date) in date > Date(timeIntervalSince1970: 631_152_000) && date <= .now }
        if let item = try? await AVURLAsset(url: url).load(.creationDate), let date = try? await item.load(.dateValue),
           plausible(date) { return date }
        return (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate.flatMap { plausible($0) ? $0 : nil }
    }

    /// Whether a file came from a drop, which the app copied for itself into its temporary folder.
    private nonisolated static func isDropped(_ url: URL) -> Bool {
        let dropped = FileManager.default.temporaryDirectory.appendingPathComponent("Dropped", isDirectory: true)
            .resolvingSymlinksInPath().path
        return url.resolvingSymlinksInPath().path.hasPrefix(dropped + "/")
    }

    /// A file the system or a drop handed over for the app alone — in its Inbox or its temporary folder — goes once
    /// it is copied; a file picked from Files stays where it is.
    private nonisolated static func releaseHandedOver(_ url: URL) {
        let path = url.resolvingSymlinksInPath().path
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true).resolvingSymlinksInPath().path
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        guard path.hasPrefix(inbox + "/") || path.hasPrefix(temporary + "/") else { return }
        try? FileManager.default.removeItem(at: url)
        if isDropped(url) { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }

    private func importedFile(_ id: UUID) -> URL? {
        guard let index = index(of: id), let name = records[index].sourcePath else { return nil }
        let file = imports.appendingPathComponent(URL(fileURLWithPath: name).lastPathComponent)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// What became of one turn of a file: done (finished, failed or stopped by hand), held for the app to be active
    /// again, or to be tried again in a moment after the connection went.
    fileprivate enum FileOutcome {
        case done, held
        /// To be tried again: after the connection went, or the service said it is busy or failing.
        case retry(service: Bool, problem: LocalizedText)
    }

    /// A connection that went is tried every ten seconds for about five minutes; a busy or failing service three
    /// times, half a minute apart, since each try sends the part again.
    private static func retryLimit(service: Bool) -> Int { service ? 3 : 30 }
    private static func retryWait(service: Bool) -> Duration { .seconds(service ? 30 : 10) }

    /// Runs the queue, one file at a time, while there is one ready.
    private func runFiles() {
        guard fileWork == nil, !filesHeld, let first = nextFile(), let index = index(of: first) else { return }
        runFinished = 0
        runTotal = fileOrder.count
        fileProcessing.expired = { [weak self] in self?.filesExpired() }
        fileProcessing.begin(title: T("Transcribing"), subtitle: records[index].shownTitle)
        fileWork = Task { [weak self] in
            while let self, !self.filesHeld {
                guard let id = self.nextFile() else {
                    // The next file is still coming in: the run, and the time the system gave it, wait for it.
                    guard self.fileOrder.contains(where: { self.fileJobs[$0]?.copying == true }) else { break }
                    try? await Task.sleep(for: .milliseconds(300))
                    continue
                }
                let job = Task { await self.transcribeFile(id) }
                self.currentFile = (id, job)
                let outcome = await job.value
                self.currentFile = nil
                switch outcome {
                case .done:
                    self.runFinished += 1
                    self.dropFileJob(id)
                case .held:
                    break
                case .retry(let service, let problem):
                    if self.fileRetryKind[id] != service { self.fileAttempts[id] = 0 }
                    self.fileRetryKind[id] = service
                    self.fileAttempts[id, default: 0] += 1
                    if self.fileAttempts[id, default: 0] > Self.retryLimit(service: service) {
                        await self.failFile(id, service ? problem : LocalizedText("Connect to the internet and try again."))
                        self.runFinished += 1
                        self.dropFileJob(id)
                    } else {
                        try? await Task.sleep(for: Self.retryWait(service: service))
                    }
                }
            }
            guard let self else { return }
            self.fileWork = nil
            self.fileProcessing.finish(success: !self.filesHeld)
            // A file whose copy finished meanwhile starts the next run.
            if !self.filesHeld { self.runFiles() }
        }
    }

    /// The first file in picked order that is ready: copied in, and not stopped.
    private func nextFile() -> UUID? {
        fileOrder.first { fileJobs[$0]?.copying == false }
    }

    private func dropFileJob(_ id: UUID) {
        fileOrder.removeAll { $0 == id }
        fileJobs[id] = nil
        fileSettings[id] = nil
        transcribedUntil[id] = nil
        fileAttempts[id] = nil
        fileRetryKind[id] = nil
        cancelledFiles.remove(id)
        libraryChanged()
    }

    /// The system ended the queue's background time — it needed the resources, or the person stopped it from its
    /// progress. With the app on screen the queue just goes on; out of sight it stops where it is and waits.
    private func filesExpired() {
        guard fileWork != nil, UIApplication.shared.applicationState != .active else { return }
        filesHeld = true
        currentFile?.task.cancel()
    }

    /// Runs again what the system stopped, and anything still queued. Called when the app becomes active.
    func resumeFiles() {
        filesHeld = false
        requeueOfflineFiles()
        runFiles()
        // A run already going asks again for the system's time: one begun at a launch out of sight was turned down.
        if fileWork != nil, let id = currentFile?.id ?? nextFile(), let index = index(of: id) {
            fileProcessing.begin(title: T("Transcribing"), subtitle: records[index].shownTitle)
        }
        catchUpText()
    }

    /// Summaries a session asked for and didn't get — it was stopped out of sight and the background time ran out — are
    /// written once the app is open again.
    private func resumeSummaries() {
        for record in records where summaryWaits(record) { resumeSummary(record.id) }
    }

    /// A summary the app was asked for and hasn't written, with nothing in its way now.
    private func summaryWaits(_ record: TranscriptRecord) -> Bool {
        record.summaryRequested == true && record.summary == nil && record.status == .completed
            && Self.summaryMayResume(record.error) && record.id != activeRecordID && !summarizing.contains(record.id)
            && fileJobs[record.id] == nil && !gapsPending(record.id)
    }

    /// Whether a transcript still has stretches heard offline on their way into its text; one that failed doesn't count.
    private func gapsPending(_ id: UUID) -> Bool {
        fillingGaps.contains(id) || gapStates[id]?.contains { !$0.failed } == true
    }

    /// Writes a waiting summary in its turn, one at a time, so many waiting don't go out at once.
    private func resumeSummary(_ id: UUID, after wait: Duration = .zero) {
        Task { [weak self] in
            try? await Task.sleep(for: wait)
            await self?.inTurn { [weak self] in
                guard let self, let record = self.records.first(where: { $0.id == id }), self.summaryWaits(record) else { return }
                await self.summarize(id, automatic: true)
            }
        }
    }

    /// No problem shown, or only a summary that failed for want of a connection or a free model.
    private static func summaryMayResume(_ error: LocalizedText?) -> Bool {
        guard let error else { return true }
        return error.context == "Summary failed: " && passes(AppError(error)) != nil
    }

    /// Stops a file. What was transcribed stays, as a transcript cut short; a file with no text yet leaves with its row.
    func cancelFile(_ id: UUID) {
        guard fileJobs[id] != nil else { return }
        if let current = currentFile, current.id == id {
            cancelledFiles.insert(id)
            current.task.cancel()
            return
        }
        copies[id]?.cancel()
        dropFileJob(id)
        endIdleProcessing()
        if let file = importedFile(id) { try? FileManager.default.removeItem(at: file) }
        guard let index = index(of: id), !records[index].segments.isEmpty else {
            Task { await remove(id) }
            return
        }
        records[index].status = .interrupted
        Task { if let index = self.index(of: id) { await self.persist(index) } }
    }

    /// Queues a file whose transcription failed again, from where its text ends.
    func transcribeAgain(_ id: UUID) {
        guard let index = index(of: id), canTranscribeAgain(records[index]) else { return }
        records[index].status = .inProgress
        records[index].error = nil
        queueFile(id, from: records[index].segments.last?.end ?? 0)
        libraryChanged()
        runFiles()
    }

    /// Whether a transcript's file is still here to be transcribed again.
    func canTranscribeAgain(_ record: TranscriptRecord) -> Bool {
        canTranscribeAgain(record.id, isFile: record.source == .file, status: record.status)
    }
    func canTranscribeAgain(_ id: UUID, isFile: Bool, status: RecordStatus) -> Bool {
        isFile && fileJobs[id] == nil && status != .completed && importedFile(id) != nil
    }

    private func queueFile(_ id: UUID, from position: Double) {
        fileJobs[id] = FileJob()
        if !fileOrder.contains(id) { fileOrder.append(id) }
        transcribedUntil[id] = position
    }

    private func failFile(_ id: UUID, _ problem: LocalizedText) async {
        guard let index = index(of: id) else { return }
        records[index].status = records[index].segments.isEmpty ? .failed : .interrupted
        records[index].error = problem
        await persist(index)
    }

    /// What kind of failure passes: the connection (`false`), the service being busy or failing (`true`), or nil for
    /// one a retry can't fix.
    private nonisolated static func passes(_ error: Error) -> Bool? {
        guard let problem = error as? AppError else { return nil }
        if problem.isNetworkFailure { return false }
        switch problem.message.key {
        case "Could not connect. Check the API URL, network and local server.",
             "The service timed out. The request was not retried; try again later or choose another model.":
            return false
        case "HTTP %@. Rate limit or quota exceeded.",
             "HTTP %@. The service is temporarily unavailable. Try again later or choose another model.":
            return true
        case "HTTP %@. The request did not complete. It was not retried.":
            return (Int(problem.message.arguments.first ?? "") ?? 0) >= 500 ? true : nil
        case "Apple's on-device model could not finish this request. Try again or choose another text service.":
            // Busy with other requests, held back for a while, or its assets not ready: worth another try later.
            return true
        default:
            return nil
        }
    }

    private func transcribeFile(_ id: UUID) async -> FileOutcome {
        #if DEBUG
        if Self.demo { return await demoFile(id) }
        #endif
        guard let index = index(of: id) else { return .done }
        let configuration = fileSettings[id] ?? fileConfiguration(for: records[index])
        let translates = records[index].targetLanguage != nil
        let wantsSummary = records[index].summaryRequested == true
        let resumeAt = transcribedUntil[id] ?? 0
        if resumeAt == 0 { records[index].segments = [] }
        records[index].status = .inProgress
        fileJobs[id]?.running = true
        defer { fileJobs[id]?.running = false }
        // Read in short stretches, sent in parts cut at pauses: about 20 s for Apple Speech, 5 min for Gemini.
        let decoder = MediaDecoder(chunkSeconds: 10)
        var cutter = configuration.speechProvider == .appleSpeech ? SilenceCutter(seconds: 20, leeway: 5)
                                                                   : SilenceCutter(seconds: 300, leeway: 30)
        var ticker: Task<Void, Never>?
        defer { ticker?.cancel() }
        // Every part heard: what is left is translating its lines.
        var heard = false
        do {
            guard let file = importedFile(id) else { throw AppError("Choose another file; this one couldn't be opened.") }
            let key = configuration.speechProvider == .appleSpeech ? "" : try await KeychainStore.read(endpoint: configuration.speechEndpoint)
            if configuration.speechProvider != .appleSpeech && key.isEmpty { throw AppError("Save an API key for the speech service.") }
            if configuration.speechProvider == .appleSpeech {
                try await Self.prepareFileSpeech(configuration.appleSpeechLocale)
                try await fileSpeech.load(locale: configuration.appleSpeechLocale)
            }
            // Going on where an earlier pass stopped, the audio before it isn't decoded again.
            let duration = try await decoder.open(file, from: resumeAt)
            if duration > 0, let index = self.index(of: id) { records[index].recordingDuration = duration }
            fileJobs[id]?.indeterminate = duration <= 0
            let share = translates ? 0.8 : 1.0
            var reading = true
            while reading {
                let stretch = try await decoder.next()
                if stretch == nil { reading = false }
                let parts = stretch.map { cutter.push($0) } ?? (cutter.flush().map { [$0] } ?? [])
                for chunk in parts {
                // On the device, a live session goes first.
                while configuration.speechProvider == .appleSpeech && busy { try await Task.sleep(for: .seconds(1)) }
                try Task.checkCancellation()
                let end = chunk.start + chunk.duration
                guard end > resumeAt + 0.5 else { continue }
                // While a part is out, the ring creeps toward its end, so a long part never looks stalled.
                if duration > 0 {
                    let from = share * min(1, chunk.start / duration), to = share * min(1, end / duration)
                    ticker?.cancel()
                    ticker = Task { [weak self] in
                        var value = from
                        while !Task.isCancelled {
                            try? await Task.sleep(for: .seconds(2))
                            guard !Task.isCancelled else { return }
                            value += (to - value) * 0.08
                            self?.setFileProgress(id, value)
                        }
                    }
                }
                let segments = try await transcribePart(chunk, configuration: configuration, key: key)
                ticker?.cancel()
                try Task.checkCancellation()
                guard let index = self.index(of: id) else { await decoder.cancel(); return .done }
                records[index].segments.append(contentsOf: segments.filter { $0.end > resumeAt })
                records[index].segments.sort { $0.start < $1.start }
                transcribedUntil[id] = end
                fileAttempts[id] = nil
                await persist(index)
                if duration > 0 { setFileProgress(id, share * min(1, end / duration)) }
                }
            }
            await decoder.cancel()
            await fileSpeech.unload()
            heard = true
            if translates, let index = self.index(of: id), let target = records[index].targetLanguage {
                let lines = records[index].segments.filter { $0.translation?.isEmpty != false && $0.text.contains { !$0.isWhitespace } }
                await translate(lines.map(\.id), in: id, target: target, using: configuration) { [weak self] done, total in
                    self?.setFileProgress(id, share + (1 - share) * Double(done) / Double(max(1, total)))
                }
            }
            try Task.checkCancellation()
            guard let index = self.index(of: id) else { return .done }
            records[index].status = .completed
            records[index].error = nil
            let hasText = !records[index].segments.isEmpty
            await persist(index)
            try? FileManager.default.removeItem(at: file)
            if wantsSummary && hasText {
                let hold = BackgroundHold("Summary")
                Task {
                    await self.summarize(id, settings: configuration, automatic: true)
                    hold.end()
                }
            }
            return .done
        } catch {
            ticker?.cancel()
            await decoder.cancel()
            await fileSpeech.unload()
            guard let index = self.index(of: id) else { return .done }
            if cancelledFiles.contains(id) {
                // Stopped by hand: what was heard stays, and the rest of the file is let go. Stopped while translating,
                // the transcript is whole; its lines without a translation wait for Complete Translation.
                if let file = importedFile(id) { try? FileManager.default.removeItem(at: file) }
                if records[index].segments.isEmpty {
                    await remove(id)
                } else {
                    records[index].status = heard ? .completed : .interrupted
                    if heard {
                        records[index].error = nil
                        for line in records[index].segments.indices where records[index].segments[line].translation?.isEmpty != false
                            && records[index].segments[line].translationError == nil
                            && records[index].segments[line].text.contains(where: { !$0.isWhitespace }) {
                            records[index].segments[line].translationError = LocalizedText("Translation stopped")
                        }
                    }
                    await persist(index)
                }
                return .done
            }
            if filesHeld || error is CancellationError {
                await persist(index)
                return .held
            }
            if let gaveUp = error as? PartGaveUp {
                // Tried where it stopped as often as such a failure is worth: the file stops with the reason, and
                // one that wanted the connection is queued again once it is back.
                await failFile(id, gaveUp.problem)
                return .done
            }
            if let service = Self.passes(error) {
                await persist(index)
                return .retry(service: service, problem: LocalizedText(error: error))
            }
            await failFile(id, LocalizedText(error: error))
            return .done
        }
    }

    /// One part of a file, tried again where it is when what failed passes, so the file isn't read again from its start:
    /// without a connection it waits for one, uncounted; a lost connection is tried 30 times, a busy service and one
    /// that timed out 3. Then it gives up with the reason.
    private func transcribePart(_ chunk: AudioChunk, configuration: AppSettings, key: String) async throws -> [TranscriptSegment] {
        var tries: [FileFailure: Int] = [:]
        while true {
            do {
                return configuration.speechProvider == .appleSpeech
                    ? try await fileSpeech.transcribe(chunk, vocabulary: configuration.vocabulary)
                    : Self.sentenceLines(try await api.transcribe(chunk, settings: configuration, key: key))
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                guard let kind = FileFailure(error) else { throw error }
                if kind == .connection && !online {
                    while !online { try await Task.sleep(for: .seconds(1)) }
                    continue
                }
                tries[kind, default: 0] += 1
                guard tries[kind, default: 0] <= kind.tries else {
                    throw PartGaveUp(problem: kind == .connection ? LocalizedText("Connect to the internet and try again.")
                                                                  : LocalizedText(error: error))
                }
                try await Task.sleep(for: kind.wait)
            }
        }
    }

    /// What stopped a part of a file, among the failures another try can mend.
    private enum FileFailure: Hashable {
        case connection, service, timeout
        init?(_ error: Error) {
            if AppModel.timedOut(error) {
                self = .timeout
                return
            }
            guard let service = AppModel.passes(error) else { return nil }
            self = service ? .service : .connection
        }
        var tries: Int { self == .connection ? 30 : 3 }
        var wait: Duration { .seconds(self == .service ? 30 : 10) }
    }

    /// A part of a file that was tried as often as its failure is worth.
    private struct PartGaveUp: Error {
        let problem: LocalizedText
    }

    /// Apple Speech for a file's language, downloaded if it isn't yet; the live session's own status is left alone.
    private static func prepareFileSpeech(_ locale: String) async throws {
        var status = await NativeAppleSpeech.status(locale: locale)
        if status == .downloadRequired || status == .downloading {
            try await NativeAppleSpeech.install(locale: locale)
            status = await NativeAppleSpeech.status(locale: locale)
        }
        switch status {
        case .installed: return
        case .unsupported: throw AppError("This language is not supported by Apple SpeechTranscriber.")
        default: throw AppError("Apple SpeechTranscriber is unavailable on this Mac.")
        }
    }

    private func setFileProgress(_ id: UUID, _ value: Double) {
        guard fileJobs[id] != nil else { return }
        fileJobs[id]?.progress = value
        guard let index = index(of: id) else { return }
        let total = Double(max(1, max(runTotal, runFinished + fileOrder.count)))
        fileProcessing.update(fraction: (Double(runFinished) + value) / total, title: T("Transcribing"),
                              subtitle: records[index].shownTitle)
    }

    /// Files given up for want of a connection go back in the queue, from where their text ends, once it is back.
    func requeueOfflineFiles() {
        guard online else { return }
        var queued = false
        for index in records.indices where records[index].source == .file && fileJobs[records[index].id] == nil
            && records[index].error?.key == "Connect to the internet and try again." && importedFile(records[index].id) != nil {
            records[index].status = .inProgress
            records[index].error = nil
            queueFile(records[index].id, from: records[index].segments.last?.end ?? 0)
            queued = true
        }
        if queued {
            libraryChanged()
            runFiles()
        }
    }

    /// Files a previous run left half done — the app was closed or stopped — go on from where their text ends, with
    /// the choices they were picked with; copies nobody needs any more go. A row whose copy never finished stays,
    /// saying the file is to be chosen again.
    private func requeueFiles(sweeping: Bool) {
        if sweeping { sweepImports() }
        for index in records.indices where records[index].source == .file && records[index].status == .interrupted
            && records[index].error == nil && records[index].segments.isEmpty && importedFile(records[index].id) == nil {
            records[index].status = .failed
            records[index].error = LocalizedText("Choose the file again; it wasn't fully imported.")
            try? store.save(records[index])
        }
        for index in records.indices where records[index].source == .file && records[index].status == .interrupted
            && records[index].error == nil && importedFile(records[index].id) != nil && fileJobs[records[index].id] == nil {
            records[index].status = .inProgress
            queueFile(records[index].id, from: records[index].segments.last?.end ?? 0)
        }
        runFiles()
    }

    /// Removes copies whose transcript is gone or done, and copies cut short. In the Inbox, where the system puts a file
    /// opened in the app, only what was left there a day ago goes: the newest may be the one the app was opened with.
    private func sweepImports() {
        let manager = FileManager.default
        let keep = Set(records.filter { $0.source == .file && $0.status != .completed }.compactMap(\.sourcePath))
        for file in (try? manager.contentsOfDirectory(at: imports, includingPropertiesForKeys: nil)) ?? []
        where !keep.contains(file.lastPathComponent) {
            try? manager.removeItem(at: file)
        }
        let inbox = paths.recordings.deletingLastPathComponent().appendingPathComponent("Inbox", isDirectory: true)
        let dayAgo = Date.now.addingTimeInterval(-24 * 60 * 60)
        // When the file arrived there, not when it was last changed: a copy keeps the original's date.
        for file in (try? manager.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.addedToDirectoryDateKey])) ?? [] {
            guard let added = (try? file.resourceValues(forKeys: [.addedToDirectoryDateKey]))?.addedToDirectoryDate else { continue }
            if added < dayAgo { try? manager.removeItem(at: file) }
        }
    }

    // MARK: The library

    /// Moves a transcript to Recently Deleted, with its recording. A file being transcribed stops first and keeps what
    /// it heard; one with nothing heard yet, or still coming in, just goes.
    func delete(_ id: UUID) {
        guard id != activeRecordID, !settingAside.contains(id) else { return }
        settingAside.insert(id)
        Task {
            defer { settingAside.remove(id) }
            if let current = currentFile, current.id == id {
                cancelledFiles.insert(id)
                current.task.cancel()
                _ = await current.task.value
            } else if fileJobs[id]?.copying == true {
                copies[id]?.cancel()
                dropFileJob(id)
                endIdleProcessing()
                await remove(id)
                return
            } else if fileJobs[id] != nil {
                dropFileJob(id)
                endIdleProcessing()
            }
            await setAside(id)
        }
    }
    @ObservationIgnored private var settingAside: Set<UUID> = []

    /// Where deleted transcripts wait 30 days, each in a folder of its own with its recording, the copy of its file and
    /// the audio still to transcribe: out of the library, and out of sight of the Files app.
    private var recentlyDeletedFolder: URL { paths.root.appendingPathComponent("Recently Deleted", isDirectory: true) }
    private static let keptDays = 30
    /// How many transcripts are in Recently Deleted.
    private(set) var deletedCount = 0

    /// In its turn among the transcript's file changes: a recording still being moved into place, or a rename, finishes
    /// first, and the transcript goes as it is then.
    private func setAside(_ id: UUID) async {
        await inOrder(for: id) { await self.setAsideNow(id) }
    }

    private func setAsideNow(_ id: UUID) async {
        guard let index = index(of: id) else { return }
        if records[index].status == .inProgress { records[index].status = .interrupted }
        await persist(index)
        let manager = FileManager.default
        let folder = recentlyDeletedFolder.appendingPathComponent(id.uuidString, isDirectory: true)
        do {
            try? manager.removeItem(at: folder)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            // The transcript goes first, at once: from then on it is deleted, whatever is moved after it.
            try await writer.setAside(id, to: folder.appendingPathComponent("record.json"))
        } catch {
            try? manager.removeItem(at: folder)
            alert = .problem(Self.storageProblem(error))
            return
        }
        guard let index = self.index(of: id) else { return }
        let record = records[index]
        if let store = gapStores.removeValue(forKey: id) { await store.close() }
        moveCompanions(of: record, into: folder)
        records.removeAll { $0.id == id }
        gapStates[id] = nil
        fillingGaps.remove(id)
        libraryChanged()
        countDeleted()
    }

    /// A transcript's own files, beside it in Recently Deleted: its recording, the copy of its file, the audio still to
    /// transcribe, and a recording's stream still to be moved into place.
    private func moveCompanions(of record: TranscriptRecord, into folder: URL) {
        let manager = FileManager.default
        func move(_ file: URL, into part: String) {
            guard manager.fileExists(atPath: file.path) else { return }
            let place = folder.appendingPathComponent(part, isDirectory: true)
            try? manager.createDirectory(at: place, withIntermediateDirectories: true)
            try? manager.moveItem(at: file, to: place.appendingPathComponent(file.lastPathComponent))
        }
        if record.hasRecording == true { move(paths.recording(record), into: "Recording") }
        if let name = record.sourcePath { move(imports.appendingPathComponent(URL(fileURLWithPath: name).lastPathComponent), into: "Import") }
        move(RecordingFile.working(record.id, paths: paths), into: "Working")
        let gaps = OfflineGaps.folder(for: record.id, paths: paths)
        if manager.fileExists(atPath: gaps.path), !manager.fileExists(atPath: folder.appendingPathComponent("Gaps").path) {
            try? manager.moveItem(at: gaps, to: folder.appendingPathComponent("Gaps"))
        }
    }

    /// A deletion the app was ended in the middle of is finished: the files of a transcript already set aside follow
    /// it, before the launch's sweep takes them for files of no transcript.
    private func completeSetAsides() {
        let manager = FileManager.default
        for name in (try? manager.contentsOfDirectory(atPath: recentlyDeletedFolder.path)) ?? [] {
            guard let id = UUID(uuidString: name), !recordIDs.contains(id) else { continue }
            let folder = recentlyDeletedFolder.appendingPathComponent(name, isDirectory: true)
            guard let record = try? store.record(at: folder.appendingPathComponent("record.json")) else { continue }
            moveCompanions(of: record, into: folder)
        }
    }

    private func countDeleted() {
        deletedCount = ((try? FileManager.default.contentsOfDirectory(atPath: recentlyDeletedFolder.path)) ?? [])
            .filter { UUID(uuidString: $0) != nil }.count
    }

    /// A transcript in Recently Deleted, as its list shows it.
    struct DeletedTranscript: Identifiable, Equatable, Sendable {
        let id: UUID
        let title: String
        let createdAt: Date
        let duration: Double
        let deletedAt: Date
    }

    /// What Recently Deleted holds, the last deleted first. Read when it is opened: a transcript may be long.
    func recentlyDeleted() async -> [DeletedTranscript] {
        let folder = recentlyDeletedFolder, store = self.store
        return await Task.detached {
            let manager = FileManager.default
            var items: [DeletedTranscript] = []
            for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] {
                guard let id = UUID(uuidString: name) else { continue }
                let item = folder.appendingPathComponent(name, isDirectory: true)
                guard let record = try? store.record(at: item.appendingPathComponent("record.json")) else { continue }
                let deletedAt = (try? item.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .now
                items.append(DeletedTranscript(id: id, title: record.shownTitle, createdAt: record.createdAt,
                                               duration: record.duration, deletedAt: deletedAt))
            }
            return items.sorted { $0.deletedAt > $1.deletedAt }
        }.value
    }

    /// Puts a transcript back in the library, with its recording, its file and the audio it still had to transcribe.
    func recover(_ id: UUID) async {
        await inOrder(for: id) { await self.recoverNow(id) }
    }

    private func recoverNow(_ id: UUID) async {
        let manager = FileManager.default
        let folder = recentlyDeletedFolder.appendingPathComponent(id.uuidString, isDirectory: true)
        let file = folder.appendingPathComponent("record.json")
        guard !recordIDs.contains(id), let record = try? store.record(at: file) else { return }
        func contents(_ part: String) -> [URL] {
            (try? manager.contentsOfDirectory(at: folder.appendingPathComponent(part), includingPropertiesForKeys: nil)) ?? []
        }
        // Its files first, so a transcript back in the library never misses one still in the folder.
        for kept in contents("Recording") {
            let place = paths.recording(record)
            try? manager.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !manager.fileExists(atPath: place.path) { try? manager.moveItem(at: kept, to: place) }
        }
        for kept in contents("Import") {
            try? manager.createDirectory(at: imports, withIntermediateDirectories: true)
            try? manager.moveItem(at: kept, to: imports.appendingPathComponent(kept.lastPathComponent))
        }
        let working = RecordingFile.working(id, paths: paths)
        for kept in contents("Working") where !manager.fileExists(atPath: working.path) {
            try? manager.createDirectory(at: working.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? manager.moveItem(at: kept, to: working)
        }
        let gaps = OfflineGaps.folder(for: id, paths: paths)
        if manager.fileExists(atPath: folder.appendingPathComponent("Gaps").path), !manager.fileExists(atPath: gaps.path) {
            try? manager.createDirectory(at: gaps.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? manager.moveItem(at: folder.appendingPathComponent("Gaps"), to: gaps)
        }
        do { try await writer.takeBack(id, from: file) } catch {
            alert = .problem(Self.storageProblem(error))
            return
        }
        try? manager.removeItem(at: folder)
        var back = record
        let streaming = manager.fileExists(atPath: working.path)
        if back.hasRecording == true, !streaming, !manager.fileExists(atPath: paths.recording(back).path) { back.hasRecording = nil }
        let place = records.firstIndex { $0.createdAt < back.createdAt } ?? records.endIndex
        records.insert(back, at: place)
        let missing = OfflineGaps.recorded(in: gaps).gaps
        if !missing.isEmpty { gapStates[id] = missing.map { GapState(start: $0.start, end: $0.end, failed: true) } }
        libraryChanged()
        countDeleted()
        // A recording whose stream was still to be moved into place goes on, after this in its turn.
        if streaming { Task { await self.keepRecording(id) } }
    }

    /// Deletes a transcript in Recently Deleted for good, with everything kept with it.
    func deleteForever(_ id: UUID) async {
        let manager = FileManager.default
        let folder = recentlyDeletedFolder.appendingPathComponent(id.uuidString, isDirectory: true)
        // A recording the app was ended before it moved is still where it was.
        if let record = try? store.record(at: folder.appendingPathComponent("record.json")), record.hasRecording == true,
           !recordIDs.contains(id) {
            try? manager.removeItem(at: paths.recording(record))
        }
        try? manager.removeItem(at: folder)
        countDeleted()
    }

    /// Transcripts deleted more than 30 days ago go for good; a folder the app was ended in the middle of making goes.
    private func purgeRecentlyDeleted() {
        let manager = FileManager.default
        let limit = Date.now.addingTimeInterval(-Double(Self.keptDays) * 24 * 60 * 60)
        for name in (try? manager.contentsOfDirectory(atPath: recentlyDeletedFolder.path)) ?? [] {
            let folder = recentlyDeletedFolder.appendingPathComponent(name, isDirectory: true)
            guard let id = UUID(uuidString: name), manager.fileExists(atPath: folder.appendingPathComponent("record.json").path) else {
                try? manager.removeItem(at: folder)
                continue
            }
            let made = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .now
            if made < limit { Task { await deleteForever(id) } }
        }
        countDeleted()
    }

    private func remove(_ id: UUID) async {
        records.removeAll { $0.id == id }
        libraryChanged()
        try? FileManager.default.removeItem(at: RecordingFile.working(id, paths: paths))
        gapStates[id] = nil
        if let store = gapStores.removeValue(forKey: id) { await store.discard() }
        fillingGaps.remove(id)
        try? FileManager.default.removeItem(at: OfflineGaps.folder(for: id, paths: paths))
        do { try await writer.delete(id) } catch { alert = .problem(LocalizedText(error: error)) }
    }

    /// A title the app wrote, given in its turn: only while the transcript's title is still one the app chose.
    private func renameGenerated(_ id: UUID, to title: String) async {
        await inOrder(for: id) {
            guard let index = self.index(of: id), (self.records[index].titleOrigin ?? .generated) == .generated else { return }
            guard let renamed = try? await self.writer.rename(self.fileReady(self.records[index]), title: title, origin: .generated),
                  let index = self.index(of: id) else { return }
            self.take(renamed, at: index)
        }
    }

    /// The transcript as a rename starts from: a recording removed in the Files app leaves it to rename on its own.
    private func fileReady(_ record: TranscriptRecord) -> TranscriptRecord {
        var record = record.committedSnapshot
        if record.hasRecording == true, !FileManager.default.fileExists(atPath: paths.recording(record).path) { record.hasRecording = nil }
        return record
    }

    /// What a rename changed, put on the transcript as it is now: lines may have come in meanwhile.
    private func take(_ renamed: TranscriptRecord, at index: Int) {
        records[index].title = renamed.title
        records[index].titleOrigin = renamed.titleOrigin
        records[index].hasRecording = renamed.hasRecording
        records[index].recordingFilename = renamed.recordingFilename
        records[index].recordingDirectory = renamed.recordingDirectory
        records[index].recordingPreviousPath = renamed.recordingPreviousPath
    }

    func rename(_ id: UUID, title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = index(of: id), !title.isEmpty, title != records[index].title else { return }
        if id == activeRecordID, FileManager.default.fileExists(atPath: RecordingFile.working(id, paths: paths).path) {
            // The running session's audio isn't in the Recordings folder yet; it takes this name when it is kept.
            records[index].title = title
            records[index].titleOrigin = .manual
            libraryChanged()
            Task { if let index = self.index(of: id) { await self.persist(index) } }
            return
        }
        // The new name shows at once, and a title the app writes meanwhile gives way to it; the files follow in turn.
        let previous = (records[index].title, records[index].titleOrigin)
        records[index].title = title
        records[index].titleOrigin = .manual
        libraryChanged()
        Task {
            await inOrder(for: id) {
                guard let index = self.index(of: id) else { return }
                do {
                    let renamed = try await self.writer.rename(self.fileReady(self.records[index]), title: title, origin: .manual)
                    guard let index = self.index(of: id) else { return }
                    self.take(renamed, at: index)
                    self.libraryChanged()
                    await self.persist(index)
                } catch {
                    if let index = self.index(of: id), self.records[index].title == title {
                        (self.records[index].title, self.records[index].titleOrigin) = previous
                        self.libraryChanged()
                    }
                    self.alert = .problem(LocalizedText(error: error))
                }
            }
        }
    }
}
#if DEBUG
/// Sample content for screenshots and checks in the simulator, which has no Apple Speech and must never use a real key:
/// the solar-panel lecture the other platforms' pictures show, and a made-up library. Debug builds only.
extension AppModel {
    static var demo: Bool { UserDefaults.standard.bool(forKey: "AltranscribeDemo") }

    /// Checks of what waits for the connection, with the Mac's own left alone: the connection is gone while a file
    /// named offline is in Caches.
    private func followDemoNetwork() {
        guard UserDefaults.standard.bool(forKey: "AltranscribeDemoNetworkFile") else { return }
        let marker = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("offline")
        Task { [weak self] in
            while let model = self {
                let gone = FileManager.default.fileExists(atPath: marker.path)
                if gone == model.online { model.connectionChanged(!gone) }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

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
            if configuration.translate, let index = self.index(of: id) {
                records[index].translated(by: sessionDirect ? configuration.liveSpeechModel : configuration.effectiveTextModel)
            }
            await apply([segment], partial: nil, to: id, provider: .appleSpeech)
        }
        while (phase == .recording || phase == .paused) && !discarding { try? await Task.sleep(for: .milliseconds(100)) }
        meter.cancel()
        if discarding {
            await remove(id)
        } else {
            await finish(id, duration: elapsedNow)
            if configuration.summarize { Task { await self.summarize(id, settings: configuration, automatic: true) } }
        }
        activeRecordID = nil
        phase = .idle; levels.set(0); clockStart = nil; clockPausedAt = nil; work = nil
        libraryChanged()
    }

    /// Two picked files, queued, for the In Progress rows: placeholders stand in for the audio.
    fileprivate func seedDemoFiles() {
        guard UserDefaults.standard.bool(forKey: "AltranscribeDemoFiles") else { return }
        let zh = InterfaceLanguage.current == .simplifiedChinese
        try? FileManager.default.createDirectory(at: imports, withIntermediateDirectories: true)
        for name in zh ? ["访谈录音", "物理讲座 第 3 讲"] : ["Interview recording", "Physics lecture 3"] {
            let id = UUID()
            let copy = imports.appendingPathComponent(id.uuidString).appendingPathExtension("m4a")
            FileManager.default.createFile(atPath: copy.path, contents: Data())
            var record = TranscriptRecord(title: name, source: .file, language: "en", speechModel: GeminiSpeechModels.file[0])
            record.id = id
            record.sourcePath = copy.lastPathComponent
            try? store.save(record)
            records.insert(record, at: 0)
            queueFile(id, from: 0)
        }
    }

    /// A file transcribed in a few seconds, the lecture's lines arriving part by part.
    fileprivate func demoFile(_ id: UUID) async -> FileOutcome {
        let steps = 10
        fileJobs[id]?.running = true
        defer { fileJobs[id]?.running = false }
        for step in 1...steps {
            try? await Task.sleep(for: .seconds(1.5))
            guard let index = index(of: id) else { return .done }
            if Task.isCancelled || cancelledFiles.contains(id) {
                if let file = importedFile(id) { try? FileManager.default.removeItem(at: file) }
                if records[index].segments.isEmpty { await remove(id) } else {
                    records[index].status = .interrupted
                    await persist(index)
                }
                return .done
            }
            if step % 2 == 0, step / 2 <= Self.lecture.count, Self.lecture[step / 2 - 1].1 > (transcribedUntil[id] ?? 0) {
                let (start, end, text, _) = Self.lecture[step / 2 - 1]
                records[index].segments.append(TranscriptSegment(start: start, end: end, text: text))
                transcribedUntil[id] = end
                records[index].recordingDuration = 36.4
                await persist(index)
            }
            setFileProgress(id, Double(step) / Double(steps))
        }
        guard let index = index(of: id) else { return .done }
        records[index].status = .completed
        await persist(index)
        if let file = importedFile(id) { try? FileManager.default.removeItem(at: file) }
        return .done
    }

    /// The lecture's summary and title, as a text model would write them.
    fileprivate func demoSummary(_ id: UUID) async {
        try? await Task.sleep(for: .seconds(2))
        guard let index = index(of: id) else { return }
        let zh = InterfaceLanguage.current == .simplifiedChinese
        records[index].summary = zh
            ? "- 太阳能板由许多小单元组成，每个单元含一层薄薄的硅。\n- 阳光使硅中的电子脱离，产生直流电。\n- 逆变器把直流电转换为家用的交流电。\n- 下周讲电池如何储存这些电能。"
            : "- Solar panels are made of many small cells, each with a thin layer of silicon.\n- Sunlight knocks electrons loose in the silicon and creates a direct current.\n- An inverter turns it into the alternating current used at home.\n- Next week: how batteries store this energy."
        records[index].summaryLanguage = zh ? "zh" : "en"
        if (records[index].titleOrigin ?? .generated) == .generated {
            await renameGenerated(id, to: zh ? "太阳能板发电原理简介" : "How Solar Panels Generate Electricity")
        }
        guard let index = self.index(of: id) else { return }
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
            record.status = .completed
            record.recordingDuration = item.3
            if index == 0 {
                record.segments = Self.lecture.map { line in
                    var segment = TranscriptSegment(start: line.0, end: line.1, text: line.2)
                    segment.translation = line.3
                    return segment
                }
                record.targetLanguage = "zh"
                record.translationModel = TextModelPresets.anthropic[0]
            } else {
                record.segments = [TranscriptSegment(start: 0, end: 4, text: "…"), TranscriptSegment(start: item.3 - 4, end: item.3, text: "…")]
            }
            if index == 3 {
                // One translated transcript whose last line failed, for the triangle and the row under its title; made
                // before the model that translates was kept.
                record.targetLanguage = "zh"
                record.segments[0].translation = "…"
                record.segments[1].translationError = LocalizedText("Connect to the internet and try again.")
                record.segments[1].translationSource = record.segments[1].text
            }
            try? store.save(record)
        }
        records = (try? store.load().records) ?? []
    }
}
#endif
