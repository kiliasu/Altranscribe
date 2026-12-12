import 'dart:async';
import 'dart:convert';

import 'package:altranscribe/app/app.dart';
import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/files/text_cleanup.dart';
import 'package:altranscribe/data/services/files/file_transcriber.dart';
import 'package:altranscribe/data/services/files/transcript_export.dart';
import 'package:altranscribe/data/services/translation/translation_terms.dart';
import 'package:altranscribe/features/records/record_export.dart';
import 'package:altranscribe/features/records/record_labels.dart';
import 'package:altranscribe/features/records/batch_export.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';
import '../transcription/transcribe_test.dart' show TwoFiles;
import 'file_transcription_test.dart' show FileDecoderFake, FileTranslatorFake;
import 'file_translation_flow_test.dart' show QueuedTranslator;

class _FailNames extends FileTranslatorFake {
  @override
  Future<TextPreparation> prepareText(
    List<String> texts,
    String source,
    String? target, {
    List<TranslationTerm> terms = const [],
    bool mergeSentences = false,
    String rules = defaultTranslationRules,
  }) async => throw StateError('llmHttpError: 503');
}

RealtimeController _session(
  FakeTranslator translator, {
  bool staged = false,
  bool twoLines = false,
}) {
  final engine = FakeEngine();
  final live =
      RealtimeController(
          audio: FakeAudio(),
          engine: engine,
          transcribe: engine,
          store: MemoryStore(),
          translator: translator,
          fileDecoder: twoLines ? FileDecoderFake() : TwoFiles(),
          catalog: FakeModelCatalog(),
        )
        ..initialized = true
        ..generateSummary = false
        ..translationModel = 'test-model'
        ..model = r'C:\models\ggml-large-v3-turbo.bin'
        ..speechProvider = staged
            ? SpeechProvider.transcribe
            : SpeechProvider.whisper;
  live.interface.addAll({'english': true, 'fileMode': true, 'translate': true});
  addTearDown(live.dispose);
  return live;
}

Future<void> _run(
  RealtimeController live, {
  List<String> paths = const ['one.wav'],
  CleanupOptions options = const CleanupOptions(),
}) => live.startFiles(
  paths: paths,
  language: 'en',
  targetLanguage: 'zh',
  summaryLanguage: 'en',
  options: options,
);

Future<void> _advance(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 80));
  }
}

