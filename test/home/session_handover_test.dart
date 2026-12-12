import 'dart:async';

import 'package:altranscribe/app/app.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/shared/ui/motion.dart';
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

/// How far the floating thing that holds [finder] has faded in.
double presence(WidgetTester tester, Finder finder) => tester
    .widget<Opacity>(
      find
          .ancestor(
            of: find.ancestor(of: finder, matching: find.byType(IgnorePointer)),
            matching: find.byType(Opacity),
          )
          .first,
    )
    .opacity;

void main() {
  testWidgets('pages, the session bar and what follows it hand over to each '
      'other instead of cutting', (tester) async {
    useWindow(tester, const Size(1000, 700));
    final live = fakeController()..generateSummary = false;
    addTearDown(live.dispose);
    await tester.pumpWidget(AltranscribeApp(realtime: live));
    await tester.pumpAndSettle();
    final stop = find.byKey(const Key('stop'));
    final restore = find.byKey(const Key('restore-session'));
    final back = find.byKey(const Key('minimize-session'));

    // Starting: the idle page fades out under the session's page while the
    // bar rises in. The page that leaves is out of reach.
    await tester.tap(find.byKey(const Key('start')));
    await tester.pump();
    await after(tester, 60);
    expect(find.byKey(const Key('start')), findsOneWidget);
    expect(find.byKey(const Key('start')).hitTestable(), findsNothing);
    expect(stop, findsOneWidget);
    expect(presence(tester, stop), allOf(greaterThan(0), lessThan(1)));
    expect(back, findsOneWidget);
    await after(tester, 600);
    expect(find.byKey(const Key('start')), findsNothing);
    expect(presence(tester, stop), 1);

    (live.engine as FakeEngine).response = Completer<String>()
      ..complete('A sentence to keep.');
    (live.audio as FakeAudio).events.add(chunk('microphone', 0));
    await after(tester, 400);
    expect(find.text('A sentence to keep.'), findsOneWidget);

    // Minimizing: the bar lifts away as the corner panel rises.
    await tester.tap(back);
    await tester.pump();
    await after(tester, 60);
    expect(stop, findsOneWidget);
    expect(presence(tester, stop), lessThan(1));
    expect(restore, findsOneWidget);
    expect(presence(tester, restore), allOf(greaterThan(0), lessThan(1)));

    // Back at once: the same bar returns from where it had got to, and
    // there is never a second one.
    await tester.tap(restore);
    await tester.pump();
    await after(tester, 30);
    expect(stop, findsOneWidget);
    expect(back, findsOneWidget);
    await after(tester, 600);
    expect(restore, findsNothing);
    expect(presence(tester, stop), 1);

    // Stopping: the bar gives way to Start in the same place, with the
    // saved mark just above it, and the idle page fades back in.
    await tester.tap(stop);
    await tester.pump();
    for (var i = 0; i < 40 && live.active; i++) {
      await after(tester, 50);
    }
    expect(live.active, isFalse);
    await tester.pump();
    await after(tester, 60);
    final saved = find.byKey(const Key('session-saved'));
    expect(saved, findsOneWidget);
    expect(stop, findsOneWidget);
    expect(presence(tester, stop), lessThan(1));
    await after(tester, 600);
    expect(stop, findsNothing);
    expect(find.byKey(const Key('start')).hitTestable(), findsOneWidget);
    expect(
      tester.getCenter(saved).dy,
      lessThan(tester.getTopLeft(find.byKey(const Key('start'))).dy),
    );
    // The mark stays a few seconds and leaves by itself.
    await after(tester, 4500);
    expect(saved, findsNothing);
    expect(find.byType(AltPresence), findsWidgets);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('while a stopped session finishes, Start stays at the foot, '
      'waiting, with the reason above it; then the saved mark takes its '
      'place', (tester) async {
    useWindow(tester, const Size(1000, 700));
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
    await after(tester, 600);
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
    await after(tester, 4500);
    expect(saved, findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the session bar fits beside the sidebar in a small window', (
    tester,
  ) async {
    useWindow(tester, const Size(860, 640));
    final live = fakeController()..generateSummary = false;
    addTearDown(live.dispose);
    await tester.pumpWidget(AltranscribeApp(realtime: live));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('start')));
    await tester.pump();
    await after(tester, 600);
    // Laid out without overflowing, the bar keeps Stop whole and in view.
    expect(tester.takeException(), isNull);
    final stop = tester.getRect(find.byKey(const Key('stop')));
    expect(stop.left, greaterThan(240));
    expect(stop.right, lessThanOrEqualTo(860));
    expect(stop.width, greaterThan(80));
    await tester.tap(find.byKey(const Key('stop')));
    for (var i = 0; i < 40 && live.active; i++) {
      await after(tester, 50);
    }
    await after(tester, 600);
    await tester.pumpWidget(const SizedBox());
  });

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
