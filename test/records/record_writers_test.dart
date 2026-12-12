import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:altranscribe/data/repositories/record_store.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/files/text_cleanup.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';
import '../transcription/transcribe_test.dart' show TwoFiles;

class _HoldThird extends FakeEngine {
  final holding = Completer<void>();
  final release = Completer<void>();
  int files = 0;

  @override
  Future<String> transcribe(Uint8List wave, String language) async {
    if (++files == 3) {
      holding.complete();
      await release.future;
    }
    return 'Sentence $files.';
  }
}

void main() {
  for (final (staged, cancel) in [
    (true, false),
    (true, true),
    (false, false),
  ]) {
    test(
      'queued text owns the record until its last write: staged=$staged cancel=$cancel',
      () async {
        final root = await Directory('build/test-data').create(recursive: true);
        final directory = await root.createTemp('writers-');
        addTearDown(() => directory.delete(recursive: true));
        final engine = _HoldThird();
        final store = RecordStore(directory);
        final live =
            RealtimeController(
                audio: FakeAudio(),
                engine: engine,
                transcribe: engine,
                store: store,
                translator: FakeTranslator(),
                fileDecoder: TwoFiles(),
              )
              ..initialized = true
              ..generateSummary = false
              ..speechProvider = staged
                  ? SpeechProvider.transcribe
                  : SpeechProvider.whisper;
        addTearDown(live.dispose);
        final run = live.startFiles(
          paths: ['a.wav', 'b.wav', 'c.wav'],
          language: 'en',
          summaryLanguage: 'en',
          options: const CleanupOptions(),
        );
        await engine.holding.future.timeout(const Duration(seconds: 5));
        final a = live.records.singleWhere((r) => r.inputFile == 'a.wav');
        final b = live.records.singleWhere((r) => r.inputFile == 'b.wav');
        expect(a.status, staged ? 'finishing' : 'completed');
        expect(live.canEditRecord(a), !staged);
        expect(live.canExportRecord(b), !staged);
        if (staged) {
          await expectLater(live.deleteRecord(a.id), throwsStateError);
          await expectLater(
            live.renameRecord(b.id, 'Edited'),
            throwsStateError,
          );
          await expectLater(
            live.generateRecordSummary(b.id, 'en'),
            throwsStateError,
          );
        } else {
          await live.deleteRecord(a.id);
          await live.renameRecord(b.id, 'Edited');
        }
        final stopping = cancel ? live.stop() : null;
        engine.release.complete();
        await run;
        await stopping;
        final saved = await store.loadRecords();
        expect(saved.any((r) => r.id == a.id), staged);
        final second = saved.singleWhere((r) => r.id == b.id);
        expect(second.displayTitle, staged ? 'b.wav' : 'Edited');
        expect(second.status, cancel ? 'interrupted' : 'completed');
        expect(live.canEditRecord(second), isTrue);
        expect(live.canExportRecord(second), isTrue);
        await live.deleteRecord(b.id);
        expect((await store.loadRecords()).any((r) => r.id == b.id), isFalse);
      },
    );
  }
}
