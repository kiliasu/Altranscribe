import 'package:altranscribe/data/models/transcript_record.dart';

import 'dart:io';

import 'package:altranscribe/data/services/translation/translation_context.dart';
import 'package:altranscribe/data/repositories/record_store.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';
import '../transcription/realtime_test.dart' show until;

import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:altranscribe/data/models/caption_preferences.dart';

void main() {
  test(
    'caption and translation-context preferences survive controller restart',
    () async {
      final root = Directory('build/test-data');
      await root.create(recursive: true);
      final directory = await root.createTemp('caption-settings-');
      addTearDown(() => directory.delete(recursive: true));
      RealtimeController controller() => testController(
        store: RecordStore(directory),
        catalog: FakeModelCatalog(),
      );
      final first = controller();
      final second = controller();
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      first.translationContext = const TranslationContextPolicy(
        automatic: false,
        count: 3,
      );
      first.translationRules = 'Keep technical speech neutral. No emoji.';
      await first.setCaptionPreferences(
        const CaptionPreferences(
          sentences: 5,
          original: false,
          translation: true,
          opacity: .6,
          fontSize: 32,
          font: 'NotoSansSC',
        ),
      );
      await second.initialize();
      expect(
        second.captionPreferences.toJson(),
        first.captionPreferences.toJson(),
      );
      expect(
        second.translationContext.toJson(),
        first.translationContext.toJson(),
      );
      expect(second.captionsVisible, false);
      expect(second.translationRules, first.translationRules);
    },
  );

  test(
    'realtime supplies context without crossing sources or sessions',
    () async {
      final live = fakeController()..generateSummary = false;
      addTearDown(live.dispose);
      final translator = live.translator as FakeTranslator;
      final audio = live.audio as FakeAudio;
      await live.start(
        microphone: true,
        system: true,
        language: 'en',
        targetLanguage: 'zh',
      );
      for (final entry in [
        ('system', 0),
        ('microphone', 2000),
        ('system', 4000),
      ]) {
        audio.events.add(chunk(entry.$1, entry.$2));
        final count = translator.calls.length + 1;
        await until(
          () => translator.calls.length == count && !live.translating,
        );
      }
      expect(translator.contexts[0], isEmpty);
      expect(translator.contexts[1], isEmpty);
      expect(translator.contexts[2].single.translation, '测试译文');
      await live.stop();
      await live.start(
        microphone: false,
        system: true,
        language: 'en',
        targetLanguage: 'zh',
      );
      audio.finalEvents.add(chunk('system', 0));
      await live.stop();
      expect(translator.contexts.last, isEmpty);
    },
  );

  test('context respects time, source and limits but retains earlier named references', () {
    TranscriptLine line(int second, String text, [String? translation]) =>
        TranscriptLine(
          source: 'microphone',
          startMs: second * 1000,
          endMs: second * 1000 + 2000,
          text: text,
          translation: translation,
          translationStatus: translation == null ? 'none' : 'done',
        );
    final hinata = line(0, 'Hinata will lead the review.', '日向会主持这次评审。');
    // The other source and unfinished text are never referenced.
    final otherSource = TranscriptLine(
      source: 'system',
      startMs: 220000,
      endMs: 222000,
      text: 'Hinata is on the call.',
      translation: '比娜塔在通话中。',
      translationStatus: 'done',
    );
    final unfinished = line(230, 'Hinata wants GPU numbers', '日向想要 GPU 数据')
      ..transcriptionStatus = 'partial';
    final gpu = line(5, 'The build uses GPU inference.', '构建使用 GPU 推理。');
    final untranslated = line(10, 'Hinata joined late.');
    final prior = line(200, 'revised text', '修订内容');
    final current = line(240, 'Hinata said the GPU build is ready.');
    final record = TranscriptRecord(
      id: 'session-1',
      createdAt: DateTime(2026),
      language: 'en',
      sources: ['microphone', 'system'],
      lines: [
        hinata,
        gpu,
        untranslated,
        prior,
        otherSource,
        unfinished,
        current,
        line(250, 'Hinata left.', '日向离开了。'),
      ],
    );
    final context = const TranslationContextPolicy().select(record, current);
    expect(context.map((item) => item.text), [
      hinata.text,
      gpu.text,
      prior.text,
    ]);
    expect(context.first.translation, hinata.translation);

    // With no matching names only manual mode reaches back this far.
    expect(const TranslationContextPolicy().select(record, prior), isEmpty);
    final manual = const TranslationContextPolicy(
      automatic: false,
      count: 1,
    ).select(record, prior);
    expect(manual.single.text, untranslated.text);
    expect(manual.single.translation, isNull);
    final bounded = TranslationContextPolicy.bound([
      TranslationContext('字' * 3000, '文' * 3000),
    ]);
    expect(
      bounded.single.text.runes.length +
          bounded.single.translation!.runes.length,
      2400,
    );
    expect(
      TranslationContextPolicy.nameTokens(
        "The review moved. We asked Geoffrey and NASA. Let's go.",
      ),
      {'Geoffrey', 'NASA'},
    );
    expect(TranslationContextPolicy.nameTokens('我们明天和 Hinata 一起用 whisper。'), {
      'Hinata',
      'whisper',
    });
    expect(TranslationContextPolicy.nameTokens('ヒナタさんは来ます。'), {'ヒナタ'});
    expect(
      TranslationContextPolicy.mentions('Geoffreys arrived', 'Geoffrey'),
      false,
    );
  });
}
