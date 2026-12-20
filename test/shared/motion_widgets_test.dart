import 'package:altranscribe/shared/ui/motion.dart';
import 'package:altranscribe/shared/ui/streaming_text.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget host(Widget child) => MaterialApp(
  home: Scaffold(
    body: Align(
      alignment: Alignment.topCenter,
      child: SizedBox(width: 300, child: child),
    ),
  ),
);

void main() {
  test('a changed suffix never starts inside a surrogate pair', () {
    // Two emoji share their first code unit; the second must not split one.
    expect(StreamingText.commonPrefix('Hi 😀', 'Hi 😃'), 3);
  });

  testWidgets('a disappearing control ignores taps until restored', (
    tester,
  ) async {
    var taps = 0;
    Widget build(String? label) => host(
      AltPresence(
        child: label == null
            ? null
            : TextButton(
                key: const Key('floating'),
                onPressed: () => taps++,
                child: Text(label),
              ),
      ),
    );
    await tester.pumpWidget(build(null));
    expect(find.byKey(const Key('floating')), findsNothing);

    await tester.pumpWidget(build('Stop'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('floating')));
    expect(taps, 1);

    // Leaving, it keeps what it showed and takes no more input.
    await tester.pumpWidget(build(null));
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.text('Stop'), findsOneWidget);
    await tester.tap(find.byKey(const Key('floating')), warnIfMissed: false);
    expect(taps, 1);

    // Wanted again before it has gone, it is the same one coming back.
    await tester.pumpWidget(build('Stop'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('floating')));
    expect(taps, 2);

    await tester.pumpWidget(build(null));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('floating')), findsNothing);
  });

  testWidgets(
    'leaving pages cannot take input and reduced motion skips the transition',
    (tester) async {
      Widget build(String page, {bool lingers = true}) => host(
        SizedBox(
          height: 200,
          child: AltPageSwitcher(
            page: page,
            lingers: lingers,
            child: TextField(key: ValueKey('field-$page')),
          ),
        ),
      );
      await tester.pumpWidget(build('one'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('field-one')), 'kept');

      await tester.pumpWidget(build('two'));
      await tester.pump(const Duration(milliseconds: 60));
      // The old page is still there, as it was, and out of reach.
      expect(find.text('kept'), findsOneWidget);
      expect(find.byKey(const ValueKey('field-two')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('field-one')).hitTestable(),
        findsNothing,
      );
      await tester.pumpAndSettle();
      expect(find.text('kept'), findsNothing);

      // A page that must not linger is gone at once.
      await tester.pumpWidget(build('two', lingers: false));
      await tester.pumpWidget(build('three'));
      await tester.pump();
      expect(find.byKey(const ValueKey('field-two')), findsNothing);
      await tester.pumpAndSettle();

      // With reduced motion the new page is simply there.
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await tester.pumpWidget(build('three'));
      await tester.pumpWidget(build('four'));
      await tester.pump();
      expect(find.byKey(const ValueKey('field-three')), findsNothing);
      expect(
        find.byKey(const ValueKey('field-four')).hitTestable(),
        findsOneWidget,
      );
    },
  );
}
