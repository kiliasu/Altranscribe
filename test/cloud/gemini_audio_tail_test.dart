import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:altranscribe/data/services/audio/speech_detector.dart';
import 'package:altranscribe/data/services/cloud/gemini_audio_tail.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/synthetic_voice.dart';

void main() {
  final detect = sileroDetector(
    File('assets/models/ggml-silero-v5.1.2.bin').readAsBytesSync(),
  );

  test('separated clicks do not require another translated sentence', () async {
    final tail = GeminiAudioTail(detect);
    for (var i = 0; i < 25; i++) {
      final samples = Float32List(1600);
      if (i % 5 == 1) {
        for (var j = 0; j < 80; j++) {
          samples[j] = (j.isEven ? .2 : -.2) * (1 - j / 80);
        }
      }
      tail.add(pcm16(samples));
    }
    expect(await tail.backgroundOnly(), isTrue);
  });

  test(
    'speech is remembered across a long tail, including a quiet word at Stop',
    () async {
      for (final parts in [
        [1000, -30000],
        [-30000, 1000],
      ]) {
        final pcm = pcm16(speechWithPauses(parts, peak: .005));
        final tail = GeminiAudioTail(detect);
        for (var start = 0; start < pcm.length; start += 3200) {
          tail.add(Uint8List.sublistView(pcm, start, start + 3200));
        }
        expect(await tail.backgroundOnly(), isFalse);
      }
    },
  );

  test(
    'an unavailable or invalid detector leaves the normal deadline intact',
    () async {
      for (final detector in <SpeechDetector>[
        (_) async => throw StateError('unavailable'),
        (_) async => Float32List(0),
        (_) async => Float32List.fromList([double.nan]),
      ]) {
        final tail = GeminiAudioTail(detector)..add(Uint8List(16000));
        expect(await tail.backgroundOnly(), isFalse);
      }
    },
  );

  test(
    'detector backlog cannot discard unseen words or build a queue',
    () async {
      final pending = Completer<Float32List>();
      var calls = 0;
      final tail = GeminiAudioTail((pcm) {
        calls++;
        return pending.future;
      });
      final second = Uint8List(32000);
      for (var i = 0; i < 120; i++) {
        tail.add(second);
      }
      pending.complete(Float32List(1000));
      expect(await tail.backgroundOnly(), isFalse);
      expect(calls, 1);
    },
  );
}
