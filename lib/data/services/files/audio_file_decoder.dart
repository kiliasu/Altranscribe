import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:altranscribe/data/services/files/media_paths.dart';
import 'package:altranscribe/data/services/files/pause_cutter.dart';

const audioFileExtensions = [
  'wav',
  'mp3',
  'm4a',
  'flac',
  'ogg',
  'opus',
  'aac',
  'wma',
  'mp4',
  'mkv',
  'webm',
  'mov',
];

bool isSupportedAudioFile(String path) => audioFileExtensions.contains(
  mediaFileName(path).split('.').last.toLowerCase(),
);

class FileAudioChunk {
  const FileAudioChunk(this.pcm, this.startMs, this.endMs);
  final Uint8List pcm;
  final int startMs;
  final int endMs;
}

abstract class AudioFileDecoder {
  /// Told the end of each piece of audio as it is read from the file, before
  /// any cutting, so progress shows while a long piece collects.
  void Function(int endMs)? onDecoded;

  /// The file's length in milliseconds when it can be read without
  /// decoding, else null.
  Future<int?> durationMs(String path) async => null;

  /// The file's audio in pieces of [chunkSeconds], or cut at pauses by
  /// [cutter] when one is given.
  Stream<FileAudioChunk> decode(
    String path, {
    int chunkSeconds = 20,
    PauseCutter? cutter,
  });
  Future<void> cancel();
}

/// Streams local media through FFmpeg; pipe backpressure bounds decoded audio
/// memory even when the model is much slower than decoding.
class FfmpegAudioDecoder extends AudioFileDecoder {
  FfmpegAudioDecoder({this.executable = 'ffmpeg'});
  final String executable;
  Process? _process;
  int _generation = 0;

  /// Check once per batch before loading speech or creating any records.
  Future<void> checkAvailable() async {
    final generation = _generation;
    try {
      final process = await Process.start(executable, ['-nostdin', '-version']);
      _process = process;
      try {
        if (generation != _generation) process.kill();
        await Future.wait<void>([
          process.exitCode,
          process.stdout.drain<void>(),
          process.stderr.drain<void>(),
        ]).timeout(const Duration(seconds: 5));
        if (await process.exitCode != 0) {
          throw const FormatException('ffmpegMissing');
        }
      } finally {
        process.kill();
        if (identical(_process, process)) _process = null;
      }
    } on ProcessException {
      throw const FormatException('ffmpegMissing');
    } on TimeoutException {
      throw const FormatException('ffmpegMissing');
    }
  }

  @override
  Future<int?> durationMs(String path) async {
    try {
      // Asked for no output, FFmpeg describes the input and stops.
      final result = await Process.run(executable, [
        '-hide_banner',
        '-nostdin',
        '-i',
        File(path).absolute.path,
      ]).timeout(const Duration(seconds: 10));
      return parseDuration('${result.stderr}');
    } on Object {
      return null;
    }
  }

  /// The length FFmpeg prints for an input, as `Duration: 01:13:19.25`.
  static int? parseDuration(String output) {
    final match = RegExp(r'Duration: (\d+):(\d\d):(\d\d)(?:\.(\d+))?')
        .firstMatch(output);
    if (match == null) return null;
    final fraction = (match[4] ?? '').padRight(3, '0').substring(0, 3);
    return ((int.parse(match[1]!) * 60 + int.parse(match[2]!)) * 60 +
                int.parse(match[3]!)) *
            1000 +
        int.parse(fraction);
  }

  @override
  Stream<FileAudioChunk> decode(
    String path, {
    int chunkSeconds = 20,
    PauseCutter? cutter,
  }) => cutter == null
      ? _decode(path, chunkSeconds)
      : cutter.cut(_decode(path, 10));

  Stream<FileAudioChunk> _decode(String path, int chunkSeconds) async* {
    final generation = _generation;
    if (!isSupportedAudioFile(path)) {
      throw const FormatException('unsupportedFile');
    }
    if (!await File(path).exists()) throw const FormatException('fileMissing');
    if (generation != _generation) return;
    final Process process;
    try {
      process = await Process.start(executable, [
        '-hide_banner',
        '-loglevel',
        'error',
        '-nostdin',
        '-i',
        File(path).absolute.path,
        '-map',
        '0:a:0',
        '-vn',
        // A soundtrack that starts after the video keeps its place on the
        // video's clock: silence fills the start. Later timing stays as is.
        '-af',
        'aresample=async=1:min_hard_comp=100000:first_pts=0',
        '-ac',
        '1',
        '-ar',
        '16000',
        '-f',
        's16le',
        'pipe:1',
      ]);
    } on ProcessException {
      throw const FormatException('ffmpegMissing');
    }
    _process = process;
    final errors = process.stderr.listen((_) {});
    final buffer = BytesBuilder(copy: false);
    var consumed = 0;
    var decoded = false;
    final chunkBytes = chunkSeconds * 32000;
    try {
      if (generation != _generation) return;
      await for (final bytes in process.stdout) {
        if (generation != _generation) return;
        buffer.add(bytes);
        while (buffer.length >= chunkBytes) {
          final available = buffer.takeBytes();
          // Prefer the quietest 100 ms boundary near the end of the window.
          var end = chunkBytes;
          var quietest = 0.003 * 32768;
          final samples = ByteData.sublistView(available);
          for (
            var offset = chunkBytes - 2 * 32000;
            offset < chunkBytes;
            offset += 3200
          ) {
            var level = 0.0;
            for (var i = offset; i < offset + 3200; i += 2) {
              level += samples.getInt16(i, Endian.little).abs();
            }
            level /= 1600;
            if (level <= quietest) {
              quietest = level;
              end = offset + 1600;
            }
          }
          buffer.add(Uint8List.sublistView(available, end));
          decoded = true;
          onDecoded?.call((consumed + end) ~/ 32);
          yield FileAudioChunk(
            Uint8List.sublistView(available, 0, end),
            consumed ~/ 32,
            (consumed + end) ~/ 32,
          );
          consumed += end;
          if (generation != _generation) return;
        }
      }
      final code = await process.exitCode;
      if (generation != _generation) return;
      if (code != 0) throw const FormatException('fileDecodeFailed');
      if (buffer.length >= 2) {
        final remaining = buffer.takeBytes();
        decoded = true;
        onDecoded?.call((consumed + remaining.length) ~/ 32);
        yield FileAudioChunk(
          remaining,
          consumed ~/ 32,
          (consumed + remaining.length) ~/ 32,
        );
      }
      if (!decoded) throw const FormatException('fileNoAudio');
    } finally {
      process.kill();
      await process.exitCode;
      await errors.cancel();
      if (identical(_process, process)) _process = null;
    }
  }

  @override
  Future<void> cancel() async {
    _generation++;
    final process = _process;
    process?.kill();
    await process?.exitCode;
  }
}
