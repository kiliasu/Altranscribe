enum CloudProvider { openAI, gemini, anthropic }

enum SpeechProvider { whisper, nemotron, transcribe, cohere, openAI, gemini }

/// What a hosted speech model is used for: live text, live translation
/// beside the source text, or files.
enum CloudTask { live, translate, file }

/// A hosted speech model the app knows how to talk to.
class CloudSpeechModel {
  const CloudSpeechModel(
    this.id,
    this.label, {
    this.renewAfter = const Duration(minutes: 9),
  });

  /// The provider's own name for the model, as requests carry it.
  final String id;

  /// What tells the models of one task apart.
  final String label;

  /// The age at which a live connection is replaced, ahead of the longest
  /// the provider keeps one open.
  final Duration renewAfter;
}

extension SpeechProviderInfo on SpeechProvider {
  /// Recognition that leaves the device for a hosted service.
  bool get isCloud =>
      this == SpeechProvider.openAI || this == SpeechProvider.gemini;
  CloudProvider get cloud => this == SpeechProvider.openAI
      ? CloudProvider.openAI
      : CloudProvider.gemini;
  String get label => switch (this) {
    SpeechProvider.whisper => 'Whisper · Local',
    SpeechProvider.nemotron => 'Nemotron · Local',
    SpeechProvider.transcribe => 'Transcribe · Local',
    SpeechProvider.cohere => 'Cohere · Local',
    SpeechProvider.openAI => 'OpenAI',
    SpeechProvider.gemini => 'Google Gemini',
  };

  /// The hosted models offered for [task], the default first. Engines that
  /// run on this computer have none.
  List<CloudSpeechModel> models(CloudTask task) => switch ((this, task)) {
    (SpeechProvider.openAI, CloudTask.live) => const [
      CloudSpeechModel('gpt-live-transcribe', 'Live Transcribe'),
    ],
    (SpeechProvider.openAI, CloudTask.translate) => const [
      CloudSpeechModel('gpt-realtime-translate', 'Realtime Translate'),
    ],
    (SpeechProvider.openAI, CloudTask.file) => const [
      CloudSpeechModel('gpt-transcribe', 'Transcribe'),
    ],
    // Google closes these connections after 10 minutes.
    (SpeechProvider.gemini, CloudTask.live) => const [
      CloudSpeechModel('gemini-transcribe-live-1', 'Transcribe Live 1'),
      CloudSpeechModel('gemini-3.5-transcribe-live', '3.5 Transcribe Live'),
    ],
    (SpeechProvider.gemini, CloudTask.translate) => const [
      // Open for up to 60 minutes; the notice comes about 50 seconds before.
      CloudSpeechModel(
        'gemini-4-live-translate',
        '4 Live Translate',
        renewAfter: Duration(minutes: 58),
      ),
      CloudSpeechModel(
        'gemini-3.5-live-translate-preview',
        '3.5 Live Translate',
      ),
    ],
    (SpeechProvider.gemini, CloudTask.file) => const [
      CloudSpeechModel('gemini-transcribe-1', 'Transcribe 1'),
      CloudSpeechModel('gemini-3.5-transcribe', '3.5 Transcribe'),
    ],
    _ => const [],
  };

  /// Map only known speech model IDs. Free-form text model names are kept.
  static String displayName(String id) {
    for (final provider in SpeechProvider.values.where((p) => p.isCloud)) {
      for (final task in CloudTask.values) {
        for (final model in provider.models(task)) {
          if (model.id == id) return model.label;
        }
      }
    }
    return id;
  }

  /// The model named [id] for [task], or the default when there is no such
  /// choice: none was made, or the app no longer offers it.
  CloudSpeechModel modelFor(CloudTask task, [String? id]) {
    final offered = models(task);
    return offered.where((model) => model.id == id).firstOrNull ??
        offered.first;
  }
}

extension CloudProviderInfo on CloudProvider {
  String get label => switch (this) {
    CloudProvider.openAI => 'OpenAI',
    CloudProvider.gemini => 'Google Gemini',
    CloudProvider.anthropic => 'Anthropic',
  };
  Uri get base => Uri.parse(switch (this) {
    CloudProvider.openAI => 'https://api.openai.com',
    CloudProvider.gemini => 'https://generativelanguage.googleapis.com',
    CloudProvider.anthropic => 'https://api.anthropic.com',
  });
}

// The ASR model's published BCP-47 identifiers differ from UI language codes.
String geminiLanguage(String language) => switch (language) {
  'zh' => 'cmn-Hans-CN',
  'en' => 'en-US',
  'ja' => 'ja-JP',
  'ko' => 'ko-KR',
  _ => language,
};
