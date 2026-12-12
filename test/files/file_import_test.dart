import 'dart:async';
import 'dart:io';

import 'package:altranscribe/app/app.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';
import 'file_transcription_test.dart' show FileDecoderFake;

import 'package:altranscribe/shared/ui/controls.dart';

class SelectorFake extends FileSelectorPlatform {
  List<XFile> files = [];
  @override
  Future<List<XFile>> openFiles({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async => files;
}

void main() {
  testWidgets(
    'a minimized batch locks the picker, remove button and native drop events',
    (tester) async {
      useWindow(tester, const Size(1186, 813));
      final dir = (await tester.runAsync(() async {
        final folder = await Directory('build').createTemp('queue-test-');
        for (final name in ['first.wav', 'next.wav']) {
          await File('${folder.path}/$name').writeAsBytes([1, 2]);
        }
        return folder.absolute.path;
      }))!;
      addTearDown(
        () => tester.runAsync(() => Directory(dir).delete(recursive: true)),
      );
      final original = FileSelectorPlatform.instance;
      FileSelectorPlatform.instance = SelectorFake()
        ..files = [XFile('$dir/first.wav')];
      addTearDown(() => FileSelectorPlatform.instance = original);
      final engine = FakeEngine()..response = Completer<String>();
      final decoder = FileDecoderFake();
      final live =
          RealtimeController(
              audio: FakeAudio(),
              engine: engine,
              store: MemoryStore(),
              translator: FakeTranslator(),
              catalog: FakeModelCatalog(),
              fileDecoder: decoder,
            )
            ..initialized = true
            ..model = r'C:\models\ggml-large-v3-turbo.bin'
            ..generateSummary = false;
      live.interface.addAll({
        'fileMode': true,
        'translate': false,
        'english': true,
      });
      addTearDown(live.dispose);
      Future<void> frames() async {
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 80));
        }
      }

      await tester.pumpWidget(AltranscribeApp(realtime: live));
      await tester.pumpAndSettle();
      final choose = find.byKey(const Key('choose-files'));
      await tester.runAsync(() async {
        await tester.tap(choose);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      expect(find.text('first.wav'), findsOneWidget);
      await tester.tap(find.byKey(const Key('start')));
      await frames();
      expect(live.processingFiles, isTrue);
      await tester.tap(find.byKey(const Key('minimize-session')));
      await frames();
      final drop = find.byKey(const Key('file-drop-target'));
      final remove = find.ancestor(
        of: find.byKey(const Key('remove-file-0')),
        matching: find.byType(IconButton),
      );
      expect(tester.widget<DropTarget>(drop).enable, isFalse);
      expect(tester.widget<TextButton>(choose).onPressed, isNull);
      expect(tester.widget<IconButton>(remove).onPressed, isNull);
      final point = tester.getCenter(drop) * tester.view.devicePixelRatio;
      Future<void> drag(String method, List<Object> args) async {
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'desktop_drop',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(method, args),
          ),
          (_) {},
        );
      }

      await tester.runAsync(() async {
        await drag('entered', [point.dx, point.dy]);
        await drag('performOperation', ['$dir/next.wav']);
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      await frames();
      expect(find.text('next.wav'), findsNothing);
      engine.response!.complete('First.');
      await frames();
      await frames();
      expect(live.active, isFalse);
      expect(live.records, hasLength(1));
      expect(decoder.paths, hasLength(1));
      expect(find.text('next.wav'), findsNothing);
      expect(tester.widget<DropTarget>(drop).enable, isTrue);
      expect(tester.widget<TextButton>(choose).onPressed, isNotNull);
      expect(tester.widget<IconButton>(remove).onPressed, isNotNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
  testWidgets(
    'file picker and drops share a queue; duplicates and unsupported files are rejected',
    (tester) async {
      useWindow(tester, const Size(1100, 950));
      final files = (await tester.runAsync(() async {
        final folder = await Directory('build').createTemp('file-import-test-');
        final first = await File('${folder.path}/one.wav').writeAsBytes([1, 2]);
        final second = await File('${folder.path}/中文录音.MP3')
            .writeAsBytes([3, 4]);
        return (folder, first, second);
      }))!;
      final (folder, first, second) = files;
      addTearDown(() => tester.runAsync(() => folder.delete(recursive: true)));
      final selector = SelectorFake()..files = [XFile(first.path)];
      final originalSelector = FileSelectorPlatform.instance;
      FileSelectorPlatform.instance = selector;
      addTearDown(() => FileSelectorPlatform.instance = originalSelector);
      final controller = fakeController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(AltranscribeApp(realtime: controller));
      await tester.pumpAndSettle();
      bool translating() => tester
          .widget<AltSwitch>(find.byKey(const Key('translate-chip')))
          .value;
      expect(translating(), true);
      await tester.tap(find.text('文件').first);
      await tester.pumpAndSettle();
      expect(translating(), true);
      expect(
        tester.widget<FilledButton>(find.byKey(const Key('start'))).onPressed,
        isNull,
      );
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('choose-files')));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
      expect(find.text('one.wav'), findsOneWidget);
      final target = tester.widget<DropTarget>(
        find.byKey(const Key('file-drop-target')),
      );
      await tester.runAsync(() async {
        target.onDragDone!(
          DropDoneDetails(
            files: [
              DropItemFile(first.path),
              DropItemFile(second.path),
              DropItemFile('${folder.path}/missing.txt'),
            ],
            localPosition: Offset.zero,
            globalPosition: Offset.zero,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
      expect(find.text('one.wav'), findsOneWidget);
      expect(find.text('中文录音.MP3'), findsOneWidget);
      expect(find.textContaining('missing.txt'), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.byKey(const Key('start'))).onPressed,
        isNotNull,
      );
      // The queue stays as it was after scrolling away and changing pages.
      await tester.drag(
        find.byType(SingleChildScrollView).first,
        const Offset(0, -250),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('设置').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('转录').last);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('remove-file-0')));
      await tester.tap(find.byKey(const Key('remove-file-0')));
      await tester.pumpAndSettle();
      expect(find.text('one.wav'), findsNothing);
      // The refinements show once refinement is turned on.
      expect(find.byKey(const ValueKey('file-option-0')), findsNothing);
      await tester.ensureVisible(find.byKey(const Key('refine')));
      await tester.tap(find.byKey(const Key('refine')));
      await tester.pumpAndSettle();
      expect(find.text('区分讲者'), findsNothing);
      expect(find.text('人名统一'), findsOneWidget);
      expect(find.text('专业术语统一'), findsOneWidget);
      expect(find.text('错词修正'), findsOneWidget);
      for (var i = 0; i < 4; i++) {
        expect(
          tester
              .widget<AltChoice>(find.byKey(ValueKey('file-option-$i')))
              .selected,
          i < 3,
        );
      }
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