void main() {
  testWidgets(
    'cleanup risk and processing failure are both shown above retry',
    (tester) async {
      useWindow(tester, const Size(386, 553));
      final live = _session(FakeTranslator());
      live.fileResult = FileBatchResult(1)
        ..failedFiles = 1
        ..cloudCleanupWarning = 'cloudFileCleanupFailed';
      await tester.pumpWidget(AltranscribeApp(realtime: live));
      await tester.pumpAndSettle();
      expect(find.textContaining('Could not confirm deletion'), findsOneWidget);
      expect(find.textContaining('One file failed'), findsOneWidget);
      expect(find.byKey(const Key('session-saved')), findsNothing);
      await _run(live);
      await _advance(tester);
      expect(find.textContaining('Could not confirm deletion'), findsNothing);
      expect(find.byKey(const Key('session-saved')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
  test(
    'a fast speech pass keeps one record per input even on the same clock tick',
    () async {
      final live = _session(FakeTranslator(), staged: true);
      final paths = List.generate(40, (i) => 'input-$i.wav');
      await _run(live, paths: paths);
      expect(live.fileResult!.successful, isTrue);
      expect(live.records.map((r) => r.inputFile), unorderedEquals(paths));
      expect(live.records.map((r) => r.id).toSet(), hasLength(paths.length));
    },
  );
  testWidgets(
    'progress counts successes separately, then keeps the source and partial translation',
    (tester) async {
      useWindow(tester, const Size(1186, 813));
      final translator = QueuedTranslator();
      final live = _session(translator, twoLines: true);
      await tester.pumpWidget(AltranscribeApp(realtime: live));
      await tester.pumpAndSettle();
      final run = _run(live);
      await _advance(tester);
      translator.next.completeError(StateError('busy'));
      await _advance(tester);
      expect(
        find.text('1/2 processed · 0 translated · 1 failed'),
        findsOneWidget,
      );
      expect(find.text('1 of 2 lines translated'), findsNothing);
      expect(live.fileTask!.processedTranslations, 1);
      expect(live.fileTask!.translatedLines, 0);
      translator.next.complete('成功译文');
      await run;
      await _advance(tester);
      expect(live.fileResult!.successful, isFalse);
      expect(find.byKey(const Key('session-saved')), findsNothing);
      expect(
        find.textContaining('Translation failed for one line'),
        findsOneWidget,
      );
      final saved = live.records.single;
      expect(saved.hasMissingTranslations, isTrue);
      expect(recordLine(saved, true), contains('Text processing incomplete'));
      final vtt = utf8.decode(
        await exportBytes(saved, ExportFormat.vtt, ExportMedia.none, true),
      );
      expect(vtt, contains(saved.lines.first.text));
      expect(vtt, contains('成功译文'));
      expect(vtt, isNot(contains('busy')));
      await tester.pumpWidget(const SizedBox());
    },
  );

  for (final staged in [false, true]) {
    testWidgets(
      'the last successful file cannot mask an earlier failure, staged=$staged',
      (tester) async {
        useWindow(tester, const Size(1186, 813));
        final translator = QueuedTranslator();
        final live = _session(translator, staged: staged);
        await tester.pumpWidget(AltranscribeApp(realtime: live));
        await tester.pumpAndSettle();
        final success = _run(live);
        await _advance(tester);
        translator.next.complete('第一份');
        await success;
        await _advance(tester);
        expect(find.textContaining('File done'), findsOneWidget);
        final mixed = _run(live, paths: ['bad-translation.wav', 'good.wav']);
        await _advance(tester);
        translator.next.completeError(StateError('busy'));
        await _advance(tester);
        translator.next.complete('最后一份');
        await mixed;
        await _advance(tester);
        expect(live.record!.lines.single.translation, '最后一份');
        expect(live.fileResult!.completed, 2);
        expect(live.fileResult!.failedTranslations, 1);
        expect(live.fileResult!.successful, isFalse);
        expect(find.textContaining('2 files done'), findsNothing);
        expect(find.byKey(const Key('session-saved')), findsNothing);
        expect(
          find.textContaining('Translation failed for one line'),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  test(
    'term preparation is not refinement and survives a saved-record edit',
    () async {
      final translator = _FailNames()
        ..failure = 'translationFailed'
        ..summaryFailure = 'summaryFailed';
      final live = _session(translator)..generateSummary = true;
      await _run(live);
      final record = live.records.single;
      expect(record.status, 'completed');
      expect(record.cleanupStatus, 'none');
      expect(record.cleanupError, isNull);
      expect(record.copy().translationTermsError, contains('503'));
      expect(live.fileResult!.termsFailed, isTrue);
      expect(live.fileResult!.refinementFailed, isFalse);
      expect(live.fileResult!.failedTranslations, 1);
      expect(live.fileResult!.summaryFailed, isTrue);
      expect(live.fileResult!.successful, isFalse);
      translator
        ..cleanupFailure = true
        ..summaryFailure = null
        ..failure = null;
      await _run(live, options: const CleanupOptions(names: true));
      expect(live.fileResult!.failedTranslations, 0);
      expect(live.fileResult!.summaryFailed, isFalse);
      expect(live.fileResult!.termsFailed, isTrue);
      expect(live.fileResult!.refinementFailed, isTrue);
      expect(live.record!.cleanupError, contains('incompleteCleanup'));
      expect(live.record!.translationTermsError, contains('503'));
    },
  );

  test('unreadable audio does not cancel the next file or disappear from the outcome', () async {
    final live = _session(FakeTranslator(), twoLines: true);
    await _run(live, paths: ['bad.mp3', 'good.wav']);
    expect(live.fileResult!.failedFiles, 1);
    expect(live.fileResult!.completed, 1);
    expect(live.fileResult!.successful, isFalse);
    expect(live.record!.status, 'completed');
  });

  testWidgets(
    'single and batch export warn before writing untranslated lines from old records',
    (tester) async {
      useWindow(tester, const Size(1100, 850));
      final old = TranscriptRecord.fromJson({
        'id': 'session-1',
        'createdAt': '2026-01-01',
        'language': 'en',
        'sources': ['file'],
        'status': 'completed',
        'targetLanguage': 'zh',
        'lines': [
          {
            'text': 'Words',
            'source': 'file',
            'startMs': 0,
            'endMs': 1000,
            'translationStatus': 'failed',
          },
        ],
      });
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Open'))),
      );
      final context = tester.element(find.text('Open'));
      final notice = find.text(strings['exportMissingTranslations']![1]);
      for (final batch in [true, false]) {
        if (batch) {
          unawaited(showBatchExportDialog(context, [old], true));
        } else {
          unawaited(showExportDialog(context, old, true));
        }
        await tester.pumpAndSettle();
        expect(notice, findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
      }
      old.lines.single
        ..translation = '文字'
        ..translationStatus = 'done';
      unawaited(showExportDialog(context, old, true));
      await tester.pumpAndSettle();
      expect(notice, findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    },
  );
}
