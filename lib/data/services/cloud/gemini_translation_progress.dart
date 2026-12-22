import 'dart:typed_data';

import 'package:altranscribe/data/services/audio/speech_detector.dart';
import 'package:altranscribe/data/services/cloud/gemini_audio_tail.dart';

enum GeminiDrain { waiting, settled, noText, incomplete }

/// Transport state for a single interpreter. A generation end describes
/// output, never the input it translates. Only the transcript knows which
/// text is outstanding. Only the session knows if any connection got text.
class GeminiTranslationProgress {
  GeminiTranslationProgress(this._detector);
  final SpeechDetector? _detector;

  GeminiAudioTail? _tail;
  int _audibleBytes = 0;
  bool _background = false, _speechStart = false, _modelActive = false;
  bool _turnPending = false;
  bool _draining = false, _endedDuringDrain = false;
  DateTime? lastActivity;

  // Mono PCM16 at 16 kHz. No amount of audio constitutes a missing translation.
  bool get hasAudio => _audibleBytes >= 32 * GeminiAudioTail.minimumMs;

  void audio(Uint8List pcm, {required bool audible, required bool inGap}) {
    if (audible) _audibleBytes += pcm.length;
    final detector = _detector;
    if (detector == null || _audibleBytes == 0 || inGap) return;
    (_tail ??= GeminiAudioTail(detector)).add(pcm);
  }

  void serviceActivity({
    required bool speechStart,
    required bool trailingPlayback,
  }) {
    // After a bilingual boundary, model audio alone must not restart the
    // wait on every packet. New speech, missing or unfinished text still
    // receive the usual budget, including late replies during the flush.
    if (_audibleBytes == 0 && (speechStart || trailingPlayback)) return;
    _speechStart |= speechStart;
    _modelActive |= !speechStart;
    lastActivity = DateTime.now();
  }

  void text({required bool output, required bool keepAudio}) {
    lastActivity = DateTime.now();
    if (output) _endedDuringDrain = false;
    if (keepAudio) return;
    _audibleBytes = 0;
    _tail = null;
    _background = _speechStart = _modelActive = false;
  }

  // A late turnComplete (or repeated generationComplete) cannot certify
  // fresh output while playback of the previous generation was pending.
  bool receipt({
    required bool generation,
    required bool turn,
    required bool output,
  }) {
    final accepted =
        (generation || turn) && (!_turnPending || (generation && output));
    if (generation) _turnPending = true;
    if (turn) _turnPending = false;
    if (accepted) _endedDuringDrain = _draining;
    return accepted;
  }

  Future<bool> backgroundOnly() async {
    final tail = _tail;
    if (_speechStart || tail == null) return false;
    final quiet = await tail.backgroundOnly();
    if (_tail == tail && !_speechStart) _background = quiet;
    return quiet;
  }

  Future<void> beginDrain() async {
    _draining = true;
    if (_tail != null) await backgroundOnly();
  }

  GeminiDrain drain(
    Duration quiet, {
    required bool expired,
    required bool missingText,
    required bool needsReview,
    required bool confirmed,
    required bool hasText,
  }) {
    // Interim text or a known missing side keeps the full provider budget.
    // Uncertain alignment of text already received cannot consume that budget.
    if (missingText) {
      return expired ? GeminiDrain.incomplete : GeminiDrain.waiting;
    }
    if (hasAudio || (_audibleBytes > 0 && (!hasText || _speechStart))) {
      // Give slow first text a chance even after trailing silence. Ongoing
      // model output renews this quiet interval, capped by the caller.
      final background = _background && !_speechStart && !_modelActive;
      final grace = Duration(seconds: background ? 3 : 5);
      if (!expired && quiet < grace) return GeminiDrain.waiting;
      return background ? GeminiDrain.settled : GeminiDrain.noText;
    }
    if (expired || (!needsReview && _endedDuringDrain && confirmed)) {
      return GeminiDrain.settled;
    }
    final grace = Duration(seconds: needsReview || _modelActive ? 5 : 2);
    return quiet >= grace ? GeminiDrain.settled : GeminiDrain.waiting;
  }

  void dispose() => _tail = null;
}
