// A single offline developer replay, outside the regular test suite.
// Use the audio clock for the conversation and wall time for Stop.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:altranscribe/data/repositories/record_store.dart';
import 'package:altranscribe/data/services/audio/speech_detector.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/files/transcript_export.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/cloud/cloud_test.dart' show MemoryCredentials;
import '../test/support/fakes.dart';
import 'gemini_debug.dart' show enableGeminiTrace;
import 'trace_fixture.dart';

class _Replay extends Stream<dynamic> implements WebSocket {
  _Replay(this.input);
  final TraceFixture input;
  final _messages = StreamController<dynamic>(sync: true);
  int sent = 0, next = 0;
  Timer? _tail;

  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _messages.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  int get readyState => _messages.isClosed ? WebSocket.closed : WebSocket.open;
  @override
  set pingInterval(Duration? value) {}

  @override
  void add(dynamic message) {
    final packet = jsonDecode(message as String) as Map;
    if (packet.containsKey('setup')) {
      _sendThrough(0);
    } else if (packet['realtimeInput']?['audio'] != null) {
      final bytes = base64Decode(
        packet['realtimeInput']['audio']['data'] as String,
      );
      sent += bytes.length;
      _sendThrough(sent ~/ 32);
    } else if (packet['realtimeInput']?['audioStreamEnd'] == true) {
      final clock = Stopwatch()..start();
      void sendRemaining() {
        final ms = sent ~/ 32 + clock.elapsedMilliseconds;
        _sendThrough(ms);
        if (next < input.frames.length) {
          _tail = Timer(
            Duration(milliseconds: input.frames[next].ms - ms),
            sendRemaining,
          );
        }
      }

      sendRemaining();
    }
  }

  void _sendThrough(int ms) {
    while (next < input.frames.length && input.frames[next].ms <= ms) {
      _messages.add(input.frames[next++].data);
    }
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    _tail?.cancel();
    await _messages.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

String _flat(String text) => text.replaceAll(RegExp(r'\s+'), '');

void main() {
  final path = Platform.environment['ALTRANSCRIBE_GEMINI_REPLAY'];
  test(
    'replay one Gemini conversation, reopen and export',
    () async {
      enableGeminiTrace();
      final fixture = TraceFixture(path!);
      final socket = _Replay(fixture);
      final audio = FakeAudio();
      final dir = await Directory.systemTemp.createTemp('altranscribe-replay-');
      addTearDown(() => dir.delete(recursive: true));
      final store = RecordStore(dir);
      await store.initialize();
      final controller =
          RealtimeController(
              audio: audio,
              engine: FakeEngine(),
              credentials: MemoryCredentials(),
              catalog: FakeModelCatalog(),
              translator: FakeTranslator(),
              store: store,
              speechDetector: sileroDetector(
                File('assets/models/ggml-silero-v5.1.2.bin').readAsBytesSync(),
              ),
              cloudSocketConnector: (_, _) async => socket,
            )
            ..initialized = true
            ..speechProvider = SpeechProvider.gemini
            ..generateSummary = false
            ..cloudDirectTranslation = true;
      addTearDown(controller.dispose);
      await controller.start(
        microphone: false,
        system: true,
        language: 'en',
        targetLanguage: 'zh',
      );
      expect(controller.phase, SessionPhase.listening);
      for (var i = 0; i < fixture.pcm.length; i += 3200) {
        final end = min(fixture.pcm.length, i + 3200);
        audio.events.add({
          'type': 'frame',
          'source': 'system',
          'startMs': i ~/ 32,
          'endMs': end ~/ 32,
          'pcm': Uint8List.sublistView(fixture.pcm, i, end),
        });
      }
      await controller.stop();
      final record = (await RecordStore(dir).loadRecords()).single;
      final subtitle = File('${dir.path}/replay.vtt');
      const exporter = TranscriptExporter(ExportLabels());
      await subtitle.writeAsString(exporter.vtt(record), flush: true);
      final vtt = await subtitle.readAsString();
      expect(
        fixture.onlyAudioRemains(socket.next),
        isTrue,
        reason: 'Unconsumed non-audio message after Stop',
      );
      final lines = record.lines;
      expect(
        _flat(lines.map((l) => l.text).join()) ==
            _flat(fixture.source.toString()),
        isTrue,
        reason: 'Source track changed',
      );
      expect(
        _flat(lines.map((l) => l.translation ?? "").join()) ==
            _flat(fixture.target.toString()),
        isTrue,
        reason: 'Target track changed',
      );
      final manifest = File('$path.expected.json');
      final expected = manifest.existsSync()
          ? jsonDecode(await manifest.readAsString()) as Map
          : null;
      expect(record.status, expected?['status'] ?? 'completed');
      if (expected != null) {
        final rows = expected['lines'] as List;
        expect(lines.length, rows.length);
        for (final (i, row) in rows.indexed) {
          final line = lines[i];
          final actual = [
            line.startMs,
            line.endMs,
            line.text,
            line.translation,
            line.translationStatus,
          ];
          expect(
            jsonEncode(actual) == jsonEncode(row),
            isTrue,
            reason: 'Cue ${i + 1}',
          );
        }
      }
      final cues = vtt.trimRight().split('\n\n');
      expect(cues.first == 'WEBVTT', isTrue);
      expect(cues.length, lines.length + 1);
      for (final (i, line) in lines.indexed) {
        String time(int ms) =>
            Duration(milliseconds: ms)
                .toString()
                .padLeft(15, '0')
                .substring(0, 12);
        final content = [line.text, line.translation ?? '']
            .where((s) => s.trim().isNotEmpty)
            .map(
              (s) =>
                  const HtmlEscape(HtmlEscapeMode.element)
                      .convert(s.trim().replaceAll(RegExp(r'\s*\n\s*'), ' ')),
            )
            .join('\n');
        final timing =
            '${time(line.startMs)} --> ${time(line.endMs > line.startMs ? line.endMs : line.startMs + 1000)}';
        expect(
          cues[i + 1] == '${i + 1}\n$timing\n$content',
          isTrue,
          reason: 'Subtitle ${i + 1}',
        );
      }
      // ignore: avoid_print
      print(
        'Replayed ${socket.next}/${fixture.frames.length} packets (${fixture.frames.length - socket.next} playback-only after close), ${lines.length} cues, ${lines.where((l) => l.translationStatus == 'unaligned').length} for review. Exact reference supplied: ${expected != null}.',
      );
    },
    skip: path == null || path.isEmpty,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
