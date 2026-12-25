import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:altranscribe/shared/platform/windows_proxy.dart';

import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kDebugMode;

import 'package:altranscribe/data/services/audio/speech_detector.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/cloud/credential_store.dart';
import 'package:altranscribe/data/services/cloud/gemini_transcript.dart';
import 'package:altranscribe/data/services/cloud/gemini_translation_progress.dart';

class CloudLiveText {
  const CloudLiveText({
    required this.id,
    required this.source,
    required this.text,
    required this.startMs,
    required this.endMs,
    this.translation,
    this.finalized = false,
    this.continuous = false,
    this.serverConfirmed = true,
    this.continues = false,
    this.translationFinalized,
    this.timingEstimated = false,
    this.alignmentUncertain = false,
  });
  final String id, source, text;
  final String? translation;
  final int startMs, endMs;
  final bool finalized, continuous, continues;
  final bool serverConfirmed;
  final bool? translationFinalized;
  final bool timingEstimated, alignmentUncertain;
}

class _TranslationWindow {
  String input = '', output = '';
}

typedef CloudSocketConnector = Future<WebSocket> Function(
  Uri uri,
  Map<String, String> headers,
);

/// One connection per audio source: no microphone/system mixing, no assistant
/// prompts, and no replay of captured audio after a failed connection.
class CloudLive {
  CloudLive({
    required this.credentials,
    required this.provider,
    required this.directTranslation,
    required this.source,
    required this.language,
    required this.targetLanguage,
    required this.onText,
    required this.onError,
    String? model,
    this.onExpiring,
    this.onIdleClosed,
    this.idleAfter = const Duration(seconds: 60),
    CloudSocketConnector? connect,
    this.speechDetector,
    this.debugReceived,
    this.drainTimeout = const Duration(seconds: 20),
    this.paceOfService = 2,
  }) : model =
           model ??
           provider
               .modelFor(
                 directTranslation ? CloudTask.translate : CloudTask.live,
               )
               .id,
       _connector = connect;
  final CredentialStore credentials;
  final SpeechProvider provider;
  final bool directTranslation;

  /// The hosted model this connection speaks to, by the provider's name.
  final String model;
  final String source, language;
  final String? targetLanguage;
  final void Function(CloudLiveText) onText;
  final void Function(String) onError;
  final void Function(Duration?)? onExpiring;

  /// The provider closed this connection after it had gone [idleAfter]
  /// without audio, as Google does at 120 seconds and without notice, for
  /// one when the computer slept through a pause. Quiet expiry itself need
  /// not stop the recording. Any one-sided text is still incomplete.
  final void Function()? onIdleClosed;
  final Duration idleAfter;
  bool _idleClosed = false;
  final CloudSocketConnector? _connector;
  HttpClient? _opening;
  final SpeechDetector? speechDetector;
  final void Function(int audioMs, Object payload)? debugReceived;
  final Duration drainTimeout;
  int get sampleRate => provider == SpeechProvider.openAI ? 24000 : 16000;
  bool get atQuietBoundary => _firstMs < 0 || _quietBytes >= sampleRate * 2;
  bool get writable =>
      !_cancelled &&
      !_closedByServer &&
      _failure == null &&
      _socket?.readyState == WebSocket.open;
  int _sentStart = -1, _sentEnd = 0;
  bool get hasSentAudio => _sentStart >= 0;
  int get endMs => _sentEnd;
  int _lastTextEnd = -1;
  // A possible loss starts after the last completed caption, not at the
  // much later instant the transport finally reports it is broken.
  int get uncertainFromMs => max(0, max(_sentStart, _lastTextEnd));
  WebSocket? _socket;
  final _ready = Completer<bool>();
  Completer<void> _changed = Completer<void>();
  bool _cancelled = false, _finishing = false, _closedByServer = false;
  String? _failure;
  int _lastMs = 0, _firstMs = -1, _windowStart = 0, _windowBytes = 0;
  bool _afterGap = false;
  int _quietBytes = 0, _sequence = 0, _pendingCommits = 0;
  bool _windowHasVoice = false, _awaitingOutput = false;
  String _input = '', _output = '';

  bool get _interpreting =>
      provider == SpeechProvider.gemini && directTranslation;
  late final _progress = GeminiTranslationProgress(speechDetector);
  // The interpreter can pause between sentences: while the two texts do not
  // match yet, it has to report nothing twice, and longer when words have no
  // translation at all.
  bool get _heardOut => _progress.heardOut(
    emptyOutputs: !_transcript.hasText || _transcript.bilingualBoundary
        ? 1
        : _transcript.missingText
        ? 4
        : 2,
  );
  bool get hasUnansweredAudio => _unansweredAudio;
  bool _unansweredAudio = false;

  /// How long the server took to accept the setup, which is about what a
  /// message takes to and fro.
  Duration _trip = Duration.zero;

  /// How many seconds of sound Gemini works through in one. What was kept
  /// through an outage comes to it faster than it is spoken, and the end that
  /// follows is answered only when it has come to it.
  final double paceOfService;
  final _clock = Stopwatch()..start();
  Duration _caughtUp = Duration.zero;

