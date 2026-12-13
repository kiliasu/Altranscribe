import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:altranscribe/data/services/audio/speech_detector.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/cloud/credential_store.dart';
import 'package:altranscribe/data/services/cloud/gemini_audio_tail.dart';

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
  });
  final String id, source, text;
  final String? translation;
  final int startMs, endMs;
  final bool finalized, continuous, continues;
  final bool serverConfirmed;
  final bool? translationFinalized;
  final bool timingEstimated;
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
    this.drainTimeout = const Duration(seconds: 20),
  }) : model =
           model ??
           provider
               .modelFor(
                 directTranslation ? CloudTask.translate : CloudTask.live,
               )
               .id,
       connect =
           connect ??
           ((uri, headers) =>
               WebSocket.connect(uri.toString(), headers: headers));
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
  final CloudSocketConnector connect;
  final SpeechDetector? speechDetector;
  final Duration drainTimeout;
  int get sampleRate => provider == SpeechProvider.openAI ? 24000 : 16000;
  bool get atQuietBoundary => _firstMs < 0 || _quietBytes >= sampleRate * 2;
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

  /// A Gemini interpreter can deliver either text first. A completion
  /// signal or a quiet connection does not supply the missing half.
  bool get hasUnpairedTranslation =>
      provider == SpeechProvider.gemini &&
      directTranslation &&
      _input.trim().isEmpty != _output.trim().isEmpty;

  /// A Gemini interpreter streams all of a connection's text as one, and a
  /// connection can last an hour. Where both texts end a sentence in a
  /// pause, once the row holds half a minute, the row is closed and the
  /// next begins, so rows, their times and subtitle cues stay short. After
  /// two minutes without such an end the row closes at the next pause.
  int _rows = 0, _rowStartMs = -1, _rowClosedMs = -1, _lastTextMs = -1;
  int _rowAudibleBytes = 0;
  GeminiAudioTail? _tail;

  /// Enough sound to start a new row when the translation arrives first.
  /// Whether we still expect text at Stop is a separate question.
  bool get _rowHasAudio =>
      _rowAudibleBytes >= sampleRate * 2 * GeminiAudioTail.minimumMs ~/ 1000;

  /// The row closed last, which a translation that is still coming in joins
  /// until the next row has speech of its own.
  String _closedId = '', _closedInput = '', _closedOutput = '';
  (int, int) _closedRange = (0, 0);
  static const _rowMinMs = 30000, _rowMaxMs = 120000, _rowPauseMs = 1000;
  static final _sentenceEnd = RegExp(r'''[.!?。！？…][\s"'”’」』）)\]]*$''');
  DateTime? _lastTranscriptAt;
  bool _generationCompleted = false;

  /// Gemini answers each turn of speech with a completion, in order, without
  /// saying which audio it covered. Runs of voice it has not answered yet,
  /// where the last voice ended, and whether the open turn has text.
  int _unansweredRuns = 0, _lastVoiceMs = -1;
  bool _turnText = false;
  DateTime _lastEventAt = DateTime.now();
  final _sinceAudio = Stopwatch();

  /// How long the open connection has had no audio to send. The provider
  /// counts this too; the pings that keep the socket open do not.
  Duration get idle => _sinceAudio.elapsed;

  /// How long the server must stay quiet after the stream end before a stop
  /// gives up on text it may still owe.
  static const _settleTime = Duration(seconds: 3);
  final _texts = <String, String>{};
  final _ranges = <String, (int, int)>{};
  final _commits = Queue<(int, int, bool)>();
  final _continuations = <String>{};
  final _completed = <String>{};
  final _eventIds = <String>{};
  final _translationWindows = <int, _TranslationWindow>{};
  int _inputWindow = -1, _outputWindow = -1;
  static const _translationWindowMs = 5000;

  Uri endpoint(String key) => provider == SpeechProvider.openAI
      ? Uri.parse(
          directTranslation
              ? 'wss://api.openai.com/v1/realtime/translations?model=$model'
              : 'wss://api.openai.com/v1/realtime?intent=transcription',
        )
      : Uri.https(
          'generativelanguage.googleapis.com',
          '/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent',
          {'key': key},
        ).replace(scheme: 'wss');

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
      final connection = connect(endpoint(key), {
        if (provider == SpeechProvider.openAI) 'Authorization': 'Bearer $key',
      });
      // Close late connections even if startup was cancelled or timed out.
      unawaited(
        connection.then((socket) {
          if (_cancelled) unawaited(socket.close());
        }, onError: (Object _) {}),
      );
      _socket = await connection.timeout(const Duration(seconds: 15));
      if (_cancelled) throw StateError('cloudCancelled');
      _socket!.pingInterval = const Duration(seconds: 15);
      _socket!.listen(
        (data) {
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
          } else if (provider == SpeechProvider.gemini &&
              _finishing &&
              _generationCompleted) {
            // A completed drain may be followed immediately by server expiry.
            _closedByServer = true;
            _signal();
          } else if (onIdleClosed != null &&
              !_finishing &&
              _failure == null &&
              _ready.isCompleted &&
              idle >= idleAfter) {
            _idleClosed = _closedByServer = true;
            onIdleClosed!();
          } else {
            _fail('cloudDisconnected');
          }
        },
      );
      _send(setup());
      if (!await _ready.future.timeout(const Duration(seconds: 15))) {
        throw StateError(_failure ?? 'cloudCancelled');
      }
      _sinceAudio.start();
    } catch (e) {
      cancel();
      if (e is StateError) rethrow;
      throw StateError('cloudConnectionFailed');
    }
  }

  void _send(Map<String, Object?> message) {
    if (_cancelled) return;
    if (_socket?.readyState != WebSocket.open) {
      _fail('cloudDisconnected');
      return;
    }
    _socket!.add(jsonEncode(message));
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
    final voice = pcm.isNotEmpty && sqrt(energy / (pcm.length / 2)) >= 0.002;
    if (voice) {
      // Voice after a pause is a run the server may answer on its own.
      if (_lastVoiceMs < 0 || _quietBytes >= sampleRate * 2 * 3 ~/ 10) {
        _unansweredRuns++;
      }
      _lastVoiceMs = endMs;
      _rowAudibleBytes += pcm.length;
      _windowHasVoice = true;
      _awaitingOutput = true;
      if (_rows > 0 && _rowStartMs < 0) _rowStartMs = startMs;
    }
    _quietBytes = voice ? 0 : _quietBytes + pcm.length;
    // Keep the gaps between sounds, without buffering long silences.
    if (_tail != null &&
        _rowAudibleBytes > 0 &&
        _quietBytes <= sampleRate * 2) {
      _tail?.add(pcm);
    }
    _windowBytes += pcm.length;
    _closeRowInPause();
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
    (int, int)? range,
  }) {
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
        continues: _continuations.contains(id),
      ),
    );
  }

  String get _rowId => _rows == 0 ? 'stream' : 'stream:$_rows';
  int get _rowStart => _rows == 0
      ? max(0, _firstMs)
      : (_rowStartMs >= 0 ? _rowStartMs : _rowClosedMs);

  void _continuous({bool finalized = false, bool serverConfirmed = true}) =>
      _emit(
        _rowId,
        _input,
        translation: _output,
        continuous: true,
        finalized: finalized,
        serverConfirmed: serverConfirmed,
        range: (_rowStart, max(_rowStart, _lastMs)),
      );

  /// Closes the interpreter's row where both texts rest in a pause.
  void _closeRowInPause() {
    if (provider != SpeechProvider.gemini || !directTranslation) return;
    if (_input.trim().isEmpty || _output.trim().isEmpty) return;
    final start = _rowStart;
    final age = _lastMs - start;
    if (age < _rowMinMs ||
        _lastVoiceMs < 0 ||
        _lastMs - _lastVoiceMs < _rowPauseMs ||
        _lastMs - _lastTextMs < _rowPauseMs) {
      return;
    }
    final whole =
        _sentenceEnd.hasMatch(_input.trimRight()) &&
        _sentenceEnd.hasMatch(_output.trimRight());
    if (!whole && age < _rowMaxMs) return;
    _closedId = _rowId;
    _closedInput = _input;
    _closedOutput = _output;
    _closedRange = (start, max(start, _lastVoiceMs));
    _emitClosed();
    _rows++;
    _input = '';
    _output = '';
    _rowClosedMs = _lastMs;
    _rowStartMs = -1;
    _rowAudibleBytes = 0;
    final detector = speechDetector;
    _tail = detector == null ? null : GeminiAudioTail(detector);
  }

  // Both came to rest in the pause; what follows belongs to the next row.
  void _emitClosed() => _emit(
    _closedId,
    _closedInput,
    translation: _closedOutput,
    continuous: true,
    finalized: true,
    serverConfirmed: true,
    range: _closedRange,
  );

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
      if (content != null) {
        final interim =
            (content['interimInputTranscription'] as Map?)?['text'] as String?;
        final input =
            (content['inputTranscription'] as Map?)?['text'] as String?;
        final output =
            (content['outputTranscription'] as Map?)?['text'] as String?;
        if (directTranslation) {
          if (input != null) _input += input;
          // A generation ends after its last output transcription. More
          // output supersedes that confirmation, including during the flush.
          // Input can arrive independently, even after its own translation.
          if (output?.isNotEmpty == true) _generationCompleted = false;
          // After speech resumes, the new translation can arrive before
          // its source. Until then a late fragment finishes the previous row.
          final lagging =
              output != null &&
              _closedId.isNotEmpty &&
              _input.isEmpty &&
              !_rowHasAudio;
          if (lagging) {
            _closedOutput += output;
            _emitClosed();
          } else if (output != null) {
            _output += output;
          }
          if (input?.isNotEmpty == true || output?.isNotEmpty == true) {
            _lastTranscriptAt = DateTime.now();
            _lastTextMs = _lastMs;
          }
          if (input != null || (output != null && !lagging)) {
            if (_tail != null &&
                (input?.trim().isNotEmpty == true ||
                    output?.trim().isNotEmpty == true)) {
              _tail = null;
            }
            _continuous();
          }
        } else {
          if (interim != null || input != null) _turnText = true;
          if (interim != null) {
            // The server heard speech it has not finished, however quiet it
            // was here: a stop waits for its final text.
            if (interim.trim().isNotEmpty) _awaitingOutput = true;
            _emit(
              '$_sequence',
              interim,
              range: (_windowStart, _lastMs),
            ); // Replacement, never append.
          }
          if (input != null) {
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
        if (content['generationComplete'] == true ||
            content['turnComplete'] == true) {
          _awaitingOutput = false;
          _generationCompleted = true;
          // A turn's text answers one run; a second signal for it does not.
          if (_turnText && _unansweredRuns > 0) _unansweredRuns--;
          _turnText = false;
        }
        if (content['interrupted'] == true) _fail('cloudIncomplete');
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

  /// Voice from the last few seconds that no completion has answered. Older
  /// voice would have been answered by now; only a merged turn leaves it.
  bool get _mayOweText =>
      provider == SpeechProvider.gemini &&
      !directTranslation &&
      _unansweredRuns > 0 &&
      _lastMs - _lastVoiceMs < 10000;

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

  /// Flush the final spoken audio before closing; a timeout is an incomplete
  /// record, never a successful stop with silently missing last words.
  Future<void> finish() async {
    if (_cancelled) return;
    if (_idleClosed) {
      // Nothing more can come; the streams end with what they hold.
      if (hasUnpairedTranslation) {
        cancel();
        throw StateError('cloudIncomplete');
      }
      if (provider == SpeechProvider.gemini &&
          directTranslation &&
          (_input.isNotEmpty || _output.isNotEmpty)) {
        _continuous(finalized: true, serverConfirmed: _generationCompleted);
      }
      cancel();
      return;
    }
    _finishing = true;
    _generationCompleted = false;
    var backgroundOnly = false;
    final tail = _tail;
    if (tail != null && _rowHasAudio) {
      // Never block a completion signal, cancellation or the deadline on VAD.
      unawaited(tail.backgroundOnly().then((quiet) => backgroundOnly = quiet));
    }
    if (provider == SpeechProvider.gemini &&
        directTranslation &&
        _firstMs >= 0) {
      // This interpreter advances on audio frames. Give it trailing silence at
      // real-time pace before ending the stream, so final words can be emitted.
      for (var i = 0; i < 30 && !_cancelled && _failure == null; i++) {
        _send({
          'realtimeInput': {
            'audio': {
              'data': base64Encode(Uint8List(sampleRate ~/ 5)),
              'mimeType': 'audio/pcm;rate=16000',
            },
          },
        });
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    if (provider == SpeechProvider.openAI) {
      if (directTranslation) {
        _send({'type': 'session.close'});
      } else {
        _commit();
      }
    } else {
      _send({
        'realtimeInput': {'audioStreamEnd': true},
      });
    }
    final deadline = DateTime.now().add(drainTimeout);
    try {
      if (provider == SpeechProvider.gemini && directTranslation) {
        // Without a completion event a bounded text drain can settle a row,
        // but only an explicit signal can confirm its streamed output.
        final drainStarted = DateTime.now();
        while (!_cancelled && _failure == null) {
          final now = DateTime.now();
          // A closed row says nothing about a translation still owed for
          // the open one. Either side can arrive first.
          if (!hasUnpairedTranslation) {
            if (_generationCompleted) break;
            final quietFrom =
                _lastTranscriptAt == null ||
                    _lastTranscriptAt!.isBefore(drainStarted)
                ? drainStarted
                : _lastTranscriptAt!;
            final settled = now.difference(quietFrom);
            final quietRow = _rows == 0 ? _lastVoiceMs < 0 : !_rowHasAudio;
            if (settled >= const Duration(seconds: 2) &&
                (_input.trim().isNotEmpty || quietRow)) {
              break;
            }
            // After sound that appeared to be background only, allow an
            // extra second for late text. Either side overrides local VAD.
            if (backgroundOnly &&
                _tail != null &&
                settled >= const Duration(seconds: 3)) {
              break;
            }
          } else if (_closedByServer) {
            throw StateError('cloudIncomplete');
          }
          if (now.isAfter(deadline)) throw TimeoutException('drain');
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        if (_failure != null) throw StateError(_failure!);
        if (_rows == 0 || _input.isNotEmpty || _output.isNotEmpty) {
          _continuous(finalized: true, serverConfirmed: _generationCompleted);
        }
        return;
      }
      bool pending() => provider == SpeechProvider.openAI
          ? (directTranslation ? !_closedByServer : _pendingCommits > 0)
          : _awaitingOutput;
      final ended = DateTime.now();
      while (_failure == null && !_cancelled) {
        final remaining = deadline.difference(DateTime.now());
        if (pending()) {
          if (remaining.isNegative) throw TimeoutException('drain');
          await _changed.future.timeout(remaining);
          continue;
        }
        // A completion that arrived late may have answered an earlier
        // sentence than the last one sent, so Gemini may still owe that one:
        // keep listening until the connection has been quiet for a while.
        if (!_mayOweText) break;
        final heard = _lastEventAt.isAfter(ended) ? _lastEventAt : ended;
        final quiet = _settleTime - DateTime.now().difference(heard);
        if (quiet <= Duration.zero || remaining <= Duration.zero) break;
        try {
          await _changed.future.timeout(quiet < remaining ? quiet : remaining);
        } on TimeoutException {
          break;
        }
      }
      if (_failure != null) throw StateError(_failure!);
    } on TimeoutException {
      throw StateError('cloudIncomplete');
    } finally {
      cancel();
    }
  }

  void cancel() {
    _cancelled = true;
    _tail = null;
    if (!_ready.isCompleted) _ready.complete(false);
    _signal();
    unawaited(_socket?.close());
  }
}
