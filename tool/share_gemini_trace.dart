// Derive a replay copy of a *synthetic* conversation. The transcripts
// themselves are kept verbatim. This cannot anonymize private speech.
import 'dart:convert';
import 'dart:io';

import 'trace_fixture.dart';

class _ReviewCopy {
  final _ids = <String, int>{};
  static const _transcripts = [
    'inputTranscription',
    'outputTranscription',
    'interimInputTranscription',
  ];
  static final _offset = RegExp(r'^\d+(?:\.\d+)?s$');

  Map<String, Object> _content(Map content) {
    final parts = content['modelTurn']?['parts'] as List?;
    return {
      for (final field in _transcripts)
        if (content[field] case final Map transcript)
          field: {
            if (transcript['text'] case final String text) 'text': text,
            for (final key in ['startOffset', 'endOffset'])
              if (transcript[key] case final String time
                  when _offset.hasMatch(time))
                key: time,
          },
      for (final key in ['generationComplete', 'turnComplete', 'interrupted'])
        if (content[key] case final bool value) key: value,
      // Keep the number of parts and the presence of audio, never its bytes.
      if (parts != null)
        'modelTurn': {
          if (content['modelTurn']['role'] == 'model') 'role': 'model',
          'parts': [
            for (final part in parts)
              {
                if (part['inlineData'] case final Map inline)
                  'inlineData': {
                    'data': '',
                    if (inline['mimeType'] case final String mime
                        when RegExp(r'^audio/[a-z0-9-]+(;rate=\d+)?$')
                            .hasMatch(mime))
                      'mimeType': mime,
                    if (inline['redactedBytes'] case final int size)
                      'redactedBytes': size
                    else if (inline['data'] case final String data)
                      'redactedBytes': base64Decode(data).length,
                  },
              },
          ],
        },
    };
  }

  String encode(InboundPacket packet) {
    final event = packet.event;
    // Positive list only. Even setupComplete can carry a session identifier.
    final clean = {
      if (event['event_id'] case final String id)
        'event_id': _ids.putIfAbsent(id, () => _ids.length).toString(),
      for (final field in ['setupComplete', 'usageMetadata', 'error'])
        if (event.containsKey(field)) field: <String, Object>{},
      if (event['voiceActivity']?['type']
          case 'ACTIVITY_START' || 'ACTIVITY_END')
        'voiceActivity': {'type': event['voiceActivity']['type']},
      if (event['goAway']?['timeLeft'] case final String duration
          when _offset.hasMatch(duration))
        'goAway': {'timeLeft': duration},
      if (event['serverContent'] case final Map content)
        'serverContent': _content(content),
    };
    return jsonEncode({
      'seq': packet.seq,
      'tMs': packet.ms,
      'connection': packet.connection,
      if (packet.audioMs != null) 'audioMs': packet.audioMs,
      'kind': packet.data is String ? 'text' : 'binary',
      'payload': clean,
    });
  }
}

void main(List<String> args) {
  if (args.length != 2 ||
      args.first != '--synthetic' ||
      !args.last.endsWith('.jsonl')) {
    stderr.writeln(
      'Usage: dart tool/share_gemini_trace.dart --synthetic <local.jsonl>',
    );
    exitCode = 64;
    return;
  }
  try {
    final file = File(File(args.last).resolveSymbolicLinksSync());
    for (var d = file.parent; ; d = d.parent) {
      if (FileSystemEntity.typeSync('${d.path}/.git') !=
          FileSystemEntityType.notFound) {
        throw const FormatException();
      }
      if (d.parent.path == d.path) break;
    }
    final copy = _ReviewCopy();
    final lines = file
        .readAsLinesSync()
        .where((line) => line.trim().isNotEmpty)
        .map(InboundPacket.parse)
        .map(copy.encode)
        .toList();
    if (lines.isEmpty) throw const FormatException();
    final out = File(
      '${file.path.substring(0, file.path.length - 6)}.review.jsonl',
    );
    out.createSync(exclusive: true);
    out.writeAsStringSync('${lines.join('\n')}\n', flush: true);
    stdout.writeln(
      'Created a review copy of ${lines.length} packets. Check all transcript text before sharing.',
    );
  } catch (_) {
    stderr.writeln(
      'Cannot prepare review copy. Check the source, location and output name.',
    );
    exitCode = 1;
  }
}