  /// How long the service will be at work on the sound it was given.
  Duration get _behind {
    final left = _caughtUp - _clock.elapsed;
    return left.isNegative ? Duration.zero : left;
  }

  void _gave(Uint8List pcm) => _caughtUp =
      _clock.elapsed +
      _behind +
      Duration(
        microseconds: (pcm.length * 1000000 / 32000 / paceOfService).round(),
      );
  // Observer-only replay time. Count the flush frames as well, then use
  // elapsed time after end-of-stream. Neither affects transcript timestamps.
  int _sentMs = 0;
  Stopwatch? _debugEnd;
  Future<void>? _pendingUpdate;

  late final _transcript = GeminiTranscript(
    (cue) => _emit(
      cue.id,
      cue.input,
      translation: cue.output,
      continuous: true,
      finalized: cue.finalized,
      serverConfirmed: cue.confirmed,
      alignmentUncertain: cue.review,
      range: (cue.start, cue.end),
    ),
  );
  bool _transcriptionCompleted = false, _streamEnded = false;

  bool get _cleanClose =>
      _socket?.closeCode == WebSocketStatus.normalClosure ||
      _socket?.closeCode == WebSocketStatus.noStatusReceived;

  bool get _expectedIdleClose {
    final code = _socket?.closeCode;
    final reason = _socket?.closeReason?.toLowerCase() ?? '';
    return _cleanClose ||
        (code == WebSocketStatus.policyViolation &&
            (reason.contains('inactiv') || reason.contains('idle')));
  }

  bool get _normalEnd {
    if (!directTranslation) return _transcriptionCompleted;
    return _cleanClose &&
        (_streamEnded || (_transcript.confirmed && !_progress.hasAudio));
  }

  /// Gemini answers each turn of speech with a completion, in order, without
  /// saying which audio it covered. Runs of voice it has not answered yet,
  /// where the last voice ended, and whether the open turn has text.
  int _unansweredRuns = 0, _lastVoiceMs = -1;
  bool _turnText = false;
  String _lastFinal = '';

  /// The words on the screen whose final text has not come, and whether the
  /// service has said since that their sound is over.
  ({String text, (int, int) range})? _interim;
  bool _turnOver = false;
  DateTime _lastEventAt = DateTime.now();
  final _sinceAudio = Stopwatch();

  /// How long the open connection has had no audio to send. The provider
  /// counts this too; the pings that keep the socket open do not.
  Duration get idle => _sinceAudio.elapsed;

  /// How long the server must stay quiet after the stream end before a stop
  /// gives up on text it may still owe. It answers within about half a second
  /// of the time a message takes to and fro.
  static const _settleTime = Duration(seconds: 2);

  /// The same for the final text of words that are shown already. A cough
  /// that was heard as a word may never get one.
  static const _finalTime = Duration(seconds: 3);

  // dart:io waits one interval to ping and one more for the pong, and closes
  // the connection when there is none.
  static const _pingInterval = Duration(seconds: 3);
  final _texts = <String, String>{};
  final _ranges = <String, (int, int)>{};
  final _commits = Queue<(int, int, bool)>();
  final _continuations = <String>{};
  final _completed = <String>{};
  final _eventIds = <String>{};
  final _translationWindows = <int, _TranslationWindow>{};
  int _inputWindow = -1, _outputWindow = -1;
  static const _translationWindowMs = 5000;

  Future<WebSocket> _connect(Uri endpoint, Map<String, String> headers) async {
    // A custom API-key header must never follow an upgrade redirect to
    // another origin. Use a fresh client with the same TLS and proxy routes.
    final client = _opening = WindowsProxy.client();
    client.connectionFactory = (uri, proxyHost, proxyPort) {
      if (uri.scheme != 'https' ||
          uri.host != endpoint.host ||
          uri.port != 443) {
        throw StateError('cloudConnectionFailed');
      }
      return proxyHost == null
          ? SecureSocket.startConnect(uri.host, uri.port)
          : Socket.startConnect(proxyHost, proxyPort!);
    };
    try {
      return await WebSocket.connect(
        endpoint.toString(),
        headers: headers,
        customClient: client,
      );
    } finally {
      _opening = null;
      client.close();
    }
  }

  // With a custom socket factory Dart forwards a missing wss port as 0
  // when constructing the HTTPS upgrade. Specify 443 on both hosts.
  Uri get endpoint => provider == SpeechProvider.openAI
      ? Uri.parse(
          directTranslation
              ? 'wss://api.openai.com:443/v1/realtime/translations?model=$model'
              : 'wss://api.openai.com:443/v1/realtime?intent=transcription',
        )
      : Uri(
          scheme: 'wss',
          host: 'generativelanguage.googleapis.com',
          port: 443,
          path: '/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent',
        );

