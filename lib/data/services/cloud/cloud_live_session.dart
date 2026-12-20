import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kDebugMode;

import 'package:altranscribe/data/services/audio/speech_detector.dart';
import 'package:altranscribe/data/services/cloud/cloud_live.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/cloud/credential_store.dart';

/// Installed only by the separate development entry point. There is one
/// observer for a recording source, even across connection renewals.
abstract interface class GeminiTrace {
  static GeminiTrace? Function(String source)? open;
  void receive(int connection, int audioMs, Object payload);
  Future<void> close();
}

/// Keeps one recording across Gemini connection limits. Each captured frame is
/// sent to exactly one connection; the retiring connection only drains its tail.
///
/// Google also closes a connection that has had no audio for 120 seconds, as
/// in a long pause, without a notice. Such a connection is ended here before
/// that, and the next one opens when audio comes again.
class CloudLiveSession {
  CloudLiveSession({
    required this.credentials,
    required this.provider,
    required this.directTranslation,
    required this.source,
    required this.language,
    required this.targetLanguage,
    required this.onText,
    required this.onError,
    this.model,
    this.onRenewed,
    this.connect,
    this.speechDetector,
    this._renewAfter,
    this._renewBy,
    this.restAfter = const Duration(seconds: 90),
    this.drainTimeout = const Duration(seconds: 20),
  });

  final CredentialStore credentials;
  final SpeechProvider provider;
  final bool directTranslation;
  final String source, language;
  final String? targetLanguage;
  final void Function(CloudLiveText) onText;
  final void Function(String) onError;
  final void Function()? onRenewed;
  final CloudSocketConnector? connect;
  final SpeechDetector? speechDetector;

  /// The hosted model to use; the provider's default when null.
  final String? model;
  final Duration? _renewAfter, _renewBy;

  /// When the next connection is opened, by the age of the one in use, and
  /// when it takes over even if nobody has stopped speaking.
  late final Duration renewAfter =
      _renewAfter ??
      provider
          .modelFor(
            directTranslation ? CloudTask.translate : CloudTask.live,
            model,
          )
          .renewAfter;
  late final Duration renewBy =
      _renewBy ?? renewAfter + const Duration(seconds: 30);

  /// How long a connection may go without audio before it is ended.
  final Duration restAfter;
  final Duration drainTimeout;
  int get sampleRate => provider == SpeechProvider.openAI ? 24000 : 16000;

  CloudLive? _active, _candidate;
  Stopwatch _age = Stopwatch();
  Stopwatch? _candidateAge;
  final _retiring = <CloudLive, Future<void>>{};
  Timer? _prepareTimer, _switchTimer, _expiryTimer, _restTimer;

  /// A quiet connection closing is expected. Remember an actual missing
  /// translation across rests without interrupting the next capture.
  final _rested = <CloudLive>{};
  String? _restFailure;
  // Audio-only intervals may be harmless on a quiet second microphone.
  // The recording assesses them across all its sources.
  bool _unansweredAudio = false;
  bool get hasUnansweredAudio => _unansweredAudio;

  /// Audio that arrived while no connection was open, and the one being
  /// opened for it.
  final _held = <(Uint8List, int, int)>[];
  Future<void>? _waking;
  Duration? _expiryAt;
  bool _candidateReady = false, _urgent = false;
  bool _stopping = false, _cancelled = false;
  String? _failure;
  int _generation = 0;
  Future<void>? _finishing;
  GeminiTrace? _trace;
  Future<void>? _flushing;

