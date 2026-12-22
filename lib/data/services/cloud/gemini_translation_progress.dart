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

  // The service works through what it hears a second at a time, a little
  // behind, and each time reports on the input and then on the output,
  // without words when there are none. A report that comes this long after
  // the last sound, plus the time a message takes to and fro and the service
  // is still at work on what it was given, is about the silence that follows.
  static const _reportLag = Duration(milliseconds: 1400);
  final _silence = Stopwatch();
  Duration _delay = Duration.zero;
  bool get pastSpeech => _silence.elapsed > _reportLag + _delay;

  // The last words come with the first or the second report after the last
  // sound. One that a slow network has held up can't be told by its time, but
  // by its number.
  static const _firstLateReport = 3;

  /// Set once a report without words shows that this service sends them.
  bool reports = false;
  bool _inputDone = false;
  int _inputReports = 0, _emptyOutputs = 0;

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

  /// [delay] is what a message takes to and fro, and the time the service will
  /// be at work on the sound it was given.
  Future<void> beginDrain(Duration delay) async {
    _draining = true;
    _delay = delay;
    _silence.start();
    if (_tail != null) await backgroundOnly();
  }

  /// What a message says of each track: its words, an empty text when there
  /// were none, or null when it is not about that track.
  void report({
    required String? input,
    required String? output,
    required bool pastSpeech,
  }) {
    final heard = input?.trim().isNotEmpty == true;
    final said = output?.trim().isNotEmpty == true;
    reports |= (input != null && !heard) || (output != null && !said);
    if (_draining && input != null) _inputReports++;
    if (heard) {
      _inputDone = false;
    } else if (input != null &&
        pastSpeech &&
        _inputReports >= _firstLateReport) {
      _inputDone = true;
    }
    if (heard || said) {
      _emptyOutputs = 0;
    } else if (output != null && _inputDone) {
      _emptyOutputs++;
    }
  }

  /// The input has no words left, and after that the output has reported none
  /// either, so many times.
  bool heardOut({required int emptyOutputs}) =>
      _inputDone && _emptyOutputs >= emptyOutputs;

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