  Map<String, Object?> setup() {
    if (provider == SpeechProvider.openAI) {
      return {
        'type': 'session.update',
        'session': directTranslation
            ? {
                'audio': {
                  'input': {
                    'transcription': {'model': 'gpt-realtime-whisper'},
                  },
                  'output': {'language': targetLanguage},
                },
              }
            : {
                'type': 'transcription',
                'audio': {
                  'input': {
                    'format': {'type': 'audio/pcm', 'rate': 24000},
                    'transcription': {
                      'model': model,
                      if (language != 'auto') 'languages': [language],
                    },
                    // Commit at a quiet boundary (or 20 s); deltas still arrive live.
                    'turn_detection': null,
                  },
                },
              },
      };
    }
    return {
      'setup': {
        'model': 'models/$model',
        'generationConfig': directTranslation
            ? {
                'responseModalities': ['AUDIO'],
                'translationConfig': {
                  'targetLanguageCode': targetLanguage == 'zh'
                      ? 'zh-Hans'
                      : targetLanguage,
                  'echoTargetLanguage': true,
                },
              }
            : {
                'responseModalities': ['TEXT'],
              },
        // These fields belong to setup, as serialized by Google's SDK.
        // The live-translate guide's nested example is rejected by the API.
        'inputAudioTranscription': directTranslation
            ? <String, Object?>{}
            : {
                'languageCodes': [
                  if (language != 'auto') geminiLanguage(language),
                ],
              },
        if (directTranslation) 'outputAudioTranscription': <String, Object?>{},
      },
    };
  }

  Future<void> start() async {
    try {
      final key = await credentials.read(provider.cloud);
      if (_cancelled) throw StateError('cloudCancelled');
      if (key.isEmpty) throw StateError('cloudKeyMissing');
      final connection = (_connector ?? _connect)(endpoint, {
        if (provider == SpeechProvider.openAI)
          'Authorization': 'Bearer $key'
        else
          'x-goog-api-key': key,
      });
      // Close late connections even if startup was cancelled or timed out.
      unawaited(
        connection.then((socket) {
          if (_cancelled) unawaited(socket.close());
        }, onError: (Object _) {}),
      );
      _socket = await connection.timeout(const Duration(seconds: 15));
      if (_cancelled) throw StateError('cloudCancelled');
      // This checks transport liveness even when the speaker is silent.
      _socket!.pingInterval = _pingInterval;
      _socket!.listen(
        (data) {
          if (kDebugMode) {
            debugReceived?.call(
              _sentMs + (_debugEnd?.elapsedMilliseconds ?? 0),
              data as Object,
            );
          }
          try {
            handle(
              jsonDecode(data is String ? data : utf8.decode(data as List<int>))
                  as Map<String, dynamic>,
            );
          } catch (_) {
            _fail('cloudInvalidResponse');
          }
        },
        onError: (Object _) => _fail('cloudConnectionFailed'),
        onDone: () {
          if (_cancelled || _closedByServer) return;
          final refusal = closeIssue(
            _socket?.closeCode,
            _socket?.closeReason,
            model,
            setup: !_ready.isCompleted,
          );
          if (refusal != null) {
            _fail(refusal);
          } else if (onIdleClosed != null &&
              (!_finishing || _interpreting) &&
              _failure == null &&
              _ready.isCompleted &&
              idle >= idleAfter &&
              _expectedIdleClose) {
            _idleClosed = _closedByServer = true;
            if (!_finishing) onIdleClosed!();
          } else if (provider == SpeechProvider.gemini &&
              _finishing &&
              (_normalEnd ||
                  (_interpreting && _cleanClose && _pendingUpdate != null))) {
            // Stop writing immediately. The last message may still be
            // waiting for local inference when the close frame arrives.
            _closedByServer = true;
            _inOrder(() {
              if (!_normalEnd) _fail('cloudDisconnected');
              _signal();
              return null;
            });
          } else {
            _fail('cloudDisconnected');
          }
        },
      );
      final asked = Stopwatch()..start();
      _send(setup());
      if (!await _ready.future.timeout(const Duration(seconds: 15))) {
        throw StateError(_failure ?? 'cloudCancelled');
      }
      _trip = asked.elapsed;
      _sinceAudio.start();
    } catch (e) {
      cancel();
      if (e is StateError) rethrow;
      if (e case WebSocketException(httpStatusCode: final int status)) {
        throw StateError('cloudHttp$status');
      }
      throw StateError('cloudConnectionFailed');
    }
  }

  void _send(Map<String, Object?> message) {
    if (_cancelled) return;
    if (_socket?.readyState != WebSocket.open) {
      _fail('cloudDisconnected');
      return;
    }
    try {
      _socket!.add(jsonEncode(message));
    } on Object {
      // A concurrent close leaves delivery ambiguous. Never replay the frame.
      _fail('cloudDisconnected');
    }
  }

  /// OpenAI associates each transcription with the range committed here.
  /// Finish speech before a break and start the next range at the first
  /// frame we actually receive, however long capture was paused.
  void gap() {
    if (provider != SpeechProvider.openAI || directTranslation) return;
    if (_cancelled || _finishing || _failure != null) return;
    // Even quiet frames are already in the provider's buffer.
    _commit();
    _afterGap = true;
  }

