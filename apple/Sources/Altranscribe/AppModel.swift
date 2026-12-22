import AppKit
import AVFoundation
import CryptoKit
import Observation
import UniformTypeIdentifiers
import AltranscribeCore

/// What the sidebar has selected: a capture page or a saved transcript.
enum Destination: Hashable {
    case live, files, transcript(UUID)
}

enum SessionPhase { case idle, preparing, recording, paused, finishing, files }
enum SettingsPage: Hashable { case general, speech, text }

/// What keeps the next session from starting, said once above the Start button with the one action that fixes it.
struct Blocker: Equatable {
    enum Action: Equatable {
        /// Opens a Settings tab; on the Speech tab, with the named engine's group open.
        case settings(SettingsPage, SpeechProvider?)
        case downloadLanguage
        case cancelDownload
    }
    let text: LocalizedText
    var action: Action?
    /// Something is under way, such as a language download: a spinner instead of the warning sign.
    var working = false

    var actionTitle: String? {
        switch action {
        case .settings(.speech, let engine?) where engine.isLocal: L("Models…")
        case .settings(.speech, _): L("Speech Settings…")
        case .settings(.text, _): L("Text Settings…")
        case .settings(.general, _): L("Settings…")
        case .downloadLanguage: L("Download")
        case .cancelDownload: L("Cancel")
        case nil: nil
        }
    }
}
enum QueueStatus { case waiting, processing, completed, failed, cancelled }
/// The file the queue is working on, for the progress shown on the files page.
struct FileRun: Equatable {
    enum Stage: Equatable { case transcribing, translating, summarizing }
    let recordID: UUID
    let fileName: String
    let duration: Double
    let configuration: AppSettings
    var resumedAt = 0.0
    var processed = 0.0 { didSet { updated = .now } }
    var stage = Stage.transcribing
    var textFailure: AppError?
    // Consecutive replies can straddle the end of a decoded audio block.
    var previousServerFailure = false
    let started = Date()
    /// When `processed` last moved, so speed and time left stay steady between chunks.
    private(set) var updated = Date()
}

/// One model an engine can use without downloading anything.
struct SpeechModelChoice: Identifiable, Hashable {
    let id: String
    let title: String
}

/// An entry of the speech model menu: an engine that takes no model choice, or one of an engine's models.
struct SpeechChoice: Hashable, Sendable {
    let engine: SpeechProvider
    var model: String?
}

/// An engine in the speech model menu, with the models it offers; none when the engine is one choice by itself.
struct SpeechMenuGroup: Identifiable {
    let engine: SpeechProvider
    let models: [SpeechModelChoice]
    var id: SpeechProvider { engine }
}

/// Where a live session listens: a microphone, the one that follows the system when `nil`, or what the Mac plays.
enum SourceChoice: Hashable {
    case microphone(String?)
    case system
}

/// A receipt describes exactly what this queue item already recognized.
/// It lives only as long as the queue. No PCM or credential is retained.
private struct FileCheckpoint {
    struct Plan: Equatable {
        let provider: SpeechProvider
        let model, endpoint, language, vocabulary: String
        let target: String?
        let boost: Bool

        init?(_ settings: AppSettings) {
            provider = settings.speechProvider
            switch provider {
            // These engines carry audio and uncommitted hypotheses between
            // calls. A fresh decoder cannot resume their hidden state.
            case .nemotron, .cohere: return nil
            case .whisper: model = settings.effectiveModelPath
            case .fluidAudio: model = settings.fluidAudioModel.id
            case .appleSpeech: model = settings.appleSpeechLocale
            case .compatible: model = settings.effectiveSpeechModel
            case .gemini: model = settings.effectiveGeminiSpeechModel
            }
            endpoint = provider.isLocal ? "" : settings.speechEndpoint
            language = settings.recognitionLanguage
            vocabulary = settings.supportsVocabulary ? settings.vocabulary : ""
            target = settings.translate ? settings.targetLanguage : nil
            boost = provider.isLocal && settings.boostQuietFiles == true
        }
    }

    // A different recognition plan can start a new record. A different
    // file needs an explicit import, even if the settings also changed.
    struct Media: Equatable {
        let size: UInt64?
        let modified: Date?

        init(_ url: URL) {
            let info = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
            size = info?[.size] as? UInt64
            modified = info?[.modificationDate] as? Date
        }
    }

    struct Block: Equatable, Sendable {
        let start: Double, end: Double
        let digest: SHA256.Digest

        @concurrent static func identify(_ chunk: AudioChunk) async -> Self {
            var hash = SHA256()
            chunk.samples.withUnsafeBytes { hash.update(bufferPointer: $0) }
            return Self(start: chunk.start, end: chunk.start + chunk.duration, digest: hash.finalize())
        }
    }

    let plan: Plan
    let media: Media
    var blocks: [Block] = []
}

struct QueuedFile: Identifiable {
    let id = UUID()
    let url: URL
    /// Resolve identity once, while keeping the user's chosen spelling for display and history.
    let location: URL
    init(url: URL) {
        self.url = url
        location = url.standardizedFileURL.resolvingSymlinksInPath()
    }
    var isPending: Bool { status == .waiting || status == .processing }
    var gaps: TextGaps = []
    var isClearable: Bool { status == .completed && gaps.isEmpty }
    var status: QueueStatus = .waiting
    var progress = 0.0
    var error: LocalizedText?
    var recordID: UUID?
    fileprivate var checkpoint: FileCheckpoint?
    /// The file's length, once it has been read.
    var duration: Double?
}

/// One answer per transcript, written by the threads of a parallel search, each into its own place.
private final class SearchResults: @unchecked Sendable {
    private let buffer: UnsafeMutableBufferPointer<Bool>
    init(count: Int) { buffer = .allocate(capacity: count); buffer.initialize(repeating: false) }
    deinit { buffer.deallocate() }
    func set(_ index: Int, _ value: Bool) { buffer[index] = value }
    var values: [Bool] { Array(buffer) }
}

/// Serialize snapshots off the UI actor; a late interim save cannot replace a newer final save.
private actor RecordWriter {
    let store: RecordStore
    private var revisions: [UUID: UInt64] = [:]
    init(store: RecordStore) { self.store = store }
    func save(_ record: TranscriptRecord, revision: UInt64) throws {
        guard revision > revisions[record.id, default: 0] else { return }
        try store.save(record)
        revisions[record.id] = revision
    }
}

/// Session preparation and server discovery must consult the same endpoint-scoped key store.
@MainActor struct ServiceKeys {
    var read: (String) async throws -> String = { try await KeychainStore.read(endpoint: $0) }
    var contains: (String) async throws -> Bool = { try await KeychainStore.contains(endpoint: $0) }
}

@MainActor @Observable final class AppModel {
    var settings = AppSettings() {
        didSet {
            // Permission is tied to the exact session configuration shown in Options.
            if settings != oldValue { useVocabularyForNextTranslation = false }
            // Every address the app reaches is checked by the core, with Tailscale numbers as Advanced allows.
            APIEndpoint.tailscaleHTTP = settings.allowsTailscaleHTTP == true
        }
    }
    var useVocabularyForNextTranslation = false
    private var sessionTranslationTerms: [String] = []
    func canIncludeTranslationTerms(live: Bool) -> Bool {
        settings.translate && settings.supportsVocabulary(live: live) && !settings.vocabularyTerms.isEmpty
    }
    private func beginSession(live: Bool) -> AppSettings {
        saveSettings()
        sessionTranslationTerms = useVocabularyForNextTranslation && canIncludeTranslationTerms(live: live)
            ? settings.vocabularyTerms : []
        useVocabularyForNextTranslation = false
        return settings
    }
    var destination: Destination? = .live {
        didSet {
            if destination != oldValue {
                showsOptions = false; showsInfo = false; useVocabularyForNextTranslation = false
            }
        }
    }
    /// The session options' popover on the composer, and a transcript's Info popover; each closes with its page.
    var showsOptions = false
    var showsInfo = false
    var settingsPage: SettingsPage = .general
    /// The engine whose group Settings ▸ Speech opens with, when it is opened to set that engine up.
    var settingsFocus: SpeechProvider?
    var source: AudioSource {
        get { settings.liveSource == .system ? .system : .microphone }
        set { settings.liveSource = newValue == .system ? .system : .microphone }
    }
    var records: [TranscriptRecord] = []
    var activeRecordID: UUID?
    var queue: [QueuedFile] = []
    var queueRunning = false
    var phase: SessionPhase = .idle
    var status = LocalizedText("Ready")
    var meter: Float = 0
    var elapsed = 0.0
    var search = "" {
        didSet {
            guard search != oldValue else { return }
            // Typing on narrows a search: a transcript without the shorter text cannot have the longer one, so only
            // what matched before is searched again.
            if !oldValue.isEmpty, search.localizedStandardContains(oldValue) {
                searchMatches = searchMatches.filter { !$0.value.matches }
            } else {
                searchMatches.removeAll()
            }
        }
    }
    /// Main and Settings share one error. Opening a sheet makes its parent inactive, so
    /// a window claims the message once and keeps it until the sheet is answered.
    struct PresentedError: Identifiable {
        let id = UUID()
        let window: UUID
        let message: LocalizedText
    }
    var error: LocalizedText? {
        didSet { if error == nil { presentedError = nil } }
    }
    private(set) var presentedError: PresentedError?
    var canPresentError: Bool {
        error != nil && presentedError == nil && batchExport == nil && pendingDeletion == nil
    }
    func presentError(in window: UUID) {
        guard canPresentError, let error else { return }
        presentedError = PresentedError(window: window, message: error)
    }
    func dismissError(_ id: UUID) {
        guard let shown = presentedError, shown.id == id else { return }
        presentedError = nil
        // Another failure may have arrived while the first sheet was open.
        if error == shown.message { error = nil }
    }
    func releaseError(from window: UUID) {
        // A closed or rebuilt window leaves the error for the next active window.
        if presentedError?.window == window { presentedError = nil }
    }

    var downloadID: String?
    private var downloadGeneration = UUID()
    var downloadTask: Task<Void, Never>?
    /// How much of the model being downloaded has arrived, from 0 to 1; nil until the first report.
    private(set) var downloadProgress: Double?
    var modelRevision = 0
    var appleSpeechLocales: [String] = []
    var appleSpeechStatus: AppleSpeechStatus = .checking
    var isPostProcessing = false
    private(set) var postProcessingID: UUID?
    var renamingRecordID: UUID?
    /// The day the sidebar groups transcripts from; it moves on at midnight, with the time zone and after sleep.
    private(set) var today = Calendar.current.startOfDay(for: .now)
    func refreshDay() {
        let day = Calendar.current.startOfDay(for: .now)
        if day != today { today = day }
    }
    var pendingDeletion: UUID?
    /// Set while the sheet that exports several transcripts is open.
    var batchExport: BatchExportRequest?
    /// When the last live session ended through Stop and Save, set in the same update that returns to idle.
    var sessionSavedAt: Date?
    private(set) var pendingTranslations = 0
    /// Set while the queue processes a file; cleared when the queue stops.
    var fileRun: FileRun?

    let paths: AppPaths
    let store: RecordStore
    private let writer: RecordWriter
    private var saveRevision: UInt64 = 0
    private let whisper = NativeWhisper()
    private let nemotron = NativeNemotron()
    private let fluidAudio = NativeFluidAudio()
    private let cohere = NativeCohere()
    private let appleSpeech = NativeAppleSpeech()
    let api: APIClient
    let serviceKeys: ServiceKeys
    private let capture: any LiveCapture
    /// Why the running session's recording ended by itself, once that has been said.
    private var reportedEnd: LocalizedText?
    private var cloudSpeech: CloudSpeechSession?
    private(set) var reconnecting = false
    private var finishWithoutText = false
    private var work: Task<Void, Never>?
    private var translationTasks: [UUID: Task<Void, Never>] = [:]
    private struct TranslationJob {
        var segment: TranscriptSegment
        var provisional: Bool
    }
    private var translationQueue: [TranslationJob] = []
    private var translationsFinished = 0
    /// How long the end of a session waits without a single translation arriving.
    var translationPatience = Duration.seconds(45)
    private var draftTranslation: Task<Void, Never>?
    private var partialID: UUID?
    /// A retiring connection can send its last updates after its successor has begun.
    private var directDrafts: [UUID: UUID] = [:]
    private var lastDraftTranslation = Date.distantPast
    private var lastDraftRequest: (id: UUID, text: String)?
    private var liveSentences = LiveSentenceAssembler()
    private var sentenceRecordID: UUID?
    private var discard = false
    private var deferredSave: Task<Void, Never>?
    private var activity: NSObjectProtocol?
    var captions: CaptionWindow?
    private var preparedRecordingLocation = false

