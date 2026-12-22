import 'dart:typed_data';

import 'package:altranscribe/data/services/audio/speech_detector.dart';

/// Audio before the first text or after a bilingual phrase. Energy alone
/// cannot tell typing or music from speech. Each source and connection
/// keeps its own buffer until the next text or the end of capture.
class GeminiAudioTail {
  GeminiAudioTail(this._detect);
  final SpeechDetector _detect;

  static const minimumMs = 300;
  static const _windowMs = 32;

  // Mono PCM16, 16 kHz. Keep at most one scan and one pending block. Most
  // rows receive text quickly and discard the buffer without any inference.
  static const _second = 16000 * 2;
  static const _block = 30 * _second;
  final _pending = BytesBuilder();
  Future<void>? _scan;
  Future<bool>? _assessment;
  bool _possibleSpeech = false;

  void add(Uint8List pcm) {
    assert(_assessment == null);
    if (_possibleSpeech) return;
    if (pcm.length > _block) {
      _keepWaiting();
      return;
    }
    _pending.add(pcm);
    if (_pending.length < _block) return;
    if (_scan != null) {
      // Never queue audio behind a slow detector or skip an unexamined word.
      _keepWaiting();
      return;
    }
    final block = _pending.takeBytes();
    // Let the next scan hear a word spanning the boundary.
    _pending.add(Uint8List.sublistView(block, block.length - _second));
    _scan = _check(block).whenComplete(() {
      _scan = null;
    });
  }

  void _keepWaiting() {
    _possibleSpeech = true;
    _pending.clear();
  }

  Future<void> _check(Uint8List pcm) async {
    try {
      final scores = await _detect(pcm);
      if (scores.isEmpty) return _keepWaiting();
      // Each Silero window spans 32 ms. Protect even a short, confident
      // word. Weaker evidence should persist for the same 300 ms as the
      // energy gate, since a musical attack can light up a few windows.
      var duration = 0;
      for (final p in scores) {
        duration = p >= .5 ? duration + _windowMs : 0;
        if (!p.isFinite || p < 0 || p >= .95 || duration >= minimumMs) {
          return _keepWaiting();
        }
      }
    } catch (_) {
      // An unavailable detector cannot rule out speech.
      _keepWaiting();
    }
  }

  /// Seals this buffer. A late translation and Stop can both need the
  /// result, even though the scan consumes the remaining bytes.
  Future<bool> backgroundOnly() => _assessment ??= _finish().timeout(
    const Duration(seconds: 2),
    onTimeout: () => false,
  );

  Future<bool> _finish() async {
    await _scan;
    if (_possibleSpeech || _pending.isEmpty) return false;
    // Give a word at the boundary a little following silence in the detector.
    _pending.add(Uint8List(10 * _windowMs * _second ~/ 1000));
    await _check(_pending.takeBytes());
    return !_possibleSpeech;
  }
}
