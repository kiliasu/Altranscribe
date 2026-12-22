import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/features/records/record_labels.dart';
import 'package:flutter_test/flutter_test.dart';

TranscriptRecord record({
  String? title,
  String status = 'completed',
  int lines = 2,
  DateTime? at,
}) => TranscriptRecord(
  id: 'r',
  createdAt: at ?? DateTime(2026, 11, 10, 22, 3, 6),
  language: 'en',
  sources: ['microphone'],
  title: title,
  status: status,
  lines: [
    for (var i = 0; i < lines; i++)
      TranscriptLine(
        source: 'microphone',
        startMs: i * 60000,
        endMs: i * 60000 + 35000,
        text: 'line $i',
      ),
  ],
);

void main() {
  final now = DateTime(2026, 11, 11, 0, 30);

  test(
    'a short interval across midnight shows yesterday and an interruption',
    () {
      // Untitled, the title is the date already.
      expect(recordLine(record(), false, now: now), '1:35');
      // Any other state is named.
      expect(
        recordLine(
          record(title: 'Cut short', status: 'interrupted'),
          false,
          now: now,
        ),
        '昨天 22:03 · 1:35 · 上次意外中断',
      );
    },
  );

  test('a transcript only just begun is not one without speech', () {
    final started = record(
      title: 'Talk',
      lines: 0,
      status: 'recording',
      at: DateTime(2026, 11, 11, 0, 5),
    );
    expect(recordLine(started, false, now: now), '今天 00:05 · 转录中');
    started.status = 'completed';
    expect(recordLine(started, false, now: now), '今天 00:05 · 无语音');
  });
}