    init(paths: AppPaths = AppPaths(), api: APIClient = APIClient(keylessServers: true), serviceKeys: ServiceKeys = ServiceKeys(),
         capture: any LiveCapture = AudioCapture()) {
        self.capture = capture
        self.api = api
        self.serviceKeys = serviceKeys
        self.paths = paths; store = RecordStore(paths: paths)
        writer = RecordWriter(store: store)
        do { settings = try store.loadSettings() }
        catch { self.error = LocalizedText("Settings could not be read. Defaults are in use; the original settings file was retained.") }
        // Observers don't run in init: the address rule takes the saved switch here.
        APIEndpoint.tailscaleHTTP = settings.allowsTailscaleHTTP == true
        do {
            let loaded = try store.load()
            records = loaded.records
            // Settings that could not be read are the first thing to know; this would replace that alert.
            if loaded.unreadable > 0, error == nil {
                error = LocalizedText("Unreadable record files: %@. The files were retained.", String(loaded.unreadable))
            }
        } catch { self.error = LocalizedText(error: error) }
    }

    var busy: Bool { phase != .idle || isPostProcessing }
    var recordingFolder: URL {
        settings.recordingDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? paths.recordings
    }
    func chooseRecordingFolder() {
        let panel = NSOpenPanel()
        panel.title = L("Recording Location")
        panel.prompt = L("Choose Folder")
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false; panel.canCreateDirectories = true
        panel.directoryURL = recordingFolder
        if panel.runModal() == .OK, let url = panel.url {
            settings.recordingDirectory = url.path
            saveSettings()
        }
    }
    func prepareRecordingLocation() async {
        guard !preparedRecordingLocation else { return }
        preparedRecordingLocation = true
        guard records.contains(where: { $0.hasManagedRecording && $0.recordingDirectory == nil }) else { return }
        do {
            let folder = paths.recordings
            // Documents access may wait for a macOS permission prompt. Keep the window responsive.
            try await Task.detached {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }.value
        } catch {
            self.error = LocalizedText("Recordings could not be moved. Existing audio is still available at its original location.")
            return
        }
        var failures = 0
        for index in records.indices where records[index].hasManagedRecording {
            do { try store.relocateRecording(&records[index]) }
            catch { failures += 1 }
        }
        if failures > 0, error == nil {
            error = LocalizedText("Could not move %@ recordings. Their original files were kept.", String(failures))
        }
    }
    func restoreFileDurations() async {
        for record in records where record.source == .file && record.recordingDuration == nil {
            if Task.isCancelled { return }
            guard let path = record.sourcePath else { continue }
            let asset = AVURLAsset(url: URL(fileURLWithPath: path))
            guard let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0,
                  !Task.isCancelled, let index = records.firstIndex(where: { $0.id == record.id }),
                  records[index].sourcePath == path, records[index].recordingDuration == nil,
                  records[index].status != .inProgress else { continue }
            var updated = records[index]
            updated.recordingDuration = duration
            do { try store.restoreDuration(updated); records[index] = updated }
            catch { self.error = LocalizedText(error: error) }
        }
    }
    var activeRecord: TranscriptRecord? { records.first { $0.id == activeRecordID } }
    var isCapturing: Bool { phase == .recording || phase == .paused }
    /// The transcripts the sidebar lists: all of them, or those that contain the search text.
    /// A session adds words to its transcript several times a second and the sidebar reads this each
    /// time, so what is known about a transcript is kept until its text changes: only the transcript
    /// being written is searched again, not the whole library.
    var filteredRecords: [TranscriptRecord] {
        guard !search.isEmpty else { return records }
        var matched = [Bool](repeating: false, count: records.count)
        var unknown: [Int] = []
        for (index, record) in records.enumerated() {
            if let known = searchMatches[record.id], known.record == record { matched[index] = known.matches }
            else { unknown.append(index) }
        }
        if !unknown.isEmpty {
            let found = Self.search(unknown.map { records[$0] }, for: search)
            for (position, index) in unknown.enumerated() {
                matched[index] = found[position]
                searchMatches[records[index].id] = (records[index], found[position])
            }
        }
        return records.indices.filter { matched[$0] }.map { records[$0] }
    }
    /// Whether each transcript has the text, looked for on all processor cores: a large library has hundreds of
    /// thousands of lines.
    nonisolated static func search(_ records: [TranscriptRecord], for query: String) -> [Bool] {
        let results = SearchResults(count: records.count)
        DispatchQueue.concurrentPerform(iterations: records.count) { results.set($0, records[$0].matches(query)) }
        return results.values
    }
    @ObservationIgnored private var searchMatches: [UUID: (record: TranscriptRecord, matches: Bool)] = [:]
    /// The record the floating captions follow: only a live session while it is captured or finishing.
    /// Idle captions are empty; a file being transcribed or a session that has ended is never shown.
    var captionRecord: TranscriptRecord? {
        guard phase == .recording || phase == .paused || phase == .finishing,
              let record = activeRecord, record.source != .file else { return nil }
        return record
    }
    var captionSegments: [TranscriptSegment] {
        guard let record = captionRecord else { return [] }
        let count = settings.visibleCaptionCount
        guard settings.captionTranslationOnly, record.targetLanguage != nil else {
            return Array(record.segments.suffix(count))
        }
        // A newer source sentence must not push the last available translation off the panel.
        return record.segments.reversed().lazy.filter(\.hasTranslation).prefix(count).reversed()
    }
    var currentCaption: TranscriptSegment? { captionSegments.last }
    var currentCaptionTranslation: TranscriptSegment? { captionRecord?.segments.last(where: \.hasTranslation) }
    var captionPlaceholder: LocalizedText? {
        guard settings.captionTranslationOnly, let record = captionRecord, record.targetLanguage != nil,
              !record.segments.isEmpty, captionSegments.isEmpty else { return nil }
        return record.segments.last?.translationError ?? LocalizedText("Waiting for translation…")
    }
    var modelReady: Bool {
        _ = modelRevision
        switch settings.speechProvider {
        case .whisper: return FileManager.default.fileExists(atPath: settings.effectiveModelPath)
        case .nemotron: return settings.nemotronModel.isInstalled(in: paths.models)
        case .fluidAudio: return settings.fluidAudioModel.isInstalled(in: paths.models)
        case .cohere: return CohereModel.pinned.isInstalled(in: paths.models)
        case .appleSpeech: return appleSpeechStatus == .installed
        default: return true
        }
    }
    func saveSettings() {
        do { try store.saveSettings(settings) } catch { self.error = LocalizedText(error: error) }
    }
    /// A session can begin only with a usable speech model and, where translation or a summary
    /// needs it, a text model. The home page explains whichever is missing.
    func canStart(live: Bool) -> Bool {
        modelReady && (!live || settings.speechProvider.supportsLive) && textIssue(live: live) == nil && keyIssue(live: live) == nil
    }
    /// Menu commands and the visible composer share a single destination-aware start action.
    enum StartAction { case live, files }
    var startAction: StartAction? {
        guard !busy, batchExport == nil, pendingDeletion == nil, error == nil else { return nil }
        switch destination {
        case .live where canStart(live: true): return .live
        case .files where queue.contains(where: { $0.status == .waiting }) && canStart(live: false): return .files
        default: return nil
        }
    }
    func startTranscription() {
        switch startAction {
        case .files: startQueue()
        case .live: startLive()
        case nil: break
        }
    }
    /// Whether Keychain holds a key for each address a session could need. A check that fails, such as one
    /// macOS would have to ask about, leaves the address out: nothing is claimed about it.
    private(set) var savedKeys: [String: Bool] = [:]
    func refreshSavedKeys() async {
        var endpoints: [String] = []
        if !settings.speechProvider.isLocal { endpoints.append(settings.speechEndpoint) }
        if settings.textProvider != .apple { endpoints.append(settings.textEndpoint) }
        var found: [String: Bool] = [:]
        for endpoint in endpoints where (try? APIEndpoint(endpoint).isLoopback) == false {
            found[endpoint] = try? await serviceKeys.contains(endpoint)
        }
        if found != savedKeys { savedKeys = found }
    }
    /// A service the next session needs that has no key saved, and the settings page to add one on.
    func keyIssue(live: Bool) -> (text: LocalizedText, page: SettingsPage)? {
        if !settings.speechProvider.isLocal, savedKeys[settings.speechEndpoint] == false, !settings.speechKeyOptional {
            return (LocalizedText("No API key is saved for %@. Add one in Settings.", settings.speechServiceTitle), .speech)
        }
        if settings.needsTextModel(live: live), settings.textProvider != .apple, savedKeys[settings.textEndpoint] == false,
           !settings.textKeyOptional,
           !(live && settings.usesDirectSpeechTranslation && !settings.summarize) {
            return (LocalizedText("No API key is saved for %@. Add one in Settings.", settings.textServiceTitle), .text)
        }
        return nil
    }
    func textIssue(live: Bool) -> LocalizedText? {
        guard settings.needsTextModel(live: live) else { return nil }
        if settings.textModelMissing(live: live) { return LocalizedText("Translation or summary needs a text model.") }
        return settings.textProvider == .apple ? NativeAppleText.availabilityIssue : nil
    }
    /// What the current engine can switch to in place: installed local models, the cloud file models,
    /// or the languages Apple's transcriber supports. Downloading stays in Settings.
    var speechModelChoices: [SpeechModelChoice] { speechModelChoices(for: settings.speechProvider) }
    func speechModelChoices(for provider: SpeechProvider) -> [SpeechModelChoice] {
        _ = modelRevision
        let models = paths.models
        switch provider {
        case .whisper:
            var choices = WhisperModel.catalog
                .filter { FileManager.default.fileExists(atPath: models.appendingPathComponent($0.filename).path) }
                .map { SpeechModelChoice(id: models.appendingPathComponent($0.filename).path, title: $0.title) }
            let path = settings.effectiveModelPath
            if !path.isEmpty, !choices.contains(where: { $0.id == path }), FileManager.default.fileExists(atPath: path) {
                choices.append(SpeechModelChoice(id: path, title: URL(fileURLWithPath: path).lastPathComponent))
            }
            return choices
        case .nemotron:
            return NemotronModel.catalog.filter { $0.isInstalled(in: models) }.map { SpeechModelChoice(id: $0.id, title: $0.shortTitle) }
        case .fluidAudio:
            return FluidAudioModel.allCases.filter { $0.isInstalled(in: models) }.map { SpeechModelChoice(id: $0.id, title: $0.shortTitle) }
        case .cohere:
            return CohereModel.pinned.isInstalled(in: models) ? [SpeechModelChoice(id: CohereModel.id, title: CohereModel.title)] : []
        case .appleSpeech:
            return appleSpeechLocales.map {
                SpeechModelChoice(id: $0, title: InterfaceLanguage.current.locale.localizedString(forIdentifier: $0) ?? $0)
            }
        case .compatible:
            var choices = OpenAITranscriptionModel.allCases.map {
                SpeechModelChoice(id: $0.rawValue, title: $0.isDeprecated ? L("%@ (legacy)", $0.rawValue) : $0.rawValue)
            }
            // A model named in Settings for another server stays the one in use and is shown as such.
            let current = settings.effectiveSpeechModel
            if !current.isEmpty, !choices.contains(where: { $0.id == current }) { choices.append(SpeechModelChoice(id: current, title: current)) }
            return choices
        case .gemini:
            let current = settings.effectiveGeminiSpeechModel
            let models = GeminiSpeechModels.file
            return (models.contains(current) ? models : models + [current]).map { SpeechModelChoice(id: $0, title: GeminiSpeechModels.title($0)) }
        }
    }
    /// What the speech model menu offers for live sessions or files: each engine with the models it has installed or
    /// offers. An engine without a choice of model is one entry; one with nothing installed is reached through Settings.
    func speechMenu(live: Bool) -> [SpeechMenuGroup] {
        SpeechProvider.choices(live: live, current: settings.speechProvider).compactMap { engine in
            var options = settings
            options.speechProvider = engine
            if live && options.usesCloudLive {
                let models = options.liveSpeechModelChoices(direct: options.usesDirectSpeechTranslation)
                return SpeechMenuGroup(engine: engine, models: models.map { SpeechModelChoice(id: $0, title: GeminiSpeechModels.title($0)) })
            }
            switch engine {
            case .appleSpeech: return SpeechMenuGroup(engine: engine, models: [])
            case .cohere: return speechModelChoices(for: .cohere).isEmpty ? nil : SpeechMenuGroup(engine: engine, models: [])
            default:
                let models = speechModelChoices(for: engine)
                return models.isEmpty ? nil : SpeechMenuGroup(engine: engine, models: models)
            }
        }
    }
    /// The menu's entry for the engine and model in use.
    func speechChoice(live: Bool) -> SpeechChoice {
        let engine = settings.speechProvider
        if live && settings.usesCloudLive { return SpeechChoice(engine: engine, model: engine == .gemini ? settings.liveSpeechModel : nil) }
        return engine == .appleSpeech || engine == .cohere ? SpeechChoice(engine: engine) : SpeechChoice(engine: engine, model: selectedSpeechModel)
    }
    /// Switches engine and model in one step.
    func selectSpeech(_ choice: SpeechChoice, live: Bool) {
        settings.speechProvider = choice.engine
        guard let model = choice.model else { return }
        if live && settings.usesCloudLive { settings.selectLiveSpeechModel(model, direct: settings.usesDirectSpeechTranslation) }
        else { selectedSpeechModel = model }
    }
    /// The engine and model in use as the bar names them: the engine, and its model where it has a choice and the model's
    /// name does not already say the engine. A model's legacy mark is for the menu, not the bar.
    func speechTitle(live: Bool) -> (engine: String, model: String?) {
        let engine = settings.speechProvider
        guard let id = speechChoice(live: live).model else { return (engine.title, nil) }
        let models = live && settings.usesCloudLive
            ? settings.liveSpeechModelChoices(direct: settings.usesDirectSpeechTranslation).map { SpeechModelChoice(id: $0, title: $0) }
            : speechModelChoices
        guard let choice = models.first(where: { $0.id == id }) else { return (engine.title, nil) }
        let title = engine == .compatible || engine == .gemini ? choice.id : choice.title
        return title.localizedCaseInsensitiveContains(engine.title) ? (title, nil) : (engine.title, title)
    }
    /// Whether the session options have anything to show: the text model, vocabulary, or how the audio is taken.
    func hasSessionOptions(live: Bool) -> Bool {
        live || settings.speechProvider.isLocal || settings.supportsVocabulary(live: false)
            || (settings.needsTextModel(live: false) && settings.textProvider != .apple)
    }
    var sourceChoice: SourceChoice {
        get { source == .system ? .system : .microphone(settings.microphoneDeviceUID) }
        set {
            switch newValue {
            case .system: source = .system
            case .microphone(let uid): source = .microphone; settings.microphoneDeviceUID = uid
            }
        }
    }