  void add(Uint8List pcm, int startMs, int endMs) {
    if (_cancelled || _finishing || _failure != null) return;
    _sinceAudio.reset();
    // Speech detection can still be queued when the transport drops.
    if (_sentStart < 0) _sentStart = startMs;
    _sentEnd = endMs;
    if (kDebugMode && debugReceived != null) _sentMs = endMs;
    if (provider == SpeechProvider.gemini) _gave(pcm);
    if (_pendingUpdate == null) {
      _observeAudio(pcm, startMs, endMs);
    } else {
      // Keep attribution in capture order while sending audio without delay.
      _inOrder(() {
        _observeAudio(pcm, startMs, endMs);
        return null;
      });
    }
    _send(
      provider == SpeechProvider.openAI
          ? {
              'type': directTranslation
                  ? 'session.input_audio_buffer.append'
                  : 'input_audio_buffer.append',
              'audio': base64Encode(pcm),
            }
          : {
              'realtimeInput': {
                'audio': {
                  'data': base64Encode(pcm),
                  'mimeType': 'audio/pcm;rate=16000',
                },
              },
            },
    );
    if (provider == SpeechProvider.openAI &&
        !directTranslation &&
        (_windowBytes >= sampleRate * 2 * 4 ||
            (_windowHasVoice && _quietBytes >= sampleRate * 2 * 0.6))) {
      _commit(continues: _quietBytes < sampleRate * 2 * 0.6);
    }
  }

  void _observeAudio(Uint8List pcm, int startMs, int endMs) {
    if (_firstMs < 0) {
      _firstMs = startMs;
      _windowStart = startMs;
    } else if (_afterGap) {
      _windowStart = startMs;
    }
    _afterGap = false;
    _lastMs = endMs;
    var energy = 0.0;
    final data = ByteData.sublistView(pcm);
    for (var i = 0; i + 1 < pcm.length; i += 2) {
      final sample = data.getInt16(i, Endian.little) / 32768;
      energy += sample * sample;
    }
    final rms = pcm.isEmpty ? 0.0 : sqrt(energy / (pcm.length / 2));
    final voice = rms >= 0.002;
    if (voice) {
      // Voice after a pause, or after all before it was answered, is a run
      // the server may answer on its own. To the server it can be noise.
      if (_unansweredRuns == 0 || _quietBytes >= sampleRate * 2 * 3 ~/ 10) {
        _unansweredRuns++;
      }
      _lastVoiceMs = endMs;
      _windowHasVoice = true;
    }
    _quietBytes = voice ? 0 : _quietBytes + pcm.length;
    if (provider == SpeechProvider.gemini) {
      _progress.audio(pcm, audible: voice, inGap: _quietBytes > sampleRate * 2);
    }
    if (_interpreting) {
      _transcript.audio(startMs, endMs, rms: rms, quietMs: _quietBytes ~/ 32);
    }
    _windowBytes += pcm.length;
  }

  void _commit({bool continues = false}) {
    if (_windowBytes == 0) return;
    // Pad sub-100 ms final buffers to the documented minimum commit length.
    final padding = sampleRate ~/ 5 - _windowBytes;
    if (padding > 0) {
      _send({
        'type': 'input_audio_buffer.append',
        'audio': base64Encode(Uint8List(padding)),
      });
    }
    _commits.add((_windowStart, _lastMs, continues));
    _pendingCommits++;
    _windowStart = _lastMs;
    _windowBytes = _quietBytes = 0;
    _windowHasVoice = false;
    _send({'type': 'input_audio_buffer.commit'});
    if (_pendingCommits > 8) _fail('cloudTooSlow');
  }

  void _emit(
    String id,
    String text, {
    bool finalized = false,
    String? translation,
    bool continuous = false,
    bool serverConfirmed = true,
    bool? translationFinalized,
    bool timingEstimated = false,
    bool alignmentUncertain = false,
    (int, int)? range,
  }) {
    if (finalized && text.trim().isNotEmpty) {
      _lastTextEnd = max(_lastTextEnd, range?.$2 ?? _lastMs);
    }
    onText(
      CloudLiveText(
        id: '$source:$id',
        source: source,
        text: text,
        startMs: range?.$1 ?? max(0, _firstMs),
        endMs: range?.$2 ?? _lastMs,
        translation: translation,
        finalized: finalized,
        continuous: continuous,
        serverConfirmed: serverConfirmed,
        translationFinalized: translationFinalized,
        timingEstimated: timingEstimated,
        alignmentUncertain: alignmentUncertain,
        continues: _continuations.contains(id),
      ),
    );
  }

  // OpenAI's fallback for output without timing metadata.
  void _continuous({bool finalized = false}) => _emit(
    'stream',
    _input,
    translation: _output,
    continuous: true,
    finalized: finalized,
  );

