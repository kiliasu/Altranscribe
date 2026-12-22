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
    'the shared picker and drop queue rejects duplicates and locks during work',
    (tester) async {
      useWindow(tester, const Size(1186, 813));
      final dir = (await tester.runAsync(() async {
        final folder = await Directory('build').createTemp('queue-test-');
        for (final name in ['first.wav', '中文录音.MP3']) {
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
      final start = find.byKey(const Key('start'));
      expect(tester.widget<FilledButton>(start).onPressed, isNull);
      await tester.runAsync(() async {
        await tester.tap(choose);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      final drop = find.byKey(const Key('file-drop-target'));
      await tester.runAsync(() async {
        tester.widget<DropTarget>(drop).onDragDone!(
          DropDoneDetails(
            files: [
              DropItemFile('$dir/first.wav'),
              DropItemFile('$dir/中文录音.MP3'),
              DropItemFile('$dir/missing.txt'),
            ],
            localPosition: Offset.zero,
            globalPosition: Offset.zero,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      await tester.pumpAndSettle();
      expect(find.text('first.wav'), findsOneWidget);
      expect(find.text('中文录音.MP3'), findsOneWidget);
      expect(find.textContaining('missing.txt'), findsOneWidget);
      await tester.tap(find.byKey(const Key('nav-3')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('nav-0')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('remove-file-1')));
      await tester.tap(find.byKey(const Key('remove-file-1')));
      await tester.pumpAndSettle();
      expect(find.text('中文录音.MP3'), findsNothing);
      await tester.tap(start);
      await frames();
      expect(live.processingFiles, isTrue);
      await tester.tap(find.byKey(const Key('minimize-session')));
      await frames();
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
        await drag('performOperation', ['$dir/中文录音.MP3']);
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      await frames();
      expect(find.text('中文录音.MP3'), findsNothing);
      engine.response!.complete('First.');
      await frames();
      await frames();
      expect(live.active, isFalse);
      expect(live.records, hasLength(1));
      expect(decoder.paths, hasLength(1));
      expect(tester.widget<DropTarget>(drop).enable, isTrue);
      expect(tester.widget<TextButton>(choose).onPressed, isNotNull);
      expect(remove, findsNothing);
      expect(tester.widget<FilledButton>(start).onPressed, isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
