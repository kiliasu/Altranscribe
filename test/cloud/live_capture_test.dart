import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:altranscribe/data/services/cloud/cloud_live.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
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

  test('Gemini late translation stays with the closed row across silence and a brief noise', () async {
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
    await until(() => live.record!.lines.single.transcriptionStatus == 'done');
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

  for (final (earlySource, earlyTranslation, speech, waitingFor) in [
    (true, false, false, 'the translation'),
    (false, false, false, 'both texts'),
    (false, true, false, 'the source'),
    (false, false, true, 'a late pair after speech'),
  ]) {
    test(
      'Gemini waits after a closed row for $waitingFor and keeps both translations separate',
      () async {
        final fixture = await SocketFixture.start((socket, event) {
          if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
          if (event['realtimeInput']?['audioStreamEnd'] == true) {
            // Later than the two seconds allowed for a complete bilingual row.
            Timer(Duration(milliseconds: speech ? 4100 : 2500), () {
              if (socket.readyState == WebSocket.open) {
                send(socket, {
                  'serverContent': {
                    if (!earlySource)
                      'inputTranscription': {
                        'text': 'Send the report tomorrow.',
                      },
                    if (!earlyTranslation)
                      'outputTranscription': {'text': '明天发报告。'},
                  },
                });
              }
            });
          }
        });
        final audio = FakeAudio();
        // A negative result allows a short drain. A spoken tail still gets
        // the full deadline when both texts are late.
        final live = await closedRow(
          audio,
          fixture,
          speech
              ? sileroDetector(
                  File('assets/models/ggml-silero-v5.1.2.bin')
                      .readAsBytesSync(),
                )
              : (_) async => Float32List(80),
        );
        final socket = fixture.sockets.single;
        final tail = speech ? pcm16(syntheticVoice(2500)) : voice(40000);
        audio.events.add(frame(32500, 35000, tail));
        await until(() => audio.events.isEmpty);
        if (earlySource || earlyTranslation) {
          final before = live.transcriptRevision;
          send(socket, {
            'serverContent': {
              if (earlySource)
                'inputTranscription': {'text': 'Send the report tomorrow.'},
              if (earlyTranslation) 'outputTranscription': {'text': '明天发报告。'},
            },
          });
          await until(() => live.transcriptRevision != before);
          expect(live.record!.lines.first.translation, '第一句。');
          expect(live.record!.lines, hasLength(2));
        }
        await live.stop();
        final saved = (await live.store.loadRecords()).single;
        expect(saved.status, 'completed', reason: live.error);
        expect(saved.lines.first.endMs, 31000);
        expect(saved.lines.last.startMs, 32500);
        expect(saved.lines.last.text, 'Send the report tomorrow.');
        expect(saved.lines.map((line) => line.translation), ['第一句。', '明天发报告。']);
        expect(saved.lines.last.translationStatus, 'streamed');
        expect(exporter.vtt(saved), contains('明天发报告。'));
      },
    );
  }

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

  for (final inputLate in [false, true]) {
    test(
      'Gemini completion applies to the output it followed (late input: $inputLate)',
      () async {
        final fixture = await SocketFixture.start((socket, event) {
          if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
          if (event['realtimeInput']?['audioStreamEnd'] == true &&
              socket.readyState == WebSocket.open) {
            send(socket, {
              'serverContent': {
                if (inputLate)
                  'inputTranscription': {'text': 'Remember the map.'}
                else
                  'outputTranscription': {'text': '带地图。'},
              },
            });
          }
        });
        final texts = <CloudLiveText>[];
        final live = CloudLive(
          provider: SpeechProvider.gemini,
          credentials: MemoryCredentials(),
          connect: fixture.connect,
          directTranslation: true,
          source: 'system',
          language: 'en',
          targetLanguage: 'zh',
          onText: texts.add,
          onError: fail,
        );
        addTearDown(live.cancel);
        await live.start();
        live.add(voice(16000), 0, 1000);
        final finishing = live.finish();
        // During the trailing silence: a confirmation precedes the next
        // output, or covers the whole translation before its source arrives.
        live.handle({
          'serverContent': {
            if (inputLate) 'outputTranscription': {'text': '记得带地图。'},
            'generationComplete': true,
          },
        });
        if (!inputLate) {
          live.handle({
            'serverContent': {
              'inputTranscription': {'text': 'Remember the map.'},
              'outputTranscription': {'text': '记得'},
            },
          });
        }
        await finishing;
        expect(texts.last.finalized, isTrue);
        expect(texts.last.text, 'Remember the map.');
        expect(texts.last.translation, '记得带地图。');
        expect(texts.last.serverConfirmed, inputLate);
      },
    );
  }

  test('Gemini cannot confirm a row still missing its translation', () async {
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
      if (event['realtimeInput']?['audioStreamEnd'] == true) {
        send(socket, {
          'serverContent': {
            'inputTranscription': {'text': 'Unanswered.'},
            'generationComplete': true,
          },
        });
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
    expect(texts.single.text, 'Unanswered.');
    expect(texts.single.finalized, isFalse);
  });
}
