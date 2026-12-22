import 'package:altranscribe/data/services/files/text_cleanup.dart';
import 'package:altranscribe/data/services/files/media_paths.dart';
import 'package:altranscribe/data/services/transcription/chinese_script.dart';
import 'package:altranscribe/data/services/translation/translation_terms.dart';

class TranscriptLine {
  TranscriptLine({
    required this.source,
    required this.startMs,
    required this.endMs,
    required this.text,
    this.translation,
    this.translationStatus = 'none',
    this.translationError,
    this.revisedText,
    this.revisedTranslation,
    this.textEdits = const [],
    this.translationEdits = const [],
    this.transcriptionStatus = 'done',
    this.continuous = false,
    this.timingEstimated = false,
    this.originalSegments = const [],
  });
  final String source;
  final int startMs;
  final int endMs;

  /// Recognized text. A streaming engine may still append punctuation it
  /// settles late, so the line object (and its translation) stays the same.
  String text;
  String transcriptionStatus;
  final bool continuous;
  final bool timingEstimated;
  final List<TranscriptLine> originalSegments;
  String? translation;
  String translationStatus;
  String? translationError;
  String? revisedText;
  String? revisedTranslation;
  List<CleanupEdit> textEdits;
  List<CleanupEdit> translationEdits;
  String get displayText => revisedText ?? text;
  String? get displayTranslation => revisedTranslation ?? translation;

  static final _han = RegExp(r'[\u3400-\u9fff]');
  static final _kana = RegExp(r'[\u3040-\u30ff]');
  static final _unspoken = RegExp(r'[^\p{L}\p{M}\p{N}]+', unicode: true);

  /// The one text to read where the translation only says the words again, as
  /// it does with speech in the target language already: the translation, or
  /// the words while the rest of it is on its way. Punctuation, case and the
  /// script Chinese is written in make no difference.
  String? get once {
    final translated = displayTranslation;
    if (translated == null || translated.trim().isEmpty) return null;
    if (translated == displayText) return translated;
    List<String> words(String text) => [
      for (final word in text.toLowerCase().split(_unspoken))
        if (word.isNotEmpty) word,
    ];
    final said = words(displayText), again = words(translated);
    var a = said.join(), b = again.join();
    if (a.isEmpty || b.isEmpty) return null;
    if (a.startsWith(_han) && b.startsWith(_han)) {
      a = normalizeChineseScript(a, 'zh');
      b = normalizeChineseScript(b, 'zh');
    }
    if (a == b) return translated;
    // What both languages share, such as a name or the characters a Japanese
    // word is written with, is no repetition.
    if (!a.startsWith(b)) return null;
    final repeats = b.contains(_han)
        ? a.contains(_kana) == b.contains(_kana)
        : again.length > 1 &&
              Iterable<int>.generate(again.length)
                  .every((i) => said[i] == again[i]);
    return repeats ? displayText : null;
  }

  /// Missing text can be filled. A provisional pairing or an existing
  /// translation (including a corrected one) must never be replaced.
  bool get needsTranslation =>
      displayText.trim().isNotEmpty &&
      translation?.trim().isNotEmpty != true &&
      revisedTranslation?.trim().isNotEmpty != true &&
      translationStatus != 'pending' &&
      translationStatus != 'unaligned';
  Map<String, Object?> toJson() => {
    'source': source,
    'startMs': startMs,
    'endMs': endMs,
    'text': text,
    'transcriptionStatus': transcriptionStatus,
    'continuous': continuous,
    'timingEstimated': timingEstimated,
    'translation': translation,
    'translationStatus': translationStatus,
    'translationError': translationError,
    'revisedText': revisedText,
    'revisedTranslation': revisedTranslation,
    'textEdits': textEdits.map((edit) => edit.toJson()).toList(),
    'translationEdits': translationEdits.map((edit) => edit.toJson()).toList(),
    if (originalSegments.isNotEmpty)
      'originalSegments': originalSegments
          .map((line) => line.toJson())
          .toList(),
  };
  factory TranscriptLine.fromJson(Map<String, dynamic> value) => TranscriptLine(
    source: value['source'] as String,
    startMs: value['startMs'] as int,
    endMs: value['endMs'] as int,
    text: value['text'] as String,
    transcriptionStatus: value['transcriptionStatus'] == 'partial'
        ? 'interrupted'
        : value['transcriptionStatus'] as String? ?? 'done',
    continuous: value['continuous'] as bool? ?? false,
    timingEstimated: value['timingEstimated'] as bool? ?? false,
    translation: value['translation'] as String?,
    translationStatus: value['translationStatus'] == 'pending'
        ? 'interrupted'
        : value['translationStatus'] as String? ?? 'none',
    translationError: value['translationError'] as String?,
    originalSegments: (value['originalSegments'] as List? ?? [])
        .map(
          (item) =>
              TranscriptLine.fromJson(Map<String, dynamic>.from(item as Map)),
        )
        .toList(),
    revisedText: value['revisedText'] as String?,
    revisedTranslation: value['revisedTranslation'] as String?,
    textEdits: (value['textEdits'] as List? ?? [])
        .map(
          (item) =>
              CleanupEdit.fromJson(Map<String, dynamic>.from(item as Map)),
        )
        .toList(),
    translationEdits: (value['translationEdits'] as List? ?? [])
        .map(
          (item) =>
              CleanupEdit.fromJson(Map<String, dynamic>.from(item as Map)),
        )
        .toList(),
  );
}

