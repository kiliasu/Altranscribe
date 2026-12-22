import Foundation
import AltranscribeCore

/// The online services the app reaches with the person's own key, each kept in the Keychain under its address. A
/// service that both hears and writes — OpenAI, Gemini — uses one key for both.
enum KeyService: String, CaseIterable, Identifiable, Sendable {
    case openAI, anthropic, gemini

    var id: String { rawValue }

    var title: String {
        switch self {
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic"
        case .gemini: "Gemini"
        }
    }

    var endpoint: String {
        switch self {
        case .openAI: TextService.openAIAddress
        case .anthropic: "https://api.anthropic.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta"
        }
    }

    /// The speech engine the service is, if it hears speech.
    var speechProvider: SpeechProvider? {
        switch self {
        case .openAI: .compatible
        case .anthropic: nil
        case .gemini: .gemini
        }
    }

    /// The text service it is, as the settings choose it.
    var textService: TextService {
        switch self {
        case .openAI: .openAI
        case .anthropic: .anthropic
        case .gemini: .gemini
        }
    }

    var textModels: [String] {
        switch self {
        case .openAI: TextModelPresets.openAI
        case .anthropic: TextModelPresets.anthropic
        case .gemini: TextModelPresets.gemini
        }
    }

    /// The service a speech engine is reached through; nil for Apple Speech, on the device.
    static func of(speech provider: SpeechProvider) -> KeyService? {
        switch provider {
        case .gemini: .gemini
        case .compatible: .openAI
        default: nil
        }
    }

    /// The service a text model is reached through; nil for Apple Intelligence and for a server of one's own.
    static func of(text settings: AppSettings) -> KeyService? {
        switch settings.textService {
        case .openAI: .openAI
        case .anthropic: .anthropic
        case .gemini: .gemini
        default: nil
        }
    }

    /// The text service to use until one is chosen: one whose key is saved — the speech engine's first — and
    /// otherwise the speech engine's, or Gemini. Never Apple Intelligence. Nil keeps what is set.
    static func defaultText(saved: Set<KeyService>, speech: SpeechProvider, current: KeyService?) -> KeyService? {
        if let current, saved.contains(current) { return nil }
        let preferred = [of(speech: speech)].compactMap { $0 } + allCases
        if let keyed = preferred.first(where: saved.contains) { return keyed == current ? nil : keyed }
        return current == nil ? of(speech: speech) ?? .gemini : nil
    }
}

/// The LLM as Settings offers it: a service's, a server of one's own, or Apple Intelligence.
enum LLMChoice: Hashable {
    case service(KeyService)
    case custom
    case apple

    init(_ settings: AppSettings) {
        switch settings.textService {
        case .appleIntelligence: self = .apple
        case .custom, .ollama: self = .custom
        default: self = KeyService.of(text: settings).map(LLMChoice.service) ?? .custom
        }
    }

    var name: String {
        switch self {
        case .service(let service): service.title
        case .custom: L("Custom Server")
        case .apple: L("Apple Intelligence")
        }
    }

    /// The LLM as people speak of it: Anthropic's goes by Claude.
    var everydayName: String { self == .service(.anthropic) ? "Claude" : name }
}

extension AppSettings {
    /// The model a speech model's service would run a session with, as things are set; nil for Apple Speech, which has
    /// only the one.
    func liveModel(of engine: SpeechProvider) -> String? {
        var asked = self
        asked.speechProvider = engine
        return asked.usesCloudLive ? asked.liveSpeechModel : nil
    }

    /// The LLM's model by its own name; nil while a server of one's own has none.
    var llmModel: String? { effectiveTextModel.isEmpty ? nil : textModelName(effectiveTextModel) }
}

extension KeyService {
    /// Of the models the service lists, the ones that write text, as the service names them: its families of chat
    /// models, without those that hear, speak, draw or embed, and without the dated snapshots of a model it also lists
    /// by name. The app's own come first elsewhere and are left out.
    func writingModels(among listed: [String]) -> [String] {
        let elsewhere = ["audio", "realtime", "transcribe", "tts", "speech", "image", "embedding", "moderation", "search",
                         "translate", "-live", "diarize", "computer-use", "instruct", "codex", "aqa", "robotics", "veo", "imagen"]
        return listed.filter { name in
            let id = name.lowercased()
            let family = switch self {
            case .openAI: id.hasPrefix("gpt-") || id.hasPrefix("chatgpt-") || (id.first == "o" && id.dropFirst().first?.isNumber == true)
            case .anthropic: id.hasPrefix("claude-")
            case .gemini: id.hasPrefix("gemini-")
            }
            guard family, !textModels.contains(name), !elsewhere.contains(where: id.contains) else { return false }
            // OpenAI pins a model by date (-2024-08-06, -0613), Gemini by number (-001); Anthropic names every model
            // with its date, so its are kept.
            switch self {
            case .openAI: return id.range(of: #"-\d{4}(-\d{2}-\d{2})?$"#, options: .regularExpression) == nil
            case .gemini: return id.range(of: #"-\d{3,4}$"#, options: .regularExpression) == nil
            case .anthropic: return true
            }
        }
    }
}

/// How far a transcript's translation into another language has come.
struct LineProgress: Equatable, Sendable {
    var done: Int
    var total: Int
    /// Held at a line until the connection is back.
    var waitsForNetwork = false
}
