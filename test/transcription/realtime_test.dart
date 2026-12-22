import 'package:altranscribe/data/models/transcript_record.dart';

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:altranscribe/data/services/audio/audio_service.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:altranscribe/data/repositories/record_store.dart';
import 'package:altranscribe/data/services/transcription/whisper_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';

Future<void> until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 4));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Condition timed out');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _StartingAudio extends FakeAudio {
  final waiting = Completer<void>();
  final resume = Completer<void>();
  @override
  Future<void> start(Map<String, Object?> options) async {
    waiting.complete();
    await resume.future;
    await super.start(options);
  }
}

void main() {
  for (final tail in [false, true]) {
    test(
      'cancel during device startup keeps only real content (tail=$tail)',
      () async {
        final audio = _StartingAudio();
        final live = testController(audio: audio)
          ..initialized = true
          ..generateSummary = false;
        addTearDown(live.dispose);
        final starting = live.start(
          microphone: true,
          system: false,
          language: 'en',
        );
        await audio.waiting.future;
        expect(await live.store.loadRecords(), hasLength(1));
        if (tail) audio.finalEvents.add(chunk('microphone', 0));
        final stopping = live.stopAndSave();
        audio.resume.complete();
        await Future.wait([starting, stopping]);
        expect(live.active, isFalse);
        expect(live.error, isNull);
        expect((live.translator as FakeTranslator).prepared, 0);
        expect(live.records, hasLength(tail ? 1 : 0));
        expect(await live.store.loadRecords(), hasLength(tail ? 1 : 0));
        if (tail) {
          expect(live.records.single.lines, isNotEmpty);
        } else {
          expect(live.record, isNull);
        }
      },
    );
  }

  test('a silent session is retained without inventing a summary', () async {
    final live = fakeController()
      ..translationModel = 'test-model'
      ..generateSummary = true;
    addTearDown(live.dispose);
    await live.start(microphone: true, system: false, language: 'en');
    await live.stop();
    expect(live.records.single.lines, isEmpty);
    expect(live.records.single.status, 'completed');
    expect(live.records.single.summaryStatus, 'empty');
    expect((live.translator as FakeTranslator).summaryCalls, isEmpty);
  });

  test(
    'the clock and level history freeze on pause and reset after stop',
    () async {
      final controller = fakeController();
      addTearDown(controller.dispose);
      final audio = controller.audio as FakeAudio;
      Map<String, Object?> level(String source, double value) => {
        'type': 'level',
        'source': source,
        'level': value,
      };
      await controller.start(microphone: true, system: true, language: 'zh');
      audio.events.addAll([
        level('microphone', .1),
        level('system', .7),
        level('microphone', 0),
      ]);
      await until(() => controller.levelHistory['microphone']?.length == 2);
      expect(controller.levelHistory['microphone'], [.1, 0]);
      expect(controller.levelHistory['system'], [.7]);
      await until(() => controller.listened > Duration.zero);
      await controller.togglePause();
      expect(audio.paused, isTrue);
      final paused = controller.listened;
      audio.events.addAll([level('microphone', 0), level('system', 0)]);
      await until(() => controller.levels['system'] == 0);
      expect(controller.levelHistory['microphone'], [.1, 0]);
      expect(controller.levelHistory['system'], [.7]);
      expect(controller.listened, paused);
      await controller.togglePause();
      await until(() => controller.listened > paused);
      audio.events.addAll(
        List.generate(100, (i) => level('microphone', i / 100)),
      );
      await until(() => controller.levels['microphone'] == .99);
      expect(controller.levelHistory['microphone']!.length, lessThan(100));
      expect(controller.levelHistory['microphone']!.last, .99);
      expect(controller.levelHistory['system'], [.7]);
      await controller.stop();
      expect(controller.levelHistory, isEmpty);
    },
  );

  test(
    'Whisper startup cancelled at its first await never launches a process',
    () async {
      final engine = WhisperService(FakeAudio());
      // Existing non-executable files pass the path check. Cancellation must happen
      // before Process.start could attempt to execute one.
      final future = engine.start(
        'pubspec.yaml',
        'pubspec.yaml',
        Directory('build'),
      );
      final assertion = expectLater(future, throwsA(isA<HttpException>()));
      await engine.stop();
      await assertion;
    },
  );

  test(
    'WAV payload preserves PCM and declares the actual native audio format',
    () {
      final bytes = pcmToWave(Uint8List.fromList([0, 0, 255, 127]));
      final header = ByteData.sublistView(bytes);
      expect(String.fromCharCodes(bytes.take(4)), 'RIFF');
      expect(header.getUint32(4, Endian.little), 40);
      expect(header.getUint16(22, Endian.little), 1);
      expect(header.getUint32(24, Endian.little), 16000);
      expect(header.getUint16(34, Endian.little), 16);
      expect(header.getUint32(40, Endian.little), 4);
      expect(bytes.sublist(44), [0, 0, 255, 127]);
    },
  );

  test(
    'stop drains pending inference and a second source tail in timestamp order',
    () async {
      final controller = fakeController();
      addTearDown(controller.dispose);
      final audio = controller.audio as FakeAudio;
      final engine = controller.engine as FakeEngine;
      await controller.start(microphone: true, system: true, language: 'zh');
      expect(controller.readySources, {'microphone', 'system'});
      expect(audio.options!['microphoneDenoise'], true);
      expect(audio.options!['microphoneAutoGain'], true);
      expect(audio.options!['systemDenoise'], false);
      expect(audio.options!['systemAutoGain'], false);
      engine.response = Completer<String>();
      audio.events.addAll([
        chunk('microphone', 500),
        {'type': 'sourceEnded', 'source': 'microphone', 'endMs': 1750},
      ]);
      await until(() => controller.recognizing);
      expect(controller.phase, SessionPhase.listening);
      expect(controller.readySources, {'system'});
      audio.finalEvents.add(chunk('system', 2000));
      final stopped = controller.stop();
      expect(controller.phase, SessionPhase.stopping);
      expect(engine.stops, 0);
      engine.response!.complete('Finished speech.');
      await stopped;
      expect(engine.stops, 1);
      expect(controller.phase, SessionPhase.idle);
      expect(engine.languages, ['zh', 'zh']);
      expect(controller.records.single.lines.map((line) => line.source), [
        'microphone',
        'system',
      ]);
      expect(controller.records.single.status, 'completed');
      expect(controller.pending, 0);
      final gap =
          (await controller.store.loadRecords()).single.captureGaps.single;
      expect((gap.issue, gap.atMs), ('microphoneLost', 1750));

      // A new capture must not inherit the previous microphone selection.
      await controller.start(microphone: false, system: true, language: 'en');
      expect(audio.options!['microphone'], isFalse);
      expect(audio.options!['system'], isTrue);
      await controller.stop();
    },
  );

  test('startup cancellation releases engine and never starts audio', () async {
    final controller = fakeController();
    addTearDown(controller.dispose);
    final engine = controller.engine as FakeEngine;
    engine.loading = Completer<void>();
    final started = controller.start(
      microphone: true,
      system: true,
      language: 'en',
    );
    await until(() => engine.starts == 1);
    await controller.stop();
    await started;
    expect((controller.audio as FakeAudio).options, isNull);
    expect(controller.error, isNull);
    expect(controller.phase, SessionPhase.idle);
  });

  test(
    'a failed audio source stops the complete session and reports the error',
    () async {
      final controller = fakeController();
      addTearDown(controller.dispose);
      (controller.audio as FakeAudio).failure = 'Access denied';
      await controller.start(microphone: true, system: true, language: 'en');
      await until(() => controller.phase == SessionPhase.idle);
      expect(controller.error, contains('Access denied'));
      expect(controller.records.single.status, 'error');
      expect((controller.audio as FakeAudio).stops, 1);
    },
  );

  test('overload stops capture and keeps all accepted chunks', () async {
    final controller = fakeController();
    addTearDown(controller.dispose);
    final engine = controller.engine as FakeEngine;
    engine.response = Completer<String>();
    await controller.start(microphone: false, system: true, language: 'en');
    (controller.audio as FakeAudio).events.addAll(
      List.generate(10, (i) => chunk('system', i * 2000)),
    );
    await until(() => controller.phase == SessionPhase.stopping);
    expect(controller.warning, 'tooSlow');
    engine.response!.complete('Speech');
    await controller.stop();
    expect(controller.record!.lines.length, 10);
    expect(controller.record!.status, 'error');
  });

  test(
    'recognition failure stops capture without inventing any transcript',
    () async {
      final controller = fakeController();
      addTearDown(controller.dispose);
      await controller.start(microphone: true, system: false, language: 'en');
      (controller.engine as FakeEngine).failure = 'Engine exited';
      (controller.audio as FakeAudio).events.add(chunk('microphone', 0));
      await until(() => controller.phase == SessionPhase.idle);
      expect(controller.error, contains('Engine exited'));
      expect(controller.record!.lines, isEmpty);
    },
  );

  test(
    'records survive reopening and interrupted sessions are labeled honestly',
    () async {
      final root = Directory('build/test-data');
      await root.create(recursive: true);
      final directory = await root.createTemp('records-');
      addTearDown(() => directory.delete(recursive: true));
      final store = RecordStore(directory);
      await store.initialize();
      await store.saveSettings({'model': 'C:/模型/turbo.bin'});
      await store.saveSettings({'model': 'C:/模型/large.bin'});
      final record = TranscriptRecord.fromJson({
        'version': 1,
        'id': 'session-123',
        'createdAt': DateTime(2026).toIso8601String(),
        'language': 'zh',
        'sources': ['system'],
        'status': 'completed',
        'lines': [
          {'source': 'system', 'startMs': 20, 'endMs': 2000, 'text': '你好，世界。'},
        ],
      });
      expect(record.title, isNull);
      expect(record.displayTitle, startsWith('2026'));
      expect(record.summaryStatus, 'none');
      expect(record.lines.single.translationStatus, 'none');

      record.status = 'recording';
      record.summaryStatus = 'pending';
      record.lines.single.translationStatus = 'pending';
      await store.save(record);
      final reopened = RecordStore(directory);
      expect((await reopened.loadSettings())['model'], 'C:/模型/large.bin');
      final interrupted = (await reopened.loadRecords()).single;
      expect(interrupted.status, 'interrupted');
      expect(interrupted.summaryStatus, 'interrupted');
      record.summaryStatus = 'none';
      expect(interrupted.lines.single.translationStatus, 'interrupted');
      record.lines.single.translationStatus = 'none';
      record.status = 'completed';
      await store.save(record);
      final saved = (await reopened.loadRecords()).single;
      expect(saved.status, 'completed');
      expect(saved.lines.single.text, '你好，世界。');
    },
  );
}
