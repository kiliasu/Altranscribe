import 'dart:io';
import 'dart:math';

import 'package:altranscribe/data/services/transcription/local_speech_server.dart';

/// Cohere Transcribe 2 in a CrispASR server. The model punctuates and times
/// every word. The program cuts what it is sent into pieces of at most 35
/// seconds itself, at quiet moments, as Cohere's own code does.
class CohereService extends LocalSpeechServer {
  CohereService(super.audio);
  @override
  String get name => 'Cohere';
  @override
  String get runtime => 'CrispASR';
  @override
  String get outOfMemory => 'cohereOutOfMemory';
  @override
  Duration get startupLimit => const Duration(minutes: 3);

  @override
  void requireFiles(String executable, String model) {
    if (!File(executable).existsSync()) {
      throw const FormatException('cohereProgramMissing');
    }
    if (!File(model).existsSync()) {
      throw const FormatException('cohereModelMissing');
    }
  }

  @override
  List<String> arguments(String model, int port) => [
    '--server',
    '--model',
    model,
    // Named, the program neither guesses the engine from the file nor holds
    // the language to Whisper's list.
    '--backend',
    'cohere_v2',
    '--host',
    '127.0.0.1',
    '--port',
    '$port',
    // What does not run on a GPU runs on these.
    '--threads',
    '${min(8, max(1, Platform.numberOfProcessors ~/ 2))}',
  ];
  @override
  String get keyVariable => 'CRISPASR_API_KEYS';
  @override
  String get readyPath => '/health';
  @override
  bool isReady(Map<String, dynamic> answer) => answer['status'] == 'ok';

  /// The program names the device once the model is loaded: CUDA0, Vulkan0
  /// or CPU. The builds for a GPU run on the CPU where there is none.
  @override
  void observe(String log) {
    final device = deviceFromLog(log);
    if (device != null) backend = '$device · CrispASR';
  }

  static String? deviceFromLog(String log) {
    final device = RegExp(
      r'^cohere_v2: encoder .*\bbackend (\w+)\s*$',
      multiLine: true,
    ).firstMatch(log)?[1];
    if (device == null) return null;
    if (device == 'CPU') return 'CPU';
    return 'GPU · ${device.replaceFirst(RegExp(r'\d+$'), '')}';
  }
}
