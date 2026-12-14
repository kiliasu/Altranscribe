import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:altranscribe/data/services/cloud/cloud_live.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/cloud/gemini_translation_progress.dart';
import 'package:altranscribe/data/services/audio/speech_detector.dart';
import 'package:altranscribe/data/services/files/transcript_export.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';
import '../support/synthetic_voice.dart';
import 'cloud_session_test.dart' show until;
import 'cloud_test.dart' show MemoryCredentials, SocketFixture, send, voice;

RealtimeController controller(
  FakeAudio audio,
  SocketFixture fixture,
  SpeechProvider provider, {
  SpeechDetector? detector,
}) {
  final live =
      RealtimeController(
          audio: audio,
          engine: FakeEngine(),
          store: MemoryStore(),
          catalog: FakeModelCatalog(),
          translator: FakeTranslator(),
          credentials: MemoryCredentials(),
          cloudSocketConnector: fixture.connect,
          speechDetector: detector,
        )
        ..initialized = true
        ..speechProvider = provider
        ..generateSummary = false;
  addTearDown(live.dispose);
  return live;
}

Map<String, Object?> frame(
  int start,
  int end,
  Uint8List pcm, {
  String source = 'microphone',
}) => {
  'type': 'frame',
  'source': source,
  'startMs': start,
  'endMs': end,
  'pcm': pcm,
};

Future<SocketFixture> transcription() {
  var commits = 0;
  final heard = <WebSocket>{};
  return SocketFixture.start((socket, event) {
    if (event['type'] == 'session.update') {
      send(socket, {'type': 'session.updated'});
    } else if (event['type'] == 'input_audio_buffer.append') {
      if (base64Decode(event['audio'] as String).any((byte) => byte != 0)) {
        heard.add(socket);
      }
    } else if (event['type'] == 'input_audio_buffer.commit') {
      final id = (++commits).toString();
      send(socket, {'type': 'input_audio_buffer.committed', 'item_id': id});
      send(socket, {
        'type': 'conversation.item.input_audio_transcription.completed',
        'item_id': id,
        'transcript': heard.remove(socket) ? 'Part $id.' : '',
      });
    }
  });
}

const exporter = TranscriptExporter(ExportLabels());

