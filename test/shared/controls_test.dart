import 'package:altranscribe/shared/ui/controls.dart';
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
}
