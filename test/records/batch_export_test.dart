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

import '../support/bars.dart';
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
        for (var i = 0; i < 200; i++)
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
    expect(find.text('已选 200 条'), findsOneWidget);
    // The last row, built once it is scrolled to, is picked as well.
    final page = find.descendant(
      of: find.byType(CustomScrollView),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.text('Talk 199'),
      600,
      scrollable: page.first,
    );
    expect(
      tester
          .widget<Checkbox>(find.byKey(const ValueKey('select-session-1199')))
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
      'a finishing record cannot be exported as a completed snapshot',
      () async {
        final item = record('a', title: 'Talk')..status = 'finishing';
        final all = ExportFormat.values.toSet();
        final first = await exportRecords(
          [item],
          all,
          ExportMedia.none,
          true,
          folder.path,
        );
        expect(first.files, 0);
        expect(first.failures, hasLength(all.length));
        expect(names(), isEmpty);
        item.status = 'interrupted';
        final recovered = await exportRecords(
          [item],
          all,
          ExportMedia.none,
          true,
          folder.path,
        );
        expect(recovered.files, all.length);
      },
    );

    test(
      'writes every record in every chosen format, as single exports do',
      () async {
        final records = [
          record('a', title: 'Team: plan?'),
          record('b', title: 'Review'),
        ];
        final progress = <(int, int)>[];
        final result = await exportRecords(
          records,
          {
            ExportFormat.srt,
            ExportFormat.text,
            ExportFormat.markdown,
            ExportFormat.vtt,
          },
          ExportMedia.none,
          true,
          folder.path,
          onProgress: (done, total) {
            progress.add((done, total));
            return true;
          },
        );
        expect(result.files, 8);
        expect(result.failures, isEmpty);
        expect(names(), [
          'Review.md',
          'Review.srt',
          'Review.txt',
          'Review.vtt',
          'Team plan.md',
          'Team plan.srt',
          'Team plan.txt',
          'Team plan.vtt',
        ]);
        expect(progress.first, (0, 8));
        expect(progress.last, (8, 8));
        final exporter = TranscriptExporter(exportLabels(true));
        expect(read('Review.txt'), exporter.text(records.last));
        expect(read('Review.md'), exporter.markdown(records.last));
        expect(read('Review.srt'), exporter.srt(records.last));
        expect(read('Review.vtt'), exporter.vtt(records.last));
      },
    );

    test('never overwrites: taken titles are numbered alike', () async {
      File('${folder.path}/notes.SRT').writeAsStringSync('mine');
      final result = await exportRecords(
        [
          record('a', title: 'Notes', text: 'First.'),
          record('b', title: 'notes', text: 'Second.'),
          record('c', title: 'Notes', text: 'Third.'),
        ],
        {ExportFormat.text, ExportFormat.srt},
        ExportMedia.none,
        true,
        folder.path,
      );
      expect(result.files, 6);
      expect(names(), [
        'Notes (2).srt',
        'Notes (2).txt',
        'Notes (4).srt',
        'Notes (4).txt',
        'notes (3).srt',
        'notes (3).txt',
        'notes.SRT',
      ]);
      expect(read('notes.SRT'), 'mine');
      expect(read('Notes (2).txt'), contains('First.'));
      expect(read('notes (3).txt'), contains('Second.'));
      expect(read('Notes (4).srt'), contains('Third.'));
    });

    test('a file that fails is named and the rest go on', () async {
      final media = File('${folder.path}/talk.wav')
        ..writeAsBytesSync([1, 2, 3]);
      final result = await exportRecords(
        [
          record('a', title: 'Gone', inputFile: '${folder.path}/gone.wav'),
          record('b', title: 'Talk', inputFile: media.path),
          record('c', title: 'Live'),
        ],
        {ExportFormat.html, ExportFormat.text},
        ExportMedia.embed,
        true,
        folder.path,
      );
      expect(result.failures.single.$1, 'Gone.html');
      expect(result.files, 5);
      expect(names(), [
        'Gone.txt',
        'Live.html',
        'Live.txt',
        'Talk.html',
        'Talk.txt',
        'talk.wav',
      ]);
      expect(read('Talk.html'), contains('data:audio/wav;base64,AQID'));
      // A recording without a file has no player to embed.
      expect(read('Live.html'), isNot(contains('data:audio')));
    });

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
          record('b', title: 'Beta plan', inputFile: r'C:\audio\beta.wav'),
          record('c', title: 'Gamma'),
          record('d', title: 'Silent', text: null),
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

    testWidgets(
      'select all skips finishing transcripts but keeps interrupted text',
      (tester) async {
        live.records.first.status = 'finishing';
        live.records[1].status = 'interrupted';
        await open(tester);
        await tap(tester, select);
        await tap(tester, select);
        expect(checked(tester, 'a'), isFalse);
        expect(checked(tester, 'b'), isTrue);
        expect(checked(tester, 'c'), isTrue);
        expect(checked(tester, 'd'), isFalse);
        await tap(tester, find.byKey(const Key('end-selection')));
        await tap(tester, row('Alpha plan'));
        expect(
          tester
              .widget<IconButton>(find.byKey(const Key('export-record')))
              .onPressed,
          isNull,
        );
      },
    );

    testWidgets('picking slides the boxes in, and a picked row says so', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await open(tester);
      final title = row('Alpha plan');
      final before = tester.getTopLeft(title).dx;
      await tester.tap(select);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      // On its way, not there yet.
      final moving = tester.getTopLeft(title).dx;
      await tester.pumpAndSettle();
      final after = tester.getTopLeft(title).dx;
      expect(after, greaterThan(before));
      expect(moving, allOf(greaterThan(before), lessThan(after)));
      await tap(tester, title);
      expect(
        tester.getSemantics(
          find.ancestor(of: title, matching: find.byType(Semantics)).first,
        ),
        isSemantics(hasCheckedState: true, isChecked: true),
      );
      semantics.dispose();
    });

    testWidgets('the picking bar holds its buttons with even room, and the '
        'button beside the search stands as the field does', (tester) async {
      await open(tester);
      final field = find.byKey(const Key('record-search'));
      expect(tester.getSize(select).height, tester.getSize(field).height);
      final border =
          Theme.of(tester.element(field)).inputDecorationTheme.border!
              as OutlineInputBorder;
      expect(buttonCorner(tester, select), border.borderRadius.topLeft.x);
      await tap(tester, select);
      expectRoundedAround(tester, [
        find.byKey(const Key('export-selected')),
        find.byKey(const Key('end-selection')),
      ], room: 12);
    });

    testWidgets('rows are picked by hand, all at once or by a search', (
      tester,
    ) async {
      await open(tester);
      expect(bar, findsNothing);
      await tap(tester, select);
      expect(find.text('已选 0 条'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('export-selected')))
            .onPressed,
        isNull,
      );
      // The row picks now instead of opening the transcript.
      await tap(tester, row('Alpha plan'));
      expect(find.byType(AlertDialog), findsNothing);
      expect(checked(tester, 'a'), isTrue);
      expect(find.text('已选 1 条'), findsOneWidget);
      expect(find.byKey(const ValueKey('delete-a')), findsNothing);
      // One without text cannot be picked.
      await tap(tester, row('Silent'));
      expect(checked(tester, 'd'), isFalse);

      // All that a search shows join what was picked before it.
      await tap(tester, row('Alpha plan'));
      await tap(tester, row('Gamma'));
      await tester.enterText(find.byKey(const Key('record-search')), 'plan');
      await tester.pumpAndSettle();
      await tap(tester, find.text('全选'));
      expect(find.text('已选 3 条'), findsOneWidget);
      await tap(tester, find.text('取消全选'));
      expect(find.text('已选 1 条'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('record-search')), '');
      await tester.pumpAndSettle();
      expect(checked(tester, 'c'), isTrue);
      expect(checked(tester, 'a'), isFalse);

      await tap(tester, find.byKey(const Key('end-selection')));
      expect(bar, findsNothing);
      expect(box('a'), findsNothing);
      await tap(tester, row('Alpha plan'));
      expect(find.byType(RecordPage), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a long press starts picking; Escape and leaving end it', (
      tester,
    ) async {
      await open(tester, size: const Size(390, 844));
      await tester.longPress(row('Gamma'));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 条'), findsOneWidget);
      expect(checked(tester, 'c'), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
      await tap(tester, select);
      expect(bar, findsOneWidget);
      await tap(tester, find.byKey(const Key('nav-3')));
      await tap(tester, find.byKey(const Key('nav-1')));
      expect(bar, findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('picked records are exported to the chosen folder', (
      tester,
    ) async {
      await open(tester);
      await tap(tester, select);
      await tap(tester, find.text('全选'));
      await tap(tester, find.byKey(const Key('export-selected')));
      expect(find.text('导出所选记录'), findsOneWidget);
      final export = find.byKey(const Key('batch-export'));
      // Without a format there is nothing to export.
      await tap(tester, find.byKey(const ValueKey('batch-text')));
      expect(tester.widget<FilledButton>(export).onPressed, isNull);
      await tap(tester, find.byKey(const ValueKey('batch-text')));
      await tap(tester, find.byKey(const ValueKey('batch-srt')));
      expect(find.byKey(const ValueKey('export-media-none')), findsNothing);
      await tap(tester, find.byKey(const ValueKey('batch-html')));
      expect(find.byKey(const ValueKey('export-media-none')), findsOneWidget);
      await tap(tester, find.byKey(const ValueKey('batch-html')));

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
        while (find.text('已导出 6 个文件').evaluate().isEmpty &&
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
      expect(names(), [
        'Alpha plan.srt',
        'Alpha plan.txt',
        'Beta plan.srt',
        'Beta plan.txt',
        'Gamma.srt',
        'Gamma.txt',
      ]);
      expect(find.text('导出所选记录'), findsNothing);
      expect(find.text('已导出 6 个文件'), findsOneWidget);
      // Done: the library is back to opening transcripts.
      expect(bar, findsNothing);
      await tap(tester, find.text('打开文件夹'));
      expect(opened, [folder.path]);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('what could not be exported is listed and stays picked', (
      tester,
    ) async {
      picker.folder = folder.path;
      await open(tester);
      await tap(tester, select);
      await tap(tester, row('Beta plan'));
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
      expect(find.textContaining('已导出 1 个文件'), findsOneWidget);
      expect(names(), ['Beta plan.txt']);
      // Exporting again would write the text a second time; what was
      // written can be looked at.
      expect(find.byKey(const Key('batch-export')), findsNothing);
      await tap(tester, find.byKey(const Key('batch-open-folder')));
      expect(opened, [folder.path]);
      expect(find.text('导出所选记录'), findsOneWidget);
      await tap(tester, find.byKey(const Key('batch-cancel')));
      expect(find.text('已选 1 条'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
