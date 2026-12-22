import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:altranscribe/data/repositories/record_store.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../cloud/cloud_test.dart' show MemoryCredentials, SocketFixture, send;
import '../support/fakes.dart';
import 'realtime_test.dart' show until;

class _ReadFailureStore extends RecordStore {
  _ReadFailureStore(super.directory);
  bool failReads = false;

  @override
  Future<RecordLibrary> loadLibrary() async {
    if (failReads) throw const FileSystemException('Library unavailable');
    return super.loadLibrary();
  }
}

void main() {
  test('unreadable older entries leave healthy and newly saved records accessible', () async {
    final directory = await Directory.systemTemp.createTemp('library-');
    addTearDown(() => directory.delete(recursive: true));
    final store = RecordStore(directory);
    final old = TranscriptRecord(
      id: 'session-1',
      createdAt: DateTime(2026),
      language: 'en',
      sources: ['microphone'],
      lines: [],
      status: 'completed',
    );
    await store.save(old);
    final truncated = File('${directory.path}/session-2.json');
    await truncated.writeAsString('{"id":');
    final malformed = File('${directory.path}/session-3.json');
    await malformed.writeAsString('{"id":3}');
    final audio = FakeAudio();
    final controller = RealtimeController(
      audio: audio,
      engine: FakeEngine(),
      store: store,
      catalog: FakeModelCatalog(),
      translator: FakeTranslator(),
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    expect(controller.records.single.id, old.id);
    controller.generateSummary = false;
    await controller.start(microphone: true, system: false, language: 'en');
    audio.finalEvents.add(chunk('microphone', 0));
    await controller.stopAndSave();
    await controller.stop();
    final saved = controller.record!;
    expect(saved.status, 'completed');
    expect(controller.error, isNull);
    final library = await store.loadRecords();
    expect(library.map((r) => r.id), [saved.id, old.id]);
    expect(library.first.lines.single.text, 'A real result would appear here.');
    expect(await truncated.readAsString(), '{"id":');
    expect(await malformed.readAsString(), '{"id":3}');
  });

  test('a final write and a library refresh report their own failures', () async {
    final directory = await Directory.systemTemp.createTemp('library-');
    addTearDown(() => directory.delete(recursive: true));
    final store = _ReadFailureStore(directory);
    final controller = RealtimeController(
      audio: FakeAudio(),
      engine: FakeEngine(),
      store: store,
      catalog: FakeModelCatalog(),
      translator: FakeTranslator(),
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.generateSummary = false;
    await controller.start(microphone: true, system: false, language: 'en');
    store.failReads = true;
    await controller.stop();
    expect(controller.error, isNull);
    expect(controller.warning, 'libraryRefreshFailed');
    expect(controller.records.single.status, 'completed');
    store.failReads = false;
    expect((await store.loadRecords()).single.status, 'completed');

    await controller.start(microphone: true, system: false, language: 'en');
    await Directory('${directory.path}/${controller.record!.id}.json.tmp').create();
    await controller.stop();
    expect(controller.record!.status, 'error');
    expect(controller.error, isNotNull);
  });

  test('stop and save returns after durable snapshot while cloud tail and summary finish', () async {
    final root = Directory('build/test-data');
    await root.create(recursive: true);
    final directory = await root.createTemp('background-finish-');
    addTearDown(() => directory.delete(recursive: true));
    final closing = Completer<WebSocket>();
    final fixture = await SocketFixture.start((socket, event) {
      if (event['type'] == 'session.update') {
        send(socket, {'type': 'session.updated'});
        send(socket, {
          'type': 'session.input_transcript.delta',
          'delta': 'Already received.',
        });
        send(socket, {
          'type': 'session.output_transcript.delta',
          'delta': '已收到。',
        });
      } else if (event['type'] == 'session.close') {
        closing.complete(socket);
      }
    });
    final audio = FakeAudio();
    final translator = FakeTranslator()
      ..summaryResponse = Completer<RecordSummary>();
    final store = RecordStore(directory);
    final controller = RealtimeController(
      audio: audio,
      engine: FakeEngine(),
      store: store,
      catalog: FakeModelCatalog(),
      translator: FakeTranslator(),
      recordSummarizer: translator,
      credentials: MemoryCredentials(),
      cloudSocketConnector: fixture.connect,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.speechProvider = SpeechProvider.openAI;
    controller.translationModel = 'test-model';
    await controller.start(
      microphone: true,
      system: false,
      language: 'en',
      targetLanguage: 'zh',
    );
    await until(() => controller.record!.lines.isNotEmpty);
    controller.setCaptionsVisible(true);
    await controller.stopAndSave().timeout(const Duration(seconds: 2));
    final id = controller.record!.id;
    final file = File('${directory.path}/$id.json');
    final snapshot = jsonDecode(await file.readAsString()) as Map;
    expect(snapshot['status'], 'finishing');
    expect(
      (snapshot['lines'] as List).first['text'],
      contains('Already received'),
    );
    expect(audio.stops, 1);
    expect(controller.backgroundFinishing, isTrue);
    expect(controller.captionsVisible, isFalse);
    expect(controller.records.single.status, 'finishing');
    expect(controller.canEditRecord(controller.records.single), isFalse);
    expect(controller.canExportRecord(controller.records.single), isFalse);
    expect((await store.loadRecords()).single.status, 'interrupted');
    await controller.start(microphone: true, system: false, language: 'en');
    expect(controller.record!.id, id);

    final socket = await closing.future;
    send(socket, {
      'type': 'session.input_transcript.delta',
      'delta': ' Late tail.',
    });
    send(socket, {'type': 'session.output_transcript.delta', 'delta': '最后一句。'});
    send(socket, {'type': 'session.closed'});
    await until(() => translator.summaryCalls.isNotEmpty);
    await until(() => !controller.active);
    expect(controller.hasUnfinishedWork, isTrue);
    expect(controller.canEditRecord(controller.records.single), isFalse);
    translator.summaryResponse!.complete(const RecordSummary('标题', '摘要'));
    await controller.stop();
    final completed = (await store.loadRecords()).single;
    expect(controller.phase, SessionPhase.idle);
    expect(controller.backgroundFinishing, isFalse);
    expect(completed.status, 'completed');
    expect(controller.canExportRecord(completed), isTrue);
    expect(
      completed.lines.map((line) => line.text).join(' '),
      contains('Late tail.'),
    );
    expect(
      completed.lines.map((line) => line.translation).join(),
      contains('最后一句。'),
    );
    expect(completed.title, '标题');
    expect(completed.summary, '摘要');
  });
}
