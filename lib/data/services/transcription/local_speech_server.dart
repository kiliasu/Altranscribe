import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:altranscribe/shared/platform/environment.dart';
import 'package:altranscribe/data/services/audio/audio_service.dart';
import 'package:altranscribe/data/services/transcription/chinese_script.dart';
import 'package:altranscribe/data/services/transcription/whisper_service.dart';

/// A speech program the app starts for itself: one model loaded once, served
/// on the loopback address only and behind a key made for that run. It
/// answers OpenAI's transcription request and times every word.
abstract class LocalSpeechServer implements TimedSpeechEngine {
  LocalSpeechServer(this.audio);
  final AudioService audio;
  Process? _process;
  HttpClient? _client;
  Uri? _base;
  String _key = '';
  String _log = '';
  int? _exitCode;
  int _generation = 0;

  /// What errors and logs call the engine.
  String get name;

  /// The program's project, shown until it is known what the model runs on.
  String get runtime;
  @override
  late String backend = runtime;

  /// The issue to report when the model does not fit in the GPU.
  String get outOfMemory;

  /// How long reading the model may take.
  Duration get startupLimit;

  /// Throws what is missing before anything is started.
  void requireFiles(String executable, String model);

  /// Throws when the model cannot fit, once an earlier server has left.
  Future<void> requireMemory(String model) async {}

  List<String> arguments(String model, int port);

  /// The variable the program takes its key from; in the environment, the
  /// key stays out of the visible command line.
  String get keyVariable;

  /// Where the program tells that its model is loaded, and how it says so.
  String get readyPath;
  bool isReady(Map<String, dynamic> answer);

  /// Sees what the program writes while it runs.
  void observe(String log) {}

