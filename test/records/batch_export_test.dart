import 'dart:io';

import 'package:altranscribe/app/app.dart';
import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/data/services/files/transcript_export.dart';
import 'package:altranscribe/features/records/batch_export.dart';
import 'package:altranscribe/features/records/record_export.dart';
import 'package:altranscribe/features/records/record_page.dart';
import 'package:altranscribe/features/records/records_screen.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';

TranscriptRecord record(
  String id, {
  String? title,
  String? inputFile,
  String? text = 'Hello there.',
}) => TranscriptRecord(
  id: id,
  createdAt: DateTime(2026, 12, 1, 9, 30),
  language: 'en',
  title: title,
  sources: [inputFile == null ? 'microphone' : 'file'],
  inputFile: inputFile,
  lines: [
    if (text != null)
      TranscriptLine(source: 'file', startMs: 0, endMs: 1000, text: text),
  ],
)..status = 'completed';

/// Answers the folder picker.
class FolderPicker extends FileSelectorPlatform {
  String? folder;
  int asked = 0;
  @override
  Future<String?> getDirectoryPath({
    String? initialDirectory,
    String? confirmButtonText,
  }) async {
    asked++;
    return folder;
  }

  @override
  Future<String?> getDirectoryPathWithOptions(FileDialogOptions options) =>
      getDirectoryPath();
}

/// A record's row in the library, not its line in the sidebar.
Finder row(String title) =>
    find.descendant(of: find.byType(RecordsScreen), matching: find.text(title));

