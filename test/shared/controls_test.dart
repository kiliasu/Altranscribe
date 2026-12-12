import 'package:altranscribe/shared/ui/controls.dart';
import 'package:altranscribe/shared/ui/page_layout.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/harness.dart';

void main() {
  testWidgets('a wide select opens over a dialog, and Escape or a click '
      'outside closes the menu alone', (tester) async {
    useWindow(tester, const Size(1000, 800));
    var value = 'a';
    await showTestDialog(
      tester,
      AlertDialog(
        content: SizedBox(
          width: 520,
          child: StatefulBuilder(
            builder: (context, update) => AltSelect<String>(
              key: const Key('select'),
              expand: true,
              value: value,
              items: const [
                AltSelectItem('a', 'Alpha'),
                AltSelectItem('b', 'Beta'),
              ],
              onChanged: (chosen) => update(() => value = chosen),
            ),
          ),
        ),
      ),
    );
    Future<void> open() async {
      await tester.tap(find.byKey(const Key('select')));
      await tester.pumpAndSettle();
      expect(find.text('Beta'), findsOneWidget);
    }

    // Wider than the menu would be on its own, it still opens.
    await open();
    expect(tester.takeException(), isNull);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Beta'), findsNothing);
    expect(find.byType(AlertDialog), findsOneWidget);

    await open();
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    expect(find.text('Beta'), findsNothing);
    expect(find.byType(AlertDialog), findsOneWidget);

    await open();
    await tester.tap(find.text('Beta'));
    await tester.pumpAndSettle();
    expect(value, 'b');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a slider row keeps its reading on one line', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AltSliderRow(
            name: 'Opacity',
            value: '100%',
            slider: Slider(value: 1, onChanged: (_) {}),
          ),
        ),
      ),
    );
    final line = tester.getSize(find.text('Opacity')).height;
    expect(tester.getSize(find.text('100%')).height, lessThanOrEqualTo(line));
  });

  testWidgets('the keyboard opens a select, moves through it and chooses, '
      'with fields below it', (tester) async {
    useWindow(tester, const Size(1000, 800));
    var value = 'a';
    await showTestDialog(
      tester,
      AlertDialog(
        content: SizedBox(
          width: 400,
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
    expect(find.byType(AlertDialog), findsOneWidget);
  });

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
      containsSemantics(
        label: 'Translate',
        hasToggledState: true,
        isToggled: true,
        hasTapAction: true,
      ),
    );
    semantics.dispose();
  });
}
