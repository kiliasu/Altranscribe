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

  ScrollPosition position(WidgetTester tester, Finder scrollView) => tester
      .state<ScrollableState>(
        find
            .descendant(of: scrollView, matching: find.byType(Scrollable))
            .first,
      )
      .position;
  final list = find.byKey(const PageStorageKey('page-1'));

  testWidgets(
    'Escape restores focus and scroll, deleting the reopened row returns to the list',
    (tester) async {
      await open(tester);
      position(tester, list).jumpTo(300);
      await tester.pumpAndSettle();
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
      expect(find.text('Line 0 of talk 20.'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(page, findsNothing);
      expect(row('Talk 20'), findsOneWidget);
      expect(position(tester, list).pixels, scrolled);
      expect(scrolled, isNonZero);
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
      await tap(tester, find.byKey(const Key('delete-record')));
      await tap(tester, find.byKey(const Key('confirm-delete')));
      expect(page, findsNothing);
      expect(row('Talk 20'), findsNothing);
      expect(live.records.any((record) => record.id == 'talk-20'), isFalse);
    },
  );

  testWidgets(
    'a long transcript with a newer status stays readable and scrolls lazily',
    (tester) async {
      final item = talk(99, lines: 3000)
        ..status = 'unrecognized'
        ..summaryStatus = 'other'
        ..cleanupStatus = 'other';
      live.records = [item, ...live.records];
      await open(tester);
      await tap(tester, row('Talk 99'));
      expect(find.textContaining('状态未知'), findsWidgets);
      expect(find.byType(TranscriptTile).evaluate().length, lessThan(60));
      final scroll = find.byKey(const Key('record-page'));
      expect(position(tester, scroll).pixels, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await tester.pumpAndSettle();
      expect(position(tester, scroll).pixels, greaterThan(0));
      final end = position(tester, scroll);
      // Scroll straight to text that hasn't been built yet. The next
      // mouse wheel event on the words must keep scrolling the record.
      end.jumpTo(end.viewportDimension * 5);
      await tester.pump();
      final words = find.descendant(
        of: scroll,
        matching: find.byType(SelectableText),
      ).hitTestable().first;
      final before = end.pixels;
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: tester.getCenter(words),
          scrollDelta: const Offset(0, 90),
        ),
      );
      await tester.pump();
      expect(end.pixels, greaterThan(before));

      for (var i = 0; i < 4; i++) {
        end.jumpTo(end.maxScrollExtent);
        await tester.pumpAndSettle();
      }
      expect(find.text('Line 2999 of talk 99.'), findsOneWidget);
    },
  );

  testWidgets(
    'the mouse back button returns a sidebar transcript to the list',
    (tester) async {
      useWindow(tester, const Size(1200, 820));
      await tester.pumpWidget(AltranscribeApp(realtime: live));
      await tester.pumpAndSettle();
      await tap(tester, find.byKey(const ValueKey('rail-talk-25')));
      expect(page, findsOneWidget);
      expect(find.text('Line 0 of talk 25.'), findsOneWidget);
      final mouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kBackMouseButton,
      );
      await mouse.down(tester.getCenter(page));
      await mouse.up();
      await tester.pumpAndSettle();
      expect(page, findsNothing);
      expect(row('Talk 25'), findsOneWidget);
    },
  );
}