    /// The current engine's model, as one of `speechModelChoices`.
    var selectedSpeechModel: String {
        get {
            switch settings.speechProvider {
            case .whisper: settings.effectiveModelPath
            case .nemotron: settings.nemotronModel.id
            case .fluidAudio: settings.fluidAudioModel.id
            case .cohere: CohereModel.id
            case .appleSpeech: settings.appleSpeechLocale
            case .compatible: settings.effectiveSpeechModel
            case .gemini: settings.effectiveGeminiSpeechModel
            }
        }
        set {
            switch settings.speechProvider {
            case .whisper: settings.modelPath = newValue
            case .nemotron: settings.nemotronModelID = newValue
            case .fluidAudio: settings.fluidAudioModelID = newValue
            case .cohere: break
            case .appleSpeech: settings.appleSpeechLocaleID = newValue
            case .compatible: settings.speechModel = newValue; settings.speechModelOverride = nil
            case .gemini: settings.geminiFileModel = newValue
            }
        }
    }
    /// The first thing that keeps a session from starting, with the action that fixes it.
    func blocker(live: Bool) -> Blocker? {
        let provider = settings.speechProvider
        if live, !provider.supportsLive {
            return Blocker(text: LocalizedText("Cohere Transcribe works on files only. Choose another engine for live sessions."))
        }
        if !modelReady {
            switch provider {
            case .appleSpeech:
                switch appleSpeechStatus {
                case .checking, .installed: return nil
                case .downloadRequired: return Blocker(text: LocalizedText("Language model download required"), action: .downloadLanguage)
                case .downloading: return Blocker(text: LocalizedText("Downloading…"), action: .cancelDownload, working: true)
                case .unavailable: return Blocker(text: LocalizedText("Apple SpeechTranscriber is unavailable on this Mac."))
                case .unsupported: return Blocker(text: LocalizedText("This language is not supported by Apple SpeechTranscriber."))
                }
            case .whisper where !settings.effectiveModelPath.isEmpty:
                return Blocker(text: LocalizedText("The selected Whisper model file is missing."), action: .settings(.speech, .whisper))
            default:
                return Blocker(text: LocalizedText("The selected model is not downloaded yet."), action: .settings(.speech, provider))
            }
        }
        if let issue = textIssue(live: live) { return Blocker(text: issue, action: .settings(.text, nil)) }
        if let issue = keyIssue(live: live) {
            return Blocker(text: issue.text, action: .settings(issue.page, issue.page == .speech ? provider : nil))
        }
        return nil
    }

    private func prepare(_ configuration: AppSettings, live: Bool = false) async throws -> (speechKey: String, textKey: String) {
        if live, !configuration.speechProvider.supportsLive {
            throw AppError("Cohere Transcribe works on files only. Choose another engine for live sessions.")
        }
        var speechKey = ""
        var textKey = ""
        if (configuration.translate && !(live && configuration.usesDirectSpeechTranslation)) || configuration.summarize {
            guard !configuration.effectiveTextModel.isEmpty else {
                throw AppError("Translation or summary is enabled. Configure a text model in Settings first.")
            }
            if configuration.textProvider == .apple {
                try NativeAppleText.checkAvailability()
            } else {
                let endpoint = try APIEndpoint(configuration.textEndpoint)
                textKey = try await serviceKeys.read(configuration.textEndpoint)
                if textKey.isEmpty && !endpoint.isLoopback && !configuration.textKeyOptional {
                    throw AppError("Save an API key for the text service.")
                }
            }
        }
        if configuration.speechProvider == .whisper {
            try await whisper.load(model: configuration.effectiveModelPath, useGPU: configuration.useGPU, live: live)
        } else if configuration.speechProvider == .nemotron {
            let model = configuration.nemotronModel
            try await nemotron.load(model: model, directory: model.directory(in: paths.models), language: configuration.recognitionLanguage, live: live)
        } else if configuration.speechProvider == .fluidAudio {
            try await fluidAudio.load(model: configuration.fluidAudioModel, models: paths.models, live: live)
        } else if configuration.speechProvider == .cohere {
            try await cohere.load(directory: CohereModel.pinned.directory(in: paths.models), language: configuration.recognitionLanguage)
        } else if configuration.speechProvider == .appleSpeech {
            try await appleSpeech.load(locale: configuration.appleSpeechLocale)
        } else {
            let endpoint = try APIEndpoint(configuration.speechEndpoint)
            speechKey = try await serviceKeys.read(configuration.speechEndpoint)
            if speechKey.isEmpty && !endpoint.isLoopback && !configuration.speechKeyOptional {
                throw AppError("Save an API key for the speech service.")
            }
        }
        try Task.checkCancellation()
        return (speechKey, textKey)
    }

    private func beginActivity(live: Bool = false) {
        activity = ProcessInfo.processInfo.beginActivity(options: live ? [.userInitiated, .latencyCritical, .idleSystemSleepDisabled] : [.userInitiated, .idleSystemSleepDisabled], reason: L("Transcribing audio"))
    }
    private func endActivity() {
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
    }
    private func createRecord(source: AudioSource, file: URL?, duration: Double? = nil, configuration: AppSettings) throws -> UUID {
        // A session is named by its source and the time it began: the day is the sidebar's header, and the time tells
        // the day's sessions apart.
        let title = file?.deletingPathExtension().lastPathComponent
            ?? source.title + " " + Date.now.formatted(.dateTime.hour().minute().locale(InterfaceLanguage.current.locale))
        let speechModel: String
        if source != .file && configuration.usesCloudLive { speechModel = configuration.liveSpeechModel }
        else { switch configuration.speechProvider {
        case .whisper: speechModel = URL(fileURLWithPath: configuration.effectiveModelPath).deletingPathExtension().lastPathComponent
        case .nemotron: speechModel = configuration.nemotronModel.id
        case .fluidAudio: speechModel = configuration.fluidAudioModel.id
        case .cohere: speechModel = CohereModel.id
        case .appleSpeech: speechModel = "Apple SpeechTranscriber · " + configuration.appleSpeechLocale
        case .gemini: speechModel = configuration.effectiveGeminiSpeechModel
        case .compatible: speechModel = configuration.effectiveSpeechModel
        } }
        var record = TranscriptRecord(title: title, source: source, language: configuration.recognitionLanguage, speechModel: speechModel)
        if source != .file, configuration.speechProvider == .gemini, configuration.usesDirectSpeechTranslation {
            record.preservesTranslationRanges = true
        }
        record.sourcePath = file?.path
        record.recordingDuration = duration
        record.hasRecording = source != .file && configuration.keepsRecording ? true : nil
        if record.hasRecording == true {
            record.recordingDirectory = configuration.recordingDirectory ?? paths.recordings.path
            record.recordingFilename = AppPaths.recordingFilename(for: record, title: source.title)
        }
        record.targetLanguage = configuration.translate ? configuration.targetLanguage : nil
        record.summaryRequested = configuration.summarize ? true : nil
        try store.save(record)
        records.insert(record, at: 0)
        activeRecordID = record.id
        return record.id
    }

