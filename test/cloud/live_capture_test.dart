import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:altranscribe/data/services/cloud/cloud_live.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/files/transcript_export.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';
import 'cloud_session_test.dart' show until;
import 'cloud_test.dart' show MemoryCredentials, SocketFixture, send, voice;

RealtimeController controller(
  FakeAudio audio,
  SocketFixture fixture,
  SpeechProvider provider,
) {
  final live =
      RealtimeController(
          audio: audio,
          engine: FakeEngine(),
          store: MemoryStore(),
          catalog: FakeModelCatalog(),
          translator: FakeTranslator(),
          credentials: MemoryCredentials(),
          cloudSocketConnector: fixture.connect,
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

  for (final (earlySource, earlyTranslation, waitingFor) in [
    (true, false, 'the translation'),
    (false, false, 'both texts'),
    (false, true, 'the source'),
  ]) {
    test(
      'Gemini waits after a closed row for $waitingFor and keeps both translations separate',
      () async {
        final fixture = await SocketFixture.start((socket, event) {
          if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
          if (event['realtimeInput']?['audioStreamEnd'] == true) {
            // Later than the two seconds allowed for a complete bilingual row.
            Timer(const Duration(milliseconds: 2500), () {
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
        final live = controller(audio, fixture, SpeechProvider.gemini)
          ..cloudDirectTranslation = true;
        await live.start(
          microphone: true,
          system: false,
          language: 'en',
          targetLanguage: 'zh',
        );
        final socket = fixture.sockets.single;
        for (var ms = 0; ms < 31000; ms += 1000) {
          audio.events.add(frame(ms, ms + 1000, voice(16000)));
        }
        await until(() => audio.events.isEmpty);
        send(socket, {
          'serverContent': {
            'inputTranscription': {'text': 'First sentence.'},
            'outputTranscription': {'text': '第一句。'},
          },
        });
        await until(() => live.record!.lines.isNotEmpty);
        audio.events.add(frame(31000, 32500, Uint8List(48000)));
        await until(
          () => live.record!.lines.first.transcriptionStatus == 'done',
        );
        audio.events.add(frame(32500, 35000, voice(40000)));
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
