import 'dart:typed_data';

import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/data/services/files/transcript_export.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final record = TranscriptRecord(
    id: 'r1',
    createdAt: DateTime(2026, 9, 24, 12, 14, 3),
    language: 'en',
    targetLanguage: 'zh',
    sources: ['microphone', 'system'],
    inputFile: r'C:\audio\lecture <1>.wav',
    title: 'Solar / panels: intro?',
    summary: 'Sun & silicon.\nTwo lines.',
    lines: [
      TranscriptLine(
        source: 'system',
        startMs: 0,
        endMs: 2000,
        text: 'Good <morning>',
        translation: '大家早上好。',
      ),
      TranscriptLine(
        source: 'microphone',
        startMs: 3725000,
        endMs: 3730000,
        text: 'Later',
        timingEstimated: true,
      ),
    ],
  );
  final single = TranscriptRecord(
    id: 'r4',
    createdAt: DateTime(2026, 1, 1),
    language: 'en',
    sources: ['file'],
    lines: [
      TranscriptLine(
        source: 'file',
        startMs: 5000,
        endMs: 5000,
        text: 'A --> B & C\nnext',
      ),
      TranscriptLine(source: 'file', startMs: 6000, endMs: 7000, text: ' '),
    ],
  );
  const exporter = TranscriptExporter(ExportLabels());

  test('plain text lists summary, sources and translations', () {
    final text = exporter.text(record);
    expect(text, startsWith('Solar / panels: intro?\n'));
    expect(text, contains('2 segments · lecture <1>.wav'));
    expect(text, contains('Summary\nSun & silicon.\nTwo lines.'));
    expect(text, contains('[00:00] System audio: Good <morning>\n'));
    expect(text, contains('\n                      大家早上好。\n'));
    expect(text, contains('[≈1:02:05] Microphone: Later'));
    expect(
      exporter.text(single),
      contains('[00:05] A --> B & C\n        next'),
    );
    expect(
      TranscriptExporter.fileName(single, ExportFormat.text),
      '2026-01-01 00-00-00.txt',
    );
  });

  test('subtitles give each line a cue with its translation below', () {
    expect(
      exporter.srt(record),
      '1\n00:00:00,000 --> 00:00:02,000\nGood <morning>\n大家早上好。\n\n'
      '2\n01:02:05,000 --> 01:02:10,000\nLater\n\n',
    );
  });

  test('WebVTT has the same cues, with its header, dots and escaped text', () {
    expect(
      exporter.vtt(record),
      'WEBVTT\n\n'
      '1\n00:00:00.000 --> 00:00:02.000\nGood &lt;morning&gt;\n大家早上好。\n\n'
      '2\n01:02:05.000 --> 01:02:10.000\nLater\n\n',
    );
    // An arrow in the text cannot end the timing line early.
    expect(
      exporter.vtt(single),
      'WEBVTT\n\n1\n00:00:05.000 --> 00:00:06.000\nA --&gt; B &amp; C next\n\n',
    );
    expect(ExportFormat.vtt.mimeType, 'text/vtt');
    expect(
      TranscriptExporter.fileName(record, ExportFormat.vtt),
      'Solar - panels- intro-.vtt',
    );
    final imported = record.copy()..title = null;
    expect(
      TranscriptExporter.fileName(imported, ExportFormat.vtt),
      'lecture -1-.vtt',
    );
  });

  test('markdown keeps hard line breaks between original and translation', () {
    final markdown = exporter.markdown(record);
    expect(exporter.markdown(single), contains('**0:05** A --> B'));
    expect(
      markdown,
      contains('**0:00** System audio · Good <morning>  \n大家早上好。  \n'),
    );
    expect(markdown, contains('**≈1:02:05** Microphone · Later  \n'));
  });

  test('html escapes content and only adds a player when media is given', () {
    final plain = exporter.html(record);
    expect(exporter.html(single), isNot(contains('class="source"')));
    expect(plain, contains('<title>Solar / panels: intro?</title>'));
    expect(plain, contains('Good &lt;morning&gt;'));
    expect(plain, contains('data-start="3725000"'));
    expect(plain, contains('Sun &amp; silicon.<br>Two lines.'));
    expect(plain, isNot(contains('<audio')));
    expect(plain, isNot(contains('<script>')));

    final audio = exporter.html(
      record,
      mediaSource: 'file:///C:/audio/lecture%20%3C1%3E.wav',
      mediaMime: 'audio/wav',
    );
    expect(audio, contains('<audio id="player" controls'));
    expect(audio, contains('src="file:///C:/audio/lecture%20%3C1%3E.wav"'));
    expect(audio, contains('<script>'));
    expect(
      audio,
      contains('id="follow-playback" type="checkbox" role="switch" checked'),
    );
    expect(audio, contains('data-start="0" data-end="2000"'));

    final video = exporter.html(
      record,
      mediaSource: TranscriptExporter.dataUri(
        Uint8List.fromList([1, 2, 3]),
        'video/mp4',
      ),
      mediaMime: 'video/mp4',
    );
    expect(video, contains('<video id="player" controls'));
    expect(video, contains('src="data:video/mp4;base64,AQID"'));
  });

  test('media types come from the file extension', () {
    expect(mediaMimeType('talk.M4A'), 'audio/mp4');
    expect(mediaMimeType('clip.webm'), 'video/webm');
    expect(mediaMimeType('unknown.bin'), 'application/octet-stream');
    expect(isVideoMimeType('video/quicktime'), isTrue);
  });
}