    func startLive() {
        guard !busy else { return }
        let configuration = beginSession(live: true)
        let summaryLanguage = InterfaceLanguage.current.speechCode
        let source = source
        phase = .preparing; status = LocalizedText("Preparing…")
        elapsed = 0; meter = 0; discard = false; finishWithoutText = false
        lastDraftTranslation = .distantPast; lastDraftRequest = nil; partialID = nil; directDrafts.removeAll()
        beginActivity(live: true)
        work = Task(priority: .userInitiated) { [self] in
            var recordID: UUID?
            var saved = false
            // Whether the session got as far as hearing anything. One that did not leaves no transcript.
            var capturing = false
            let previousRecordID = activeRecordID
            do {
                if source == .microphone { _ = try MicrophoneDevice.resolve(configuration.microphoneDeviceUID) }
                let keys = try await prepare(configuration, live: true)
                try await prepareRecordingFolder(configuration)
                let id = try createRecord(source: source, file: nil, configuration: configuration)
                recordID = id
                if configuration.usesCloudLive {
                    let speech = CloudSpeechSession(settings: configuration, key: keys.speechKey, onUpdate: { [weak self] update in
                        try await self?.saveSpeechUpdate(update, recordID: id, configuration: configuration, textKey: keys.textKey)
                    }, onFailure: { [weak self] _ in
                        Task { @MainActor in
                            guard let self, self.activeRecordID == id else { return }
                            await self.capture.stop()
                        }
                    }, onRecovery: { [weak self] reconnecting in
                        Task { @MainActor in
                            guard let self, self.activeRecordID == id, self.cloudSpeech != nil else { return }
                            self.reconnecting = reconnecting
                        }
                    })
                    cloudSpeech = speech
                    try await speech.start()
                }
                if configuration.speechProvider == .appleSpeech {
                    try await appleSpeech.startLive(vocabulary: configuration.vocabulary, onUpdate: { [weak self] update in
                        try await self?.saveSegments(update.finalized, partial: update.partial, recordID: id,
                                                     configuration: configuration, textKey: keys.textKey)
                    }, onFailure: { [weak self] in await self?.capture.stop() })
                }
                status = LocalizedText("Starting audio capture…")
                let chunks = try await capture.start(source: source, chunkSeconds: configuration.liveChunkSeconds,
                    automaticChunks: configuration.usesBatchLiveAudio && (configuration.liveChunkMode ?? .automatic) == .automatic,
                    adaptiveGain: configuration.adaptiveInputGain ?? true, voiceProcessing: configuration.microphoneVoiceProcessing ?? false,
                    microphoneUID: configuration.microphoneDeviceUID,
                    recordingURL: configuration.keepsRecording ? activeRecord.map { paths.recording($0) } : nil,
                    ended: { [weak self] cause in Task { @MainActor in self?.captureEnded(cause, recordID: id) } }) { [weak self] level, duration in
                    Task { @MainActor in
                        guard let self, self.phase == .recording else { return }
                        self.meter = level
                        // The clock shows whole seconds. Publishing every audio buffer would
                        // re-evaluate each view that shows it about ten times a second.
                        let seconds = duration.rounded(.down)
                        if seconds != self.elapsed { self.elapsed = seconds }
                    }
                }
                try Task.checkCancellation()
                capturing = true
                phase = .recording; status = LocalizedText("Listening")
                try await processLiveStream(chunks, recordID: id, configuration: configuration, keys: keys,
                                            summaryLanguage: summaryLanguage)
                saved = true
            } catch is CancellationError {
                if let recordID, capturing { await finishInterrupted(recordID) }
            } catch {
                if let recordID, capturing {
                    if let gaps = await cloudSpeech?.gaps, !gaps.isEmpty,
                       let row = records.firstIndex(where: { $0.id == recordID }), records[row].gaps == nil {
                        records[row].gaps = gaps
                    }
                    await failRecord(recordID, error: error)
                }
                report(error, ofRecording: capturing)
            }
            await capture.stop()
            if let id = recordID, !capturing {
                // A missing permission, an unreachable service or Cancel ended the session before it
                // began. The alert says why; an empty "failed" transcript in the library would not help.
                discardUnstarted(id, restoring: previousRecordID)
                recordID = nil
            }
            if let recordID, let index = records.firstIndex(where: { $0.id == recordID }), records[index].hasRecording == true {
                records[index].hasRecording = FileManager.default.fileExists(atPath: paths.recording(records[index]).path) ? true : nil
                records[index].recordingDuration = capture.recordedDuration
                await persist(index)
            }
            await cloudSpeech?.cancel(); cloudSpeech = nil; reconnecting = false; finishWithoutText = false
            await drainTranslations(cancel: true)
            liveSentences = LiveSentenceAssembler(); sentenceRecordID = nil; directDrafts.removeAll()
            if let recordID, let index = records.firstIndex(where: { $0.id == recordID }) {
                records[index] = records[index].committedSnapshot
            }
            await whisper.unload()
            await nemotron.unload()
            await fluidAudio.unload()
            await cohere.unload()
            await appleSpeech.unload()
            sessionTranslationTerms = []
            if discard, let recordID { deleteRecord(recordID) }
            if saved { sessionSavedAt = .now }
            phase = .idle; meter = 0; status = LocalizedText("Ready"); work = nil; reportedEnd = nil
            endActivity()
        }
    }

    /// The input ended by itself: its buffer ran full, its device went away, or the recording could not be written.
    /// The stream says so only behind the sound it still holds, which can take a slow model minutes. That sound is
    /// finished as after Stop, and a failure is told now. A session that was cancelled, or has failed already, closes
    /// its input too: that says nothing new.
    private func captureEnded(_ cause: Error, recordID: UUID) {
        guard isCapturing, activeRecordID == recordID, reportedEnd == nil, !(cause is CancellationError) else { return }
        stopAndSave()
        if !(cause is CaptureSourceInterruption) { report(cause, ofRecording: true) }
    }

    private func report(_ failure: Error, ofRecording capturing: Bool) {
        let message = LocalizedText(error: failure)
        // Told when the recording ended, and perhaps dismissed since.
        guard message != reportedEnd else { return }
        error = message
        guard capturing else { return }
        reportedEnd = message
        // The alert waits for the window to come to the front. A recording that stopped by itself
        // while the person is in another app must not go unnoticed until then.
        if let app = NSApp, !app.isActive { app.requestUserAttention(.criticalRequest) }
    }

    /// Only a recoverable source interruption delivers its tail. Encoding,
    /// storage and backpressure errors still go to the failure path.
    func processLiveStream(_ chunks: AsyncThrowingStream<AudioChunk, Error>, recordID id: UUID,
                           configuration: AppSettings, keys: (speechKey: String, textKey: String),
                           summaryLanguage: String) async throws {
        var end = 0.0
        var sourceEnded = false
        do {
            for try await chunk in chunks {
                try Task.checkCancellation()
                end = chunk.start + chunk.duration
                if let cloudSpeech { try await cloudSpeech.accept(chunk) }
                else if configuration.speechProvider == .appleSpeech { try await appleSpeech.acceptLive(chunk) }
                else { try await process(chunk, recordID: id, configuration: configuration, keys: keys) }
            }
        } catch is CaptureSourceInterruption {
            sourceEnded = true
            // The recording ended without a click. Keep the background
            // indication even when its transcript can be saved normally.
            if let app = NSApp, !app.isActive { app.requestUserAttention(.informationalRequest) }
        }
        try Task.checkCancellation()
        phase = .finishing
        if configuration.speechProvider == .appleSpeech { try await appleSpeech.finishLive() }
        if let cloudSpeech {
            _ = try await cloudSpeech.finish()
            let gaps = await cloudSpeech.gaps
            let warning = await cloudSpeech.warning
            if let index = records.firstIndex(where: { $0.id == id }) {
                if !gaps.isEmpty { records[index].gaps = gaps }
                else if let warning, warning != CloudSpeechSession.missingTranslation ||
                    (!records[index].textGaps.contains(.translation) &&
                     !records[index].segments.contains(where: \.needsAlignmentReview)) {
                    records[index].error = warning.message
                }
            }
            if await cloudSpeech.offlineAtStop { deferOptionalText(id) }
        }
        if sourceEnded, let index = records.firstIndex(where: { $0.id == id }) {
            let at = max(end, records[index].duration)
            let mark = TranscriptGap(start: at, end: at, reason: .input)
            records[index].gaps = (records[index].gaps ?? []) + [mark]
            deferOptionalText(id)
        }
        try await finishRecord(id, configuration: configuration, textKey: keys.textKey, summaryLanguage: summaryLanguage)
    }

    private func deferOptionalText(_ id: UUID) {
        finishWithoutText = true
        draftTranslation?.cancel()
        leaveTranslationsForLater(id)
    }

    func systemWillSleep() {
        guard isCapturing || phase == .finishing, let speech = cloudSpeech else { return }
        let finishing = phase == .finishing
        if finishing, let id = activeRecordID {
            deferOptionalText(id)
            if activeRecord?.status == .completed { work?.cancel() }
        }
        Task { await speech.prepareForSleep(finishing: finishing) }
    }

    func systemDidWake() {
        if isCapturing { capture.refreshMicrophone() }
    }

    /// Quit drains speech exactly like Stop. Optional text requests can be
    /// resumed from Library, so they must not hold the application open.
    func stopForQuit() {
        guard isCapturing || phase == .finishing else { cancel(); return }
        if let id = activeRecordID { deferOptionalText(id) }
        if isCapturing { stopAndSave() }
        else if activeRecord?.status == .completed { cancel() }
    }

    func togglePause() {
        guard phase == .recording || phase == .paused else { return }
        let pause = phase == .recording
        capture.pause(pause)
        phase = pause ? .paused : .recording
        meter = 0; status = pause ? LocalizedText("Paused") : LocalizedText("Listening")
    }
    func stopAndSave() {
        guard phase == .recording || phase == .paused else { return }
        phase = .finishing; status = LocalizedText("Finishing remaining audio…")
        let speech = cloudSpeech
        Task {
            await speech?.stopWaitingForConnection()
            await capture.stop()
        }
    }
    func cancel(discardRecording: Bool = false) {
        discard = discardRecording
        work?.cancel()
        translationTasks.values.forEach { $0.cancel() }
        status = LocalizedText("Stopping…")
        Task { await cloudSpeech?.cancel(); await capture.stop() }
    }

    private func process(_ chunk: AudioChunk, recordID: UUID, configuration: AppSettings,
                         keys: (speechKey: String, textKey: String), endOfFile: Bool = false,
                         fileAccepted: (() -> Void)? = nil) async throws {
        if configuration.usesBatchLiveAudio && !configuration.speechProvider.isLocal && !chunk.containsSpeech {
            fileAccepted?()
            return
        }
        let segments: [TranscriptSegment]
        var partial: TranscriptSegment?
        if configuration.speechProvider == .whisper {
            segments = try await whisper.transcribe(chunk, language: configuration.recognitionLanguage, vocabulary: configuration.vocabulary)
        } else if configuration.speechProvider == .nemotron {
            let update = try await nemotron.accept(chunk)
            segments = update.finalized; partial = update.partial
        } else if configuration.speechProvider == .fluidAudio {
            segments = try await fluidAudio.transcribe(chunk)
        } else if configuration.speechProvider == .cohere {
            segments = try await cohere.accept(chunk)
        } else if configuration.speechProvider == .appleSpeech {
            segments = try await appleSpeech.transcribe(chunk, vocabulary: configuration.vocabulary)
        } else {
            let note: @Sendable (AppError) -> Void = { [weak self] warning in
                Task { @MainActor in self?.error = warning.message }
            }
            if fileAccepted != nil {
                segments = try await api.transcribeFileChunk(chunk, settings: configuration, key: keys.speechKey, onWarning: note)
            } else {
                segments = try await api.transcribe(chunk, settings: configuration, key: keys.speechKey, onWarning: note)
            }
        }
        let hasTail = configuration.speechProvider == .nemotron || configuration.speechProvider == .cohere
        try await saveSegments(segments, partial: partial, recordID: recordID, configuration: configuration, textKey: keys.textKey,
                               completesSpeech: endOfFile && !hasTail, fileAccepted: fileAccepted)
    }

    func saveSpeechUpdate(_ update: CloudSpeechUpdate, recordID: UUID, configuration: AppSettings, textKey: String) async throws {
        try await saveSegments(update.preceding + (update.finalized ? [update.segment] : []),
                               partial: update.finalized ? nil : update.segment,
                               recordID: recordID, configuration: configuration, textKey: textKey,
                               directLine: update.directLine, supersededIDs: update.supersededIDs)
    }

