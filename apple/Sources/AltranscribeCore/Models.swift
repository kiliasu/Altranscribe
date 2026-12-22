import Foundation

public struct AppError: LocalizedError, Equatable, Sendable {
    public let message: LocalizedText
    /// A connection, access or quota failure affects other pending requests to the same service.
    public let affectsService: Bool
    /// Preserve the status for batch policy without inspecting localized copy.
    public let httpStatus: Int?
    public init(_ key: String, _ arguments: String..., affectsService: Bool = false, httpStatus: Int? = nil) {
        message = LocalizedText(key: key, arguments: arguments)
        self.affectsService = affectsService
        self.httpStatus = httpStatus
    }
    public init(_ message: LocalizedText) { self.message = message; affectsService = false; httpStatus = nil }
    public var errorDescription: String? { message.text }
}

public enum AudioSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case microphone, system, file
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .microphone: L("Microphone")
        case .system: L("System Audio")
        case .file: L("Media File")
        }
    }
    public var symbol: String {
        switch self { case .microphone: "mic"; case .system: "speaker.wave.2"; case .file: "doc.text" }
    }
}

public enum SpeechProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case whisper, nemotron, fluidAudio, cohere, appleSpeech, compatible, gemini
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .whisper: "Whisper"
        case .nemotron: "Nemotron"
        case .fluidAudio: "Parakeet"
        case .cohere: "Cohere Transcribe"
        case .appleSpeech: L("Apple Speech")
        case .compatible: "OpenAI"
        case .gemini: "Gemini"
        }
    }
    public var isLocal: Bool { self != .compatible && self != .gemini }
    /// Cohere Transcribe only takes whole passages, so it transcribes files and not live audio.
    public var supportsLive: Bool { self != .cohere }
    /// The engines in the order they are offered: those on this Mac, then the online services.
    public static let onThisMac: [SpeechProvider] = [.appleSpeech, .nemotron, .fluidAudio, .whisper, .cohere]
    public static let online: [SpeechProvider] = [.compatible, .gemini]
    /// The engines to offer for live sessions or files, with `current` kept in the list while it is selected.
    public static func choices(live: Bool, current: SpeechProvider) -> [SpeechProvider] {
        (onThisMac + online).filter { !live || $0.supportsLive || $0 == current }
    }
}

public enum TextProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case compatible, gemini, anthropic, apple
    public var id: String { rawValue }
}

