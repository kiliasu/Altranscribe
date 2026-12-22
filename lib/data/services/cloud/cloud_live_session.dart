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

  /// Uncertain delivery on the old socket differs from known unsent audio.
  final void Function(int startMs, int endMs, {required bool unsent})? onGap;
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
  static const _bufferSeconds = 30;
  final _held = Queue<(Uint8List, int, int)>();
  int _heldBytes = 0, _lastEnd = -1, _failures = 0;
  Timer? _retry, _pump;
  bool _offline = false;
  bool get offline => _offline;
  bool _stopRequested = false;

  // Capture may still deliver its last frames while the controller
  // checkpoints the transcript. Never restart a known outage after Stop.
  void stopReconnecting() {
    _stopRequested = true;
    if (_offline) _cancelCandidate();
  }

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
          final issue = error is StateError ? error.message : 'cloudIncomplete';
          if (!_transient(issue)) _tailFailure ??= issue;
          _markInterrupted(previous);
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

  void _markInterrupted(CloudLive connection) {
    if (!connection.hasSentAudio) return;
    onGap?.call(connection.uncertainFromMs, connection.endMs, unsent: false);
  }

  void _connectionError(CloudLive connection, String message) {
    if (_cancelled || _failure != null) return;
    if (connection == _candidate) {
      if (_candidateReady) _replaceFailed(connection, message);
      return;
    }
    if (connection != _active) return;
    if (!_started || !_transient(message)) {
      _fail(message);
      return;
    }
    _markInterrupted(connection);
    _offline = true;
    if (_stopRequested || _stopping) {
      _cancelCandidate();
      _dropBacklog();
      for (final old in _retiring.keys) {
        old.disconnect();
      }
      return;
    }
    if (_age.elapsed >= const Duration(seconds: 10)) _failures = 0;
    _retire(connection, disconnected: true);
    if (_candidateReady) {
      _switchIfReady();
    } else {
      _setWaiting(true);
      // Pace repeated short-lived connections too. A paused source never
      // opens another connection just to send padding.
      if (_candidate == null && _retry == null) _scheduleRetry();
    }
  }

  void _setWaiting(bool value) {
    if (value == _waiting) return;
    _waiting = value;
    onRecovering?.call(value);
  }

  void _recover() {
    if (_stopping ||
        _cancelled ||
        _failure != null ||
        (_stopRequested && _offline)) {
      return;
    }
    _setWaiting(true);
    if (_candidate == null && _retry == null) unawaited(_prepare());
  }

  void _replaceFailed(CloudLive next, String message) {
    if (_cancelled || _failure != null || _candidate != next) return;
    _cancelCandidate();
    if (!_transient(message)) {
      _fail(message);
      return;
    }
    if (_active == null) _offline = true;
    if (_stopping || _stopRequested) {
      _dropBacklog();
      return;
    }
    if (_held.isNotEmpty || _active != null) _scheduleRetry();
  }

  void _scheduleRetry() {
    final delay = Duration(milliseconds: 500 << _failures.clamp(0, 3));
    if (_failures < 3) _failures++;
    _retry = Timer(delay, () {
      _retry = null;
      if (!_stopping && (_held.isNotEmpty || _active != null)) {
        unawaited(_prepare());
      }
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
      // A speculative preconnect may have failed while the old socket
      // was healthy. Try the actual handoff promptly on the next frame.
      _retry?.cancel();
      _retry = null;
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
    _offline = false;
    _candidateReady = _urgent = false;
    _age = _candidateAge!;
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
    if (pcm.isEmpty) return;
    _pending ??= Completer<void>();
    final limit = sampleRate * 2 * _bufferSeconds;
    if (pcm.length > limit) {
      final keepFrom = endMs - (endMs - startMs) * limit ~/ pcm.length;
      _dropBacklog();
      onGap?.call(startMs, keepFrom, unsent: true);
      pcm = pcm.sublist(pcm.length - limit);
      startMs = keepFrom;
      _pending = Completer<void>();
    }
    while (_heldBytes + pcm.length > limit) {
      _dropFirst();
    }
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
    } else if (_heldBytes + sampleRate * 2 <= sampleRate * 2 * _bufferSeconds) {
      // Never evict recorded speech to make space for synthetic silence.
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

  void _dropFirst() {
    final (pcm, start, end) = _held.removeFirst();
    _heldBytes -= pcm.length;
    if (end > start && pcm.isNotEmpty) onGap?.call(start, end, unsent: true);
  }

  void _dropBacklog() {
    _pump?.cancel();
    while (_held.isNotEmpty) {
      _dropFirst();
    }
    _settled();
  }

  void _clearBacklog() {
    _cancelCandidate();
    _pump?.cancel();
    _held.clear();
    _heldBytes = 0;
    _settled();
    _setWaiting(false);
  }

  void _fail(String message) {
    if (_cancelled || _failure != null) return;
    _failure = message;
    _cancelTimers();
    _dropBacklog();
    _clearBacklog();
    onError(message);
  }

  Future<void> finish() => _finishing ??= _finish();

  Future<void> _finish() async {
    if (_cancelled) return;
    _stopping = true;
    stopReconnecting();
    _cancelTimers();
    // A fresh connection after a normal long pause may already be
    // opening. Give only that first handshake a brief chance to finish.
    // A known outage, including a pending retry, never waits for a socket.
    if (_held.isNotEmpty &&
        !_offline &&
        _active == null &&
        _candidate != null) {
      await _pending?.future.timeout(
        const Duration(seconds: 2),
        onTimeout: () {},
      );
    }
    _cancelCandidate();
    if (_held.isNotEmpty && _active?.writable != true) {
      _offline = true;
      _dropBacklog();
    }
    if (_offline) {
      for (final connection in _retiring.keys) {
        connection.disconnect();
      }
    }
    try {
      // A connected socket may still be sending the bounded catch-up queue.
      // A drop wakes this wait immediately and records the unsent range.
      await _pending?.future;
      await Future.wait([
        if (_active != null) _finishActive(_active!),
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

  Future<void> _finishActive(CloudLive connection) async {
    try {
      await connection.finish();
    } on StateError catch (error) {
      if (!_transient(error.message)) rethrow;
      if (!_offline) _markInterrupted(connection);
      _offline = true;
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