  // Most events are synchronous. Only the first output across an ambiguous
  // audio gap needs local inference. Later events cannot overtake it.
  void _inOrder(Future<void>? Function() apply) {
    final previous = _pendingUpdate;
    final task = previous == null
        ? apply()
        : previous.then<void>((_) async {
            if (!_cancelled) await apply();
          });
    if (task == null) return;
    late final Future<void> ordered;
    ordered = task
        .catchError((Object _) => _fail('cloudInvalidResponse'))
        .whenComplete(() {
          if (_pendingUpdate == ordered) _pendingUpdate = null;
        });
    _pendingUpdate = ordered;
  }

  Future<void> _settleUpdates() async {
    while (!_cancelled && _pendingUpdate != null) {
      await _pendingUpdate;
    }
  }

  Future<void>? _interpret({
    String? input,
    String? output,
    required bool interim,
    required bool generation,
    required bool turn,
    required bool interrupted,
  }) {
    final hasInput = input?.trim().isNotEmpty == true;
    final hasOutput = output?.trim().isNotEmpty == true;
    final outputOnly = hasOutput && !hasInput && !interim;
    final canLead = outputOnly && _transcript.canStartWithOutput;
    void accept(bool continuation) {
      if (_cancelled) return;
      if (hasInput || hasOutput || interim) {
        // A late rendering of earlier speech does not answer new audio.
        _progress.text(
          output: hasOutput,
          keepAudio: outputOnly && !canLead && _transcript.speechResumed,
        );
      }
      _transcript.accept(
        input: input,
        output: output,
        interim: interim,
        receipt: _progress.receipt(
          generation: generation || interrupted,
          turn: turn,
          output: hasOutput,
        ),
        continuation: continuation,
        interrupted: interrupted,
      );
    }

    // A delayed suffix after room noise should amend the last cue. Audio
    // classification must never move a rendering past an outstanding source.
    if (canLead) {
      if (_progress.hasAudio) return _progress.backgroundOnly().then(accept);
      accept(true);
    } else {
      accept(false);
    }
    return null;
  }

  void _translationDelta(Map<String, dynamic> event, {required bool input}) {
    final delta = event['delta'] as String;
    final elapsed = event['elapsed_ms'];
    if (elapsed is! num || !elapsed.isFinite || elapsed < 0) {
      // Without alignment metadata there is no safe sentence-to-sentence match.
      // Keep these fragments in a separate continuous stream, never guess a row.
      if (input) {
        _input += delta;
      } else {
        _output += delta;
      }
      _continuous();
      return;
    }
    final index = elapsed ~/ _translationWindowMs;
    final window = _translationWindows.putIfAbsent(
      index,
      _TranslationWindow.new,
    );
    final previous = input ? _inputWindow : _outputWindow;
    if (input) {
      window.input += delta;
      _inputWindow = max(_inputWindow, index);
    } else {
      window.output += delta;
      _outputWindow = max(_outputWindow, index);
    }
    if (previous >= 0 && index > previous) _translationWindow(previous);
    _translationWindow(index);
  }

  void _translationWindow(int index) {
    final window = _translationWindows[index]!;
    final start = max(0, _firstMs) + index * _translationWindowMs;
    _emit(
      'window:$index',
      window.input,
      translation: window.output,
      // A closed reading window is not a provider-confirmed speech turn.
      finalized: _closedByServer || index < _inputWindow,
      translationFinalized: _closedByServer || index < _outputWindow,
      serverConfirmed: _closedByServer,
      continuous: true,
      timingEstimated: true,
      range: (start, max(start, min(_lastMs, start + _translationWindowMs))),
    );
  }