/// End time is absent for device events and records saved before range tracking.
typedef CaptureGap = ({String source, String issue, int atMs, int? endMs});

class TranscriptRecord {
  TranscriptRecord({
    required this.id,
    required this.createdAt,
    required this.language,
    required this.sources,
    required this.lines,
    this.status = 'recording',
    this.hasUnansweredAudio = false,
    List<CaptureGap>? captureGaps,
    this.error,
    this.targetLanguage,
    this.translationModel,
    this.title,
    this.summary,
    this.summaryStatus = 'none',
    this.summaryError,
    this.summaryLanguage,
    this.llmProvider,
    this.llmModel,
    this.summaryProvider,
    this.summaryModel,
    this.inputFile,
    this.cleanupOptions,
    this.cleanupStatus = 'none',
    this.cleanupError,
    this.speechProvider,
    this.speechModel,
    this.directTranslation = false,
    this.translationRules = defaultTranslationRules,
    this.translationTerms = const [],
    this.translationTermsError,
  }) : captureGaps = captureGaps ?? [];
  final String id;
  final DateTime createdAt;
  final String language;
  final String? speechProvider, speechModel;
  final bool directTranslation;
  final String? targetLanguage;
  final String? translationModel;
  final String translationRules;
  List<TranslationTerm> translationTerms;

  /// Automatic name preparation is independent of user-selected refinement.
  String? translationTermsError;
  String? summaryLanguage;
  String? summaryProvider;
  String? summaryModel;
  final String? llmProvider;
  final String? llmModel;
  final String? inputFile;
  final Map<String, dynamic>? cleanupOptions;
  String cleanupStatus;
  String? cleanupError;
  String get dateTimeLabel => createdAt.toLocal().toString().split('.').first;
  String? title;
  String? summary;
  String summaryStatus;
  String? summaryError;
  String get displayTitle => title?.trim().isNotEmpty == true
      ? title!
      : inputFile == null
      ? dateTimeLabel
      : mediaFileName(inputFile!);
  final List<String> sources;
  final List<TranscriptLine> lines;
  String status;
  String? error;

  // Saving, receiving text and assigning it to individual phrases are
  // independent. Older records named a single warning in their status.
  final List<CaptureGap> captureGaps;
  bool hasUnansweredAudio;
  bool get needsTranslationReview =>
      status == 'reviewTranslation' ||
      (directTranslation &&
          lines.any(
            (l) => l.translationStatus == 'unaligned' && l.once == null,
          ));
  bool get needsSummary => summary?.trim().isNotEmpty != true;

  /// Export uses display text, including for records from older versions.
  bool get hasMissingTranslations =>
      targetLanguage != null &&
      lines.any(
        (line) =>
            line.displayText.trim().isNotEmpty &&
            (line.displayTranslation?.trim().isEmpty ?? true),
      );

  bool get canFillTranslations =>
      targetLanguage != null && lines.any((line) => line.needsTranslation);

  bool get hasIncompleteText =>
      summaryStatus == 'failed' ||
      cleanupStatus == 'failed' ||
      translationTermsError != null ||
      hasMissingTranslations;

  /// Interrupted and failed recordings can still contain useful text.
  /// A recording that is still changing would export a partial snapshot.
  bool get canExport =>
      lines.isNotEmpty && status != 'recording' && status != 'finishing';

  // Live and imported lines stay chronological. Equal timestamps keep their
  // arrival order, including independent sources and estimated sentence times.
  void insertLine(TranscriptLine line) {
    if (lines.isEmpty || lines.last.startMs <= line.startMs) {
      lines.add(line);
      return;
    }
    lines.insert(_lineOffset(line.startMs, after: true), line);
  }