  @override
  Future<void> start(
    String executable,
    String model,
    Directory directory, {
    ComputeMode compute = ComputeMode.automatic,
  }) async {
    if (Platform.isAndroid) throw const FormatException('mobileRemoteOnly');
    requireFiles(executable, model);
    final generation = _generation + 1;
    void stillWanted() {
      if (generation != _generation) {
        throw HttpException('$name startup cancelled');
      }
    }

    await stop();
    stillWanted();
    await requireMemory(model);
    stillWanted();
    _log = '';
    _exitCode = null;
    backend = runtime;
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    final random = Random.secure();
    _key = List.generate(
      24,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    _base = Uri.parse('http://127.0.0.1:$port');
    final process = await Process.start(
      executable,
      arguments(model, port),
      workingDirectory: directory.path,
      environment: {
        keyVariable: _key,
        'CUDA_CACHE_PATH': Directory(
          environmentValue('CUDA_CACHE_PATH') ?? '${directory.path}/cuda-cache',
        ).absolute.path,
      },
    );
    if (generation != _generation) {
      process.kill();
      await process.exitCode;
      stillWanted();
    }
    _process = process;
    void log(List<int> bytes) {
      _log += utf8.decode(bytes, allowMalformed: true);
      observe(_log);
      if (_log.length > 6000) _log = _log.substring(_log.length - 6000);
    }

    process.stdout.listen(log);
    process.stderr.listen(log);
    unawaited(
      process.exitCode.then((value) {
        if (identical(_process, process)) _exitCode = value;
      }),
    );
    try {
      await audio.ownProcess(process.pid);
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 2);
      _client = client;
      final deadline = DateTime.now().add(startupLimit);
      while (DateTime.now().isBefore(deadline)) {
        stillWanted();
        if (_exitCode != null) {
          if (RegExp(
            'out of (device )?memory|cudaMalloc',
            caseSensitive: false,
          ).hasMatch(_log)) {
            throw FormatException(outOfMemory);
          }
          throw ProcessException(executable, [], _log, _exitCode!);
        }
        try {
          final request = await client.getUrl(Uri.parse('$_base$readyPath'));
          final response = await request.close().timeout(
            const Duration(seconds: 2),
          );
          final body = await response
              .transform(utf8.decoder)
              .join()
              .timeout(const Duration(seconds: 2));
          if (response.statusCode == 200) {
            final answer = jsonDecode(body);
            if (answer is Map<String, dynamic> && isReady(answer)) return;
          }
        } on SocketException {
          // The server is still loading the model.
        } on TimeoutException {
          // Keep the startup deadline bounded even for a stalled server.
        } on HttpException {
          if (generation != _generation) rethrow;
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      throw TimeoutException(
        '$name model startup exceeded ${startupLimit.inMinutes} minutes. $_log',
      );
    } catch (_) {
      await stop();
      rethrow;
    }
  }

  @override
  Future<String> transcribe(Uint8List wave, String language) async =>
      (await _request(wave, language, timed: false)).text;

  @override
  Future<TimedTranscript> transcribeTimed(Uint8List wave, String language) =>
      _request(wave, language, timed: true);

  Future<TimedTranscript> _request(
    Uint8List wave,
    String language, {
    required bool timed,
  }) async {
    if (_process == null || _client == null || _exitCode != null) {
      throw StateError('$name is not running. $_log');
    }
    final boundary = 'altranscribe-${DateTime.now().microsecondsSinceEpoch}';
    final head = StringBuffer();
    void field(String name, String value) => head.write(
      '--$boundary\r\nContent-Disposition: form-data; name="$name"\r\n\r\n$value\r\n',
    );
    // Without a language the model works it out itself.
    if (language != 'auto') field('language', language.split('-').first);
    field('response_format', timed ? 'verbose_json' : 'json');
    if (timed) field('timestamp_granularities[]', 'word');
    head.write(
      '--$boundary\r\nContent-Disposition: form-data; name="file"; filename="audio.wav"\r\nContent-Type: audio/wav\r\n\r\n',
    );
    // An hour of audio is a hundred megabytes: it goes out between the
    // form's parts as it is, not copied into one body first.
    final opening = utf8.encode(head.toString());
    final closing = utf8.encode('\r\n--$boundary--\r\n');
    final request = await _client!.postUrl(
      Uri.parse('$_base/v1/audio/transcriptions'),
    );
    request.headers
      ..set(
        HttpHeaders.contentTypeHeader,
        'multipart/form-data; boundary=$boundary',
      )
      ..set(HttpHeaders.authorizationHeader, 'Bearer $_key');
    request.contentLength = opening.length + wave.length + closing.length;
    request
      ..add(opening)
      ..add(wave)
      ..add(closing);
    try {
      // A long piece is one request.
      final response = await request.close().timeout(
        const Duration(minutes: 30),
      );
      final result = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) {
        throw HttpException('$name ${response.statusCode}: $result');
      }
      return decodeTranscript(
        jsonDecode(result) as Map<String, dynamic>,
        language,
      );
    } catch (_) {
      request.abort();
      rethrow;
    }
  }

  /// The text and, with `verbose_json`, its words in milliseconds. Programs
  /// list the words for the whole answer or with each of its segments.
  static TimedTranscript decodeTranscript(
    Map<String, dynamic> result,
    String language,
  ) {
    final text = result['text'];
    if (text is! String) {
      throw const FormatException('Transcription response has no text');
    }
    int ms(Object? seconds) => seconds is num
        ? (seconds * 1000).round()
        : throw const FormatException('Invalid word time');
    final listed =
        result['words'] as List? ??
        [
          for (final segment in result['segments'] as List? ?? const [])
            if (segment is Map) ...?segment['words'] as List?,
        ];
    // Words only place sentences in time; their script does not matter.
    final words = [
      for (final word in listed)
        if (word is Map && word['word'] is String)
          TimedWord(word['word'] as String, ms(word['start']), ms(word['end'])),
    ];
    return TimedTranscript(
      normalizeChineseScript(text.trim(), language),
      words,
    );
  }

  @override
  Future<void> stop() async {
    _generation++;
    _client?.close(force: true);
    _client = null;
    final process = _process;
    _process = null;
    if (process != null) {
      process.kill();
      await process.exitCode;
    }
  }
}