  void handle(Map<String, dynamic> event) {
    if (_cancelled) return;
    _lastEventAt = DateTime.now();
    final eventId = event['event_id'] as String?;
    if (eventId != null && !_eventIds.add(eventId)) return;
    if (_eventIds.length > 4096) _eventIds.remove(_eventIds.first);
    if (event['type'] == 'error' || event['error'] != null) {
      final code = (event['error'] as Map?)?['code'];
      _fail(switch (code) {
        'insufficient_quota' || 'rate_limit_exceeded' || 429 => 'cloudHttp429',
        'invalid_api_key' || 401 => 'cloudHttp401',
        'permission_denied' || 403 => 'cloudHttp403',
        'server_error' ||
        'unavailable' ||
        500 ||
        502 ||
        503 ||
        504 => 'cloudHttp503',
        'model_not_found' || 404 => 'cloudModelUnavailable: $model',
        _ => 'cloudResponseFailed',
      });
      return;
    }
    if (event['type'] == 'session.updated' ||
        event.containsKey('setupComplete')) {
      if (!_ready.isCompleted) _ready.complete(true);
    }
    if (provider == SpeechProvider.openAI) {
      switch (event['type']) {
        case 'input_audio_buffer.committed':
          final id = event['item_id'] as String;
          if (_commits.isEmpty) {
            _fail('cloudInvalidResponse');
            break;
          }
          final committed = _commits.removeFirst();
          _ranges[id] = (committed.$1, committed.$2);
          if (committed.$3) _continuations.add(id);
          if (_texts.containsKey(id)) {
            _emit(
              id,
              _texts[id]!,
              finalized: _completed.contains(id),
              range: _ranges[id],
            );
          }
        case 'conversation.item.input_audio_transcription.delta':
          final id = event['item_id'] as String;
          if (_completed.contains(id)) break;
          _texts[id] = '${_texts[id] ?? ''}${event['delta'] as String}';
          _emit(id, _texts[id]!, range: _ranges[id] ?? (_windowStart, _lastMs));
        case 'conversation.item.input_audio_transcription.completed':
          final id = event['item_id'] as String;
          if (!_completed.add(id)) break;
          _texts[id] = event['transcript'] as String;
          _pendingCommits = max(0, _pendingCommits - 1);
          _emit(
            id,
            _texts[id]!,
            finalized: true,
            range: _ranges[id] ?? (_windowStart, _lastMs),
          );
        case 'conversation.item.input_audio_transcription.failed':
          _fail('cloudResponseFailed');
        case 'session.input_transcript.delta':
          _translationDelta(event, input: true);
        case 'session.output_transcript.delta':
          _translationDelta(event, input: false);
        case 'session.closed':
          _closedByServer = true;
          for (final index in _translationWindows.keys) {
            _translationWindow(index);
          }
          if (_input.isNotEmpty || _output.isNotEmpty) {
            _continuous(finalized: true);
          }
      }
    } else {
      if (event.containsKey('goAway') && !_finishing) {
        final timeLeft = (event['goAway'] as Map?)?['timeLeft'];
        final match = RegExp(r'^(\d+(?:\.\d{1,9})?)s$')
            .firstMatch(timeLeft is String ? timeLeft : '');
        final remaining = match == null
            ? null
            : Duration(milliseconds: (double.parse(match[1]!) * 1000).floor());
        if (onExpiring != null) {
          onExpiring!(remaining);
        } else {
          _fail('cloudSessionExpiring');
        }
      }
      final content = event['serverContent'] as Map?;
      final activity = (event['voiceActivity'] as Map?)?['type'];
      if (activity == 'ACTIVITY_END') _turnOver = true;
      if (directTranslation) {
        final parts = (content?['modelTurn'] as Map?)?['parts'];
        if (activity == 'ACTIVITY_START' ||
            (parts is List && parts.isNotEmpty)) {
          final playback =
              parts is List &&
              parts.isNotEmpty &&
              parts.every((p) {
                if (p is! Map || p.length != 1) return false;
                final inline = p['inlineData'];
                final type = inline is Map ? inline['mimeType'] : null;
                return type is String && type.startsWith('audio/');
              });
          _inOrder(() {
            _progress.serviceActivity(
              speechStart: activity == 'ACTIVITY_START',
              trailingPlayback: playback && _transcript.bilingualBoundary,
            );
            return null;
          });
        }
      }
      if (content != null) {
        final interim =
            (content['interimInputTranscription'] as Map?)?['text'] as String?;
        final input =
            (content['inputTranscription'] as Map?)?['text'] as String?;
        final output =
            (content['outputTranscription'] as Map?)?['text'] as String?;
        final generation = content['generationComplete'] == true;
        final turn = content['turnComplete'] == true;
        if (directTranslation) {
          final pastSpeech = _progress.pastSpeech;
          _inOrder(() {
            // Before it has heard any language its reports are blank.
            final blank = content.isEmpty && !_transcript.hasText;
            String? track(String name, String? text) =>
                blank || content.containsKey(name) ? text ?? '' : null;
            _progress.report(
              input: track('inputTranscription', input),
              output: track('outputTranscription', output),
              pastSpeech: pastSpeech,
            );
            return _interpret(
              input: input,
              output: output,
              interim: interim?.trim().isNotEmpty == true,
              generation: generation,
              turn: turn,
              interrupted: content['interrupted'] == true,
            );
          });
        } else {
          if (interim != null || input != null) _turnText = true;
          if (interim != null) {
            final words = withoutRepeat(_lastFinal, interim);
            if (words.trim().isNotEmpty) {
              // The server heard speech it has not finished, however quiet it
              // was here: a stop waits for its final text.
              _awaitingOutput = true;
              _turnOver = false;
              _progress.text(output: true, keepAudio: false);
            }
            final range = (_windowStart, _lastMs);
            _interim = (text: words, range: range);
            _emit('$_sequence', words, range: range); // Replaces, never adds.
          }
          if (input != null) {
            _interim = null;
            if (_word.hasMatch(input)) _lastFinal = input;
            _progress.text(output: true, keepAudio: false);
            _emit(
              '${_sequence++}',
              input,
              finalized: true,
              range: (_windowStart, _lastMs),
            );
            _windowStart = _lastMs;
          }
        }
        // Transcribe Live sends generationComplete without turnComplete.
        // We consume text and do not wait for generated audio to be played.
        if (!directTranslation && (generation || turn)) {
          _awaitingOutput = false;
          _transcriptionCompleted = true;
          // A turn's text answers one run; a second signal for it does not.
          if (_turnText && _unansweredRuns > 0) _unansweredRuns--;
          _turnText = false;
        }
        if (!directTranslation && content['interrupted'] == true) {
          _fail('cloudIncomplete');
        }
      }
    }
    _signal();
  }

