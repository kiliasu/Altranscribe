import 'package:altranscribe/data/models/transcript_record.dart';

import 'dart:async';

import 'package:altranscribe/app/app.dart';
import 'package:altranscribe/features/records/records_screen.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:altranscribe/data/services/files/audio_file_decoder.dart';
import 'package:altranscribe/data/services/files/pause_cutter.dart';
import 'package:altranscribe/data/services/files/text_cleanup.dart';
import 'package:altranscribe/shared/ui/audio_visualizer.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';

class _FileDecoder extends AudioFileDecoder {
  final chunks = StreamController<FileAudioChunk>();
  @override
  Stream<FileAudioChunk> decode(
    String path, {
    int chunkSeconds = 20,
    PauseCutter? cutter,
  }) => chunks.stream;
  @override
  Future<void> cancel() => chunks.close();
}

void main() {
  setUpAll(() async {
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
    for (final family in ['RobotoFlex', 'MaterialSymbolsRounded']) {
      await (FontLoader(
        family,
      )..addFont(rootBundle.load('assets/fonts/$family.ttf'))).load();
    }
    final chinese = FontLoader('NotoSansSC');
    for (final weight in ['Regular', 'Medium', 'Bold']) {
      chinese.addFont(rootBundle.load('assets/fonts/NotoSansSC-$weight.ttf'));
    }
    await chinese.load();
  });

  testWidgets(
    'discard confirmation pauses capture, cancel stays paused and history deletion is confirmed',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      final controller = fakeController();
      addTearDown(controller.dispose);
      final saved = TranscriptRecord(
        id: 'session-42',
        createdAt: DateTime(2026, 9, 12, 10, 20),
        language: 'en',
        sources: ['microphone'],
        lines: [],
        status: 'completed',
        title: '保留的历史记录',
      );
      await controller.store.save(saved);
      controller.records = [saved];
      await tester.pumpWidget(AltranscribeApp(realtime: controller));
      await tester.pumpAndSettle();
      Future<void> tap(String key) async {
        await tester.tap(find.byKey(Key(key)));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      await tap('start');
      final id = controller.record!.id;
      await tap('discard-session');
      expect(controller.phase, SessionPhase.paused);
      expect((controller.audio as FakeAudio).paused, true);
      expect(find.byKey(const Key('confirm-discard')), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(controller.phase, SessionPhase.paused);
      expect(controller.record!.id, id);
      expect((controller.store as MemoryStore).values.containsKey(id), true);
      await tap('pause');
      expect(controller.phase, SessionPhase.listening);
      await tap('discard-session');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(controller.phase, SessionPhase.paused);
      await tap('discard-session');
      await tap('confirm-discard');
      expect(controller.active, false);
      expect((controller.store as MemoryStore).values.containsKey(id), false);
      expect(controller.records.single.id, saved.id);
      await tap('nav-1');
      // The library says when it was made the way one would say it.
      expect(find.text('9月12日 10:20 · 无语音'), findsOneWidget);
      // On a phone, deleting is in the row's menu.
      Future<void> delete() async {
        await tap('more-${saved.id}');
        await tester.tap(find.text('删除记录'));
        await tester.pumpAndSettle();
      }

      await delete();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(controller.records.single.id, saved.id);
      await delete();
      await tap('confirm-delete');
      expect(controller.records, isEmpty);
      expect((controller.store as MemoryStore).values, isEmpty);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'navigation keeps capture while minimized, swaps languages, searches and opens records',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 820);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      final controller = fakeController();
      addTearDown(controller.dispose);
      controller.model =
          '${controller.catalog.directory.path}/ggml-large-v3-turbo.bin';
      controller.translationModel = 'gemma3:12b';
      controller.records = [
        TranscriptRecord(
          id: 'session-100',
          createdAt: DateTime(2026, 9, 11, 10, 32, 18),
          language: 'en',
          sources: ['microphone'],
          title: 'GPU 联调与翻译队列讨论',
          summary: '团队讨论了 GPU 转录和翻译队列。',
          summaryStatus: 'done',
          status: 'completed',
          lines: [
            TranscriptLine(
              source: 'microphone',
              startMs: 4000,
              endMs: 11000,
              text: "Okay, let's start with the GPU results from yesterday.",
              translation: '好，我们先从昨天的 GPU 测试结果开始。',
              translationStatus: 'done',
            ),
          ],
        ),
        TranscriptRecord(
          id: 'session-200',
          createdAt: DateTime(2026, 9, 10, 16, 5, 44),
          language: 'en',
          sources: ['system'],
          status: 'completed',
          lines: [],
        ),
      ];
      for (final record in controller.records) {
        await controller.store.save(record);
      }
      await tester.pumpWidget(AltranscribeApp(realtime: controller));
      await tester.pumpAndSettle();
      Future<void> tap(Key key) async {
        await tester.ensureVisible(find.byKey(key));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(key));
        await tester.pumpAndSettle();
      }

      await tap(const Key('swap-languages'));
      await tap(const Key('system-audio'));
      await tap(const Key('start'));
      expect(controller.record!.language, 'zh');
      expect(controller.record!.targetLanguage, 'en');
      (controller.audio as FakeAudio).events.add(chunk('microphone', 0));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.byType(AudioLevelHistory), findsNWidgets(2));
      final activeRecord = controller.record!.id;
      await tap(const Key('minimize-session'));
      expect(controller.active, true);
      expect(find.byKey(const Key('restore-session')), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const Key('mini-translation'))).data,
        '测试译文',
      );
      // A line that its translation only repeats is there once, in a panel
      // of the same height.
      final corner = tester.getSize(find.byKey(const Key('restore-session')));
      final line = controller.record!.lines.last;
      line.translation = line.text;
      controller.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text(line.text), findsOneWidget);
      expect(tester.getSize(find.byKey(const Key('restore-session'))), corner);
      // While a session runs, its corner panel stands for it, not Start.
      expect(find.byKey(const Key('start')), findsNothing);
      await tap(const ValueKey('nav-1'));
      expect(controller.record!.id, activeRecord);
      await tap(const Key('restore-session'));
      expect(find.byKey(const Key('stop')), findsOneWidget);
      await tap(const Key('stop'));
      await tap(const ValueKey('nav-1'));
      await tester.enterText(find.byKey(const Key('record-search')), 'GPU');
      await tester.pumpAndSettle();
      final found = find.descendant(
        of: find.byType(RecordsScreen),
        matching: find.text('GPU 联调与翻译队列讨论'),
      );
      expect(found, findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(RecordsScreen),
          matching: find.text('2026-09-10 16:05:44'),
        ),
        findsNothing,
      );
      await tester.tap(found);
      await tester.pumpAndSettle();
      expect(find.textContaining('Okay, let'), findsWidgets);
      expect(controller.sharedHost.running, isFalse);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'file processing uses the session layout and remains cancellable after minimizing',
    (tester) async {
      final decoder = _FileDecoder();
      final controller = RealtimeController(
        audio: FakeAudio(),
        engine: FakeEngine(),
        store: MemoryStore(),
        translator: FakeTranslator(),
        catalog: FakeModelCatalog(),
        fileDecoder: decoder,
      )..initialized = true;
      addTearDown(controller.dispose);
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await tester.pumpWidget(AltranscribeApp(realtime: controller));
      await tester.pumpAndSettle();
      final processing = controller.startFiles(
        paths: ['meeting.wav'],
        language: 'en',
        targetLanguage: 'zh',
        summaryLanguage: 'zh',
        options: const CleanupOptions(),
      );
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      decoder.chunks.add(FileAudioChunk(Uint8List(64000), 0, 2000));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.textContaining('meeting.wav'), findsOneWidget);
      expect(controller.record!.lines.length, 1);
      expect(find.byKey(const Key('pause')), findsNothing);
      await tester.tap(find.byKey(const Key('minimize-session')));
      await tester.pump();
      expect(controller.active, true);
      expect(find.byKey(const Key('restore-session')), findsOneWidget);
      await tester.tap(find.byKey(const Key('restore-session')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('stop')));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await processing;
      expect(controller.active, false);
      expect(
        (controller.store as MemoryStore).values.values.single['lines'],
        hasLength(1),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
