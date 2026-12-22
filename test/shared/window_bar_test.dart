import 'package:altranscribe/app/theme/app_theme.dart';
import 'package:altranscribe/shared/ui/window_bar.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('the window bar draws what the runner reports, and its buttons '
      'reach the runner', (tester) async {
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('altranscribe/window'),
      (call) async {
        calls.add(call);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('altranscribe/window'),
        null,
      ),
    );
    final state = AltWindowState.detached();
    await tester.pumpWidget(
      MaterialApp(
        theme: altranscribeTheme(Brightness.dark),
        home: Scaffold(body: AltWindowBar(english: true, state: state)),
      ),
    );
    // The border follows the app's dark theme.
    expect(calls.single.method, 'dark');
    expect(calls.single.arguments, isTrue);
    expect(find.text('Altranscribe'), findsOneWidget);
    expect(find.bySemanticsLabel('Maximize'), findsOneWidget);

    // Maximized, the middle button restores; hovered, close turns red.
    state.report({'maximized': true, 'hover': 'close', 'pressed': ''});
    await tester.pump();
    expect(find.bySemanticsLabel('Restore'), findsOneWidget);
    Color? fill(String key) =>
        (tester
                    .widget<AnimatedContainer>(
                      find.descendant(
                        of: find.byKey(Key(key)),
                        matching: find.byType(AnimatedContainer),
                      ),
                    )
                    .decoration
                as BoxDecoration?)
            ?.color;
    expect(fill('window-close'), const Color(0xFFC42B1C));
    expect(fill('window-minimize'), Colors.transparent);

    calls.clear();
    for (final key in ['window-minimize', 'window-maximize', 'window-close']) {
      await tester.tap(find.byKey(Key(key)));
    }
    expect(calls.map((call) => call.method), ['minimize', 'maximize', 'close']);
    expect(tester.takeException(), isNull);
  });
}
