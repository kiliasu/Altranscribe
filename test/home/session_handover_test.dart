import 'dart:async';

import 'package:altranscribe/app/app.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';

/// A session's shapes keep turning, so the screen never settles: time is
/// moved by hand.
Future<void> after(WidgetTester tester, int milliseconds) async {
  for (var left = milliseconds; left > 0; left -= 50) {
    await tester.pump(Duration(milliseconds: left < 50 ? left : 50));
  }
}

void main() {
  testWidgets(
    'Stop fits beside the sidebar and Start waits for background work',
    (tester) async {
      useWindow(tester, const Size(860, 640));
      final summary = Completer<RecordSummary>();
      final live =
          testController(
              translator: FakeTranslator()..summaryResponse = summary,
              recordSummarizer: FakeTranslator(),
              catalog: FakeModelCatalog(),
            )
            ..initialized = true
            ..model = r'C:\models\ggml-large-v3-turbo.bin';
      addTearDown(live.dispose);
      await tester.pumpWidget(AltranscribeApp(realtime: live));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('start')));
      await tester.pump();
      await after(tester, 60);
      expect(find.byKey(const Key('start')).hitTestable(), findsNothing);
      await after(tester, 600);
      final stop = tester.getRect(find.byKey(const Key('stop')));
      expect(stop.left, greaterThan(240));
      expect(stop.right, lessThanOrEqualTo(860));
      expect(find.byKey(const Key('stop')).hitTestable(), findsOneWidget);
      (live.engine as FakeEngine).response = Completer<String>()
        ..complete('A sentence to keep.');
      (live.audio as FakeAudio).events.add(chunk('microphone', 0));
      await after(tester, 400);
      await tester.tap(find.byKey(const Key('stop')));
      await tester.pump();
      for (var i = 0; i < 40 && !live.backgroundFinishing; i++) {
        await after(tester, 50);
      }
      expect(live.backgroundFinishing, isTrue);
      await after(tester, 600);
      final start = find.byKey(const Key('start'));
      final reason = find.byKey(const Key('speech-status'));
      final saved = find.byKey(const Key('session-saved'));
      expect(start.hitTestable(), findsOneWidget);
      expect(tester.widget<FilledButton>(start).onPressed, isNull);
      expect(
        find.descendant(of: reason, matching: find.text('正在后台收尾')),
        findsOneWidget,
      );
      expect(
        tester.getBottomLeft(reason).dy,
        lessThanOrEqualTo(tester.getTopLeft(start).dy),
      );

      summary.complete(const RecordSummary('标题', '摘要'));
      for (var i = 0; i < 40 && live.active; i++) {
        await after(tester, 50);
      }
      await after(tester, 600);
      expect(tester.widget<FilledButton>(start).onPressed, isNotNull);
      expect(reason, findsNothing);
      expect(
        tester.getBottomLeft(saved).dy,
        lessThanOrEqualTo(tester.getTopLeft(start).dy),
      );
      await tester.tap(find.byKey(const Key('open-saved')));
      await tester.pumpAndSettle();
      expect(find.text('A sentence to keep.'), findsWidgets);
      expect(saved, findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('on a phone the bar keeps Cancel and Stop whole, with '
      'discarding at the top of the page', (tester) async {
    useWindow(tester, const Size(360, 780));
    final live = fakeController()..generateSummary = false;
    final loading = (live.engine as FakeEngine).loading = Completer<void>();
    addTearDown(live.dispose);
    await tester.pumpWidget(AltranscribeApp(realtime: live));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('start')));
    await tester.pump();
    await after(tester, 600);
    // Preparing: the stage, then Cancel, inside the screen.
    expect(tester.takeException(), isNull);
    Rect stop() => tester.getRect(find.byKey(const Key('stop')));
    expect(stop().left, greaterThanOrEqualTo(0));
    expect(stop().right, lessThanOrEqualTo(360));
    expect(
      find.descendant(
        of: find.byKey(const Key('stop')),
        matching: find.text('取消'),
      ),
      findsOneWidget,
    );
    // Listening: the bar has the width to itself; discarding is at the top.
    loading.complete();
    await after(tester, 600);
    expect(tester.takeException(), isNull);
    expect(stop().right, lessThanOrEqualTo(360));
    expect(
      tester.getCenter(find.byKey(const Key('discard-session'))).dy,
      lessThan(
        tester.getCenter(find.byKey(const Key('minimize-session'))).dy + 1,
      ),
    );
    await tester.tap(find.byKey(const Key('stop')));
    for (var i = 0; i < 40 && live.active; i++) {
      await after(tester, 50);
    }
    await after(tester, 600);
    await tester.pumpWidget(const SizedBox());
  });
}
