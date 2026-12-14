import 'dart:typed_data';

import 'package:altranscribe/data/services/audio/speech_detector.dart';
import 'package:altranscribe/data/services/cloud/gemini_audio_tail.dart';

enum GeminiDrain { waiting, settled, noText, incomplete }

/// One interpreter connection. A display row can contain several phrases.
/// Only the provider can supply either text or confirm the latest output.
class GeminiTranslationProgress {
  GeminiTranslationProgress(this._detector);
  final SpeechDetector? _detector;
  bool _input = false, _output = false, _interim = false;
  bool _confirmed = false, _turnPending = false, _textSettled = false;
  bool _draining = false, _confirmedDuringDrain = false;
  int _audibleBytes = 0;
  GeminiAudioTail? _tail;
  bool _background = false, _serviceActive = false, _heardSpeech = false;
  bool _continuedAcrossAudio = false;

  bool get paired => _input && _output && !_interim;
  bool get confirmed => paired && _confirmed;
  bool get _oneSided => _interim || _input != _output;
  bool get _unanswered => !_input && !_output && _audibleBytes > 0;
  bool get incomplete =>
      _oneSided || (_unanswered && (!_background || _serviceActive));
  // Mono PCM16 at 16 kHz.
  bool get hasAudio => _audibleBytes >= 32 * GeminiAudioTail.minimumMs;
  bool get mayStartWithOutput =>
      paired && (_textSettled || _confirmed) && hasAudio;
  bool get drained => confirmed && _confirmedDuringDrain && !hasAudio;

  void audio(Uint8List pcm, {required bool audible, required bool inGap}) {
    if (audible) _audibleBytes += pcm.length;
    // A connection may retire before the first word of a meeting. Keep
    // the same bounded audio evidence before and after a bilingual phrase.
    // Never let local inference clear actual one-sided text.
    final detector = _detector;
    if (_oneSided || detector == null || _audibleBytes == 0 || inGap) return;
    (_tail ??= GeminiAudioTail(detector)).add(pcm);
  }

  void textSettled() => _textSettled = true;

  // Provisional output was resolved as a suffix of an earlier phrase.
  // Keep the current source (possibly interim) and any outstanding turn.
  void detachOutput() {
    _output = _confirmed = _confirmedDuringDrain = false;
    _textSettled = _continuedAcrossAudio = false;
  }

  // Model audio can be part of an output already in progress. It may
  // extend the wait for text but must never begin a new translation.
  void serviceActivity({bool speechStart = false}) {
    if (_audibleBytes == 0) return;
    _serviceActive = true;
    _heardSpeech |= speechStart;
  }

  // Playback can delay a turn end. Until it arrives, a bare repeat of the
  // generation end (or its turn end) cannot certify newer output.
  bool acceptsEnd({
    required bool generation,
    required bool turn,
    required bool output,
  }) => (generation || turn) && (!_turnPending || (generation && output));

  void update({
    bool input = false,
    bool output = false,
    bool interim = false,
    bool startsRow = false,
    bool continuation = false,
    bool generationComplete = false,
    bool turnComplete = false,
  }) {
    if (input || output || interim) {
      // Text can come to rest even during continuous speech. Don't let an
      // earlier pair in the display row supply the missing counterpart.
      final resumed =
          (_textSettled || _confirmed) &&
          (hasAudio || (input && (_audibleBytes > 0 || _continuedAcrossAudio)));
      if (startsRow || (paired && (interim || (resumed && !continuation)))) {
        _input = _output = _confirmed = _confirmedDuringDrain = false;
      }
      _input |= input;
      _output |= output;
      _interim = !input && (interim || _interim);
      if (output) _confirmed = _confirmedDuringDrain = false;
      // A delayed translation does not restart the source's pause.
      if (continuation || (_textSettled && paired && !input && !interim)) {
        _textSettled = true;
        _continuedAcrossAudio |= hasAudio;
      } else {
        _textSettled = _continuedAcrossAudio = false;
      }
      _serviceActive = _heardSpeech = false;
      _audibleBytes = 0;
      _tail = null;
      _background = false;
    }
    if (_output &&
        acceptsEnd(
          generation: generationComplete,
          turn: turnComplete,
          output: output,
        )) {
      _confirmed = true;
      _confirmedDuringDrain = _draining;
    }
    if (generationComplete) _turnPending = true;
    if (turnComplete) _turnPending = false;
  }

  Future<bool> backgroundOnly() async {
    final tail = _tail;
    if (_heardSpeech || tail == null) return false;
    final quiet = await tail.backgroundOnly();
    if (_tail == tail) _background = quiet;
    return quiet;
  }

  Future<void> beginDrain() async {
    _draining = true;
    if (_tail != null && (hasAudio || _unanswered)) await backgroundOnly();
  }

  /// With no new text a voice-like sound could be TV, or a real last word.
  /// Reserve ten seconds after stream end for a slow first response. Once
  /// either text starts, the full provider deadline protects the other.
  GeminiDrain drain(
    Duration quiet, {
    required bool expired,
    bool retiringForPause = false,
    bool awaitingAlignment = false,
  }) {
    // A single end on a shared target may only finish the earlier
    // phrase. Closing its display row must not shorten the provider wait.
    if (awaitingAlignment && !expired) return GeminiDrain.waiting;
    // A connection retired during a pause can have sound but no words
    // at all. Only the recording knows if another connection got text.
    // Preserve the full wait for service activity and any one-sided text.
    final pausedAudio =
        retiringForPause && _unanswered && !_oneSided && incomplete;
    if (incomplete && !pausedAudio) {
      return expired ? GeminiDrain.incomplete : GeminiDrain.waiting;
    }
    if (_unanswered && !pausedAudio) {
      // The detector found only background sound.
      return expired || quiet >= const Duration(seconds: 3)
          ? GeminiDrain.settled
          : GeminiDrain.waiting;
    }
    if (hasAudio || pausedAudio) {
      if (_serviceActive) {
        return expired ? GeminiDrain.noText : GeminiDrain.waiting;
      }
      if (_background && quiet >= const Duration(seconds: 3)) {
        return GeminiDrain.settled;
      }
      if (expired || quiet >= const Duration(seconds: 10)) {
        return GeminiDrain.noText;
      }
      return GeminiDrain.waiting;
    }
    if (drained || expired || quiet >= const Duration(seconds: 2)) {
      return GeminiDrain.settled;
    }
    return GeminiDrain.waiting;
  }

  void dispose() => _tail = null;
}