/// The text services in the words the settings use.
public enum TextService: String, CaseIterable, Identifiable, Sendable {
    case appleIntelligence, ollama, openAI, gemini, anthropic, custom
    public static let onThisMac: [TextService] = [.appleIntelligence, .ollama]
    public static let online: [TextService] = [.openAI, .gemini, .anthropic]
    public static let ollamaAddress = "http://127.0.0.1:11434/v1"
    public static let openAIAddress = "https://api.openai.com/v1"
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .appleIntelligence: L("Apple Intelligence")
        case .ollama: "Ollama"
        case .openAI: "OpenAI"
        case .gemini: "Gemini"
        case .anthropic: "Anthropic"
        case .custom: L("Custom Server")
        }
    }
    /// Whether the service takes an API key. A custom server may or may not want one.
    public var takesKey: Bool { self != .appleIntelligence && self != .ollama }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var speechProvider: SpeechProvider = .nemotron
    public var modelPath = ""
    // Optional so settings saved before Nemotron was added still decode unchanged.
    public var nemotronModelID: String?
    // Optional fields preserve settings written by earlier app versions.
    public var fluidAudioModelID: String?
    public var appleSpeechLocaleID: String?
    public var useGPU = true
    public var speechBaseURL = "https://api.openai.com/v1"
    public var speechModel = "gpt-transcribe"
    public var speechModelOverride: String?
    /// The Gemini file model as versions up to 1.0.1 know it. They saved their default here whether or not
    /// anyone had chosen it, so a choice is kept in `geminiFileModel` instead.
    public var geminiSpeechModel = "gemini-3.5-transcribe"
    /// The Gemini models someone chose, for files and for each kind of live session. Nil follows the
    /// app's default, so a newer default reaches everyone who never chose.
    public var geminiFileModel: String?
    public var geminiLiveModel: String?
    public var geminiLiveTranslationModel: String?
    public var cloudDirectTranslation: Bool?
    public var textProvider: TextProvider = .compatible
    public var textBaseURL = "http://127.0.0.1:11434/v1"
    public var textModel = ""
    public var textModelOverride: String?
    public var anthropicWorkspaceID: String?
    /// The address of a custom text server, kept while another service is chosen.
    public var customTextBaseURL: String?
    /// The model last chosen for each text service, so switching services and back restores it.
    public var textModels: [String: String]?
    /// Whether plain HTTP may reach Tailscale addresses by their numbers, not only by their ts.net names.
    public var allowsTailscaleHTTP: Bool?
    /// A server of one's own that speaks OpenAI's API may want no key; OpenAI itself and the other services do.
    public var textKeyOptional: Bool { textProvider == .compatible && textService != .openAI }
    public var speechKeyOptional: Bool {
        speechProvider == .compatible && URL(string: speechBaseURL)?.host?.lowercased() != "api.openai.com"
    }
    public var sourceLanguage = "auto"
    public var targetLanguage = "zh"
    public var translate = false
    public var summarize = false
    public var vocabulary = ""
    public var captionSize = 20.0
    public var captionTranslationOnly = false
    public var liveChunkMode: LiveChunkMode?
    public var adaptiveInputGain: Bool?
    public var boostQuietFiles: Bool?
    public var microphoneVoiceProcessing: Bool?
    public var microphoneDeviceUID: String?
    /// Older settings remember a device but not the selected input. Files are never a live source.
    public var liveSource: AudioSource?
    public var saveRecording: Bool? = true
    public var recordingDirectory: String?
    public var captionSentenceCount: Int?

    public var usesBatchLiveAudio: Bool {
        !usesCloudLive && ![SpeechProvider.nemotron, .appleSpeech, .cohere].contains(speechProvider)
    }
    public var liveChunkSeconds: Double {
        if usesCloudLive || speechProvider == .appleSpeech { return 0.1 }
        if speechProvider == .nemotron { return 0.32 }
        return (liveChunkMode ?? .automatic).seconds
    }
    public var visibleCaptionCount: Int { min(8, max(1, captionSentenceCount ?? 3)) }
    public var keepsRecording: Bool { saveRecording != false }
    public var fileTranslationConcurrency: Int {
        if textProvider == .apple || textProvider == .gemini { return 1 }
        if textProvider == .compatible, (try? APIEndpoint(textEndpoint).isLoopback) == true { return 1 }
        return 4
    }

    public init() {}

    public var nemotronModel: NemotronModel {
        NemotronModel.catalog.first { $0.id == nemotronModelID } ?? NemotronModel.catalog[0]
    }
    public var recognitionLanguage: String {
        switch speechProvider {
        case .nemotron where !nemotronModel.multilingual: "en"
        case .fluidAudio: fluidAudioModel == .english ? "en" : "auto"
        case .appleSpeech: Locale(identifier: appleSpeechLocale).language.languageCode?.identifier ?? "en"
        default: spokenLanguage
        }
    }
    /// The spoken languages the engine can be told, in the order they are listed.
    public var languageChoices: [(String, String)] {
        guard speechProvider == .cohere else { return Self.languages }
        let standard = Self.languages.filter { $0.0 == "auto" || CohereModel.languages.contains($0.0) }
        return standard + CohereModel.languages.subtracting(standard.map(\.0)).sorted().map(Self.languageName)
    }
    /// The spoken language as the engine's pickers show it. One the engine does not know is detected instead.
    public var spokenLanguage: String {
        get { languageChoices.contains { $0.0 == sourceLanguage } ? sourceLanguage : "auto" }
        set { sourceLanguage = newValue }
    }
    public var fluidAudioModel: FluidAudioModel { FluidAudioModel(rawValue: fluidAudioModelID ?? "") ?? .english }
    public var appleSpeechLocale: String { appleSpeechLocaleID ?? "en-US" }
    public var effectiveSpeechModel: String {
        (speechModelOverride ?? speechModel).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    public var openAITranscriptionModel: OpenAITranscriptionModel? { OpenAITranscriptionModel(rawValue: effectiveSpeechModel) }
    public var effectiveGeminiSpeechModel: String {
        if let geminiFileModel { return geminiFileModel }
        // The first version let any name be typed in. One that was not a default is still a choice.
        let saved = geminiSpeechModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return saved.isEmpty || GeminiSpeechModels.unchosenFile.contains(saved) ? GeminiSpeechModels.file[0] : saved
    }
    public var vocabularyTerms: [String] {
        vocabulary.components(separatedBy: CharacterSet(charactersIn: ",，\r\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    public var geminiLanguage: String {
        switch spokenLanguage {
        case "zh": "cmn-Hans-CN"
        case "en": "en-US"
        case "ja": "ja-JP"
        case "ko": "ko-KR"
        case "es": "es-US"
        case "fr": "fr-FR"
        case "de": "de-DE"
        case "pt": "pt-BR"
        case "it": "it-IT"
        case "ru": "ru-RU"
        case "ar": "ar-EG"
        case "hi": "hi-IN"
        default: spokenLanguage
        }
    }
    public var supportsVocabulary: Bool {
        switch speechProvider {
        case .nemotron, .fluidAudio, .cohere: false
        case .compatible: openAITranscriptionModel?.supportsVocabulary ?? false
        default: true
        }
    }
    /// A live cloud session has its own model: it takes terms when it transcribes and none when it
    /// translates speech directly, whatever the model chosen for files can do.
    public func supportsVocabulary(live: Bool) -> Bool {
        if live && usesCloudLive { return !usesDirectSpeechTranslation }
        return supportsVocabulary
    }

    public var effectiveModelPath: String { modelPath }

    public var speechEndpoint: String { speechEndpoint(for: speechProvider) }
    /// The address an online engine is reached at, whichever engine is in use.
    public func speechEndpoint(for provider: SpeechProvider) -> String {
        provider == .gemini ? "https://generativelanguage.googleapis.com/v1beta" : speechBaseURL
    }
    public var textEndpoint: String {
        switch textProvider {
        case .compatible: textBaseURL
        case .gemini: "https://generativelanguage.googleapis.com/v1beta"
        case .anthropic: "https://api.anthropic.com/v1"
        case .apple: ""
        }
    }
    public var effectiveTextModel: String {
        textProvider == .apple ? NativeAppleText.modelName : (textModelOverride ?? textModel).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    public var textModelPresets: [String] {
        switch textProvider {
        case .compatible:
            URL(string: textBaseURL)?.host?.lowercased() == "api.openai.com" ? TextModelPresets.openAI : []
        case .gemini: TextModelPresets.gemini
        case .anthropic: TextModelPresets.anthropic
        case .apple: []
        }
    }
    // MARK: Presentation shared by the home page, the inspectors and the settings pages.

    /// The speech service as a user would name it: the official provider, or another server by its host.
    public var speechServiceTitle: String {
        guard speechProvider == .compatible else { return speechProvider.title }
        let host = URL(string: speechBaseURL)?.host?.lowercased() ?? ""
        if host == "api.openai.com" { return "OpenAI" }
        // Another server is named by its host, which says more than "custom".
        return host.isEmpty ? L("Custom Server") : host
    }
    /// Records keep model identifiers; show them the way the settings name them.
    public static func speechModelDisplayName(_ stored: String) -> String {
        if let nemotron = NemotronModel.catalog.first(where: { $0.id == stored }) {
            return nemotron.multilingual ? L("Nemotron 3.5 Multilingual") : L("Nemotron English")
        }
        if let fluid = FluidAudioModel(rawValue: stored) { return fluid.shortTitle }
        if stored == CohereModel.id { return CohereModel.title }
        // Records keep the system's name of the transcriber and its locale; the locale is shown as the language.
        if stored.hasPrefix(appleSpeechModelPrefix) { return SpeechProvider.appleSpeech.title }
        return stored
    }
    /// How a record names Apple's transcriber, followed by the locale it used.
    public static let appleSpeechModelPrefix = "Apple SpeechTranscriber"
    /// The locale an Apple Speech record was made in, from its stored model name.
    public static func appleSpeechLocale(of stored: String) -> String? {
        guard stored.hasPrefix(appleSpeechModelPrefix) else { return nil }
        let locale = stored.dropFirst(appleSpeechModelPrefix.count).drop { !$0.isLetter }
        return locale.isEmpty ? nil : String(locale)
    }
    /// The text service as it is offered: Ollama, OpenAI and any other server all use the compatible API and
    /// are told apart by their address.
    public var textService: TextService {
        switch textProvider {
        case .apple: return .appleIntelligence
        case .gemini: return .gemini
        case .anthropic: return .anthropic
        case .compatible:
            // Only the whole address counts: one that is still being typed stays a custom server.
            guard let endpoint = try? APIEndpoint(textBaseURL) else { return .custom }
            if endpoint.base == (try? APIEndpoint(TextService.openAIAddress))?.base { return .openAI }
            if endpoint.isLoopback, endpoint.base.port == 11434, endpoint.base.path == "/v1" { return .ollama }
            return .custom
        }
    }
    public var textServiceTitle: String {
        let service = textService
        guard service == .custom else { return service.title }
        let host = URL(string: textBaseURL)?.host?.lowercased() ?? ""
        return host.isEmpty ? service.title : host
    }
    /// Choose a text service as it is offered. A custom server's address is kept while another service is in use.
    public mutating func switchTextService(to service: TextService) {
        guard service != textService else { return }
        if textService == .custom, !textBaseURL.isEmpty { customTextBaseURL = textBaseURL }
        switch service {
        case .appleIntelligence: switchTextService(provider: .apple)
        case .gemini: switchTextService(provider: .gemini)
        case .anthropic: switchTextService(provider: .anthropic)
        case .ollama: switchTextService(provider: .compatible, baseURL: TextService.ollamaAddress)
        case .openAI: switchTextService(provider: .compatible, baseURL: TextService.openAIAddress)
        case .custom: switchTextService(provider: .compatible, baseURL: customTextBaseURL ?? "")
        }
    }
    /// Engines whose spoken language the user picks; the others fix it through the chosen model or locale.
    public var offersLanguageChoice: Bool {
        speechProvider == .whisper || speechProvider == .cohere || !speechProvider.isLocal || (speechProvider == .nemotron && nemotronModel.multilingual)
    }
    /// Direct speech translation is not told the source language, so a live session has none to choose,
    /// and neither has an engine that only takes files.
    public func offersLanguageChoice(live: Bool) -> Bool {
        offersLanguageChoice && !(live && (usesDirectSpeechTranslation || !speechProvider.supportsLive))
    }
    /// Translation of files and summaries always need the text service; live direct translation does not.
    public func needsTextModel(live: Bool) -> Bool { (translate && !(live && usesDirectSpeechTranslation)) || summarize }
    public func textModelMissing(live: Bool) -> Bool { needsTextModel(live: live) && effectiveTextModel.isEmpty }
    private func isLoopback(_ url: String) -> Bool { (try? APIEndpoint(url).isLoopback) == true }

    var textModelKey: String {
        textProvider == .compatible ? "compatible:" + ((try? APIEndpoint(textBaseURL).base.absoluteString) ?? textBaseURL) : textProvider.rawValue
    }
    /// Change the text service or its address, keeping the model chosen for the service being left and
    /// restoring the one chosen earlier for the service being entered, or its first preset.
    public mutating func switchTextService(provider: TextProvider? = nil, baseURL: String? = nil) {
        let previous = textModelKey
        let selection = effectiveTextModel
        if let provider { textProvider = provider }
        if let baseURL { textBaseURL = baseURL }
        guard textModelKey != previous else { return }
        var memory = textModels ?? [:]
        if !selection.isEmpty { memory[previous] = selection }
        textModel = memory[textModelKey] ?? textModelPresets.first ?? ""
        textModelOverride = nil
        textModels = memory
    }

    /// The languages to choose from, named in the interface's language like the rest of the app.
    public static var languages: [(String, String)] {
        [("auto", L("Detect Automatically"))] + ["zh", "en", "ja", "ko", "es", "fr", "de", "pt", "it", "ru", "ar", "hi"].map(languageName)
    }
    private static func languageName(_ code: String) -> (String, String) {
        (code, InterfaceLanguage.current.locale.localizedString(forLanguageCode: code) ?? code)
    }
}

public struct TranscriptSegment: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID = UUID()
    public var start: Double
    public var end: Double
    public var text: String
    public var translation: String?
    public var translationError: LocalizedText?
    /// Paid results of an unfinished replacement. Never render a mix of
    /// target languages while the remaining source lines are outstanding.
    public var replacementTranslation: String?
    public var translationIsProvisional: Bool?
    public var translationSource: String?
    /// A direct speech service's unconfirmed tail can be recovered after a disconnect, but never shared.
    public var recoveredTranslation: String?
    /// Kept for records written by earlier builds. A sentence-count mismatch
    /// did not establish which words, if any, were untranslated.
    public var translationTailForReview: String?
    /// Non-nil means the provider did not establish an individual match.
    /// True asks for review. False keeps a reviewed source-only observation
    /// out of automatic gap filling without claiming it has a translation.
    public var translationNeedsReview: Bool?
    public var hasTranslation: Bool { translation?.contains { !$0.isWhitespace } == true }
    /// What there is to read of the line: its words and their translation, or one text for both when what was said is in
    /// the target language already and the translation only says it again.
    public var shown: (text: String, translation: String?) {
        guard let translation, hasTranslation else { return (text, nil) }
        return Self.once(text, translation).map { ($0, nil) } ?? (text, translation)
    }
    /// Whether the translation only repeats the words, so the line is shown once.
    public var repeatsItself: Bool { hasTranslation && shown.translation == nil }
    /// The one text for words and a translation that say the same, but for punctuation, case and the script Chinese is
    /// written in: the translation, as the target language is written, or the words while the rest of it is on its way.
    public static func once(_ text: String, _ translation: String) -> String? {
        func isLetter(_ character: Character) -> Bool { character.isLetter || character.isNumber }
        func isHan(_ character: Character) -> Bool { character.unicodeScalars.first.map { (0x3400...0x9FFF).contains($0.value) } ?? false }
        func isKana(_ character: Character) -> Bool { character.unicodeScalars.first.map { (0x3040...0x30FF).contains($0.value) } ?? false }
        func words(_ text: String) -> [Substring] { text.split { !isLetter($0) } }
        var a = text.lowercased().filter(isLetter).map { $0 }, b = translation.lowercased().filter(isLetter).map { $0 }
        // Most translations differ from their first letter on.
        guard let start = a.first, let other = b.first, start == other || (isHan(start) && isHan(other)) else { return nil }
        if isHan(start) {
            let simplified = StringTransform("Hant-Hans")
            a = Array(String(a).applyingTransform(simplified, reverse: false) ?? String(a))
            b = Array(String(b).applyingTransform(simplified, reverse: false) ?? String(b))
        }
        if a == b { return translation }
        // What both languages share, such as a name or the characters a Japanese word is written with, is no repetition.
        guard a.starts(with: b) else { return nil }
        if b.contains(where: isHan) { return a.contains(where: isKana) == b.contains(where: isKana) ? text : nil }
        let again = words(translation.lowercased())
        return again.count > 1 && words(text.lowercased()).starts(with: again) ? text : nil
    }
    public var displayedTranslation: (text: String, recovered: Bool)? {
        if let translation, hasTranslation { return (translation, false) }
        if let recoveredTranslation, recoveredTranslation.contains(where: { !$0.isWhitespace }) {
            return (recoveredTranslation, true)
        }
        return nil
    }
    public func matches(_ query: String) -> Bool {
        text.localizedStandardContains(query) || displayedTranslation?.text.localizedStandardContains(query) == true
    }
    public var estimated = false
    public init(start: Double, end: Double, text: String, estimated: Bool = false) {
        self.start = start; self.end = end; self.text = text; self.estimated = estimated
    }
}

public enum RecordStatus: String, Codable, Sendable {
    case inProgress, completed, interrupted, failed
    public var title: String {
        switch self {
        case .inProgress: L("In Progress")
        case .completed: L("Completed")
        case .interrupted: L("Interrupted")
        case .failed: L("Processing Failed")
        }
    }
}

public enum TitleOrigin: String, Codable, Sendable { case generated, manual }

/// A location on the capture clock, independent of sentence boundaries.
/// A zero-length input interruption marks where the source stopped.
public struct TranscriptGap: Codable, Hashable, Sendable {
    public enum Reason: String, Codable, Sendable { case connection, input }
    public let start: Double, end: Double
    public let reason: Reason

    public init(start: Double, end: Double, reason: Reason) {
        self.start = start
        self.end = max(start, end)
        self.reason = reason
    }
}

public struct TranscriptRecord: Codable, Equatable, Identifiable, Sendable {
    public var version = 2
    public var id = UUID()
    public var title: String
    /// Missing on historical records. Their titles may have been chosen by the user.
    public var titleOrigin: TitleOrigin?
    public var createdAt = Date()
    /// When an imported file was recorded, from its own date; a session's recording begins at `createdAt`.
    public var recordedAt: Date?
    public var source: AudioSource
    public var sourcePath: String?
    public var hasRecording: Bool?
    public var recordingFilename: String?
    public var recordingDirectory: String?
    public var recordingPreviousPath: String?
    public var recordingDuration: Double?
    public var language: String
    public var targetLanguage: String?
    /// The optional replacement belongs to this target, not the published one.
    public var replacementLanguage: String?
    public var speechModel: String
    /// The model the translation is by: the speech model's own live translation, or the text model that was given
    /// the lines. Missing where it isn't known, as on older records, and without a translation.
    public var translationModel: String?
    /// Live translation can supply bilingual ranges without any finer timing.
    /// Older records identify the built-in service by its speech model.
    public var preservesTranslationRanges: Bool?
    public var status: RecordStatus = .inProgress
    public var segments: [TranscriptSegment] = []
    public var gaps: [TranscriptGap]?
    public var summary: String?
    public var summaryLanguage: String?
    public var summaryRequested: Bool?
    public var error: LocalizedText?
    public init(title: String, source: AudioSource, language: String, speechModel: String) {
        self.title = title; self.titleOrigin = .generated; self.source = source; self.language = language; self.speechModel = speechModel
    }
    public var duration: Double {
        if source == .file, let recordingDuration { return recordingDuration }
        return max(recordingDuration ?? 0, segments.last?.end ?? 0)
    }
    public var fullText: String { segments.map(\.text).joined(separator: "\n") }
    /// One commit boundary for autosave, copying and export. Keep explicitly marked recovery data
    /// separate from the confirmed translation, including when a revised source invalidates an old line.
    public var committedSnapshot: TranscriptRecord {
        guard segments.contains(where: { $0.translationIsProvisional == true }) else { return self }
        var copy = self
        for index in copy.segments.indices where copy.segments[index].translationIsProvisional == true {
            copy.segments[index].translation = nil
            copy.segments[index].translationSource = nil
            copy.segments[index].translationIsProvisional = nil
        }
        return copy
    }
    public func matches(_ query: String) -> Bool {
        if query.isEmpty || title.localizedStandardContains(query) || summary?.localizedStandardContains(query) == true { return true }
        return segments.contains { $0.matches(query) }
    }
}

public func timestamp(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.isFinite ? seconds : 0))
    return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
                        : String(format: "%02d:%02d", total / 60, total % 60)
}

public struct AudioChunk: Sendable {
    public var samples: [Float]
    public var start: Double
    public var containsSpeech: Bool
    public var duration: Double { Double(samples.count) / 16_000 }
    public init(samples: [Float], start: Double, containsSpeech: Bool = true) {
        self.samples = samples; self.start = start; self.containsSpeech = containsSpeech
    }
}