void main() {
  test(
    'cancelling a pending handshake leaves no completed empty record',
    () async {
      final waiting = Completer<void>();
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) waiting.complete();
      });
      final audio = FakeAudio();
      final live = controller(audio, fixture, SpeechProvider.gemini);
      final starting = live.start(
        microphone: true,
        system: false,
        language: 'en',
      );
      await waiting.future.timeout(const Duration(seconds: 4));
      expect(live.phase, SessionPhase.loading);
      await live.stopAndSave().timeout(const Duration(seconds: 3));
      await starting;
      expect(audio.options, isNull);
      expect(live.error, isNull);
      expect(live.records, isEmpty);
      expect(await live.store.loadRecords(), isEmpty);
    },
  );

  test('OpenAI subtitle ranges resume on the first captured frame', () async {
    final audio = FakeAudio();
    final live = controller(
      audio,
      await transcription(),
      SpeechProvider.openAI,
    );
    await live.start(microphone: true, system: false, language: 'en');
    Future<void> pause(int end) async {
      await live.togglePause();
      audio.events.add({
        'type': 'paused',
        'source': 'microphone',
        'endMs': end,
      });
      await live.togglePause();
    }

    audio.events.add(frame(0, 1000, voice(24000)));
    await pause(1000);
    audio.events.add(frame(61000, 62000, voice(24000)));
    audio.events.add(frame(62000, 62600, Uint8List(28800)));
    await pause(62600);
    audio.events.add(frame(62600, 63600, voice(24000)));
    await live.stop();
    final saved = (await live.store.loadRecords()).single;
    expect(saved.lines.map((line) => (line.startMs, line.endMs)), [
      (0, 1000),
      (61000, 62600),
      (62600, 63600),
    ]);
    expect(exporter.vtt(saved), contains('00:01:01.000 --> 00:01:02.600'));
    expect(exporter.srt(saved), contains('00:01:01,000 --> 00:01:02,600'));
  });

  test('quiet audio before a gap cannot cut the first resumed word', () async {
    final audio = FakeAudio();
    final live = controller(
      audio,
      await transcription(),
      SpeechProvider.openAI,
    );
    await live.start(microphone: true, system: false, language: 'en');
    audio.events.addAll([
      // The open buffer is only 100 ms short of the four-second commit.
      frame(0, 3900, Uint8List(187200)),
      {'type': 'gap', 'source': 'microphone'},
      frame(65000, 65100, voice(2400)),
      frame(65100, 66000, voice(21600)),
    ]);
    await live.stop();
    final line = (await live.store.loadRecords()).single.lines.single;
    expect((line.startMs, line.endMs), (65000, 66000));
  });

  test('an audio gap ends only the affected OpenAI source window', () async {
    final audio = FakeAudio();
    final live = controller(
      audio,
      await transcription(),
      SpeechProvider.openAI,
    );
    await live.start(microphone: true, system: true, language: 'en');
    audio.events.addAll([
      frame(0, 1000, voice(24000)),
      frame(0, 1000, voice(24000), source: 'system'),
      {'type': 'gap', 'source': 'microphone'},
      frame(1000, 2000, voice(24000), source: 'system'),
      frame(1300, 2300, voice(24000)),
    ]);
    await live.stop();
    final saved = (await live.store.loadRecords()).single;
    expect(
      saved.lines.map((l) => (l.source, l.startMs, l.endMs)),
      unorderedEquals([
        ('microphone', 0, 1000),
        ('microphone', 1300, 2300),
        ('system', 0, 2000),
      ]),
    );
    expect(live.warning, 'audioGap');
  });

  test(
    'Gemini separates unpunctuated turns and bounds an uncertain target',
    () async {
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
        if (event['realtimeInput']?['audioStreamEnd'] != true) return;
        send(socket, {
          'serverContent': {
            'outputTranscription': {'text': '从南门出发'},
            'generationComplete': true,
          },
        });
        Timer(const Duration(milliseconds: 350), () {
          if (socket.readyState != WebSocket.open) return;
          send(socket, {
            'serverContent': {
              'outputTranscription': {'text': '紫色渡轮停靠北岸'},
              'turnComplete': true,
            },
          });
        });
      });
      final rows = <String, CloudLiveText>{};
      final live = CloudLive(
        provider: SpeechProvider.gemini,
        credentials: MemoryCredentials(),
        connect: fixture.connect,
        directTranslation: true,
        source: 'system',
        language: 'en',
        targetLanguage: 'zh',
        onText: (row) => rows[row.id] = row,
        onError: fail,
        drainTimeout: const Duration(milliseconds: 850),
      );
      addTearDown(live.cancel);
      await live.start();
      void reply({String? source, String? target, bool end = false}) =>
          live.handle({
            'serverContent': {
              if (source != null) 'inputTranscription': {'text': source},
              if (target != null) 'outputTranscription': {'text': target},
              if (end) 'turnComplete': true,
            },
          });

      // Waiting for the meeting must not stretch the first cue to time zero.
      live.add(voice(16000), 0, 1000);
      live.add(Uint8List(32000 * 45), 1000, 46000);
      live.add(voice(16000), 46000, 47000);
      reply(source: 'Amber train.', target: '琥珀号', end: true);
      // The Pause button sends silence without advancing recording time.
      live.add(Uint8List(32000), 47000, 47000);
      live.add(voice(16000), 48000, 49000);
      reply(source: 'Blue bus.', target: '蓝色');
      live.add(Uint8List(32000), 49000, 50000);
      reply(target: '巴士');
      live.add(voice(16000), 50000, 51000);
      reply(source: 'Red boat.');
      // Splitting a fresh reply into packets is not proof of a late suffix.
      reply(target: '红');
      reply(target: '船。', end: true);
      live.add(Uint8List(32000), 51000, 52000);
      live.add(voice(16000), 52000, 53000);
      reply(source: 'Green tram.');
      live.add(Uint8List(32000), 53000, 54000);
      live.add(voice(4800), 54000, 54300);
      // Its first target arrives after audio has already resumed.
      reply(target: '绿色电车', end: true);
      live.add(voice(11200), 54300, 55000);
      reply(source: 'Silver plane.', target: '银色飞机');
      live.add(Uint8List(32000), 55000, 56000);
      live.add(voice(16000), 56000, 57000);
      reply(source: 'White taxi.');
      // This time the preceding turn ends before the next target.
      reply(end: true);
      reply(target: '白色出租车', end: true);
      live.add(Uint8List(32000), 57000, 58000);

      expect(
        rows.values.map(
          (t) =>
              (t.startMs, t.endMs, t.text, t.translation, t.alignmentUncertain),
        ),
        [
          (46000, 47000, 'Amber train.', '琥珀号', false),
          (48000, 51000, 'Blue bus. Red boat.', '蓝色巴士 红船。', true),
          (52000, 53000, 'Green tram.', '绿色电车', false),
          (54000, 55000, 'Silver plane.', '银色飞机', false),
          (56000, 57000, 'White taxi.', '白色出租车', false),
        ],
      );
      expect(rows.values.every((row) => row.finalized), isTrue);
      expect(rows.values.map((row) => row.serverConfirmed), [
        true,
        false,
        true,
        true,
        true,
      ]);

      // A closed but unresolved group still needs its second response.
      live.add(voice(16000), 58000, 59000);
      reply(source: 'Gold cab leaves through the south gate.', target: '金色出租车');
      live.add(Uint8List(32000), 59000, 60000);
      live.add(voice(16000), 60000, 61000);
      reply(source: 'Purple ferry docks on the north bank.');
      live.add(Uint8List(32000), 61000, 62000);
      await live.finish();
      final last = rows.values.last;
      expect(
        (last.startMs, last.endMs, last.text, last.translation),
        (
          58000,
          61000,
          'Gold cab leaves through the south gate. Purple ferry docks on the north bank.',
          '金色出租车 从南门出发 紫色渡轮停靠北岸',
        ),
      );
      expect(last.alignmentUncertain, isTrue);
      expect(last.serverConfirmed, isFalse);
    },
  );

  test('Gemini keeps late fragments with their source', () async {
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
    });
    final texts = <CloudLiveText>[];
    final live = CloudLive(
      provider: SpeechProvider.gemini,
      credentials: MemoryCredentials(),
      connect: fixture.connect,
      directTranslation: true,
      source: 'microphone',
      language: 'auto',
      targetLanguage: 'zh',
      onText: texts.add,
      onError: fail,
      speechDetector: (_) async => Float32List(32),
      drainTimeout: const Duration(milliseconds: 350),
    );
    addTearDown(live.cancel);
    await live.start();
    for (var ms = 0; ms < 31000; ms += 1000) {
      live.add(voice(16000), ms, ms + 1000);
    }
    live.handle({
      'serverContent': {
        'inputTranscription': {'text': 'First sentence.'},
        'outputTranscription': {'text': '第一句。'},
      },
    });
    live.add(Uint8List(48000), 31000, 32500);
    expect(texts.last.finalized, isTrue);
    final first = texts.last;
    void late(String text) => live.handle({
      'serverContent': {
        'outputTranscription': {'text': text},
      },
    });
    late('（补充）');
    expect(texts.last.id, first.id);
    live.add(voice(3200), 32500, 32700);
    late('（完）');
    expect(texts.last.id, first.id);
    expect(texts.last.endMs, first.endMs);
    expect(texts.last.translation, '第一句。（补充）（完）');
    expect(texts.last.finalized, isTrue);

    // More than 300 ms above the volume gate. New audio and text may
    // arrive before the background assessment completes.
    live.add(voice(12800, level: 200), 32700, 33500);
    late('（甲站台）');
    live.add(voice(16000), 33500, 34500);
    live.handle({
      'serverContent': {
        'inputTranscription': {
          'text': 'The blue bus leaves from the west gate.',
        },
        'outputTranscription': {'text': '蓝色巴士'},
      },
    });
    live.add(Uint8List(48000), 34500, 36000);
    live.add(voice(12800, level: 200), 36000, 36800);
    late('从');
    live.add(voice(16000), 36800, 37800);
    // Part of the bus translation shares a message with the boat source.
    live.handle({
      'serverContent': {
        'inputTranscription': {'text': 'The red boat docks at the south pier.'},
        'outputTranscription': {'text': '西门'},
      },
    });
    late('出发。');
    live.handle({
      'serverContent': {'generationComplete': true},
    });
    await expectLater(
      live.finish(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'cloudIncomplete',
        ),
      ),
    );
    final latest = {for (final t in texts) t.id: t}.values;
    expect(latest.map((t) => (t.startMs, t.endMs, t.text, t.translation)), [
      (0, 31000, 'First sentence.', '第一句。（补充）（完）（甲站台）'),
      (33500, 34500, 'The blue bus leaves from the west gate.', '蓝色巴士从西门出发。'),
      (36800, 37800, 'The red boat docks at the south pier.', ''),
    ]);
    expect(latest.last.finalized, isFalse);
  });

  Future<RealtimeController> closedRow(
    FakeAudio audio,
    SocketFixture fixture,
    SpeechDetector detector, {
    bool confirmed = false,
  }) async {
    final live = controller(
      audio,
      fixture,
      SpeechProvider.gemini,
      detector: detector,
    )..cloudDirectTranslation = true;
    await live.start(
      microphone: true,
      system: false,
      language: 'en',
      targetLanguage: 'zh',
    );
    for (var ms = 0; ms < 31000; ms += 1000) {
      audio.events.add(frame(ms, ms + 1000, voice(16000)));
    }
    await until(() => audio.events.isEmpty);
    send(fixture.sockets.single, {
      'serverContent': {
        'inputTranscription': {'text': 'First sentence.'},
        'outputTranscription': {'text': '第一句。'},
        if (confirmed) 'generationComplete': true,
      },
    });
    await until(() => live.record!.lines.isNotEmpty);
    audio.events.add(frame(31000, 32500, Uint8List(48000)));
    await until(
      () =>
          live.record!.lines.single.transcriptionStatus ==
          (confirmed ? 'done' : 'streamed'),
    );
    return live;
  }

  test('Gemini finishes a closed bilingual row followed by music without an end signal', () async {
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
    });
    final audio = FakeAudio();
    final detector = sileroDetector(
      File('assets/models/ggml-silero-v5.1.2.bin').readAsBytesSync(),
    );
    final live = await closedRow(audio, fixture, detector, confirmed: true);
    // A sustained chord clears the volume gate, without a new spoken word.
    for (var i = 0; i < 25; i++) {
      final pcm = Uint8List(3200);
      final data = ByteData.sublistView(pcm);
      for (var j = 0; j < 1600; j++) {
        final t = (1600 * i + j) / 16000;
        final value = [
          220,
          277,
          330,
        ].fold<double>(0, (sum, hz) => sum + math.sin(2 * math.pi * hz * t));
        data.setInt16(j * 2, (1200 * value).round(), Endian.little);
      }
      final start = 32500 + i * 100;
      audio.events.add(frame(start, start + 100, pcm));
    }
    await until(() => audio.events.isEmpty);
    await live.stopAndSave();
    expect(live.records.single.status, 'finishing');
    await live.stop();
    final record = (await live.store.loadRecords()).single;
    expect(record.status, 'completed', reason: record.error);
    expect(record.error, isNull);
    expect(record.lines.single.translationStatus, 'done');
    expect(record.lines.single.endMs, 31000);
    expect(exporter.vtt(record), contains('First sentence.\n第一句。'));
  });

  test(
    'Gemini keeps a slow output-first reply after a duplicate end',
    () async {
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
        if (event['realtimeInput']?['audioStreamEnd'] != true) return;
        send(socket, {
          'serverContent': {'generationComplete': true},
        });
        Timer(const Duration(milliseconds: 4100), () {
          if (socket.readyState != WebSocket.open) return;
          send(socket, {
            'serverContent': {
              'interimInputTranscription': {'text': 'Send...'},
            },
          });
          send(socket, {
            'serverContent': {
              'outputTranscription': {'text': '明天发报告。'},
            },
          });
          // The old generation end repeats before playback finally ends.
          send(socket, {
            'serverContent': {'generationComplete': true},
          });
          send(socket, {
            'serverContent': {'turnComplete': true},
          });
          send(socket, {
            'serverContent': {
              'inputTranscription': {'text': 'Send the report tomorrow.'},
            },
          });
        });
      });
      final audio = FakeAudio();
      final live = await closedRow(
        audio,
        fixture,
        sileroDetector(
          File('assets/models/ggml-silero-v5.1.2.bin').readAsBytesSync(),
        ),
        confirmed: true,
      );
      audio.events.add(frame(32500, 35000, pcm16(syntheticVoice(2500))));
      await until(() => audio.events.isEmpty);
      await live.stop();
      final saved = (await live.store.loadRecords()).single;
      expect(saved.status, 'completed', reason: live.error);
      expect(saved.lines.first.endMs, 31000);
      expect(saved.lines.last.startMs, 32500);
      expect(saved.lines.last.text, 'Send the report tomorrow.');
      expect(saved.lines.map((l) => l.translation), ['第一句。', '明天发报告。']);
      expect(saved.lines.last.translationStatus, 'streamed');
      expect(exporter.vtt(saved), contains('明天发报告。'));
    },
  );

  test(
    'Gemini keeps waiting when text starts during a background-only drain',
    () async {
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
        if (event['realtimeInput']?['audioStreamEnd'] != true) return;
        void later(int ms, String side, String content) {
          Timer(Duration(milliseconds: ms), () {
            if (socket.readyState == WebSocket.open) {
              send(socket, {
                'serverContent': {
                  side: {'text': content},
                },
              });
            }
          });
        }

        later(2400, 'inputTranscription', 'Last.');
        later(4100, 'outputTranscription', '最后。');
      });
      final audio = FakeAudio();
      final live = await closedRow(
        audio,
        fixture,
        (_) async => Float32List(80),
      );
      audio.events.add(frame(32500, 35000, voice(40000)));
      await until(() => audio.events.isEmpty);
      await live.stop();
      final saved = (await live.store.loadRecords()).single;
      expect(saved.status, 'completed');
      expect(saved.lines.last.text, 'Last.');
      expect(saved.lines.last.translation, '最后。');
      expect(saved.lines.last.translationStatus, 'streamed');
    },
  );

  test('sound, missing text and output receipts stay separate', () async {
    final speech = pcm16(syntheticVoice(2500));
    final progress = GeminiTranslationProgress(
      sileroDetector(
        File('assets/models/ggml-silero-v5.1.2.bin').readAsBytesSync(),
      ),
    );
    progress.audio(speech, audible: true, inGap: false);
    await progress.beginDrain();
    progress.update(generationComplete: true);
    expect(
      progress.drain(Duration.zero, expired: true),
      GeminiDrain.incomplete,
    );
    // Model audio between two chunks of the same translation does not
    // imply that the source changed, even with a frame of background sound.
    progress.update(input: true, output: true);
    progress.audio(voice(1600), audible: true, inGap: false);
    progress.serviceActivity();
    progress.update(output: true, generationComplete: true);
    expect(progress.confirmed, isTrue);
    progress.textSettled();
    progress.audio(speech, audible: true, inGap: false);
    await progress.beginDrain();
    progress.update(turnComplete: true);
    expect(progress.confirmed, isTrue);
    expect(
      progress.drain(const Duration(seconds: 9), expired: false),
      GeminiDrain.waiting,
    );
    expect(
      progress.drain(const Duration(seconds: 10), expired: false),
      GeminiDrain.noText,
    );
    progress.serviceActivity();
    expect(
      progress.drain(const Duration(seconds: 12), expired: false),
      GeminiDrain.waiting,
    );
    // Its source can arrive after the matching output has been confirmed.
    progress.update(output: true, generationComplete: true);
    expect(
      progress.drain(Duration.zero, expired: true),
      GeminiDrain.incomplete,
    );
    progress.update(input: true);
    expect(progress.drained, isTrue);
    progress.update(output: true);
    expect(progress.confirmed, isFalse);
    expect(
      progress.drain(const Duration(seconds: 2), expired: false),
      GeminiDrain.settled,
    );

    // A second packet of the same suffix must not erase the source pause.
    progress.textSettled();
    progress.audio(voice(8000), audible: true, inGap: false);
    progress.update(output: true, continuation: true);
    progress.update(output: true);
    progress.audio(voice(1600), audible: true, inGap: false);
    progress.update(input: true);
    expect(
      progress.drain(Duration.zero, expired: true),
      GeminiDrain.incomplete,
    );
  });

  test(
    'an earlier translation in the same row cannot answer new input',
    () async {
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
        if (event['realtimeInput']?['audioStreamEnd'] == true) {
          send(socket, {
            'serverContent': {'generationComplete': true},
          });
          unawaited(socket.close(WebSocketStatus.normalClosure));
        }
      });
      final texts = <CloudLiveText>[];
      final live = CloudLive(
        provider: SpeechProvider.gemini,
        credentials: MemoryCredentials(),
        connect: fixture.connect,
        directTranslation: true,
        source: 'microphone',
        language: 'auto',
        targetLanguage: 'zh',
        onText: texts.add,
        onError: fail,
        drainTimeout: const Duration(milliseconds: 300),
      );
      await live.start();
      live.add(voice(16000), 0, 1000);
      live.handle({
        'serverContent': {
          'inputTranscription': {'text': 'First. '},
          'outputTranscription': {'text': '第一句。'},
        },
      });
      // The texts have rested for two seconds but the speaker has not.
      live.add(voice(32000), 1000, 3000);
      live.handle({
        'serverContent': {
          'inputTranscription': {'text': 'Unanswered.'},
        },
      });
      await expectLater(
        live.finish(),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            'cloudIncomplete',
          ),
        ),
      );
      expect(texts.last.text, 'First. Unanswered.');
      expect(texts.last.translation, '第一句。');
      expect(texts.last.finalized, isFalse);
    },
  );
}