  int _lineOffset(int startMs, {bool after = false}) {
    var low = 0, high = lines.length;
    while (low < high) {
      final middle = low + ((high - low) >> 1);
      final time = lines[middle].startMs;
      if (time < startMs || (after && time == startMs)) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  int indexOfLine(TranscriptLine line) {
    if (lines.isNotEmpty && identical(lines.last, line)) {
      return lines.length - 1;
    }
    for (
      var i = _lineOffset(line.startMs);
      i < lines.length && lines[i].startMs == line.startMs;
      i++
    ) {
      if (identical(lines[i], line)) return i;
    }
    return -1;
  }

  void removeLine(TranscriptLine line) {
    final index = indexOfLine(line);
    if (index >= 0) lines.removeAt(index);
  }

  // Edit a saved snapshot without changing the visible record before disk succeeds.
  TranscriptRecord copy({List<TranscriptLine>? editedLines}) =>
      TranscriptRecord(
        id: id,
        createdAt: createdAt,
        language: language,
        speechProvider: speechProvider,
        speechModel: speechModel,
        directTranslation: directTranslation,
        sources: sources,
        lines: editedLines ?? lines,
        status: status,
        captureGaps: [...captureGaps],
        hasUnansweredAudio: hasUnansweredAudio,
        error: error,
        targetLanguage: targetLanguage,
        translationModel: translationModel,
        translationRules: translationRules,
        translationTerms: [...translationTerms],
        translationTermsError: translationTermsError,
        title: title,
        summary: summary,
        summaryStatus: summaryStatus,
        summaryError: summaryError,
        summaryLanguage: summaryLanguage,
        llmProvider: llmProvider,
        llmModel: llmModel,
        summaryProvider: summaryProvider,
        summaryModel: summaryModel,
        inputFile: inputFile,
        cleanupOptions: cleanupOptions,
        cleanupStatus: cleanupStatus,
        cleanupError: cleanupError,
      );
  Map<String, Object?> toJson() => {
    'version': 6,
    'id': id,
    'createdAt': createdAt.toIso8601String(),
    'language': language,
    'speechProvider': speechProvider,
    'speechModel': speechModel,
    'directTranslation': directTranslation,
    'targetLanguage': targetLanguage,
    'translationModel': translationModel,
    'translationRules': translationRules,
    'translationTerms': translationTerms.map((term) => term.toJson()).toList(),
    if (translationTermsError != null)
      'translationTermsError': translationTermsError,
    'title': title,
    'summary': summary,
    'summaryStatus': summaryStatus,
    'summaryError': summaryError,
    'summaryLanguage': summaryLanguage,
    'summaryProvider': summaryProvider,
    'summaryModel': summaryModel,
    'llmProvider': llmProvider,
    'llmModel': llmModel,
    'inputFile': inputFile,
    'cleanupOptions': cleanupOptions,
    'cleanupStatus': cleanupStatus,
    'cleanupError': cleanupError,
    'sources': sources,
    'status': status,
    if (captureGaps.isNotEmpty)
      'captureGaps': [
        for (final gap in captureGaps)
          {
            'source': gap.source,
            'issue': gap.issue,
            'atMs': gap.atMs,
            if (gap.endMs != null) 'endMs': gap.endMs,
          },
      ],
    if (hasUnansweredAudio) 'hasUnansweredAudio': true,
    'error': error,
    'lines': lines.map((line) => line.toJson()).toList(),
  };
  factory TranscriptRecord.fromJson(Map<String, dynamic> value) =>
      TranscriptRecord(
        id: value['id'] as String,
        createdAt: DateTime.parse(value['createdAt'] as String),
        language: value['language'] as String,
        speechProvider: value['speechProvider'] as String?,
        speechModel: value['speechModel'] as String?,
        directTranslation: value['directTranslation'] as bool? ?? false,
        targetLanguage: value['targetLanguage'] as String?,
        translationModel: value['translationModel'] as String?,
        translationRules: normalizeTranslationRules(
          value['translationRules'] as String?,
        ),
        translationTermsError: value['translationTermsError'] as String?,
        translationTerms: (value['translationTerms'] as List? ?? [])
            .map((term) => TranslationTerm.fromJson(term as Map))
            .toList(),
        title: value['title'] as String?,
        summary: value['summary'] as String?,
        summaryStatus: value['summaryStatus'] == 'pending'
            ? 'interrupted'
            : value['summaryStatus'] as String? ?? 'none',
        summaryError: value['summaryError'] as String?,
        summaryLanguage: value['summaryLanguage'] as String?,
        summaryProvider: value['summaryProvider'] as String?,
        summaryModel: value['summaryModel'] as String?,
        llmProvider: value['llmProvider'] as String?,
        llmModel: value['llmModel'] as String?,
        inputFile: value['inputFile'] as String?,
        cleanupOptions: value['cleanupOptions'] == null
            ? null
            : Map<String, dynamic>.from(value['cleanupOptions'] as Map),
        cleanupStatus: value['cleanupStatus'] == 'pending'
            ? 'interrupted'
            : value['cleanupStatus'] as String? ?? 'none',
        cleanupError: value['cleanupError'] as String?,
        sources: List<String>.from(value['sources'] as List),
        lines: (value['lines'] as List)
            .map(
              (line) => TranscriptLine.fromJson(
                Map<String, dynamic>.from(line as Map),
              ),
            )
            .toList(),
        status: value['status'] == 'recording' || value['status'] == 'finishing'
            ? 'interrupted'
            : value['status'] as String,
        captureGaps: [
          for (final gap in value['captureGaps'] as List? ?? const [])
            if (gap case {
              'source': String source,
              'issue': String issue,
              'atMs': int atMs,
            })
              (
                source: source,
                issue: issue,
                atMs: atMs,
                endMs: gap['endMs'] is int ? gap['endMs'] as int : null,
              ),
        ],
        hasUnansweredAudio: value['hasUnansweredAudio'] == true,
        error: value['error'] as String?,
      );
}
