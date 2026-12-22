import 'dart:io';
import 'dart:typed_data';

import 'package:altranscribe/data/services/files/audio_file_decoder.dart';
import 'package:altranscribe/data/services/files/pause_cutter.dart';
import 'package:altranscribe/data/services/models/model_catalog.dart';
import 'package:altranscribe/data/services/transcription/nemotron_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

// What the Nemotron tests share: the native library, the English model
// and the lecture clip on a developer machine, and how audio is fed in.

/// The native library and a downloaded model are only present on a developer
/// machine; elsewhere these tests are skipped rather than failed.
String? sherpaLibrary() {
  final dir = Directory(
    '.tools/pub-cache/hosted/pub.dev/sherpa_onnx_windows-1.13.8/windows',
  );
  return Platform.isWindows && dir.existsSync() ? dir.absolute.path : null;
}

String? englishModel() {
  final folder = Directory(
    '.tools/sherpa-onnx/models/sherpa-onnx-nemotron-speech-streaming-en-0.6b-560ms-int8-2026-04-25',
  );
  return folder.existsSync() ? folder.absolute.path : null;
}

Uint8List pcmSlice(Uint8List wave, int fromMs, int toMs) =>
    Uint8List.sublistView(wave, 44 + fromMs * 32, 44 + toMs * 32);

/// A catalog whose Nemotron folder is the spike model on this machine.
class SpikeCatalog extends FakeModelCatalog {
  SpikeCatalog(this.modelFolder);
  final String modelFolder;
  @override
  String folder(FolderModel model) => modelFolder;
}

/// Feeds a stretch of the clip as 100 ms frames placed at [sessionFrom],
/// waiting every [every] ms like capture would.
Future<void> play(
  NemotronLive live,
  Uint8List wave,
  int fromMs,
  int toMs, {
  int sessionFrom = -1,
  int every = 500,
}) async {
  final shift = sessionFrom < 0 ? 0 : sessionFrom - fromMs;
  for (var ms = fromMs; ms < toMs; ms += 100) {
    live.add(pcmSlice(wave, ms, ms + 100), ms + shift, ms + shift + 100);
    if ((ms + 100 - fromMs) % every == 0) await live.idle;
  }
}

/// Decodes a file to one long stretch of the clip, so a cancel lands while
/// the engine is still working on it.
class ClipDecoder extends AudioFileDecoder {
  ClipDecoder(this.pcm);
  final Uint8List pcm;
  bool started = false;
  @override
  Stream<FileAudioChunk> decode(
    String path, {
    int chunkSeconds = 20,
    PauseCutter? cutter,
  }) async* {
    started = true;
    yield FileAudioChunk(pcm, 0, pcm.length ~/ 32);
  }

  @override
  Future<void> cancel() async {}
}

Matcher stoppedError() => throwsA(
  isA<StateError>().having((e) => e.message, 'message', 'nemotronStopped'),
);

Future<NemotronEngine> englishEngine(String library, String model) async {
  final engine = NemotronEngine(libraryPath: library);
  await engine.start('', model, Directory('unused'));
  return engine;
}