  CloudLive _create() {
    final generation = _generation++;
    final trace = _trace;
    late final CloudLive connection;
    connection = CloudLive(
      credentials: credentials,
      provider: provider,
      model: model,
      directTranslation: directTranslation,
      source: source,
      language: language,
      targetLanguage: targetLanguage,
      connect: connect,
      debugReceived: !kDebugMode || trace == null
          ? null
          : (ms, data) => trace.receive(generation, ms, data),
      speechDetector: speechDetector,
      drainTimeout: drainTimeout,
      onText: (text) {
        if (_cancelled ||
            (connection != _active && !_retiring.containsKey(connection))) {
          return;
        }
        onText(
          CloudLiveText(
            id: '$generation/${text.id}',
            source: text.source,
            text: text.text,
            translation: text.translation,
            startMs: text.startMs,
            endMs: text.endMs,
            finalized: text.finalized,
            continuous: text.continuous,
            serverConfirmed: text.serverConfirmed,
            continues: text.continues,
            translationFinalized: text.translationFinalized,
            timingEstimated: text.timingEstimated,
            alignmentUncertain: text.alignmentUncertain,
          ),
        );
      },
      onError: (message) {
        if (!_rested.contains(connection)) {
          _fail(message);
        } else if (provider == SpeechProvider.gemini && directTranslation) {
          _restFailure ??= message;
        }
      },
      // Closed by the provider during a pause, before it was ended here.
      onIdleClosed: () {
        if (connection == _active) _rest();
      },
      idleAfter: restAfter * 2 ~/ 3,
      onExpiring: (remaining) {
        if (_stopping || _cancelled || _retiring.containsKey(connection)) {
          return;
        }
        // An already expiring replacement must not cause an endless retry loop.
        if (connection != _active || remaining == null) {
          _fail('cloudSessionExpiring');
          return;
        }
        final budget = remaining - drainTimeout - const Duration(seconds: 4);
        if (budget <= Duration.zero) {
          _fail('cloudSessionExpiring');
          return;
        }
        _urgent = true;
        // Repeated GoAway messages can only shorten the existing deadline.
        final deadline = _age.elapsed + budget;
        if (_expiryAt == null || deadline < _expiryAt!) {
          _expiryAt = deadline;
          _expiryTimer?.cancel();
          _expiryTimer = Timer(budget, () => _fail('cloudSessionExpiring'));
        }
        unawaited(_prepare());
        _switchIfReady();
      },
    );
    return connection;
  }

  Future<void> start() async {
    if (kDebugMode && provider == SpeechProvider.gemini && directTranslation) {
      _trace = GeminiTrace.open?.call(source);
    }
    _age = Stopwatch()..start();
    _active = _create();
    await _active!.start();
    if (_failure != null) throw StateError(_failure!);
    if (!_stopping && !_cancelled) _schedule();
  }

  void _schedule() {
    _cancelTimers();
    if (provider != SpeechProvider.gemini) return;
    // Connection age includes setup and user pauses, independently per source.
    _prepareTimer = Timer(
      renewAfter - _age.elapsed,
      () => unawaited(_prepare()),
    );
    _switchTimer = Timer(renewBy - _age.elapsed, () {
      _urgent = true;
      if (!_candidateReady) {
        _fail('cloudSessionRenewalFailed');
      } else {
        _switchIfReady();
      }
    });
    _watchIdle();
  }

  void _watchIdle() {
    _restTimer?.cancel();
    final left = restAfter - _active!.idle;
    if (left <= Duration.zero) {
      _rest();
    } else {
      _restTimer = Timer(left, _watchIdle);
    }
  }

  void _rest() {
    if (_stopping || _cancelled || _failure != null) return;
    final previous = _active!;
    _active = null;
    _cancelTimers();
    _candidate?.cancel();
    _candidate = null;
    _candidateReady = _urgent = false;
    _rested.add(previous);
    _retiring[previous] = Future<void>.microtask(previous.finish)
        .catchError((Object _) {
          // An idle interpreter can finish after a new connection has
          // opened. Keep its failure without interrupting resumed capture.
          if (provider == SpeechProvider.gemini && directTranslation) {
            _restFailure ??= 'cloudIncomplete';
          }
        })
        .whenComplete(() {
          _unansweredAudio |= previous.hasUnansweredAudio;
          _retiring.remove(previous);
          _rested.remove(previous);
        });
  }

