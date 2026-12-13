import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:altranscribe/data/services/files/silero_vad.dart';

/// Speech probabilities for 16-bit mono 16 kHz audio, one per 512 samples.
typedef SpeechDetector = Future<Float32List> Function(Uint8List pcm);

/// Silero, run in a background isolate on the bundled ggml model. Quiet
/// recordings are raised to speech level first: the detector hears little in
/// a distant lecture at its recorded level.
SpeechDetector sileroDetector(Uint8List model) =>
    (pcm) => Isolate.run(() => _detect(model, pcm));

Float32List _detect(Uint8List model, Uint8List pcm) {
  final data = ByteData.sublistView(pcm);
  final samples = Float32List(pcm.length ~/ 2);
  var energy = 0.0;
  for (var i = 0; i < samples.length; i++) {
    final value = data.getInt16(2 * i, Endian.little) / 32768;
    samples[i] = value;
    energy += value * value;
  }
  final rms = samples.isEmpty ? 0.0 : math.sqrt(energy / samples.length);
  final gain = rms <= 0 ? 1.0 : (0.06 / rms).clamp(1.0, 40.0);
  if (gain > 1) {
    for (var i = 0; i < samples.length; i++) {
      samples[i] = (samples[i] * gain).clamp(-1.0, 1.0);
    }
  }
  return SileroVad.parse(model).probabilities(samples);
}
