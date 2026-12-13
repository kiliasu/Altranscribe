import 'dart:async';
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
  bool _background = false, _serviceActive = false;

  bool get paired => _input && _output && !_interim;
  bool get confirmed => paired && _confirmed;
  bool get incomplete =>
      _interim || _input != _output || (!paired && _audibleBytes > 0);
  // Mono PCM16 at 16 kHz.
  bool get hasAudio => _audibleBytes >= 32 * GeminiAudioTail.minimumMs;
  bool get drained => confirmed && _confirmedDuringDrain && !hasAudio;

  void audio(Uint8List pcm, {required bool audible, required bool inGap}) {
    if (audible) _audibleBytes += pcm.length;
    // No detector can settle one-sided text. Retain only sound after a pair,
    // including short gaps so the detector sees words in context.
    final detector = _detector;
    if (!paired || detector == null || _audibleBytes == 0 || inGap) return;
    (_tail ??= GeminiAudioTail(detector)).add(pcm);
  }

  void textSettled() => _textSettled = true;

  // Model audio can be part of an output already in progress. It may
  // extend the wait for text but must never begin a new translation.
  void serviceActivity() {
    if (paired && _audibleBytes > 0) _serviceActive = true;
  }

  void update({
    bool input = false,
    bool output = false,
    bool interim = false,
    bool startsRow = false,
    bool generationComplete = false,
    bool turnComplete = false,
  }) {
    if (input || output || interim) {
      // Text can come to rest even during continuous speech. Don't let an
      // earlier pair in the display row supply the missing counterpart.
      final resumed =
          (_textSettled || _confirmed) &&
          (hasAudio || (input && _audibleBytes > 0));
      if (startsRow || (paired && (resumed || interim))) {
        _input = _output = _confirmed = _confirmedDuringDrain = false;
      }
      _input |= input;
      _output |= output;
      _interim = !input && (interim || _interim);
      if (output) _confirmed = _confirmedDuringDrain = false;
      _textSettled = _serviceActive = false;
      _audibleBytes = 0;
      _tail = null;
      _background = false;
    }
    // Playback can delay a turn end. Until it arrives, a bare repeat of
    // the generation end (or its turn end) cannot certify newer output.
    final receipt = generationComplete || turnComplete;
    if (_output &&
        receipt &&
        (!_turnPending || (generationComplete && output))) {
      _confirmed = true;
      _confirmedDuringDrain = _draining;
    }
    if (generationComplete) _turnPending = true;
    if (turnComplete) _turnPending = false;
  }

  void beginDrain() {
    _draining = true;
    final tail = _tail;
    if (tail != null && hasAudio) {
      // Inference never holds up Stop. Late text supersedes this evidence.
      unawaited(
        tail.backgroundOnly().then((quiet) {
          if (_tail == tail) _background = quiet;
        }),
      );
    }
  }

  /// With no new text a voice-like sound could be TV, or a real last word.
  /// Reserve ten seconds after stream end for a slow first response. Once
  /// either text starts, the full provider deadline protects the other.
  GeminiDrain drain(Duration quiet, {required bool expired}) {
    if (incomplete) {
      return expired ? GeminiDrain.incomplete : GeminiDrain.waiting;
    }
    if (hasAudio) {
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
