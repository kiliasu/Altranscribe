import 'dart:async';
import 'dart:collection';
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

/// Owns the connections for one recording source. Only frames not handed to
/// a socket may cross a connection boundary. A submitted frame might already
/// have been accepted and billed, even if no text reached us.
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
    this.onGap,
    this.onRecovering,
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
  final void Function(int atMs)? onGap;
  final void Function(bool waiting)? onRecovering;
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

  String? _tailFailure;
  bool _unansweredAudio = false;
  bool get hasUnansweredAudio => _unansweredAudio;

  // The buffer is memory-only and limited independently for each source.
  // Empty packets are OpenAI commit boundaries, not captured samples.
  static const _recoveryLimit = Duration(seconds: 30);
  final _held = Queue<(Uint8List, int, int)>();
  int _heldBytes = 0, _lastEnd = -1, _failures = 0, _shortDrops = 0;
  Timer? _retry, _deadline, _pump;
  Completer<void>? _pending;
  bool _started = false, _waiting = false;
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
      onError: (message) => _connectionError(connection, message),
      // Closed by the provider during a pause, before it was ended here.
      onIdleClosed: () {
        if (connection == _active) _rest();
        if (connection == _candidate && _candidateReady) {
          _replaceFailed(connection, 'cloudDisconnected');
        }
      },
      idleAfter: restAfter * 2 ~/ 3,
      onExpiring: (remaining) {
        if (_stopping || _cancelled || _retiring.containsKey(connection)) {
          return;
        }
        if (connection == _candidate) {
          // Never promote a replacement already being retired by the provider.
          _replaceFailed(connection, 'cloudSessionExpiring');
          return;
        }
        if (connection != _active) return;
        _urgent = true;
        final budget =
            (remaining ?? Duration.zero) -
            drainTimeout -
            const Duration(seconds: 4);
        if (budget <= Duration.zero) {
          _handoff();
          return;
        }
        final deadline = _age.elapsed + budget;
        if (_expiryAt == null || deadline < _expiryAt!) {
          _expiryAt = deadline;
          _expiryTimer?.cancel();
          _expiryTimer = Timer(budget, _handoff);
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
    _started = true;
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
    _switchTimer = Timer(renewBy - _age.elapsed, _handoff);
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
    if (_stopping || _cancelled || _failure != null || _active == null) return;
    _cancelCandidate();
    _retire(_active!);
  }

  void _retire(CloudLive previous, {bool disconnected = false}) {
    _active = null;
    _cancelTimers();
    // Keep accepting the old stream's text with its own generation ID.
    // Losing its last answer must not cancel the new microphone session.
    _retiring[previous] = Future<void>.microtask(previous.finish)
        .catchError((Object error) {
          if (disconnected || _cancelled) return;
          _tailFailure ??= error is StateError
              ? error.message
              : 'cloudIncomplete';
          onGap?.call(previous.endMs);
        })
        .whenComplete(() {
          _unansweredAudio |= previous.hasUnansweredAudio;
          _retiring.remove(previous);
        });
  }

  static bool _transient(String message) =>
      message == 'cloudConnectionFailed' ||
      message == 'cloudDisconnected' ||
      message == 'cloudSessionExpiring' ||
      message == 'cloudHttp408' ||
      message.startsWith('cloudHttp5');

  void _connectionError(CloudLive connection, String message) {
    if (_cancelled || _failure != null) return;
    if (connection == _candidate) {
      // start() handles setup failures. A prepared socket may also be
      // closed before the old stream reaches a hand-off point.
      if (_candidateReady) _replaceFailed(connection, message);
      return;
    }
    if (connection != _active) return;
    if (!_started || !_transient(message) || _stopping && _held.isEmpty) {
      _fail(message);
      return;
    }
    if (_age.elapsed >= const Duration(seconds: 10)) _shortDrops = 0;
    if (++_shortDrops > 5) {
      _fail('cloudSessionRenewalFailed');
      return;
    }
    if (connection.hasSentAudio) onGap?.call(connection.endMs);
    _retire(connection, disconnected: true);
    if (_candidateReady) {
      _switchIfReady();
    } else if (_held.isNotEmpty) {
      _recover();
    }
    // If capture is paused there is nothing to upload. Connect only on
    // the next frame; a pause never consumes the recovery budget.
  }

  void _setWaiting(bool value) {
    if (value == _waiting) return;
    _waiting = value;
    onRecovering?.call(value);
  }

  void _recover() {
    if (_cancelled || _failure != null) return;
    _setWaiting(true);
    _deadline ??= Timer(
      _recoveryLimit,
      () => _fail('cloudSessionRenewalFailed'),
    );
    if (_candidate == null && _retry == null) unawaited(_prepare());
  }

  void _replaceFailed(CloudLive next, String message) {
    if (_cancelled || _failure != null || _candidate != next) return;
    _cancelCandidate();
    if (!_transient(message)) {
      _fail(message);
      return;
    }
    if (_held.isEmpty && _active == null) return;
    // With a healthy old connection, continue sending there until the
    // switch deadline. A cold start is bounded by time and PCM size.
    final delay = Duration(milliseconds: 500 << _failures.clamp(0, 3));
    _failures++;
    _retry = Timer(delay, () {
      _retry = null;
      unawaited(_prepare());
    });
  }

  Future<void> _prepare() async {
    if (_cancelled ||
        _failure != null ||
        _candidate != null ||
        _retry != null ||
        _stopping && _held.isEmpty) {
      return;
    }
    final next = _candidate = _create();
    _candidateAge = Stopwatch()..start();
    try {
      await next.start();
    } catch (e) {
      _replaceFailed(
        next,
        e is StateError ? e.message : 'cloudConnectionFailed',
      );
      return;
    }
    if (_candidate != next || _cancelled || _failure != null) {
      next.cancel();
      return;
    }
    if (!next.writable) {
      _replaceFailed(next, 'cloudDisconnected');
      return;
    }
    _candidateReady = true;
    _switchIfReady();
  }

  void _handoff() {
    if (_stopping || _cancelled || _failure != null || _active == null) return;
    _urgent = true;
    if (_candidateReady) {
      _switchIfReady();
    } else {
      // Let the provider finish what was already sent. From this point all
      // new frames wait for a fresh connection just like a resumed capture.
      _retire(_active!);
      if (_held.isNotEmpty) _recover();
    }
  }

  void _switchIfReady() {
    if (_cancelled || _failure != null || !_candidateReady) return;
    if (!_candidate!.writable) {
      _replaceFailed(_candidate!, 'cloudDisconnected');
      return;
    }
    final previous = _active;
    if (previous != null) {
      if (_stopping || !_urgent && !previous.atQuietBoundary) return;
      _retire(previous);
    }
    _active = _candidate;
    _candidate = null;
    _failures = 0;
    _candidateReady = _urgent = false;
    _age = _candidateAge!;
    _deadline?.cancel();
    _deadline = null;
    _setWaiting(false);
    if (!_stopping) _schedule();
    if (previous != null) onRenewed?.call();
    _pumpHeld();
  }

  void add(Uint8List pcm, int startMs, int endMs) {
    if (_stopping || _cancelled || _failure != null) return;
    _lastEnd = endMs;
    final active = _active;
    if (active != null && _held.isEmpty && active.writable) {
      active.add(pcm, startMs, endMs);
      _switchIfReady();
      return;
    }
    if (_heldBytes + pcm.length > sampleRate * 2 * _recoveryLimit.inSeconds) {
      onGap?.call(startMs);
      _fail('cloudSessionRenewalFailed');
      return;
    }
    _pending ??= Completer<void>();
    _held.add((pcm, startMs, endMs));
    _heldBytes += pcm.length;
    if (active != null && !active.writable) {
      _connectionError(active, 'cloudDisconnected');
    } else if (active == null) {
      _recover();
    }
  }

  // Catch up in order at up to 3x real time without dumping a whole outage
  // into the socket. Once removed, a packet is never put back on failure.
  void _pumpHeld() {
    _pump?.cancel();
    final active = _active;
    if (_cancelled || _failure != null || active == null) return;
    var bytes = 0;
    while (_held.isNotEmpty && bytes < sampleRate ~/ 2) {
      if (!active.writable) {
        _connectionError(active, 'cloudDisconnected');
        return;
      }
      final (pcm, start, end) = _held.removeFirst();
      _heldBytes -= pcm.length;
      bytes += pcm.length;
      if (pcm.isEmpty) {
        active.gap();
      } else {
        active.add(pcm, start, end);
      }
      if (_active != active || _failure != null) break;
    }
    if (_held.isEmpty) {
      _settled();
    } else if (_active == active) {
      _pump = Timer(
        Duration(microseconds: bytes * 1000000 ~/ (sampleRate * 6)),
        _pumpHeld,
      );
    }
  }

  void _settled() {
    _pending?.complete();
    _pending = null;
  }

  /// Native sends this after its final frame. OpenAI transcription has
  /// explicit commits. The other streams need silence to end the turn.
  void pause(int endMs) {
    // A padding-only frame must not wake an offline or retired stream.
    if (_held.isEmpty && _active?.writable != true) return;
    if (provider == SpeechProvider.openAI && !directTranslation) {
      gap();
    } else {
      add(Uint8List(sampleRate * 2), endMs, endMs);
    }
  }

  void gap() {
    if (_held.isNotEmpty) {
      if (_held.last.$1.isNotEmpty) {
        _held.add((Uint8List(0), _lastEnd, _lastEnd));
      }
    } else {
      _active?.gap();
    }
  }

  void _cancelCandidate() {
    _retry?.cancel();
    _retry = null;
    _candidate?.cancel();
    _candidate = null;
    _candidateReady = _urgent = false;
  }

  void _clearBacklog() {
    _cancelCandidate();
    _pump?.cancel();
    _deadline?.cancel();
    _held.clear();
    _heldBytes = 0;
    _settled();
    _setWaiting(false);
  }

  void _fail(String message) {
    if (_cancelled || _failure != null) return;
    _failure = message;
    _cancelTimers();
    _clearBacklog();
    onError(message);
  }

  Future<void> finish() => _finishing ??= _finish();

  Future<void> _finish() async {
    if (_cancelled) return;
    _stopping = true;
    _cancelTimers();
    if (_held.isNotEmpty) {
      // Stopping while offline must neither silently drop queued speech
      // nor block indefinitely on a handshake.
      try {
        await _pending?.future.timeout(const Duration(seconds: 12));
      } on TimeoutException {
        onGap?.call(_lastEnd);
        _fail('cloudSessionRenewalFailed');
      }
    }
    _cancelCandidate();
    try {
      await Future.wait([
        if (_active != null) _active!.finish(),
        ..._retiring.values,
      ]);
      _unansweredAudio |= _active?.hasUnansweredAudio ?? false;
      if (_failure != null) throw StateError(_failure!);
      if (_tailFailure != null) throw StateError(_tailFailure!);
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
    _clearBacklog();
    for (final connection in _retiring.keys) {
      connection.cancel();
    }
    if (kDebugMode) _flushing ??= _trace?.close();
  }
}