    func saveSegments(_ segments: [TranscriptSegment], partial: TranscriptSegment? = nil,
                      recordID: UUID, configuration: AppSettings, textKey: String, completesSpeech: Bool = false,
                      directLine: CloudSpeechUpdate.DirectLine? = nil, supersededIDs: [UUID] = [],
                      fileAccepted: (() -> Void)? = nil) async throws {
        // A valid file response that won the race with Stop has already
        // been processed by the service. Keep that result before stopping.
        if fileAccepted == nil { try Task.checkCancellation() }
        guard let index = records.firstIndex(where: { $0.id == recordID }) else { return }
        var segments = segments, partial = partial
        // Direct speech protocols supply bilingual boundaries themselves. A monolingual merge
        // across two connections would commit both tails as soon as either connection closes.
        if directLine == nil, records[index].source != .file && configuration.speechProvider != .nemotron {
            if sentenceRecordID != recordID { liveSentences = LiveSentenceAssembler(); sentenceRecordID = recordID }
            (segments, partial) = liveSentences.update(segments, partial: partial)
        }
        let previousDraft: UUID?
        switch directLine {
        case .continuous(let stream):
            if !supersededIDs.isEmpty {
                let retired = Set(supersededIDs)
                records[index].segments.removeAll { retired.contains($0.id) }
                if let draft = directDrafts[stream], retired.contains(draft) { directDrafts[stream] = nil }
            }
            if segments.contains(where: { $0.id == directDrafts[stream] }) { directDrafts[stream] = nil }
            previousDraft = directDrafts[stream]
            if let partial { directDrafts[stream] = partial.id }
        case .timedWindow:
            // A later input window may arrive before even the first translation has finished.
            previousDraft = nil
        case nil:
            if segments.contains(where: { $0.id == partialID }) {
                partialID = nil; draftTranslation?.cancel()
            }
            previousDraft = partialID
            if let partial { partialID = partial.id }
        }
        var changed = !supersededIDs.isEmpty, needsSort = false
        let direct = configuration.usesDirectSpeechTranslation && records[index].source != .file
        if direct, let partial, let previous = previousDraft, previous != partial.id,
           let line = records[index].segments.lastIndex(where: { $0.id == previous }),
           records[index].segments[line].translationIsProvisional == true,
           records[index].segments[line].hasTranslation,
           records[index].segments[line].text.contains(where: { !$0.isWhitespace }),
           records[index].segments[line].start <= partial.start {
            // Direct translation moves on to its next line without saying the last one is final; that
            // comes only when the session closes. A line the stream has left is as final as it gets,
            // so it is saved with its translation now and is not lost with a session that ends badly.
            records[index].segments[line].translationIsProvisional = nil
            records[index].segments[line].translationSource = nil
            records[index].segments[line].recoveredTranslation = nil
            changed = true
        }
        for segment in segments + (partial.map { [$0] } ?? []) {
            var segment = segment
            if direct {
                if !segment.hasTranslation { segment.translation = nil }
                let provisional = partial?.id == segment.id && segment.hasTranslation
                segment.translationIsProvisional = provisional ? true : nil
                segment.translationSource = provisional ? segment.text : nil
                segment.recoveredTranslation = provisional ? segment.translation : nil
            }
            if segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                (segment.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let line = records[index].segments.lastIndex(where: { $0.id == segment.id }) {
                    records[index].segments.remove(at: line); changed = true
                }
                continue
            }
            if let line = records[index].segments.lastIndex(where: { $0.id == segment.id }) {
                if direct {
                    // The speech service supplies a complete revision. A repeated final acknowledgment
                    // for an already settled line should not force a full transcript rewrite.
                    let old = records[index].segments[line]
                    if segment.translation == nil, configuration.speechProvider != .gemini {
                        segment.recoveredTranslation = old.recoveredTranslation
                    }
                    if segment != old {
                        needsSort = needsSort || old.start != segment.start
                        records[index].segments[line] = segment
                        changed = true
                    }
                    continue
                }
                if records[index].segments[line].text != segment.text || records[index].segments[line].end != segment.end {
                    let old = records[index].segments[line]
                    if translationText(old.text) != translationText(segment.text) {
                        records[index].segments[line].translationError = nil
                        // Keep feedback while the growing sentence is translated again.
                        records[index].segments[line].translationIsProvisional = old.translation == nil ? nil : true
                        records[index].segments[line].translationSource = old.translation == nil ? nil : (old.translationSource ?? old.text)
                    }
                    records[index].segments[line].text = segment.text
                    records[index].segments[line].end = segment.end
                    changed = true
                }
                if records[index].segments[line].start != segment.start {
                    records[index].segments[line].start = segment.start; changed = true; needsSort = true
                }
                if let translation = segment.translation, records[index].segments[line].translation != translation {
                    records[index].segments[line].translation = translation; changed = true
                }
            } else {
                needsSort = needsSort || (records[index].segments.last.map { $0.start > segment.start } ?? false)
                records[index].segments.append(segment); changed = true
            }
        }
        // Commit the speech result before a cancellable text request. Retrying after EOF must not
        // retranscribe or re-upload the file. Streaming recognizers reach this point after their tail.
        fileAccepted?()
        let complete = completesSpeech && records[index].source == .file
        if changed || complete {
            if needsSort { records[index].segments.sort { $0.start < $1.start } }
            if !complete, segments.isEmpty, partial != nil, supersededIDs.isEmpty { scheduleSave(recordID) }
            else { try await persistNow(index, completingSpeech: complete) }
        }
        if fileAccepted != nil { try Task.checkCancellation() }
        if configuration.translate && !direct && !finishWithoutText {
            if records[index].source == .file {
                let snapshot = records[index], incoming = Set(segments.map(\.id))
                let pending = snapshot.segments.indices.filter {
                    let line = snapshot.segments[$0]
                    return incoming.contains(line.id) && (line.translation == nil || line.translationIsProvisional == true) && line.translationError == nil
                }
                if !pending.isEmpty, fileRun?.recordID == recordID { fileRun?.stage = .translating }
                if fileRun?.recordID == recordID, fileRun?.textFailure != nil { return }
                do {
                    _ = try await fillTranslations(snapshot, indices: pending, configuration: configuration, key: textKey,
                                                   vocabulary: sessionTranslationTerms)
                } catch let error as AppError where error.affectsService && fileRun?.recordID == recordID {
                    // Do not spend the rest of a file repeating a quota, connection or access failure.
                    fileRun?.textFailure = error
                }
            } else {
                for segment in segments {
                    try Task.checkCancellation()
                    guard let line = records[index].segments.last(where: { $0.id == segment.id }),
                          line.translation == nil || line.translationIsProvisional == true,
                          line.translationError == nil else { continue }
                    try enqueueTranslation(line, recordID: recordID, configuration: configuration, textKey: textKey)
                }
            }
            if let partial, records[index].source != .file,
               configuration.textProvider != .gemini {
                scheduleDraftTranslation(partial.id, recordID: recordID, configuration: configuration, textKey: textKey)
            }
        }
    }

    private func scheduleDraftTranslation(_ id: UUID, recordID: UUID, configuration: AppSettings, textKey: String) {
        guard draftTranslation == nil else { return }
        draftTranslation = Task(priority: .userInitiated) {
            defer { draftTranslation = nil }
            do {
                try await Task.sleep(for: .seconds(max(0.6, 4 - Date().timeIntervalSince(lastDraftTranslation))))
                guard partialID == id, let line = records.first(where: { $0.id == recordID })?.segments.last(where: { $0.id == id }),
                      line.text.count >= 16, line.translationSource != line.text,
                      lastDraftRequest?.id != id || lastDraftRequest?.text != line.text else { return }
                lastDraftTranslation = .now
                lastDraftRequest = (id, line.text)
                try enqueueTranslation(line, recordID: recordID, configuration: configuration, textKey: textKey, provisional: true)
            } catch is CancellationError { }
            catch { self.error = LocalizedText(error: error) }
        }
    }

    private func translateSegment(_ segment: TranscriptSegment, recordID: UUID, configuration: AppSettings, textKey: String, provisional: Bool = false) async throws {
        guard let recordIndex = records.firstIndex(where: { $0.id == recordID }),
              let segmentIndex = records[recordIndex].segments.lastIndex(where: { $0.id == segment.id }) else { return }
        let language = records[recordIndex].language
        let context = records[recordIndex].segments[..<segmentIndex].suffix(3).map(\.text).joined(separator: "\n")
        var translation: String?
        var failure: LocalizedText?
        do {
            translation = try await api.translate(segment.text, sourceLanguage: language, context: context, settings: configuration, key: textKey,
                                                  vocabulary: sessionTranslationTerms)
        } catch is CancellationError { throw CancellationError() }
        catch { failure = LocalizedText(error: error) }
        try Task.checkCancellation()
        guard let index = records.firstIndex(where: { $0.id == recordID }),
              let line = records[index].segments.lastIndex(where: { $0.id == segment.id }) else { return }
        let current = translationText(records[index].segments[line].text), requested = translationText(segment.text)
        guard current == requested || (provisional && current.hasPrefix(requested)) else { return }
        // A draft failure must not prevent the eventual final translation.
        if provisional && failure != nil { return }
        records[index].segments[line].translation = translation
        records[index].segments[line].translationError = failure
        records[index].segments[line].translationIsProvisional = provisional ? true : nil
        records[index].segments[line].translationSource = provisional ? segment.text : nil
        try await writeSnapshot(records[index])
    }

    private func enqueueTranslation(_ segment: TranscriptSegment, recordID: UUID, configuration: AppSettings, textKey: String, provisional: Bool = false) throws {
        if let queued = translationQueue.firstIndex(where: { $0.segment.id == segment.id }) {
            translationQueue[queued] = TranslationJob(segment: segment, provisional: provisional)
            return
        }
        // Text-service latency must not fill the audio queue or stop recognition.
        if !provisional, translationQueue.count >= 8,
           let draft = translationQueue.firstIndex(where: \.provisional) { translationQueue.remove(at: draft) }
        guard translationQueue.count < 8 else {
            if provisional { return }
            if let index = records.firstIndex(where: { $0.id == recordID }),
               let line = records[index].segments.lastIndex(where: { $0.id == segment.id }) {
                records[index].segments[line].translationError = LocalizedText("Translation is falling behind. The original text was saved; translate it later from Library.")
                scheduleSave(recordID)
            }
            return
        }
        translationQueue.append(TranslationJob(segment: segment, provisional: provisional))
        pendingTranslations = translationQueue.count + translationTasks.count
        startTranslations(recordID: recordID, configuration: configuration, textKey: textKey)
    }

    private func startTranslations(recordID: UUID, configuration: AppSettings, textKey: String) {
        // Keep Gemini and the shared on-device model serial; other text services get two bounded lanes.
        let limit = [.apple, .gemini].contains(configuration.textProvider) ? 1 : 2
        while translationTasks.count < limit,
              let index = translationQueue.firstIndex(where: { !$0.provisional && translationTasks[$0.segment.id] == nil }) ??
                translationQueue.firstIndex(where: { translationTasks[$0.segment.id] == nil }) {
            let next = translationQueue.remove(at: index)
            translationTasks[next.segment.id] = Task(priority: .userInitiated) {
                defer {
                    translationTasks[next.segment.id] = nil
                    translationsFinished &+= 1
                    pendingTranslations = translationQueue.count + translationTasks.count
                    if !Task.isCancelled { startTranslations(recordID: recordID, configuration: configuration, textKey: textKey) }
                }
                do { try await translateSegment(next.segment, recordID: recordID, configuration: configuration, textKey: textKey, provisional: next.provisional) }
                catch is CancellationError { }
                catch { self.error = LocalizedText(error: error); cancel() }
            }
        }
    }

