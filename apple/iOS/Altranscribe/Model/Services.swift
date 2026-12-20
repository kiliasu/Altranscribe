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

/// A text model as the Text Model menu offers it: one of a service's, a server of one's own, or Apple Intelligence.
enum TextChoice: Hashable {
    case model(KeyService, String)
    case custom
    case apple
}
