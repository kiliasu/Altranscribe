import 'dart:io';

import 'package:altranscribe/data/services/cloud/cloud_live.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/nemotron.dart';

void main() {
  final library = sherpaLibrary();
  final model = englishModel();
  final clip = File('build/spike/clip.wav');
  final ready = library != null && model != null && clip.existsSync();

  test(
    'late punctuation joins the line before and batching changes nothing',
    () async {
      final engine = await englishEngine(library!, model!);
      addTearDown(engine.stop);
      final wave = await clip.readAsBytes();
      Future<List<String>> run(int every) async {
        final out = <String>[];
        final live = await engine.openLive(
          source: 'system',
          language: 'en',
          onText: (update) {
            if (update.finalized) out.add(update.text);
          },
          onAmend: (_, text) => out.add('+$text'),
        );
        await play(live, wave, 0, 90000, every: every);
        await live.finish();
        return out;
      }

      final paced = await run(100);
      final bunched = await run(2500);
      expect(bunched, paced, reason: 'grouping of frames must not matter');
      final lines = paced.where((text) => !text.startsWith('+')).toList();
      expect(lines, isNotEmpty);
      for (final line in lines) {
        expect(line, isNot(matches(RegExp(r'^[.,!?;:]'))), reason: line);
      }
      expect(paced.where((text) => text.startsWith('+')), isNotEmpty);
    },
    skip: ready
        ? false
        : 'needs the sherpa-onnx library, a model and build/spike/clip.wav',
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test(
    'a pause keeps line times on the session clock',
    () async {
      final engine = await englishEngine(library!, model!);
      addTearDown(engine.stop);
      final wave = await clip.readAsBytes();
      Future<List<CloudLiveText>> run(int resumeAt) async {
        final out = <CloudLiveText>[];
        final live = await engine.openLive(
          source: 'system',
          language: 'en',
          onText: (update) {
            if (update.finalized) out.add(update);
          },
        );
        await play(live, wave, 13000, 31000);
        await live.flush();
        await play(live, wave, 31000, 52000, sessionFrom: resumeAt);
        await live.finish();
        return out;
      }

      // Resuming at once or ten seconds later decodes the same audio the
      // same way; only the session times of what follows the pause move.
      final soon = await run(31000);
      final later = await run(41000);
      expect(later.map((line) => line.text), soon.map((line) => line.text));
      for (var i = 0; i < soon.length; i++) {
        final shift = soon[i].startMs >= 31000 ? 10000 : 0;
        expect(
          later[i].startMs,
          soon[i].startMs + shift,
          reason: later[i].text,
        );
        expect(later[i].endMs, soon[i].endMs + shift, reason: later[i].text);
      }
      final resumed = later.where((line) => line.startMs >= 41000).toList();
      expect(resumed, isNotEmpty);
      // "is changing" begins about half a second into the resumed audio; the
      // silence that closes the paused stream must not push it further.
      expect(resumed.first.startMs, lessThan(42500));
      for (final line in later) {
        expect(line.endMs - line.startMs, greaterThan(300), reason: line.text);
        expect(line.endMs, lessThanOrEqualTo(62000));
      }
    },
    skip: ready
        ? false
        : 'needs the sherpa-onnx library, a model and build/spike/clip.wav',
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
