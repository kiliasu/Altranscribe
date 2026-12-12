import 'dart:convert';
import 'dart:io';

import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/data/repositories/record_store.dart';
import 'package:altranscribe/data/services/files/text_cleanup.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../files/file_transcription_test.dart' show FileDecoderFake;
import '../support/fakes.dart';

void main() {
  late Directory directory;
  late RecordStore store;
  setUp(() async {
    final root = await Directory('build/test-data').create(recursive: true);
    directory = await root.createTemp('record-store-');
    store = RecordStore(directory);
  });
  tearDown(() => directory.delete(recursive: true));

  TranscriptRecord record(String id, int count) => TranscriptRecord(
    id: id,
    createdAt: DateTime(2026),
    language: 'en',
    sources: ['microphone'],
    lines: List.generate(
      count,
      (i) => TranscriptLine(
        source: 'microphone',
        startMs: i * 2000,
        endMs: i * 2000 + 1000,
        text: 'Sentence $i.',
      ),
    ),
  );

  test(
    'queued long snapshots retain call-time values and write in order',
    () async {
      final item = record('session-1', 20000);
      final first = store.save(item);
      item.lines.first.text = 'Changed after the first save.';
      final copy = record('session-2', 1)..lines.first.text = 'Original.';
      final second = store.save(copy);
      copy.lines.first.text = 'Changed after the second save.';
      await Future.wait([first, second]);
      final saved = await store.loadRecords();
      expect(
        saved.firstWhere((record) => record.id == item.id).lines.first.text,
        'Sentence 0.',
      );
      expect(
        saved.firstWhere((record) => record.id == copy.id).lines.first.text,
        'Original.',
      );
      final older = store.save(item);
      item.lines.last.translation = '最后一句';
      item.lines.last.translationStatus = 'done';
      item.status = 'completed';
      final newer = store.save(item);
      await Future.wait([older, newer]);
      final latest = (await store.loadRecords()).firstWhere(
        (r) => r.id == item.id,
      );
      expect(latest.lines, hasLength(20000));
      expect(latest.lines.last.translation, '最后一句');
      expect(latest.status, 'completed');
    },
  );

  test(
    'delete waits for pending encoding and cannot resurrect a record',
    () async {
      final item = record('session-1', 20000);
      await Future.wait([store.save(item), store.delete(item.id)]);
      expect(await store.loadRecords(), isEmpty);
      expect(await directory.list().toList(), isEmpty);
    },
  );

  test(
    'a broken record does not hide the library or abort a file queue',
    () async {
      final bad = File('${directory.path}/session-2.json');
      final wrongShape = File('${directory.path}/session-3.json');
      await store.save(record('session-1', 1)..status = 'completed');
      await bad.writeAsString('{"id":');
      await wrongShape.writeAsString('{"lines": 42}');
      final library = await store.loadLibrary();
      expect(library.records.single.id, 'session-1');
      expect(library.unreadable, 2);
      final decoder = FileDecoderFake();
      final live =
          RealtimeController(
              audio: FakeAudio(),
              engine: FakeEngine(),
              store: store,
              translator: FakeTranslator(),
              fileDecoder: decoder,
            )
            ..initialized = true
            ..generateSummary = false;
      addTearDown(live.dispose);
      await live.startFiles(
        paths: ['one.wav', 'two.wav'],
        language: 'en',
        summaryLanguage: 'en',
        options: const CleanupOptions(),
      );
      expect(live.error, isNull);
      expect(decoder.paths, ['one.wav', 'two.wav']);
      expect(live.records, hasLength(3));
      expect(live.unreadableRecords, 2);
      expect(await bad.readAsString(), '{"id":');
      expect(await wrongShape.readAsString(), '{"lines": 42}');
      await store.save(record('session-2', 1));
      expect((await store.loadLibrary()).unreadable, 1);
    },
  );

  test(
    'an incorrectly renamed backup cannot alias the editable original',
    () async {
      final original = record('session-10', 1)..status = 'completed';
      await store.save(original);
      final backup = await File('${directory.path}/session-10.json')
          .copy('${directory.path}/session-12.json');
      final before = await backup.readAsString();
      final library = await store.loadLibrary();
      expect(library.unreadable, 1);
      expect(library.records.single.id, original.id);
      await store.delete(original.id);
      expect(await store.loadRecords(), isEmpty);
      expect(await backup.readAsString(), before);
    },
  );

  test('failure to read the directory is not an empty library', () async {
    final missing = RecordStore(Directory('${directory.path}/missing'));
    await expectLater(
      missing.loadLibrary(),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('a failed write does not poison later saves or settings', () async {
    final blocked = await Directory('${directory.path}/session-1.json.tmp')
        .create();
    await expectLater(
      store.save(record('session-1', 1)),
      throwsA(isA<FileSystemException>()),
    );
    await blocked.delete();
    await store.save(record('session-1', 1));
    await store.saveSettings({'language': 'zh'});
    expect((await store.loadRecords()).single.lines.single.text, 'Sentence 0.');
    expect(await store.loadSettings(), {'language': 'zh'});
    expect(
      jsonDecode(await File('${directory.path}/session-1.json').readAsString()),
      containsPair('version', 6),
    );
  });
}
