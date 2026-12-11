import 'dart:async';
import 'dart:io';

import 'package:altranscribe/data/services/transcription/local_speech_server.dart';

/// Nemotron 3.5 Transcribe in a NeMo-Speech.cpp server. The model writes
/// punctuation itself and times every word, so files keep its own sentence
/// timing.
class TranscribeService extends LocalSpeechServer {
  TranscribeService(super.audio, {this.freeGpuMemory = nvidiaFreeMemory});

  /// Free GPU memory in bytes, or null when it cannot be read.
  final Future<int?> Function() freeGpuMemory;
  @override
  String get name => 'Transcribe';
  @override
  String get runtime => 'NeMo-Speech.cpp';
  @override
  String get outOfMemory => 'transcribeOutOfMemory';

  /// Twenty gigabytes come off the disk before the server is ready.
  @override
  Duration get startupLimit => const Duration(minutes: 10);

  /// Memory the server needs beyond its model files: KV cache, recurrent
  /// state and work buffers. Measured on an RTX 5090, a 55-minute piece
  /// peaked at 7.2 GB above the files.
  static const headroomBytes = 7500000000;

  /// What a live session adds to the files: its short windows stay near
  /// the 2.3 GB measured once the model has loaded.
  static const liveHeadroomBytes = 2500000000;

  /// Where NeMo-Speech.cpp's own installer puts the program, if it is there.
  static String? installedProgram() {
    final base = Platform.environment['LOCALAPPDATA'];
    if (!Platform.isWindows || base == null) return null;
    final path = '$base\\Programs\\NeMoSpeech\\bin\\nemo-speech.exe';
    return File(path).existsSync() ? path : null;
  }

  static List<File> _files(String model) =>
      Directory(File(model).parent.path)
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.gguf'))
          .toList();

  @override
  void requireFiles(String executable, String model) {
    if (!File(executable).existsSync()) {
      throw const FormatException('transcribeProgramMissing');
    }
    if (!File(model).existsSync() || _files(model).length < 2) {
      throw const FormatException('transcribeModelMissing');
    }
  }

  @override
  Future<void> requireMemory(String model) async {
    final needed =
        _files(model).fold<int>(0, (sum, file) => sum + file.lengthSync()) +
        headroomBytes;
    final free = await freeGpuMemory();
    if (free != null && free < needed) {
      throw FormatException(
        'transcribeMemory: ${(free / 1e9).toStringAsFixed(1)} '
        '${(needed / 1e9).toStringAsFixed(0)}',
      );
    }
  }

  @override
  List<String> arguments(String model, int port) => [
    'serve',
    '--asr-model',
    model,
    '--host',
    '127.0.0.1',
    '--port',
    '$port',
    // The 4-bit weights run only on CUDA; without it the server stops
    // instead of falling back to the CPU.
    '--device',
    'cuda:0',
    // The app sends one request at a time: two slots whose shared cache
    // holds an hour of audio use less memory than the default sixteen.
    '--asr.salm.max_sequences',
    '2',
    '--asr.salm.n_ctx_per_sequence',
    '36864',
  ];
  @override
  String get keyVariable => 'NEMO_SPEECH_HTTP_API_KEY';
  @override
  String get readyPath => '/ready';
  @override
  bool isReady(Map<String, dynamic> answer) {
    if (answer['ready'] != true) return false;
    backend = 'GPU · CUDA · NeMo-Speech.cpp';
    return true;
  }
}

/// The free memory nvidia-smi reports for the first GPU.
Future<int?> nvidiaFreeMemory() => _nvidiaMemory('free');

/// The first GPU's total memory.
Future<int?> nvidiaTotalMemory() => _nvidiaMemory('total');

Future<int?> _nvidiaMemory(String field) async {
  try {
    final result = await Process.run('nvidia-smi', [
      '--query-gpu=memory.$field',
      '--format=csv,noheader,nounits',
    ]).timeout(const Duration(seconds: 5));
    if (result.exitCode != 0) return null;
    final mebibytes = int.tryParse(
      (result.stdout as String).trim().split(RegExp(r'\s+')).first,
    );
    return mebibytes == null ? null : mebibytes * 1048576;
  } on Object {
    return null;
  }
}