    private func translationText(_ text: String) -> String {
        var value = text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        // A delayed sentence-ending period is harmless; signs, decimals and word boundaries are not.
        while let last = value.last, last == "." || last == "。" { value.removeLast() }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Adding results in the recorded language is resumable. Save successes one line at a time,
    /// leave line-specific errors visible and stop dispatching requests on service-wide failure.
    private func fillTranslations(_ record: TranscriptRecord, indices: [Int], configuration: AppSettings,
                                  key: String, vocabulary: [String] = [], reporting: Bool = false) async throws -> LocalizedText? {
        var firstError: LocalizedText?
        var completed = 0
        try await translateBatch(record, indices: indices, configuration: configuration, key: key, vocabulary: vocabulary) { line, result in
            guard let index = self.records.firstIndex(where: { $0.id == record.id }),
                  let current = self.records[index].segments.firstIndex(where: { $0.id == record.segments[line].id }) else { return }
            var edited = self.records[index].segments[current]
            switch result {
            case .success(let text):
                edited.translation = text
                edited.translationNeedsReview = nil
                edited.translationTailForReview = nil
                edited.translationError = nil
                edited.recoveredTranslation = nil
            case .failure(let error):
                edited.translation = nil
                edited.translationError = LocalizedText(error: error)
                firstError = firstError ?? edited.translationError
            }
            edited.translationIsProvisional = nil
            edited.translationSource = nil
            var updated = self.records[index]
            updated.segments[current] = edited
            if case .success(let text) = result,
               let match = record.existingReply(for: line, translatedAs: text),
               let found = updated.segments.firstIndex(where: { $0.id == match }) {
                // Preserve the provider's exact spelling. Save the new
                // association and removal together, or neither on failure.
                updated.segments[current].translation = updated.segments[found].translation
                updated.segments.remove(at: found)
            }
            if reporting {
                updated.targetLanguage = configuration.targetLanguage
                updated.clearResolvedTranslationWarning()
            }
            try await self.writeSnapshot(updated)
            self.records[index] = updated
            completed += 1
            if reporting { self.status = LocalizedText("Translating %@/%@", String(completed), String(indices.count)) }
        }
        return firstError
    }

    /// A first translation can publish immediately, line by line. When a
    /// translation already exists, checkpoint the new language separately
    /// until it can replace the old one without exposing a mixed export.
    private func replaceTranslations(_ record: TranscriptRecord, configuration: AppSettings, key: String) async throws -> LocalizedText? {
        let source = record.segments.indices.filter { record.segments[$0].text.contains { !$0.isWhitespace } }
        guard !source.isEmpty else { return nil }
        if record.status == .completed, record.replacementLanguage == nil,
           !record.segments.contains(where: { $0.hasTranslation || $0.hasUnconfirmedTranslation || $0.needsAlignmentReview }) {
            return try await fillTranslations(record, indices: source, configuration: configuration, key: key, reporting: true)
        }
        var updated = record
        if updated.replacementLanguage != configuration.targetLanguage {
            updated.replacementLanguage = configuration.targetLanguage
            for i in updated.segments.indices { updated.segments[i].replacementTranslation = nil }
        }
        let pending = source.filter { updated.segments[$0].replacementTranslation == nil }
        var completed = source.count - pending.count
        var firstError: LocalizedText?
        try await translateBatch(record, indices: pending, configuration: configuration, key: key) { line, result in
            guard let index = self.records.firstIndex(where: { $0.id == record.id }) else { return }
            switch result {
            case .success(let text):
                updated.segments[line].replacementTranslation = text
                completed += 1
            case .failure(let error):
                firstError = firstError ?? LocalizedText(error: error)
            }
            if completed == source.count { updated.publishReplacement() }
            try await self.writeSnapshot(updated)
            self.records[index] = updated
            self.status = LocalizedText("Translating %@/%@", String(completed), String(source.count))
        }
        return firstError
    }

    /// A bounded pool shared by file chunks and historical retranslations. Context and result
    /// indices come from the original transcript, so completion order never changes sentence order.
    private func translateBatch(_ record: TranscriptRecord, indices: [Int], configuration: AppSettings, key: String,
                                vocabulary: [String] = [], receive: @MainActor (Int, Result<String, Error>) async throws -> Void) async throws {
        let api = api
        let translate: @Sendable (Int) async throws -> (Int, Result<String, Error>) = { index in
            try Task.checkCancellation()
            let context = record.segments[..<index].suffix(3).map(\.text).joined(separator: "\n")
            do {
                let text = try await api.translate(record.segments[index].text, sourceLanguage: record.language,
                                                   context: context, settings: configuration, key: key, vocabulary: vocabulary)
                return (index, .success(text))
            } catch is CancellationError { throw CancellationError() }
            catch { return (index, .failure(error)) }
        }
        try await withThrowingTaskGroup(of: (Int, Result<String, Error>).self) { group in
            var next = 0
            for index in indices.prefix(configuration.fileTranslationConcurrency) {
                group.addTask { try await translate(index) }; next += 1
            }
            var blocked: AppError?
            var previousServerFailure = fileRun?.recordID == record.id && fileRun?.previousServerFailure == true
            while let answer = await group.nextResult() {
                // Stop issuing work after a service-wide refusal, but let
                // successes already returned by the other lanes reach disk.
                if case .failure(is CancellationError) = answer, blocked != nil || Task.isCancelled { continue }
                let (index, result) = try answer.get()
                if blocked == nil {
                    // One 5xx leaves that line for explicit retry. A second
                    // consecutive 5xx closes dispatch across the batch.
                    // Never repeat a request that may already be billable.
                    var serverFailure = false
                    if case .failure(let error as AppError) = result, error.affectsService {
                        serverFailure = error.httpStatus.map { (500...599).contains($0) } == true
                        if !serverFailure || previousServerFailure {
                            blocked = error
                            if !serverFailure { group.cancelAll() }
                        }
                    }
                    previousServerFailure = serverFailure
                    if fileRun?.recordID == record.id { fileRun?.previousServerFailure = serverFailure }
                }
                try await receive(index, result)
                if blocked == nil, !Task.isCancelled, next < indices.count {
                    let index = indices[next]; next += 1
                    group.addTask { try await translate(index) }
                }
            }
            try Task.checkCancellation()
            if let blocked { throw blocked }
        }
    }

    /// Waits for the translations still on their way. With `recordID`, a text service that has stopped
    /// answering does not hold the end of a session for as long as its requests take to time out: when
    /// no translation arrives for `translationPatience`, the lines still waiting are left for later.
    @discardableResult
    private func drainTranslations(cancel: Bool = false, finishing recordID: UUID? = nil) async -> Bool {
        draftTranslation?.cancel(); await draftTranslation?.value
        draftTranslation = nil; partialID = nil
        if cancel {
            translationQueue.removeAll()
            translationTasks.values.forEach { $0.cancel() }
        }
        var watch: Task<Bool, Never>?
        if let recordID, !cancel, !translationTasks.isEmpty {
            watch = Task { [weak self] in
                var seen = self?.translationsFinished
                while let self, !Task.isCancelled {
                    try? await Task.sleep(for: self.translationPatience)
                    if Task.isCancelled { return false }
                    if self.translationsFinished == seen { self.leaveTranslationsForLater(recordID); return true }
                    seen = self.translationsFinished
                }
                return false
            }
        }
        while let task = translationTasks.values.first { await task.value }
        watch?.cancel()
        pendingTranslations = 0
        return await watch?.value ?? false
    }
    private func leaveTranslationsForLater(_ recordID: UUID) {
        let waiting = Set(translationQueue.map(\.segment.id)).union(translationTasks.keys)
        translationQueue.removeAll()
        translationTasks.values.forEach { $0.cancel() }
        guard let index = records.firstIndex(where: { $0.id == recordID }) else { return }
        for line in records[index].segments.indices where waiting.contains(records[index].segments[line].id)
            && (records[index].segments[line].translation == nil || records[index].segments[line].translationIsProvisional == true) {
            records[index].segments[line].translationError = LocalizedText("Translation is falling behind. The original text was saved; translate it later from Library.")
        }
    }

    func finishRecord(_ id: UUID, configuration: AppSettings, textKey: String,
                      summaryLanguage: String = InterfaceLanguage.current.speechCode) async throws {
        if fileRun?.recordID == id { fileRun?.stage = .transcribing }
        if configuration.speechProvider == .nemotron {
            let tail = try await nemotron.finish()
            try await saveSegments(tail.finalized, recordID: id, configuration: configuration, textKey: textKey,
                                   completesSpeech: fileRun?.recordID == id)
        } else if configuration.speechProvider == .cohere {
            let tail = try await cohere.finish()
            try await saveSegments(tail, recordID: id, configuration: configuration, textKey: textKey,
                                   completesSpeech: fileRun?.recordID == id)
        }
        // Recognition has drained. Cancellation of the remaining text work
        // must never turn a complete transcript back into an interrupted one.
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        let file = records[index].source == .file
        if records[index].status != .completed {
            if file {
                try await persistNow(index, completingSpeech: true)
            } else {
                // A concurrent translation can enqueue its own newer snapshot
                // while the writer is saving this one. Give both the same status.
                records[index].status = .completed
                try await persistNow(index)
            }
        }
        if !translationTasks.isEmpty { status = LocalizedText("Translating…") }
        let unanswered = await drainTranslations(finishing: id)
        if finishWithoutText || Task.isCancelled {
            if !file { try await persistNow(index) }
            try Task.checkCancellation()
            return
        }
        if configuration.summarize, !records[index].segments.isEmpty {
            status = LocalizedText("Creating summary…")
            if fileRun?.recordID == id { fileRun?.stage = .summarizing }
            do {
                // A text service that has just left translations unanswered is not asked for a summary as well.
                if fileRun?.recordID == id, let failure = fileRun?.textFailure { throw failure }
                if unanswered { throw AppError("The service timed out. The request was not retried; try again later or choose another model.") }
                let result = try await api.summarize(records[index].fullText, language: summaryLanguage, settings: configuration, key: textKey)
                try Task.checkCancellation()
                try saveSummary(result, language: summaryLanguage, at: index)
            } catch is CancellationError { throw CancellationError() }
            catch {
                // A transcript can already carry a notice about its last sentence; that one stays on it.
                let failure = LocalizedText(error: error, context: "Summary failed: ")
                if records[index].error == nil {
                    records[index].error = failure
                    if file { try await persistNow(index) }
                } else { self.error = failure }
            }
        }
        if !file { try await persistNow(index) }
    }
    /// The folder a session's audio goes to is made and tried before anything is recorded. Otherwise a
    /// folder that cannot be written, on a drive that is not connected or behind a permission macOS
    /// was refused, ends every session at its first sound with an empty transcript left behind.
    func prepareRecordingFolder(_ configuration: AppSettings) async throws {
        guard configuration.keepsRecording else { return }
        let folder = configuration.recordingDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? paths.recordings
        do {
            // Documents access may wait for a macOS permission prompt. Keep the window responsive.
            try await Task.detached {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let trial = folder.appendingPathComponent(".altranscribe-\(UUID().uuidString)")
                try Data().write(to: trial)
                try FileManager.default.removeItem(at: trial)
            }.value
        } catch {
            throw AppError("Recordings cannot be saved in %@. Allow Altranscribe to use that folder, choose another one in Settings, or turn off Save Recording.",
                           folder.path)
        }
        try Task.checkCancellation()
    }
    private func discardUnstarted(_ id: UUID, restoring previous: UUID?) {
        deferredSave?.cancel(); deferredSave = nil
        do { try store.delete(id, permanently: true) } catch { self.error = self.error ?? LocalizedText(error: error) }
        records.removeAll { $0.id == id }
        if destination == .transcript(id) { destination = .live }
        // The live page goes back to the session it showed before.
        activeRecordID = records.contains { $0.id == previous } ? previous : nil
    }
    private func finishInterrupted(_ id: UUID) async {
        // A transcript that was already complete when the rest was stopped stays complete.
        guard let index = records.firstIndex(where: { $0.id == id }), records[index].status != .completed else { return }
        records[index].status = .interrupted
        records[index].retainInterruptedDirectOutput()
        await persist(index)
    }
    private func failRecord(_ id: UUID, error: Error) async {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].status = .failed; records[index].error = LocalizedText(error: error)
        records[index].retainInterruptedDirectOutput()
        await persist(index)
    }
    private func persist(_ index: Int) async {
        do { try await persistNow(index) } catch { self.error = LocalizedText(error: error) }
    }
    private func persistNow(_ index: Int, completingSpeech: Bool = false) async throws {
        deferredSave?.cancel(); deferredSave = nil
        var snapshot = records[index]
        if completingSpeech { snapshot.status = .completed }
        try await writeSnapshot(snapshot)
        // The queue may rely on .completed to skip retranscription only after a successful write.
        if completingSpeech, let current = records.firstIndex(where: { $0.id == snapshot.id }) {
            records[current].status = .completed
        }
    }
    private func writeSnapshot(_ record: TranscriptRecord) async throws {
        saveRevision += 1
        try await writer.save(record, revision: saveRevision)
    }
    /// Interim text changes several times a second and is rewritten in place, so it is written at most
    /// once a second. Final text, translations and status changes are written immediately.
    private func scheduleSave(_ recordID: UUID) {
        guard deferredSave == nil else { return }
        deferredSave = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            self.deferredSave = nil
            if let index = self.records.firstIndex(where: { $0.id == recordID }) { await self.persist(index) }
        }
    }

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.title = L("Import Audio or Video…")
        panel.prompt = L("Import")
        panel.allowedContentTypes = [.audio, .movie]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { addFiles(panel.urls) }
    }
    func addFiles(_ urls: [URL]) {
        var pending = Set(queue.lazy.filter(\.isPending).map(\.location))
        let added = urls.flatMap(Self.mediaFiles).map(QueuedFile.init).filter { pending.insert($0.location).inserted }
        queue += added
        destination = .files
        guard !added.isEmpty else { return }
        Task {
            for item in added {
                let asset = AVURLAsset(url: item.url)
                guard let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0,
                      let index = queue.firstIndex(where: { $0.id == item.id }) else { continue }
                queue[index].duration = seconds
            }
        }
    }
    /// A file stands for itself. A folder stands for the audio and video inside it, in the order Finder lists them.
    static func mediaFiles(at url: URL) -> [URL] {
        guard url.isFileURL else { return [] }
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        guard values?.isDirectory == true, values?.isPackage != true else { return [url] }
        let contents = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.contentTypeKey],
                                                      options: [.skipsHiddenFiles, .skipsPackageDescendants])
        var files: [URL] = []
        while let file = contents?.nextObject() as? URL {
            guard let type = try? file.resourceValues(forKeys: [.contentTypeKey]).contentType else { continue }
            if type.conforms(to: .audio) || type.conforms(to: .movie) { files.append(file) }
        }
        return files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
    func restartsFile(_ item: QueuedFile) -> Bool {
        guard let saved = item.checkpoint, !saved.blocks.isEmpty else { return false }
        return item.recordID == nil || saved.plan != FileCheckpoint.Plan(settings)
    }

    // The running queue addresses items by index, so it is only edited while idle.
    func retryQueued(_ id: UUID) {
        guard !queueRunning, let index = queue.firstIndex(where: { $0.id == id }) else { return }
        guard queue[index].status == .failed || queue[index].status == .cancelled else { return }
        if let pending = queue.firstIndex(where: { $0.isPending && $0.location == queue[index].location }) {
            // A second import already scheduled this retry. Keep one job
            // without accidentally losing the paid prefix of the first.
            if queue[pending].checkpoint == nil, let checkpoint = queue[index].checkpoint {
                queue[pending].checkpoint = checkpoint
                queue[pending].recordID = queue[index].recordID
                queue[pending].progress = queue[index].progress
            }
            queue.remove(at: index)
            return
        }
        queue[index].status = .waiting; queue[index].error = nil
        if queue[index].checkpoint == nil {
            queue[index].progress = 0
            queue[index].recordID = nil
        }
        queue[index].gaps = []
    }
    func removeQueued(_ id: UUID) {
        guard !queueRunning else { return }
        queue.removeAll { $0.id == id }
    }
    func clearCompletedQueue() {
        guard !queueRunning else { return }
        queue.removeAll { $0.isClearable }
    }
    /// Verify the already recognized prefix locally before modifying the
    /// transcript or sending any requests. Presentation timestamps can
    /// jump, and silence may have produced no line to infer an offset from.
    private func openFileRecord(_ index: Int, decoder: MediaDecoder, duration: Double,
                                configuration: AppSettings) async throws -> UUID {
        let item = queue[index]
        let plan = FileCheckpoint.Plan(configuration)
        let media = FileCheckpoint.Media(item.url)
        let mismatch = AppError("The source file changed. Import it again.")
        if let saved = item.checkpoint, saved.media != media { throw mismatch }
        if let saved = item.checkpoint, saved.plan == plan, let id = item.recordID,
           let position = records.firstIndex(where: { $0.id == id }),
           records[position].status != .completed,
           records[position].targetLanguage == saved.plan.target,
           records[position].replacementLanguage == nil {
            for block in saved.blocks {
                guard let decoded = try await decoder.next(),
                      await FileCheckpoint.Block.identify(decoded) == block else { throw mismatch }
            }
            try Task.checkCancellation()
            var resumed = records[position]
            resumed.status = .inProgress
            resumed.error = nil
            resumed.summaryRequested = configuration.summarize ? true : nil
            try await writeSnapshot(resumed)
            records[position] = resumed
            activeRecordID = id
            return id
        }
        let id = try createRecord(source: .file, file: item.url, duration: duration > 0 ? duration : nil, configuration: configuration)
        queue[index].progress = 0
        queue[index].checkpoint = plan.map { FileCheckpoint(plan: $0, media: media) }
        queue[index].recordID = id
        return id
    }

    func startQueue() {
        guard !busy, queue.contains(where: { $0.status == .waiting }) else { return }
        queueRunning = true
        let configuration = beginSession(live: false)
        let summaryLanguage = InterfaceLanguage.current.speechCode
        phase = .preparing; status = LocalizedText("Preparing…"); discard = false
        beginActivity()
        work = Task {
            do {
                let keys = try await prepare(configuration)
                phase = .files
                while let index = queue.firstIndex(where: { $0.status == .waiting }), !Task.isCancelled {
                    queue[index].status = .processing
                    let decoder = MediaDecoder(chunkSeconds: configuration.speechProvider.isLocal ? 20 : 600,
                        boostQuietAudio: configuration.speechProvider.isLocal && configuration.boostQuietFiles == true)
                    var recordID: UUID?
                    do {
                        status = LocalizedText(verbatim: queue[index].url.lastPathComponent)
                        let duration = try await decoder.open(queue[index].url)
                        if configuration.speechProvider == .nemotron { await nemotron.beginStream() }
                        if configuration.speechProvider == .cohere { await cohere.beginStream() }
                        let id = try await openFileRecord(index, decoder: decoder, duration: duration, configuration: configuration)
                        recordID = id
                        let offset = queue[index].checkpoint?.blocks.last?.end ?? 0
                        fileRun = FileRun(recordID: id, fileName: queue[index].url.lastPathComponent, duration: duration,
                                          configuration: configuration, resumedAt: offset, processed: offset)
                        while let chunk = try await decoder.next() {
                            fileRun?.stage = .transcribing
                            let block = queue[index].checkpoint == nil ? nil : await FileCheckpoint.Block.identify(chunk)
                            let end = chunk.start + chunk.duration
                            try Task.checkCancellation()
                            try await process(chunk, recordID: id, configuration: configuration, keys: keys,
                                              endOfFile: await decoder.reachedEnd) {
                                if let block { self.queue[index].checkpoint?.blocks.append(block) }
                                self.queue[index].progress = duration > 0 ? min(0.99, end / duration) : 0
                                self.fileRun?.processed = duration > 0 ? min(duration, end) : end
                            }
                        }
                        try Task.checkCancellation()
                        if duration == 0, let end = fileRun?.processed, end > 0,
                           let index = records.firstIndex(where: { $0.id == id }) {
                            records[index].recordingDuration = end
                            if records[index].status == .completed { try await persistNow(index) }
                        }
                        try await finishRecord(id, configuration: configuration, textKey: keys.textKey, summaryLanguage: summaryLanguage)
                        queue[index].status = .completed; queue[index].progress = 1
                    } catch is CancellationError {
                        if let recordID { await finishInterrupted(recordID) }
                        let complete = records.first { $0.id == recordID }?.status == .completed
                        queue[index].status = complete ? .completed : .cancelled
                        if complete { queue[index].progress = 1 }
                    } catch {
                        if let recordID, records.contains(where: { $0.id == recordID && $0.status == .completed }) {
                            // A text write failed after a durable EOF. Keep the transcript, derive
                            // missing text below, and never turn this into another audio upload.
                            queue[index].status = .completed; queue[index].progress = 1
                            self.error = LocalizedText(error: error, context: "The transcript was saved. Later changes could not be saved. ")
                        } else {
                            queue[index].status = .failed; queue[index].error = LocalizedText(error: error)
                            if let recordID { await failRecord(recordID, error: error) }
                        }
                    }
                    if let recordID, queue[index].status == .completed {
                        queue[index].checkpoint = nil
                        refreshQueueResult(for: recordID)
                    }
                    await decoder.cancel()
                }
            } catch is CancellationError { /* Nothing was captured. */ }
            catch { self.error = LocalizedText(error: error) }
            await whisper.unload()
            await nemotron.unload()
            await fluidAudio.unload()
            await cohere.unload()
            await appleSpeech.unload()
            sessionTranslationTerms = []
            fileRun = nil
            phase = .idle; queueRunning = false; work = nil; status = LocalizedText("Ready")
            endActivity()
        }
    }

    func renameRecord(_ id: UUID, title: String) {
        guard !busy, let index = records.firstIndex(where: { $0.id == id }) else { return }
        var updated = records[index]
        if updated.error?.context == "Recording could not be renamed: " { updated.error = nil }
        do { records[index] = try store.rename(updated, title: title) }
        catch { self.error = LocalizedText(error: error) }
    }
    /// Commit the summary and its optional generated title together. Preserve manual and legacy titles,
    /// and keep a usable summary even when moving a recording fails.
    private func saveSummary(_ result: (title: String?, summary: String), language: String, at index: Int) throws {
        var updated = records[index]
        updated.summary = result.summary
        updated.summaryLanguage = language
        if updated.error?.context == "Summary failed: " { updated.error = nil }
        if updated.titleOrigin == .generated, let title = result.title, title.contains(where: { !$0.isWhitespace }) {
            let renameContext = "Recording could not be renamed: "
            if updated.error?.context == renameContext { updated.error = nil }
            do {
                records[index] = try store.rename(updated, title: title, origin: .generated)
                return
            } catch {
                let warning = LocalizedText(error: error, context: renameContext)
                if updated.error == nil { updated.error = warning } else { self.error = warning }
            }
        }
        try store.save(updated)
        records[index] = updated
    }
    func deleteRecord(_ id: UUID) {
        do {
            deferredSave?.cancel(); deferredSave = nil
            try store.delete(id)
            if destination == .transcript(id) {
                // Like Notes and Mail, move the selection to the neighbouring transcript.
                let visible = filteredRecords
                let next = visible.firstIndex { $0.id == id }.flatMap { index in
                    visible.indices.contains(index + 1) ? visible[index + 1] : index > 0 ? visible[index - 1] : nil
                }
                destination = next.map { .transcript($0.id) } ?? .live
            }
            records.removeAll { $0.id == id }
            searchMatches.removeValue(forKey: id)
            for index in queue.indices where queue[index].recordID == id {
                queue[index].recordID = nil; queue[index].gaps = []
            }
            if activeRecordID == id { activeRecordID = nil }
        } catch { self.error = LocalizedText(error: error) }
    }
    func export(_ record: TranscriptRecord, format: ExportFormat) {
        let panel = NSSavePanel()
        panel.title = L("Export")
        panel.message = ExportNotes(record).message(for: format) ?? ""
        panel.prompt = L("Save")
        panel.nameFieldLabel = L("Save As:")
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .plainText]
        panel.nameFieldStringValue = "\(TranscriptExport.filename(for: record.title)).\(format.rawValue)"
        if panel.runModal() == .OK, let url = panel.url {
            do { try TranscriptExport.write(record, as: format, to: url) }
            catch { self.error = LocalizedText(error: error) }
        }
    }
    /// Opens the sheet that exports several transcripts. It starts with the given one selected, or with
    /// everything a search in the sidebar has found, or with the transcript on screen.
    func chooseBatchExport(including id: UUID? = nil) {
        var selection: Set<UUID> = []
        if let id { selection = [id] }
        else if !search.isEmpty { selection = Set(filteredRecords.map(\.id)) }
        else if case .transcript(let id) = destination { selection = [id] }
        batchExport = BatchExportRequest(records: records, selection: selection.intersection(records.map(\.id)))
    }
    func chooseExportFolder(message: String? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.message = message ?? ""
        panel.title = L("Export Transcripts")
        panel.prompt = L("Export")
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false; panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }
    /// Writes the transcripts as they are now, off the main thread. `progress` hears how many are done.
    /// Cancelling the calling task stops between two transcripts and keeps the files already written.
    func export(_ ids: [UUID], format: ExportFormat, into folder: URL,
                progress: @escaping @MainActor (Int) -> Void = { _ in }) async -> TranscriptExport.BatchResult {
        await writeExport(exportRecords(ids), format: format, into: folder, progress: progress)
    }

    func exportRecords(_ ids: [UUID]) -> [TranscriptRecord] {
        let indexed = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { indexed[$0] }
    }

    func writeExport(_ chosen: [TranscriptRecord], format: ExportFormat, into folder: URL,
                     progress: @escaping @MainActor (Int) -> Void) async -> TranscriptExport.BatchResult {
        let language = InterfaceLanguage.current
        let writing = Task.detached {
            TranscriptExport.write(chosen, as: format, into: folder, language: language) { done in
                Task { @MainActor in progress(done) }
            }
        }
        return await withTaskCancellationHandler { await writing.value } onCancel: { writing.cancel() }
    }
    func showInFinder(_ files: [URL]) {
        guard !files.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(files)
    }
    func copy(_ record: TranscriptRecord) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(TranscriptExport.render(record, as: .text), forType: .string)
    }
    var downloadingModelTitle: String? {
        guard let id = downloadID, downloadTask != nil else { return nil }
        if id == "apple-speech" { return SpeechProvider.appleSpeech.title }
        if id == CohereModel.id { return CohereModel.title }
        if let item = WhisperModel.catalog.first(where: { $0.id == id }) { return item.title }
        if let item = NemotronModel.catalog.first(where: { $0.id == id }) { return item.shortTitle }
        if let item = FluidAudioModel.allCases.first(where: { $0.id == id }) { return item.shortTitle }
        return id
    }
    func cancelDownload() { downloadTask?.cancel() }

    func download(_ model: WhisperModel) {
        downloadModel(model.id) { directory, progress in
            let url = try await model.download(to: directory, progress: progress)
            return SpeechChoice(engine: .whisper, model: url.path)
        }
    }
    func download(_ model: NemotronModel) {
        downloadModel(model.id) { directory, progress in
            _ = try await model.download(to: directory, progress: progress)
            return SpeechChoice(engine: .nemotron, model: model.id)
        }
    }
    func download(_ model: FluidAudioModel) {
        downloadModel(model.id) { directory, progress in
            try await model.download(to: directory, progress: progress)
            return SpeechChoice(engine: .fluidAudio, model: model.id)
        }
    }
    func downloadCohere() {
        downloadModel(CohereModel.id) { directory, progress in
            _ = try await CohereModel.pinned.download(to: directory, progress: progress)
            return SpeechChoice(engine: .cohere)
        }
    }

    /// Installation outlives the settings window. A new session or a later choice wins over
    /// automatic selection. A cancelled installer can still finish its last atomic file move.
    func downloadModel(_ id: String, install: @escaping @Sendable (URL, @escaping @Sendable (Double) -> Void)
                       async throws -> SpeechChoice) {
        guard downloadTask == nil, !busy else { return }
        let original = settings
        downloadID = id; downloadProgress = nil; downloadGeneration = UUID()
        downloadTask = Task {
            defer {
                downloadID = nil; downloadTask = nil; downloadProgress = nil
                modelRevision += 1
            }
            do {
                try Task.checkCancellation()
                let choice = try await install(paths.models, downloadReport(id))
                try Task.checkCancellation()
                guard !busy, settings.speechProvider == original.speechProvider, let model = choice.model else { return }
                switch choice.engine {
                case .whisper where settings.modelPath == original.modelPath: settings.modelPath = model
                case .nemotron where settings.nemotronModelID == original.nemotronModelID: settings.nemotronModelID = model
                case .fluidAudio where settings.fluidAudioModelID == original.fluidAudioModelID: settings.fluidAudioModelID = model
                default: return
                }
                saveSettings()
            } catch is CancellationError { }
            catch { if !Task.isCancelled { self.error = LocalizedText(error: error) } }
        }
    }
    /// Deletes a downloaded model. When it was the one in use, another installed model of the same engine
    /// takes its place, so the engine keeps working if it can.
    func deleteModel(at url: URL, of engine: SpeechProvider) {
        guard !busy else { return }
        do { try FileManager.default.removeItem(at: url) } catch { self.error = LocalizedText(error: error); return }
        let models = paths.models
        switch engine {
        case .whisper where settings.modelPath == url.path:
            settings.modelPath = WhisperModel.catalog.lazy.map { models.appendingPathComponent($0.filename).path }
                .first { FileManager.default.fileExists(atPath: $0) } ?? ""
        case .nemotron where settings.nemotronModel.directory(in: models).path == url.path:
            if let other = NemotronModel.catalog.first(where: { $0.isInstalled(in: models) }) { settings.nemotronModelID = other.id }
        case .fluidAudio where settings.fluidAudioModel.directory(in: models).path == url.path:
            if let other = FluidAudioModel.allCases.first(where: { $0.isInstalled(in: models) }) { settings.fluidAudioModelID = other.id }
        default: break
        }
        saveSettings()
        modelRevision += 1
    }
    /// Reports arrive on the download's own thread, a percent at a time, and are shown from here.
    private func downloadReport(_ id: String) -> @Sendable (Double) -> Void {
        let generation = downloadGeneration
        return { [weak self] fraction in
            Task { @MainActor in
                guard let self, self.downloadID == id, self.downloadGeneration == generation,
                      fraction > self.downloadProgress ?? -1 else { return }
                self.downloadProgress = fraction
            }
        }
    }

    func refreshAppleSpeech() async {
        let locale = settings.appleSpeechLocale
        let locales = await NativeAppleSpeech.supportedLocales()
        let status = await NativeAppleSpeech.status(locale: locale)
        guard !Task.isCancelled, settings.appleSpeechLocale == locale else { return }
        appleSpeechLocales = locales
        appleSpeechStatus = status
    }

    func installAppleSpeech() {
        guard downloadTask == nil, !busy else { return }
        let locale = settings.appleSpeechLocale
        downloadID = "apple-speech"
        appleSpeechStatus = .downloading
        downloadTask = Task {
            do { try await NativeAppleSpeech.install(locale: locale) }
            catch is CancellationError { }
            catch { if !Task.isCancelled { self.error = LocalizedText(error: error) } }
            downloadID = nil; downloadTask = nil
            Task { await refreshAppleSpeech() }
        }
    }

    var captionsVisible: Bool {
        get { captions?.isVisible ?? false }
        set {
            if newValue { showCaptions() }
            else { captions?.hide() }
        }
    }
    func showCaptions() {
        if captions == nil { captions = CaptionWindow(model: self) }
        captions?.show()
    }
    private func refreshQueueResult(for id: UUID) {
        guard let index = queue.firstIndex(where: { $0.recordID == id && $0.status == .completed }) else { return }
        queue[index].gaps = records.first(where: { $0.id == id })?.retryableTextGaps ?? []
    }

    func retryTextTasks(_ recordID: UUID) {
        guard let record = records.first(where: { $0.id == recordID }) else { return }
        startTextTasks(record, tasks: record.retryableTextGaps,
                       language: record.replacementLanguage ?? record.targetLanguage,
                       mode: record.replacementLanguage == nil ? .fillGaps : .replace)
    }

    /// Always use the latest checkpoint, including when invoked from a
    /// menu that was opened before the last translation finished.
    func postProcess(_ record: TranscriptRecord, summary: Bool, into language: String? = nil) {
        guard let current = records.first(where: { $0.id == record.id }) else { return }
        startTextTasks(current, tasks: summary ? .summary : .translation, language: language, mode: .replace)
    }

    /// Reviewing uncertain ranges is a local edit. A detached source
    /// stays independent until explicitly selected for translation.
    func markTranslationReviewed(_ id: UUID, lineID: UUID? = nil) {
        guard !busy, let index = records.firstIndex(where: { $0.id == id }),
              records[index].needsAlignmentReview else { return }
        var updated = records[index]
        for line in updated.segments.indices where updated.segments[line].needsAlignmentReview {
            guard lineID == nil || updated.segments[line].id == lineID else { continue }
            let detached = updated.segments[line].canTranslateUnpaired
            updated.segments[line].translationNeedsReview = detached ? false : nil
            updated.segments[line].translationTailForReview = nil
        }
        updated.clearResolvedTranslationWarning()
        do {
            try store.save(updated)
            records[index] = updated
        } catch { self.error = LocalizedText(error: error) }
    }

    func translateUnpaired(_ id: UUID, lineID: UUID? = nil) {
        guard let record = records.first(where: { $0.id == id }), record.status != .inProgress,
              let language = record.targetLanguage, record.replacementLanguage == nil,
              record.segments.contains(where: { (lineID == nil || $0.id == lineID) && $0.canTranslateUnpaired }) else { return }
        startTextTasks(record, tasks: .translation, language: language, mode: .unpaired(lineID))
    }

    private enum TextTaskMode { case replace, fillGaps, unpaired(UUID?) }

    private func startTextTasks(_ record: TranscriptRecord, tasks: TextGaps, language: String?, mode: TextTaskMode) {
        guard !busy, !record.segments.isEmpty, !tasks.isEmpty else { return }
        var configuration = settings
        if let language { configuration.targetLanguage = language }
        // Say what is missing here; asked without it, the service only answers with an error of its own.
        guard !configuration.effectiveTextModel.isEmpty else {
            error = LocalizedText("Translation or summary needs a text model."); return
        }
        if configuration.textProvider == .apple, let issue = NativeAppleText.availabilityIssue { error = issue; return }
        let summaryLanguage = InterfaceLanguage.current.speechCode
        isPostProcessing = true; postProcessingID = record.id
        status = tasks.contains(.translation) ? LocalizedText("Translating…") : LocalizedText("Creating summary…")
        beginActivity()
        work = Task {
            defer {
                refreshQueueResult(for: record.id)
                isPostProcessing = false; postProcessingID = nil; work = nil; status = LocalizedText("Ready"); endActivity()
            }
            do {
                let key = configuration.textProvider == .apple ? "" : try await serviceKeys.read(configuration.textEndpoint)
                if key.isEmpty, configuration.textProvider != .apple, !configuration.textKeyOptional,
                   try !APIEndpoint(configuration.textEndpoint).isLoopback {
                    throw AppError("Save an API key for the text service.")
                }
                var missed: LocalizedText?
                if tasks.contains(.translation) {
                    switch mode {
                    case .unpaired(let id):
                        let lines = record.segments.indices.filter {
                            (id == nil || record.segments[$0].id == id) && record.segments[$0].canTranslateUnpaired
                        }
                        missed = try await fillTranslations(record, indices: lines, configuration: configuration, key: key, reporting: true)
                    case .fillGaps:
                        let indices = record.segments.indices.filter { record.canRetryTranslation(of: record.segments[$0]) }
                        missed = try await fillTranslations(record, indices: indices, configuration: configuration, key: key, reporting: true)
                    case .replace:
                        missed = try await replaceTranslations(record, configuration: configuration, key: key)
                    }
                }
                if tasks.contains(.summary) {
                    try Task.checkCancellation()
                    status = LocalizedText("Creating summary…")
                    let result = try await api.summarize(record.fullText, language: summaryLanguage, settings: configuration, key: key)
                    try Task.checkCancellation()
                    if let index = records.firstIndex(where: { $0.id == record.id }) {
                        try saveSummary(result, language: summaryLanguage, at: index)
                    }
                }
                if let missed { self.error = missed }
            } catch is CancellationError { }
            catch { self.error = LocalizedText(error: error) }
        }
    }
}