  /// Opens a connection for audio that came after a rest. What is captured
  /// meanwhile is held, so the first words are not lost.
  Future<void> _wake() async {
    final age = Stopwatch()..start();
    final next = _candidate = _create();
    try {
      await next.start();
    } catch (e) {
      if (!_cancelled) {
        _fail(e is StateError ? e.message : 'cloudConnectionFailed');
      }
      return;
    }
    if (_cancelled || _failure != null) {
      next.cancel();
      return;
    }
    _candidate = null;
    _active = next;
    _age = age;
    for (final (pcm, startMs, endMs) in _held) {
      next.add(pcm, startMs, endMs);
    }
    _held.clear();
    if (!_stopping) _schedule();
  }

  Future<void> _prepare() async {
    if (_stopping || _cancelled || _failure != null || _candidate != null) {
      return;
    }
    if (_retiring.isNotEmpty) {
      _fail('cloudSessionRenewalFailed');
      return;
    }
    final next = _candidate = _create();
    _candidateAge = Stopwatch()..start();
    try {
      await next.start();
      if (_stopping || _cancelled || _failure != null) {
        next.cancel();
        return;
      }
      _candidateReady = true;
      _switchIfReady();
    } catch (_) {
      // One given up for a rest is no failed renewal.
      if (!_stopping && !_cancelled && _candidate == next) {
        _fail('cloudSessionRenewalFailed');
      }
    }
  }

  void add(Uint8List pcm, int startMs, int endMs) {
    if (_stopping || _cancelled || _failure != null) return;
    final active = _active;
    if (active == null) {
      _held.add((pcm, startMs, endMs));
      _waking ??= _wake().whenComplete(() => _waking = null);
      return;
    }
    active.add(pcm, startMs, endMs);
    _switchIfReady();
  }

  /// Native sends this after its final frame. OpenAI transcription has
  /// explicit commits. The other streams need silence to end the turn.
  void pause(int endMs) {
    if (provider == SpeechProvider.openAI && !directTranslation) {
      gap();
    } else {
      add(Uint8List(sampleRate * 2), endMs, endMs);
    }
  }

  void gap() => _active?.gap();

  void _switchIfReady() {
    if (_stopping || _cancelled || _failure != null || !_candidateReady) return;
    if (!_urgent && !_active!.atQuietBoundary) return;
    final previous = _active!;
    _active = _candidate;
    _candidate = null;
    _candidateReady = _urgent = false;
    _age = _candidateAge!;
    _schedule();
    // Register before finish can emit text, including synchronous completions.
    _retiring[previous] = Future<void>.microtask(previous.finish)
        .catchError((Object _) {
          _fail('cloudIncomplete');
        })
        .whenComplete(() {
          _unansweredAudio |= previous.hasUnansweredAudio;
          _retiring.remove(previous);
        });
    onRenewed?.call();
  }

  void _fail(String message) {
    if (_cancelled || _failure != null) return;
    _failure = message;
    _cancelTimers();
    _candidate?.cancel();
    onError(message);
  }

  Future<void> finish() => _finishing ??= _finish();

  Future<void> _finish() async {
    if (_cancelled) return;
    _stopping = true;
    _cancelTimers();
    // A connection still opening has audio waiting for it.
    if (_waking != null) {
      await _waking;
    } else {
      _candidate?.cancel();
    }
    try {
      await Future.wait([
        if (_active != null) _active!.finish(),
        ..._retiring.values,
      ]);
      _unansweredAudio |= _active?.hasUnansweredAudio ?? false;
      if (_failure != null) throw StateError(_failure!);
      if (_restFailure != null) throw StateError(_restFailure!);
    } finally {
      cancel();
      if (_flushing != null) await _flushing;
    }
  }

  void _cancelTimers() {
    _prepareTimer?.cancel();
    _switchTimer?.cancel();
    _expiryTimer?.cancel();
    _restTimer?.cancel();
    _expiryTimer = null;
    _expiryAt = null;
  }

  void cancel() {
    _cancelled = true;
    _cancelTimers();
    _active?.cancel();
    _candidate?.cancel();
    for (final connection in _retiring.keys) {
      connection.cancel();
    }
    if (kDebugMode) _flushing ??= _trace?.close();
  }
}
