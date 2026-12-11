import 'dart:io';
import 'dart:typed_data';

import 'package:altranscribe/data/services/audio/audio_service.dart';
import 'package:altranscribe/data/services/cloud/cloud_live.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/files/text_cleanup.dart';
import 'package:altranscribe/data/services/transcription/nemotron_engine.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';
import '../support/nemotron.dart';

void main() {
  final library = sherpaLibrary();
  final model = englishModel();
  final clip = File('build/spike/clip.wav');
  final ready = library != null && model != null && clip.existsSync();

  test(
    'the English model transcribes a window and streams a live source',
    () async {
      final engine = NemotronEngine(libraryPath: library);
      addTearDown(engine.stop);
      await engine.start('', model!, Directory('unused'));
      // The spike folder keeps the release name, so it is not a catalog entry.
      expect(engine.backend, startsWith('CPU · Nemotron · '));
      expect(engine.running, isTrue);
      final wave = await clip.readAsBytes();

      // Chunk mode, on the very quiet recording, relies on the built-in gain.
      final text = await engine.transcribe(
        pcmToWave(pcmSlice(wave, 13000, 30000)),
        'en',
      );
      expect(text.toLowerCase(), contains('amplifier'));

      // Streaming mode: frames of 100 ms, an endpoint at the pause after
      // "amplifier", and everything else at finish.
      final updates = <CloudLiveText>[];
      final live = await engine.openLive(
        source: 'microphone',
        language: 'en',
        onText: updates.add,
      );
      for (var ms = 13000; ms < 30000; ms += 100) {
        live.add(pcmSlice(wave, ms, ms + 100), ms, ms + 100);
        // Paced like capture: let each half second be decoded before more arrives.
        if (ms % 500 == 0) await live.idle;
      }
      await live.finish();
      expect(updates.any((update) => !update.finalized), isTrue);
      final finals = updates.where((update) => update.finalized).toList();
      expect(finals, isNotEmpty);
      expect(
        finals.map((update) => update.text.toLowerCase()).join(' '),
        contains('amplifier'),
      );
      for (final update in finals) {
        expect(update.startMs, lessThan(update.endMs));
        expect(update.startMs, greaterThanOrEqualTo(12400));
        expect(update.endMs, lessThanOrEqualTo(30000));
        expect(update.source, 'microphone');
      }
      final ids = finals.map((update) => update.id).toSet();
      expect(ids.length, finals.length, reason: 'each segment has its own id');
    },
    skip: ready
        ? false
        : 'needs the sherpa-onnx library, a model and build/spike/clip.wav',
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'a live session through the controller keeps punctuation with its line',
    () async {
      final audio = FakeAudio();
      final live =
          RealtimeController(
              audio: audio,
              engine: FakeEngine(),
              store: MemoryStore(),
              translator: FakeTranslator(),
              recordSummarizer: FakeTranslator(),
              catalog: SpikeCatalog(model!),
              nemotron: NemotronEngine(libraryPath: library),
            )
            ..initialized = true
            ..generateSummary = false
            ..speechProvider = SpeechProvider.nemotron;
      addTearDown(live.dispose);
      await live.start(
        microphone: false,
        system: true,
        language: 'en',
        targetLanguage: 'zh',
      );
      final deadline = DateTime.now().add(const Duration(seconds: 60));
      while (live.phase != SessionPhase.listening) {
        if (DateTime.now().isAfter(deadline)) fail('session did not start');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final wave = await clip.readAsBytes();
      for (var ms = 13000; ms < 56000; ms += 100) {
        audio.events.add({
          'type': 'frame',
          'source': 'system',
          'startMs': ms - 13000,
          'endMs': ms - 12900,
          'pcm': pcmSlice(wave, ms, ms + 100),
        });
        if (ms % 500 == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
      }
      await live.stop();
      final record = live.records.first;
      final texts = record.lines.map((line) => line.text).toList();
      expect(texts, isNotEmpty);
      for (final text in texts) {
        expect(text.trim(), isNot(matches(RegExp(r'^[.,!?;:]+$'))));
      }
      expect(texts.any((text) => RegExp(r'[.,]$').hasMatch(text)), isTrue);
      expect(
        record.lines.every((line) => line.translationStatus == 'done'),
        isTrue,
      );
      expect(record.speechProvider, 'nemotron');
    },
    skip: ready
        ? false
        : 'needs the sherpa-onnx library, a model and build/spike/clip.wav',
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test(
    'stopping fails a waiting window at once and frees the model',
    () async {
      final engine = await englishEngine(library!, model!);
      addTearDown(engine.stop);
      final loaded = ProcessInfo.currentRss;
      final wave = await clip.readAsBytes();
      // Eighty seconds keep the worker busy well past the stop.
      final window = expectLater(
        engine.transcribe(pcmToWave(pcmSlice(wave, 0, 80000)), 'en'),
        stoppedError(),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final clock = Stopwatch()..start();
      await engine.stop();
      await window;
      expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
      // The next start waits until the old worker has freed its model, so
      // memory holds one model instead of one more per session.
      await engine.start('', model, Directory('unused'));
      expect(ProcessInfo.currentRss - loaded, lessThan(300 << 20));
    },
    skip: ready
        ? false
        : 'needs the sherpa-onnx library, a model and build/spike/clip.wav',
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'a live stream whose engine stops fails its finish instead of waiting',
    () async {
      final engine = await englishEngine(library!, model!);
      addTearDown(engine.stop);
      final live = await engine.openLive(
        source: 'system',
        language: 'en',
        onText: (_) {},
      );
      final wave = await clip.readAsBytes();
      for (var ms = 13000; ms < 33000; ms += 100) {
        live.add(pcmSlice(wave, ms, ms + 100), ms, ms + 100);
      }
      await engine.stop();
      await expectLater(live.finish(), stoppedError());
      await live.idle;
      // Audio after the failure is dropped, not queued behind it.
      live.add(pcmSlice(wave, 33000, 33100), 33000, 33100);
      expect(live.backlogMs, 0);
      await live.cancel();
    },
    skip: ready
        ? false
        : 'needs the sherpa-onnx library, a model and build/spike/clip.wav',
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'cancelling a file while Nemotron decodes it returns to idle at once',
    () async {
      final wave = await clip.readAsBytes();
      final decoder = ClipDecoder(
        Uint8List.sublistView(wave, 44, 44 + 80000 * 32),
      );
      final controller =
          RealtimeController(
              audio: FakeAudio(),
              engine: FakeEngine(),
              store: MemoryStore(),
              translator: FakeTranslator(),
              recordSummarizer: FakeTranslator(),
              catalog: SpikeCatalog(model!),
              nemotron: NemotronEngine(libraryPath: library),
              fileDecoder: decoder,
            )
            ..initialized = true
            ..generateSummary = false
            ..speechProvider = SpeechProvider.nemotron;
      addTearDown(controller.dispose);
      final run = controller.startFiles(
        paths: ['lecture.wav'],
        language: 'en',
        targetLanguage: 'zh',
        summaryLanguage: 'zh',
        options: const CleanupOptions(),
      );
      final deadline = DateTime.now().add(const Duration(seconds: 60));
      while (!decoder.started) {
        if (DateTime.now().isAfter(deadline)) fail('decoding did not start');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final clock = Stopwatch()..start();
      await controller.stop().timeout(const Duration(seconds: 10));
      await run;
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
      expect(controller.phase, SessionPhase.idle);
      expect(controller.error, isNull);
      expect(controller.record!.status, 'interrupted');
    },
    skip: ready
        ? false
        : 'needs the sherpa-onnx library, a model and build/spike/clip.wav',
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'a missing model folder is reported before any library is loaded',
    () async {
      final engine = NemotronEngine(libraryPath: library);
      await expectLater(
        engine.start('', 'build/no-such-model', Directory('unused')),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'nemotronModelMissing',
          ),
        ),
      );
      expect(engine.running, isFalse);
      await expectLater(
        engine.transcribe(Uint8List(44), 'en'),
        throwsA(isA<StateError>()),
      );
    },
  );
}
