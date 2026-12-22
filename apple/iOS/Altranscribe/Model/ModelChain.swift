import Foundation
import AltranscribeCore

/// Who does a session's work, in the order they do it: the speech model, the LLM when the lines go through it to be
/// translated, and the language they come out in. "Gemini → 中文" is a speech model that translates as it listens,
/// "Gemini → Claude → 中文" one that writes down what it hears for an LLM to translate. The capsule beside Record shows
/// the next session's, the session's page the running one's.
struct ModelChain: Equatable, Sendable {
    /// The speech model, by the service that runs it.
    let speech: String
    /// The LLM, by the name it goes by; nil when the speech model translates, or nothing is translated.
    let llm: String?
    /// The language translated into.
    let target: String?
    /// The models at work by their makers' names: the speech model's, then the LLM's. Apple's own go by the name the
    /// chain has.
    let models: [String]

    init(_ settings: AppSettings) {
        speech = speechServiceName(settings.speechProvider)
        target = settings.translate ? AppModel.languageName(settings.targetLanguage) : nil
        llm = settings.translate && !settings.usesDirectSpeechTranslation ? LLMChoice(settings).everydayName : nil
        models = [settings.liveModel(of: settings.speechProvider).map(modelName) ?? speech]
            + (llm.map { [settings.llmModel ?? $0] } ?? [])
    }

    /// The LLM as the chain shows it. Of the same service as the speech model it would only say that name again, which
    /// reads as a slip: there it goes by what it is.
    private var translator: String? { llm == speech ? T("LLM") : llm }

    /// A part as it is drawn: a model at work, the language its words come out in, or the one listened for.
    enum Part: Hashable {
        case model(String), language(String), heard(String)
        var name: String {
            switch self {
            case .model(let name), .language(let name), .heard(let name): name
            }
        }
    }

    /// The whole chain, then what is left of it short of room. The language goes; the LLM's name never does, as it is
    /// what tells the two ways of translating apart. `heard` is the language listened for, when one is chosen by hand,
    /// which stands beside the speech model while nothing is translated.
    func forms(heard: String? = nil) -> [[Part]] {
        let work = [speech, translator].compactMap { $0 }.map(Part.model)
        guard let last = target.map(Part.language) ?? heard.map(Part.heard) else { return [work] }
        return [work + [last], work]
    }

    /// The same in words, as a page's title has it.
    var titles: [String] { forms().map { $0.map(\.name).joined(separator: " → ") } }

    /// Whether the models' own names say more than the chain does.
    var namesModels: Bool { models != [speech, llm].compactMap { $0 } }

    /// The chain as VoiceOver says it, which would read the arrows out.
    var spoken: String {
        guard let target else { return T("%@ transcribes", speech) }
        guard let llm else { return T("%@ transcribes and translates into %@", speech, target) }
        return T("%@ transcribes, %@ translates into %@", speech, llm == speech ? llm + " " + T("LLM") : llm, target)
    }
}

extension TranscriptRecord {
    /// A translation came from a model and is about to take its place. The first says whose the transcript's translation
    /// is; a line completed later by another model leaves that as it is. A session translated `asHeard` is its own
    /// model's all the same when the LLM had filled in a stretch before it, heard without a connection.
    mutating func translated(by model: String, asHeard: Bool = false) {
        if asHeard || !segments.contains(where: \.hasTranslation) { translationModel = model }
    }
}
