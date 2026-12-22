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

  test(
    'Silero rejects spaced clicks but retains quiet speech across a long tail',
    () async {
      Future<bool> background(Float32List samples) {
        final tail = GeminiAudioTail(detect);
        final pcm = pcm16(samples);
        for (var start = 0; start < pcm.length; start += 3200) {
          tail.add(Uint8List.sublistView(pcm, start, start + 3200));
        }
        return tail.backgroundOnly();
      }

      final clicks = Float32List(40000);
      for (var offset = 1600; offset < clicks.length; offset += 8000) {
        for (var j = 0; j < 80; j++) {
          clicks[offset + j] = (j.isEven ? .2 : -.2) * (1 - j / 80);
        }
      }
      expect(await background(clicks), isTrue);
      expect(
        await background(speechWithPauses([1000, -30000], peak: .005)),
        isFalse,
      );
      expect(
        await background(speechWithPauses([-30000, 1000], peak: .005)),
        isFalse,
      );
    },
  );

  test('unknown or unexamined sound is not certified as background', () async {
    final busy = Completer<Float32List>();
    final delayed = GeminiAudioTail((_) => busy.future);
    final block = Uint8List(32000 * 30);
    delayed
      ..add(block)
      ..add(block);
    busy.complete(Float32List(1000));
    expect(await delayed.backgroundOnly(), isFalse);
    for (final detector in <SpeechDetector>[
      (_) async => throw StateError('unavailable'),
      (_) async => Float32List(0),
      (_) async => Float32List.fromList([double.nan]),
    ]) {
      final tail = GeminiAudioTail(detector)..add(Uint8List(16000));
      expect(await tail.backgroundOnly(), isFalse);
    }
  });
}
