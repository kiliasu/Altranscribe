import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

typedef Frame = ({int ms, Object data});

/// Raw messages and review copies use the same envelope. Never include
/// payloads or parser exceptions in test-runner logs.
class InboundPacket {
  InboundPacket._(
    this.seq,
    this.ms,
    this.audioMs,
    this.connection,
    this.data,
    this.event,
  );

  factory InboundPacket.parse(String line) {
    try {
      final row = jsonDecode(line) as Map<String, dynamic>;
      final Object data;
      if (row['payloadBase64'] is String) {
        data = base64Decode(row['payloadBase64'] as String);
      } else if (row['payload'] is Map) {
        final cleaned = jsonEncode(row['payload']);
        data = row['kind'] == 'binary' ? utf8.encode(cleaned) : cleaned;
      } else {
        final raw = row['payload'] as String;
        data = row['kind'] == 'binary' ? utf8.encode(raw) : raw;
      }
      final event = jsonDecode(
        data is String ? data : utf8.decode(data as List<int>),
      ) as Map<String, dynamic>;
      return InboundPacket._(
        row['seq'] as int,
        (row['tMs'] ??
                (row['elapsedUs'] != null
                    ? (row['elapsedUs'] as int) / 1000
                    : row['elapsedMs']))
            as num,
        row['audioMs'] as int?,
        (row['connection'] ?? 0) as int,
        data,
        event,
      );
    } catch (_) {
      throw const FormatException('Invalid Gemini trace packet');
    }
  }
  final int seq, connection;
  final num ms;
  final int? audioMs;
  final Object data;
  final Map<String, dynamic> event;
}

class TraceFixture {
  TraceFixture(String path) {
    final bytes = File('$path.wav').readAsBytesSync();
    final wave = ByteData.sublistView(bytes);
    if (ascii.decode(bytes.sublist(0, 4)) != 'RIFF' ||
        ascii.decode(bytes.sublist(8, 12)) != 'WAVE' ||
        wave.getUint16(20, Endian.little) != 1 ||
        wave.getUint16(22, Endian.little) != 1 ||
        wave.getUint32(24, Endian.little) != 16000 ||
        wave.getUint16(34, Endian.little) != 16 ||
        ascii.decode(bytes.sublist(36, 40)) != 'data' ||
        wave.getUint32(40, Endian.little) != bytes.length - 44) {
      throw const FormatException('Expected mono 16 kHz PCM16 WAV');
    }
    pcm = Uint8List.sublistView(bytes, 44);
    int seq = -1;
    num time = -1;
    int? ready;
    final seen = <String>{};
    for (final line in File('$path.jsonl').readAsLinesSync()) {
      if (line.trim().isEmpty) continue;
      final packet = InboundPacket.parse(line);
      final n = packet.seq, ms = packet.ms;
      if (n <= seq || ms < time || ms < 0) {
        throw const FormatException('Non-monotonic input');
      }
      seq = n;
      time = ms;
      if (packet.connection != 0) {
        throw const FormatException('Use a single connection per fixture.');
      }
      final event = packet.event;
      if (event.containsKey('setupComplete')) ready ??= ms.round();
      final elapsed = ms.round() - (ready ?? ms.round());
      final audioMs = packet.audioMs;
      // Windows captures the replay clock at WebSocket receive, including
      // flush audio and late output. Other senders can use monotonic time.
      // A capture may stop advancing audioMs at the last input sample.
      // Replay its drain in arrival order on the recording's relative clock.
      final at =
          audioMs != null && audioMs == pcm.length ~/ 32 && elapsed > audioMs
          ? elapsed
          : (audioMs ?? elapsed);
      if (at < 0 || (frames.isNotEmpty && at < frames.last.ms)) {
        throw const FormatException('Non-monotonic audio clock');
      }
      frames.add((ms: at, data: packet.data));
      final id = event['event_id'] as String?;
      if (id != null && !seen.add(id)) continue;
      final content = event['serverContent'] as Map?;
      source.write(content?['inputTranscription']?['text'] ?? '');
      target.write(content?['outputTranscription']?['text'] ?? '');
    }
    if (ready == null) throw const FormatException('Missing setupComplete');
  }
  // A recording may finish before the end of synthesized playback. Inspect
  // every unsent packet independently. Even a receipt or a usage message
  // alongside the audio must fail this check.
  bool onlyAudioRemains(int next) => frames.skip(next).every((frame) {
    final raw = frame.data;
    final event =
        jsonDecode(raw is String ? raw : utf8.decode(raw as List<int>)) as Map;
    final sc = event['serverContent'];
    if (event.length != 1 || sc is! Map || sc.length != 1) return false;
    final turn = sc['modelTurn'];
    if (turn is! Map || !turn.keys.every((k) => k == 'parts' || k == 'role')) {
      return false;
    }
    final parts = turn['parts'];
    return parts is List &&
        parts.isNotEmpty &&
        parts.every((p) {
          if (p is! Map || p.length != 1 || p['inlineData'] is! Map) {
            return false;
          }
          final type = p['inlineData']['mimeType'];
          return type is String && type.startsWith('audio/');
        });
  });

  final source = StringBuffer(), target = StringBuffer();
  late final Uint8List pcm;
  final frames = <Frame>[];
}