void main() {
  testWidgets('a long library builds only the rows in view, and picking all '
      'still takes every one', (tester) async {
    useWindow(tester, const Size(1200, 820));
    final live = fakeController()
      ..records.addAll([
        for (var i = 0; i < 64; i++)
          record('session-${1000 + i}', title: 'Talk $i'),
      ]);
    addTearDown(live.dispose);
    await tester.pumpWidget(AltranscribeApp(realtime: live));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('nav-1')));
    await tester.pumpAndSettle();
    final talks = find.textContaining(RegExp(r'^Talk \d+$'));
    expect(talks, findsWidgets);
    expect(talks.evaluate().length, lessThan(30));
    await tester.tap(find.byKey(const Key('select-records')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    expect(find.text('已选 64 条'), findsOneWidget);
    // The last row, built once it is scrolled to, is picked as well.
    final page = find.descendant(
      of: find.byType(CustomScrollView),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.text('Talk 63'),
      600,
      scrollable: page.first,
    );
    expect(
      tester
          .widget<Checkbox>(find.byKey(const ValueKey('select-session-1063')))
          .value,
      isTrue,
    );
    expect(tester.takeException(), isNull);
  });

  late Directory folder;
  setUp(() => folder = Directory.systemTemp.createTempSync('batch-export-'));
  tearDown(() => folder.deleteSync(recursive: true));
  List<String> names() =>
      folder.listSync().map((file) => file.uri.pathSegments.last).toList()
        ..sort();
  String read(String name) => File('${folder.path}/$name').readAsStringSync();

  group('exportRecords', () {
    test(
      'a mixed batch numbers both formats alike and skips unfinished text',
      () async {
        File('${folder.path}/notes-.SRT').writeAsStringSync('mine');
        final result = await exportRecords(
          [
            record('a', title: 'Notes?', text: 'First.')
              ..status = 'interrupted',
            record('b', title: 'notes:', text: 'Second.'),
            record('c', title: 'Pending')..status = 'finishing',
          ],
          {ExportFormat.text, ExportFormat.srt},
          ExportMedia.none,
          true,
          folder.path,
        );
        expect(result.files, 4);
        expect(
          result.failures.map((item) => item.$1),
          unorderedEquals(['Pending.srt', 'Pending.txt']),
        );
        expect(names(), [
          'Notes- (2).srt',
          'Notes- (2).txt',
          'notes- (3).srt',
          'notes- (3).txt',
          'notes-.SRT',
        ]);
        expect(read('notes-.SRT'), 'mine');
        expect(read('Notes- (2).txt'), contains('First.'));
        expect(read('notes- (3).txt'), contains('Second.'));
        expect(
          read('Notes- (2).srt'),
          '1\n00:00:00,000 --> 00:00:01,000\nFirst.\n\n',
        );
      },
    );

    test('stops after the file in hand when asked to', () async {
      final result = await exportRecords(
        [record('a', title: 'One'), record('b', title: 'Two')],
        {ExportFormat.text},
        ExportMedia.none,
        true,
        folder.path,
        onProgress: (done, total) => done < 1,
      );
      expect(result.files, 1);
      expect(names(), ['One.txt']);
    });
  });

  group('the library', () {
    late FolderPicker picker;
    late RealtimeController live;
    late List<String> opened;
    setUp(() {
      opened = [];
      final explorer = openFolder;
      openFolder = (folder) async => opened.add(folder);
      addTearDown(() => openFolder = explorer);
      final original = FileSelectorPlatform.instance;
      FileSelectorPlatform.instance = picker = FolderPicker();
      addTearDown(() => FileSelectorPlatform.instance = original);
      live = fakeController()
        ..records = [
          record('a', title: 'Alpha plan'),
          record(
            'b',
            title: 'Beta plan',
            inputFile: '${folder.path}/missing.wav',
          ),
          record('c', title: 'Gamma', text: 'A different talk.'),
          record('d', title: 'Silent plan', text: null),
        ];
      addTearDown(live.dispose);
    });

    Future<void> open(
      WidgetTester tester, {
      Size size = const Size(1200, 900),
    }) async {
      useWindow(tester, size);
      await tester.pumpWidget(AltranscribeApp(realtime: live));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('nav-1')));
      await tester.pumpAndSettle();
    }

    Future<void> tap(WidgetTester tester, Finder finder) async {
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    final select = find.byKey(const Key('select-records'));
    final bar = find.byKey(const Key('selection-bar'));
    Finder box(String id) => find.byKey(ValueKey('select-$id'));
    bool? checked(WidgetTester tester, String id) =>
        tester.widget<Checkbox>(box(id)).value;

    testWidgets('selection survives filtering and Escape returns to browsing', (
      tester,
    ) async {
      live.records.first.status = 'finishing';
      live.records[1].status = 'interrupted';
      await open(tester);
      final title = row('Gamma');
      await tester.longPress(title);
      await tester.pumpAndSettle();
      expect(
        tester.getSemantics(
          find.ancestor(of: title, matching: find.byType(Semantics)).first,
        ),
        isSemantics(hasCheckedState: true, isChecked: true),
      );
      // Filtered selection includes interrupted text, but skips finishing notes.
      await tester.enterText(find.byKey(const Key('record-search')), 'plan');
      await tester.pumpAndSettle();
      await tap(tester, find.text('全选'));
      expect(find.text('已选 2 条'), findsOneWidget);
      expect(checked(tester, 'a'), isFalse);
      expect(checked(tester, 'b'), isTrue);
      expect(checked(tester, 'd'), isFalse);
      await tap(tester, find.text('取消全选'));
      expect(find.text('已选 1 条'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('record-search')), '');
      await tester.pumpAndSettle();
      expect(checked(tester, 'c'), isTrue);
      expect(checked(tester, 'a'), isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
      expect(box('a'), findsNothing);
      await tap(tester, row('Alpha plan'));
      expect(find.byType(RecordPage), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(find.byKey(const Key('export-record')))
            .onPressed,
        isNull,
      );
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'a cancelled folder choice can retry the selected subtitle export',
      (tester) async {
        await open(tester);
        await tap(tester, select);
        await tap(tester, row('Alpha plan'));
        await tap(tester, row('Gamma'));
        await tap(tester, find.byKey(const Key('export-selected')));
        expect(find.text('导出所选记录'), findsOneWidget);
        final export = find.byKey(const Key('batch-export'));
        // Without a format there is nothing to export.
        await tap(tester, find.byKey(const ValueKey('batch-text')));
        expect(tester.widget<FilledButton>(export).onPressed, isNull);
        await tap(tester, find.byKey(const ValueKey('batch-srt')));

        // Giving up on the folder leaves everything as it was.
        await tap(tester, export);
        expect(picker.asked, 1);
        expect(find.text('导出所选记录'), findsOneWidget);
        expect(names(), isEmpty);

        picker.folder = folder.path;
        await tester.runAsync(() async {
          await tester.tap(export);
          // The dialog closes once the last file is written.
          final deadline = DateTime.now().add(const Duration(seconds: 10));
          while (find.text('已导出 2 个文件').evaluate().isEmpty &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            await tester.pump();
          }
        });
        await tester.pumpAndSettle();
        // The bar began to leave on the real clock, so its end comes there.
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pumpAndSettle();
        expect(names(), ['Alpha plan.srt', 'Gamma.srt']);
        expect(
          read('Gamma.srt'),
          contains('00:00:00,000 --> 00:00:01,000\nA different talk.'),
        );
        expect(
          read('Alpha plan.srt'),
          contains('00:00:00,000 --> 00:00:01,000\nHello there.'),
        );
        expect(find.text('导出所选记录'), findsNothing);
        expect(find.text('已导出 2 个文件'), findsOneWidget);
        // Done: the library is back to opening transcripts.
        expect(bar, findsNothing);
        // Only the Windows app can open a folder.
        if (Platform.isWindows) {
          await tap(tester, find.text('打开文件夹'));
          expect(opened, [folder.path]);
        } else {
          expect(find.text('打开文件夹'), findsNothing);
        }
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('what could not be exported is listed and stays picked', (
      tester,
    ) async {
      picker.folder = folder.path;
      final audio = File('${folder.path}/talk.wav')
        ..writeAsBytesSync([1, 2, 3]);
      live.records[2] = record('c', title: 'Gamma', inputFile: audio.path);
      await open(tester);
      await tap(tester, select);
      await tap(tester, row('Alpha plan'));
      await tap(tester, row('Beta plan'));
      await tap(tester, row('Gamma'));
      await tap(tester, find.byKey(const Key('export-selected')));
      await tap(tester, find.byKey(const ValueKey('batch-html')));
      await tap(tester, find.byKey(const ValueKey('export-media-embed')));
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('batch-export')));
        for (var i = 0; i < 100; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
          if (find.byKey(const Key('batch-failures')).evaluate().isNotEmpty) {
            break;
          }
        }
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('1 个文件未能导出'), findsOneWidget);
      expect(find.textContaining('Beta plan.html'), findsOneWidget);
      expect(find.textContaining('已导出 5 个文件'), findsOneWidget);
      expect(names(), [
        'Alpha plan.html',
        'Alpha plan.txt',
        'Beta plan.txt',
        'Gamma.html',
        'Gamma.txt',
        'talk.wav',
      ]);
      expect(read('Beta plan.txt'), contains('Hello there.'));
      expect(read('Gamma.html'), contains('data:audio/wav;base64,AQID'));
      expect(read('Alpha plan.html'), isNot(contains('data:audio')));
      // Exporting again would write the text a second time; what was
      // written can be looked at, on Windows from here.
      expect(find.byKey(const Key('batch-export')), findsNothing);
      if (Platform.isWindows) {
        await tap(tester, find.byKey(const Key('batch-open-folder')));
        expect(opened, [folder.path]);
      } else {
        expect(find.byKey(const Key('batch-open-folder')), findsNothing);
      }
      expect(find.text('导出所选记录'), findsOneWidget);
      await tap(tester, find.byKey(const Key('batch-cancel')));
      expect(find.text('已选 3 条'), findsOneWidget);
      await tap(tester, find.byKey(const Key('end-selection')));
      expect(bar, findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
