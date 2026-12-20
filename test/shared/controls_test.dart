import 'package:altranscribe/shared/ui/controls.dart';
import 'package:altranscribe/shared/ui/page_layout.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/harness.dart';

void main() {
  testWidgets(
    'a wide select keeps focus and dismisses without closing the dialog',
    (tester) async {
      useWindow(tester, const Size(1000, 800));
      var value = 'a';
      await showTestDialog(
        tester,
        AlertDialog(
          content: SizedBox(
            width: 520,
            child: StatefulBuilder(
              builder: (context, update) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AltSelect<String>(
                    key: const Key('select'),
                    expand: true,
                    value: value,
                    items: const [
                      AltSelectItem('a', 'Alpha'),
                      AltSelectItem('b', 'Beta'),
                      AltSelectItem('c', 'Gamma'),
                    ],
                    onChanged: (chosen) => update(() => value = chosen),
                  ),
                  const TextField(),
                  const TextField(),
                ],
              ),
            ),
          ),
        ),
      );
      for (
        var i = 0;
        i < 6 && FocusManager.instance.primaryFocus?.debugLabel != 'AltSelect';
        i++
      ) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
      }
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'AltSelect');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('Gamma'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(value, 'b');
      expect(find.text('Gamma'), findsNothing);
      final select = find.byKey(const Key('select'));
      await tester.tap(select);
      await tester.pumpAndSettle();
      expect(find.text('Gamma'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Gamma'), findsNothing);
      await tester.tap(select);
      await tester.pumpAndSettle();
      expect(find.text('Gamma'), findsOneWidget);
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(find.text('Gamma'), findsNothing);
      expect(value, 'b');
      expect(find.byType(AlertDialog), findsOneWidget);
    },
  );

  testWidgets('a row is one stop for the keyboard, and a fold remembers it '
      'was open', (tester) async {
    final bucket = PageStorageBucket();
    var group = 'one';
    Widget page({required bool fold}) => MaterialApp(
      home: Scaffold(
        body: PageStorage(
          bucket: bucket,
          child: Column(
            children: [
              StatefulBuilder(
                builder: (context, update) => RadioGroup<String>(
                  groupValue: group,
                  onChanged: (chosen) => update(() => group = chosen!),
                  child: const Column(
                    children: [
                      AltRadioRow<String>(
                        key: Key('first'),
                        value: 'one',
                        title: Text('One'),
                      ),
                      AltRadioRow<String>(
                        key: Key('second'),
                        value: 'two',
                        title: Text('Two'),
                      ),
                    ],
                  ),
                ),
              ),
              if (fold)
                const AltFold(
                  key: PageStorageKey('fold'),
                  title: 'More',
                  children: [Text('Inside')],
                ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpWidget(page(fold: true));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    final focused = FocusManager.instance.primaryFocus!.context!;
    expect(
      find.ancestor(
        of: find.byElementPredicate((element) => element == focused),
        matching: find.byKey(const Key('second')),
      ),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(group, 'two');

    await tester.tap(find.text('More'));
    await tester.pumpAndSettle();
    expect(find.text('Inside'), findsOneWidget);
    await tester.pumpWidget(page(fold: false));
    await tester.pumpWidget(page(fold: true));
    await tester.pumpAndSettle();
    expect(find.text('Inside'), findsOneWidget);
  });

  testWidgets('a switch row is one node that says its name and state', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AltSwitchRow(name: 'Translate', on: true, onChanged: (_) {}),
        ),
      ),
    );
    expect(
      tester.getSemantics(find.byType(AltSwitchRow)),
      isSemantics(
        label: 'Translate',
        hasToggledState: true,
        isToggled: true,
        hasTapAction: true,
      ),
    );
    semantics.dispose();
  });
}
