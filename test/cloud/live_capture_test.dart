import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:altranscribe/data/models/transcript_record.dart';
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
      {'type': 'gap', 'source': 'microphone', 'endMs': 1000},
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
    final gap = saved.captureGaps.single;
    expect((gap.source, gap.issue, gap.atMs), ('microphone', 'audioGap', 1000));
    expect(live.warning, isNull);
  });

  test('Gemini keeps delayed output with its source window and resumes after a joint reply', () async {
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
      if (event['realtimeInput']?['audioStreamEnd'] == true) {
        send(socket, {
          'serverContent': {
            'outputTranscription': {'text': '在308号柜台见'},
          },
        });
      }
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
      drainTimeout: const Duration(milliseconds: 600),
    );
    addTearDown(live.cancel);
    await live.start();
    expect(fixture.requested.single.hasQuery, isFalse);
    expect(fixture.requested.single.port, 443);
    expect(fixture.headers.single['x-goog-api-key']?.isNotEmpty, isTrue);

    void input(String text) => live.handle({
      'serverContent': {
        'inputTranscription': {'text': text},
      },
    });

    void source(int at, String text, {String? delayed}) {
      live.add(voice(16000), at, at + 1000);
      if (delayed != null) {
        live.handle({
          'serverContent': {
            'outputTranscription': {'text': delayed},
          },
        });
      }
      input(text);
    }

    void translation(String text, {bool end = true}) {
      live.handle({
        'serverContent': {
          'outputTranscription': {'text': text},
        },
      });
      if (end) {
        live.handle({
          'serverContent': {'turnComplete': true},
        });
      }
    }

    void pause(int at) => live.add(Uint8List(32000), at, at + 1000);

    // A long wait and the explicit Pause frame add no time to a cue.
    live.add(voice(16000), 0, 1000);
    live.add(Uint8List(32000 * 45), 1000, 46000);
    source(46000, 'Amber');
    translation('琥珀号');
    // The final input delta can arrive after the output receipt, even
    // across a pause. The trailing word is still part of this source.
    live.add(Uint8List(32000), 47000, 47000);
    input(' train.');
    // The next rendering can also lead the next source during continuous speech.
    live.add(voice(16000), 47000, 48000);
    live.handle({
      'serverContent': {
        'interimInputTranscription': {'text': 'Change'},
      },
    });
    translation('换乘地铁');
    input('Change trains.');
    live.add(Uint8List(32000), 48000, 48000);

    // A receipt for the bus follows the boat source. Neither the receipt
    // nor a matching number of sentences resolves this boundary.
    source(48000, 'Blue bus.');
    pause(49000);
    source(50000, 'Red boat.');
    translation('蓝色巴士。');
    pause(51000);
    source(52000, 'Board tram 42.');
    translation('红船。');
    pause(53000);
    source(54000, 'Flight 75 is late.');
    translation('乘坐42路电车。');
    translation('75航班延误');
    pause(55000);

    source(56000, 'Dock 18 closed.');
    pause(57000);
    source(58000, 'Ask Alice about the east gate.');
    translation('18号码头关闭，请向爱丽丝询问东门。', end: false);
    pause(59000);
    // The complete suffix arrives as one packet after an internal pause.
    // This cue must still cover the second run without taking the next one.
    live.add(voice(4800), 60000, 60300);
    input('Feed');
    live.add(Uint8List(12800), 60300, 60700);
    live.add(voice(4800), 60700, 61000);
    input(' the cat.');
    translation('喂猫。');
    pause(61000);
    source(62000, 'Send Dr. Lee to example.com.');
    translation('请李医生访问 example.com。');
    pause(63000);
    source(64000, 'Hmm.');
    pause(65000);

    // No completion. The last fragment arrives during the next utterance,
    // before its transcript. The next translation takes the same route.
    source(66000, 'Open the gate.');
    translation('请把', end: false);
    pause(67000);
    source(68000, 'Check the map.', delayed: '门打开。');
    pause(69000);
    source(70000, 'Close the curtains.', delayed: '查看地图。');
    translation('拉上', end: false);
    live.handle({
      'serverContent': {'interrupted': true},
    });
    live.handle({
      'serverContent': {'turnComplete': true},
    });
    pause(71000);
    source(72000, 'Meet at desk 308.');
    await live.finish();
    expect(
      rows.values.map(
        (t) => (
          t.startMs,
          t.endMs,
          t.text,
          t.translation,
          t.alignmentUncertain,
          t.serverConfirmed,
        ),
      ),
      [
        (46000, 47000, 'Amber train.', '琥珀号', false, true),
        (47000, 48000, 'Change trains.', '换乘地铁', false, true),
        (48000, 51000, 'Blue bus. Red boat.', '蓝色巴士。 红船。', true, false),
        (52000, 53000, 'Board tram 42.', '乘坐42路电车。', false, true),
        (54000, 55000, 'Flight 75 is late.', '75航班延误', false, true),
        (
          56000,
          59000,
          'Dock 18 closed. Ask Alice about the east gate.',
          '18号码头关闭，请向爱丽丝询问东门。',
          true,
          false,
        ),
        (60000, 61000, 'Feed the cat.', '喂猫。', false, true),
        (62000, 63000, 'Send Dr. Lee to example.com.', '请李医生访问 example.com。', false, true),
        (64000, 65000, 'Hmm.', '', true, false),
        (66000, 67000, 'Open the gate.', '请把门打开。', true, false),
        // The translation starts during a third utterance. A full reply
        // there could also be leading that source. Keep the text and clock
        // intact, but don't silently pass this pairing as settled.
        (68000, 69000, 'Check the map.', '查看地图。', true, false),
        (70000, 71000, 'Close the curtains.', '拉上', true, false),
        (72000, 73000, 'Meet at desk 308.', '在308号柜台见', false, false),
      ],
    );
    expect(rows.values.every((r) => r.finalized), isTrue);
  });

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
    late('出发');
    // The output turn ends without punctuation. A subsequent rendering
    // cannot still be a suffix of that turn.
    live.handle({
      'serverContent': {'generationComplete': true},
    });
    live.handle({
      'serverContent': {'turnComplete': true},
    });
    late('红船停在南码头。');
    live.handle({
      'serverContent': {'turnComplete': true},
    });
    live.add(Uint8List(32000), 37800, 38800);
    live.add(voice(16000), 38800, 39800);
    live.handle({
      'serverContent': {
        'inputTranscription': {'text': 'The last train is cancelled.'},
      },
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
      (33500, 34500, 'The blue bus leaves from the west gate.', '蓝色巴士从西门出发'),
      (36800, 37800, 'The red boat docks at the south pier.', '红船停在南码头。'),
      (38800, 39800, 'The last train is cancelled.', ''),
    ]);
    expect(latest.last.finalized, isFalse);
  });

  Future<RealtimeController> closedRow(
    FakeAudio audio,
    SocketFixture fixture,
    SpeechDetector detector,
  ) async {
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
        'generationComplete': true,
      },
    });
    await until(() => live.record!.lines.isNotEmpty);
    audio.events.add(frame(31000, 32500, Uint8List(48000)));
    await until(() => live.record!.lines.single.transcriptionStatus == 'done');
    return live;
  }

  test(
    'Gemini distinguishes trailing music from a wholly unanswered recording',
    () async {
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
      });
      final audio = FakeAudio();
      final detector = sileroDetector(
        File('assets/models/ggml-silero-v5.1.2.bin').readAsBytesSync(),
      );
      final live = await closedRow(audio, fixture, detector);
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
      expect(record.hasUnansweredAudio, isFalse);
      expect(record.lines.single.endMs, 31000);
      expect(exporter.vtt(record), contains('First sentence.\n第一句。'));

      // Start again against the same silent provider. No usable text was
      // received in this recording, so the previous success cannot mask it.
      await live.start(
        microphone: true,
        system: false,
        language: 'en',
        targetLanguage: 'zh',
      );
      audio.events.add(frame(0, 2500, pcm16(syntheticVoice(2500))));
      await until(() => audio.events.isEmpty);
      await live.stop();
      final saved = await live.store.loadRecords();
      final missing = saved.singleWhere((item) => item.id != record.id);
      expect((missing.status, missing.error), ('error', 'cloudIncomplete'));
      expect(missing.lines, isEmpty);
    },
  );

  test('Gemini transcription misses unanswered speech, not noise', () async {
    final detector = sileroDetector(
      File('assets/models/ggml-silero-v5.1.2.bin').readAsBytesSync(),
    );
    final random = math.Random(7);
    // The noise of a room, well above the volume that counts as voice.
    final room = pcm16(
      Float32List.fromList([
        for (var i = 0; i < 40000; i++) (random.nextDouble() - .5) * .014,
      ]),
    );
    final speech = pcm16(syntheticVoice(2500));
    // A second stretch of sound follows a sentence that was answered. The
    // service never says anything more.
    Future<TranscriptRecord> record(List<Uint8List> sound) async {
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
      });
      final audio = FakeAudio();
      final live = controller(
        audio,
        fixture,
        SpeechProvider.gemini,
        detector: detector,
      )..cloudDirectTranslation = false;
      await live.start(microphone: true, system: false, language: 'en');
      for (final (i, pcm) in sound.indexed) {
        audio.events.add(frame(i * 2500, i * 2500 + 2500, pcm));
        await until(() => audio.events.isEmpty);
        if (i > 0 || sound.length == 1) continue;
        send(fixture.sockets.single, {
          'serverContent': {
            'inputTranscription': {'text': 'Good morning, everyone.'},
            'generationComplete': true,
          },
        });
        await until(() => live.record!.lines.isNotEmpty);
      }
      final clock = Stopwatch()..start();
      await live.stop();
      expect(clock.elapsed, lessThan(const Duration(seconds: 7)));
      return (await live.store.loadRecords()).single;
    }

    final [noise, more, alone] = await Future.wait([
      record([speech, room]),
      record([speech, speech]),
      record([speech]),
    ]);
    expect((noise.status, noise.error), ('completed', null));
    expect(noise.lines.single.text, 'Good morning, everyone.');
    expect(noise.hasUnansweredAudio, isFalse);
    expect((more.status, more.error), ('completed', null));
    expect(more.hasUnansweredAudio, isTrue);
    expect((alone.status, alone.error), ('error', 'cloudIncomplete'));
    expect(alone.lines, isEmpty);
  });

  test('a stop after a cough heard as a word is no error', () async {
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
      if (event['realtimeInput']?['audioStreamEnd'] != true) return;
      send(socket, {
        'serverContent': <String, Object?>{},
        'voiceActivity': {'type': 'ACTIVITY_END'},
      });
    });
    final audio = FakeAudio();
    final live = controller(audio, fixture, SpeechProvider.gemini)
      ..cloudDirectTranslation = false;
    await live.start(
      microphone: true,
      system: false,
      language: 'en',
      targetLanguage: 'zh',
    );
    for (final (i, content) in [
      {
        'inputTranscription': {'text': 'Good morning, everyone.'},
        'generationComplete': true,
      },
      {
        'interimInputTranscription': {'text': 'Hm'},
      },
    ].indexed) {
      audio.events.add(frame(i * 1000, i * 1000 + 1000, voice(16000)));
      await until(() => audio.events.isEmpty);
      send(fixture.sockets.single, {'serverContent': content});
      await until(() => live.record!.lines.length == i + 1);
    }
    expect(live.record!.lines.last.transcriptionStatus, 'partial');
    final clock = Stopwatch()..start();
    await live.stop();
    expect(clock.elapsed, lessThan(const Duration(seconds: 6)));
    final record = (await live.store.loadRecords()).single;
    expect((record.status, record.error), ('completed', null));
    expect(record.lines.map((line) => line.text), [
      'Good morning, everyone.',
      'Hm',
    ]);
    expect(record.lines.map((line) => line.transcriptionStatus).toSet(), {
      'done',
    });
    expect(
      record.lines.every((line) => line.translation?.isNotEmpty == true),
      isTrue,
    );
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
}
