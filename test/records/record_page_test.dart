import 'package:altranscribe/app/app.dart';
import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/features/records/record_page.dart';
import 'package:altranscribe/features/records/records_screen.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:altranscribe/shared/ui/press.dart';
import 'package:altranscribe/shared/ui/transcript_tile.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';

TranscriptRecord talk(int i, {int lines = 3}) => TranscriptRecord(
  id: 'talk-$i',
  createdAt: DateTime(2026, 12, 1, 9, i % 60),
  language: 'en',
  title: 'Talk $i',
  sources: ['microphone'],
  lines: [
    for (var n = 0; n < lines; n++)
      TranscriptLine(
        source: 'microphone',
        startMs: n * 2000,
        endMs: n * 2000 + 1800,
        text: 'Line $n of talk $i.',
      ),
  ],
)..status = 'completed';

void main() {
  late RealtimeController live;
  setUp(() {
    live = fakeController()..records = [for (var i = 29; i >= 0; i--) talk(i)];
    addTearDown(live.dispose);
  });

  Future<void> open(
    WidgetTester tester, {
    Size size = const Size(1200, 820),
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

  Finder row(String title) => find.descendant(
    of: find.byType(RecordsScreen),
    matching: find.text(title),
  );
  final page = find.byType(RecordPage);
  testWidgets('unreadable transcripts do not look like a new empty library', (
    tester,
  ) async {
    live
      ..records = []
      ..unreadableRecords = 2;
    await open(tester);
    expect(find.textContaining('有 2 份记录无法读取'), findsOneWidget);
    expect(find.text('还没有记录'), findsNothing);
  });

  final back = find.byKey(const Key('close-record'));
  ScrollPosition position(WidgetTester tester, Finder scrollView) => tester
      .state<ScrollableState>(
        find
            .descendant(of: scrollView, matching: find.byType(Scrollable))
            .first,
      )
      .position;
  final list = find.byKey(const PageStorageKey('page-1'));

  testWidgets('newer status names keep saved transcripts readable', (
    tester,
  ) async {
    live.records.first
      ..status = 'unrecognized'
      ..summaryStatus = 'other'
      ..cleanupStatus = 'other';
    await open(tester);
    expect(tester.takeException(), isNull);
    await tap(tester, row('Talk 29'));
    expect(find.byType(RecordPage), findsOneWidget);
    expect(find.textContaining('状态未知'), findsWidgets);
    expect(find.text('Line 0 of talk 29.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a transcript opens as a page of the library, and the way back '
      'returns to its row, where the list was; left by the keyboard, the row '
      'has the keyboard again, left by a pointer it shows no ring', (
    tester,
  ) async {
    await open(tester);
    position(tester, list).jumpTo(300);
    await tester.pumpAndSettle();
    final at = position(tester, list).pixels;
    final title = row('Talk 20');
    await tester.ensureVisible(title);
    await tester.pumpAndSettle();
    final scrolled = position(tester, list).pixels;
    // Keyboard first, so that the row's ring shows once it is back.
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    addTearDown(
      () => FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic,
    );
    await tap(tester, title);
    expect(page, findsOneWidget);
    expect(find.byType(RecordsScreen), findsNothing);
    // The header names the transcript and leads back.
    expect(back, findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('talk-20'))).data,
      'Talk 20',
    );
    expect(find.text('Line 0 of talk 20.'), findsOneWidget);
    expect(find.byKey(const Key('record-meta')), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(page, findsNothing);
    expect(row('Talk 20'), findsOneWidget);
    expect(position(tester, list).pixels, scrolled);
    expect(at, isNonZero);
    // A running session builds the page again and again; the place holds.
    live.notifyListeners();
    await tester.pumpAndSettle();
    // The keyboard's place is the row the page came from.
    final focused = FocusManager.instance.primaryFocus!.context!;
    var inRow = false;
    final rowElement = tester.element(
      find.ancestor(of: row('Talk 20'), matching: find.byType(AltTap)).first,
    );
    focused.visitAncestorElements((element) {
      inRow = element == rowElement;
      return !inRow;
    });
    expect(inRow || focused == rowElement, isTrue);

    await tap(tester, row('Talk 20'));
    await tap(tester, back);
    var ringed = false;
    FocusManager.instance.primaryFocus?.context?.visitAncestorElements((
      element,
    ) {
      ringed = element.widget is AltTap;
      return !ringed;
    });
    expect(ringed, isFalse);
  });

  testWidgets('Escape, the mouse\'s back button and the library\'s own tab '
      'all lead back to the list; leaving the library closes it', (
    tester,
  ) async {
    await open(tester);
    await tap(tester, row('Talk 29'));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(page, findsNothing);

    await tap(tester, row('Talk 29'));
    final mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      buttons: kBackMouseButton,
    );
    await mouse.down(tester.getCenter(page));
    await mouse.up();
    await tester.pumpAndSettle();
    expect(page, findsNothing);

    await tap(tester, row('Talk 29'));
    await tap(tester, find.byKey(const Key('nav-1')));
    expect(page, findsNothing);

    await tap(tester, row('Talk 29'));
    await tap(tester, find.byKey(const Key('nav-3')));
    await tap(tester, find.byKey(const Key('nav-1')));
    expect(page, findsNothing);
    expect(row('Talk 29'), findsOneWidget);
  });

  testWidgets('a long transcript opens at once, builds only the lines in '
      'view, and the keyboard scrolls it', (tester) async {
    live.records = [talk(99, lines: 3000), ...live.records];
    await open(tester);
    await tap(tester, row('Talk 99'));
    expect(find.byType(TranscriptTile).evaluate().length, lessThan(60));
    final scroll = find.byKey(const Key('record-page'));
    expect(position(tester, scroll).pixels, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.pumpAndSettle();
    expect(position(tester, scroll).pixels, greaterThan(0));
    final end = position(tester, scroll);
    for (var i = 0; i < 4; i++) {
      end.jumpTo(end.maxScrollExtent);
      await tester.pumpAndSettle();
    }
    expect(find.text('Line 2999 of talk 99.'), findsOneWidget);
  });

  testWidgets('the sidebar opens a transcript as the library\'s page', (
    tester,
  ) async {
    useWindow(tester, const Size(1200, 820));
    await tester.pumpWidget(AltranscribeApp(realtime: live));
    await tester.pumpAndSettle();
    await tap(tester, find.byKey(const ValueKey('rail-talk-25')));
    expect(page, findsOneWidget);
    expect(find.text('Line 0 of talk 25.'), findsOneWidget);
    await tap(tester, back);
    expect(row('Talk 25'), findsOneWidget);
  });

  testWidgets('deleting a transcript from its page leads back to the list', (
    tester,
  ) async {
    await open(tester);
    await tap(tester, row('Talk 28'));
    await tap(tester, find.byKey(const Key('delete-record')));
    await tap(tester, find.byKey(const Key('confirm-delete')));
    expect(page, findsNothing);
    expect(row('Talk 28'), findsNothing);
    expect(live.records.any((record) => record.id == 'talk-28'), isFalse);
  });
}
