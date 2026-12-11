import Foundation

/// File Transcriptions API models, checked against OpenAI's reference on 2026-10-25.
/// Realtime-only models require a different transport and are not file-model presets.
public enum OpenAITranscriptionModel: String, CaseIterable, Identifiable, Sendable {
    case transcribe = "gpt-transcribe"
    case transcribe4o = "gpt-4o-transcribe"
    case mini = "gpt-4o-mini-transcribe"
    case miniSnapshot = "gpt-4o-mini-transcribe-2025-12-15"
    case whisper = "whisper-1"
    case diarize = "gpt-4o-transcribe-diarize"

    public var id: String { rawValue }
    public var supportsVocabulary: Bool { self != .diarize }
    public var isDeprecated: Bool { self != .transcribe }
}

/// Gemini's dedicated speech models, checked against Google's documentation on 2026-12-11. The first of
/// each kind is the default. Google has announced no shutdown date for the 3.5 models, which stay selectable.
public enum GeminiSpeechModels {
    public static let file = ["gemini-transcribe-1", "gemini-3.5-transcribe"]
    public static let liveTranscription = ["gemini-transcribe-live-1", "gemini-3.5-transcribe-live"]
    public static let liveTranslation = ["gemini-4-live-translate", "gemini-3.5-live-translate-preview"]
    /// File models that settings from before there was a choice can name without anyone having chosen
    /// them: the defaults of those versions, and general models the dedicated transcription replaced.
    static let unchosenFile: Set<String> = ["gemini-3.5-transcribe", "gemini-2.5-flash", "gemini-2.5-pro"]

    /// A model as the pickers list it: the older generation is marked, the way OpenAI's older models are.
    public static func title(_ model: String) -> String {
        [file, liveTranscription, liveTranslation].contains { $0.dropFirst().contains(model) } ? model + " · " + L("legacy") : model
    }

    /// How long one connection may carry a session before a new one takes over: when the replacement is
    /// prepared, and when it is switched to at the latest. The service ends most Live API connections
    /// after 10 minutes, and those of Gemini 4 Live Translate after 60.
    static func renewal(of model: String) -> (after: Duration, by: Duration) {
        model == "gemini-4-live-translate" ? (.seconds(3300), .seconds(3330)) : (.seconds(540), .seconds(570))
    }
}

/// General text models from the providers' official catalogs, checked on 2026-10-25.
public enum TextModelPresets {
    public static let openAI = ["gpt-6.1-sol", "gpt-6-luna", "gpt-6-astra"]
    /// 3.5 Flash-Lite leads because it is the preset that completed real requests on 2026-10-25;
    /// 3.8 Flash, the newer recommendation, returned 503 or timed out that day and stays selectable.
    public static let gemini = ["gemini-3.5-flash-lite", "gemini-3.8-flash", "gemini-4-argon"]
    public static let anthropic = ["claude-sonnet-5-5", "claude-haiku-5-5", "claude-opus-5-5"]
}