  /// What a closed connection says about why, where it says something the
  /// user can act on: a key that is refused, quota that ran out, a model
  /// that is not offered. [setup] is a close before the connection was
  /// ready, which is otherwise a connection that could not be made. Null
  /// leaves the close to the usual handling. The reason is only matched
  /// here, never shown or logged: it may echo the request.
  static String? closeIssue(
    int? code,
    String? reason,
    String model, {
    required bool setup,
  }) {
    final text = (reason ?? '').toLowerCase();
    bool says(List<String> words) => words.any(text.contains);
    if (says(['api key', 'api_key', 'unauthenticated'])) return 'cloudHttp401';
    if (says(['quota', 'resource_exhausted', 'rate limit'])) {
      return 'cloudHttp429';
    }
    if (says(['permission', 'denied'])) return 'cloudHttp403';
    if (says(['not found', 'not supported', 'unknown model'])) {
      return 'cloudModelUnavailable: $model';
    }
    return setup ? 'cloudConnectionFailed' : null;
  }

  // A word, or a character where words are not written apart.
  static final _word = RegExp(
    r'[\u3040-\u30ff\u3400-\u9fff\uf900-\ufaff]|'
    r'(?:(?![\u3040-\u30ff\u3400-\u9fff\uf900-\ufaff])[\p{L}\p{M}\p{N}])+',
    unicode: true,
  );

  /// Gemini hears a little of the turn before along with a new one, and its
  /// interim texts begin with those words until the final text corrects them.
  /// Left there, a short sentence stands in the transcript twice. What is
  /// really said again comes back with its final text.
  static String withoutRepeat(String previous, String interim) {
    final said = [
      for (final m in _word.allMatches(previous)) m[0]!.toLowerCase(),
    ];
    final now = _word.allMatches(interim).toList();
    for (var n = min(said.length, now.length); n > 0; n--) {
      final from = said.length - n;
      if (!Iterable<int>.generate(n)
          .every((i) => said[from + i] == now[i][0]!.toLowerCase())) {
        continue;
      }
      // One character of a longer text can agree by chance.
      if (n == 1 && now.length > 1 && now.first[0]!.length == 1) break;
      return n == now.length ? '' : interim.substring(now[n].start);
    }
    return interim;
  }

  /// Voice from the last few seconds that no completion has answered. Older
  /// voice would have been answered by now; only a merged turn leaves it, or
  /// noise, which gets no completion at all.
  bool get _mayOweText =>
      provider == SpeechProvider.gemini &&
      !directTranslation &&
      _unansweredRuns > 0 &&
      _lastMs - _lastVoiceMs < 10000;

  /// Words that were shown and got no final text were still received: they
  /// stay as they stand.
  void _keepInterim() {
    final interim = _interim;
    _interim = null;
    if (_cancelled || interim == null || interim.text.trim().isEmpty) return;
    _emit(
      '${_sequence++}',
      interim.text,
      finalized: true,
      range: interim.range,
    );
  }

  void _signal() {
    final changed = _changed;
    _changed = Completer<void>();
    changed.complete();
  }

  void _fail(String error) {
    if (_failure != null || _cancelled) return;
    _failure = error;
    if (!_ready.isCompleted) _ready.complete(false);
    _signal();
    onError(error);
  }

  /// The server says nothing about noise. Sound that got no text lacks one
  /// only if it may have been speech.
  Future<bool> _missedSpeech() async =>
      _progress.hasAudio && !await _progress.backgroundOnly();

  /// How soon each tenth of a second of silence follows the one before. The
  /// interpreter keeps up with sound that comes faster than it is spoken, so
  /// it is done sooner.
  static const _silencePace = Duration(milliseconds: 25);

  void _sendSilence() {
    if (kDebugMode && debugReceived != null) _sentMs += 100;
    _send({
      'realtimeInput': {
        'audio': {
          'data': base64Encode(Uint8List(sampleRate ~/ 5)),
          'mimeType': 'audio/pcm;rate=16000',
        },
      },
    });
  }

  /// Flush the final spoken audio. A missing half of an interpretation is
  /// distinct from sound for which the service returned neither text.
  Future<void> finish() async {
    if (_cancelled) return;
    if (_idleClosed && !_interpreting) {
      // The provider is already gone. A pause must not silently turn
      // outstanding speech or an uncommitted translation into a success.
      final pending =
          provider == SpeechProvider.openAI &&
          (directTranslation
              ? _windowHasVoice ||
                    _translationWindows.isNotEmpty ||
                    _input.isNotEmpty ||
                    _output.isNotEmpty
              : _pendingCommits > 0 || _windowHasVoice);
      _keepInterim();
      _unansweredAudio = await _missedSpeech();
      cancel();
      if (pending) throw StateError('cloudIncomplete');
      return;
    }
    _finishing = true;
    _transcriptionCompleted = false;
    if (_pendingUpdate != null) await _settleUpdates();
    if (_cancelled) return;
    if (_failure != null) {
      // Preserve both tracks received before a cut. A new socket never
      // supplies a receipt or a missing translation for this utterance.
      try {
        if (_interpreting) _transcript.finish();
      } finally {
        cancel();
      }
      throw StateError(_failure!);
    }
    // Assess in parallel with the flush. If the idle peer has closed first
    // we skip the flush but still use the same bounded check.
    final behind = _behind, caughtUp = DateTime.now().add(behind);
    final assessment = _progress.beginDrain(_trip + behind);
    if (_interpreting && !_closedByServer && _firstMs >= 0) {
      // This interpreter advances on audio frames. Give it trailing silence,
      // so final words can be emitted, until it reports that there are none
      // left. If it sends no such reports, three seconds have to do before the
      // stream is ended.
      final flushed = Stopwatch()..start();
      while (flushed.elapsed < const Duration(seconds: 3) &&
          !_heardOut &&
          !_cancelled &&
          !_closedByServer &&
          _failure == null) {
        _sendSilence();
        await Future<void>.delayed(_silencePace);
      }
    }
    if (provider == SpeechProvider.openAI) {
      if (directTranslation) {
        _send({'type': 'session.close'});
      } else {
        _commit();
      }
    } else if (!_closedByServer && !_progress.reports) {
      _streamEnded = true;
      if (kDebugMode && debugReceived != null) _debugEnd = Stopwatch()..start();
      _send({
        'realtimeInput': {'audioStreamEnd': true},
      });
    }
    final deadline = DateTime.now().add(drainTimeout);
    try {
      if (_interpreting) {
        final drainStarted = DateTime.now();
        await assessment;
        while (!_cancelled) {
          if (_pendingUpdate != null) await _settleUpdates();
          if (_cancelled || _failure != null) break;
          final now = DateTime.now();
          // Quiet says nothing while the service is still at work on what it
          // was given.
          var quietFrom = drainStarted;
          for (final time in [_progress.lastActivity, caughtUp]) {
            if (time != null && time.isAfter(quietFrom)) quietFrom = time;
          }
          final state = _progress.drain(
            now.difference(quietFrom),
            expired: _closedByServer || _heardOut || !now.isBefore(deadline),
            missingText: _transcript.missingText,
            needsReview: _transcript.needsReview,
            confirmed: _transcript.confirmed && _transcript.bilingualBoundary,
            hasText: _transcript.hasText,
          );
          if (state != GeminiDrain.waiting) {
            _transcript.finish();
            if (state == GeminiDrain.incomplete) {
              throw StateError('cloudIncomplete');
            }
            _unansweredAudio = state == GeminiDrain.noText;
            break;
          }
          // It still reports, but not yet that there are no words left.
          if (!_streamEnded) _sendSilence();
          await Future<void>.delayed(_silencePace);
        }
        if (_failure != null) {
          _transcript.finish();
          throw StateError(_failure!);
        }
        return;
      }
      bool pending() =>
          provider == SpeechProvider.openAI &&
          (directTranslation ? !_closedByServer : _pendingCommits > 0);
      final ended = DateTime.now();
      while (_failure == null && !_cancelled) {
        final remaining = deadline.difference(DateTime.now());
        if (pending()) {
          if (remaining.isNegative) throw TimeoutException('drain');
          await _changed.future.timeout(remaining);
          continue;
        }
        // Gemini owes the words it has begun to show their final text. And a
        // completion that arrived late may have answered an earlier sentence
        // than the last one sent, so it may still owe that one. Keep listening
        // until the connection has been quiet for a while.
        if (!_awaitingOutput && !_mayOweText) break;
        final answered = _lastEventAt.isAfter(ended);
        // With words still open and no answer at all, the network may have
        // become slow. A dead connection is closed after two ping intervals.
        final patience = !_awaitingOutput
            ? _settleTime
            : answered || _turnOver
            ? _finalTime
            : _pingInterval * 2;
        final heard = answered ? _lastEventAt : ended;
        final quiet =
            patience + _trip + behind - DateTime.now().difference(heard);
        if (quiet <= Duration.zero || remaining <= Duration.zero) break;
        try {
          await _changed.future.timeout(quiet < remaining ? quiet : remaining);
        } on TimeoutException {
          break;
        }
      }
      if (_failure != null) throw StateError(_failure!);
      _keepInterim();
      _unansweredAudio = await _missedSpeech();
    } on TimeoutException {
      throw StateError('cloudIncomplete');
    } finally {
      cancel();
    }
  }

  /// Stop waiting on a retiring socket during a known transport outage.
  /// Locally queued transcript events still run before finish() returns.
  void disconnect() => _fail('cloudDisconnected');

  void cancel() {
    _cancelled = true;
    _opening?.close(force: true);
    _opening = null;
    _progress.dispose();
    if (!_ready.isCompleted) _ready.complete(false);
    _signal();
    unawaited(_socket?.close());
  }
}
