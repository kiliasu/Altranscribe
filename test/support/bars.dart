import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// The corner of a button's outline: its own, or its theme's.
double buttonCorner(WidgetTester tester, Finder button) {
  final widget = tester.widget(button);
  final theme = Theme.of(tester.element(button));
  final own = switch (widget) {
    ButtonStyleButton(:final style) => style,
    IconButton(:final style) => style,
    _ => null,
  };
  final themed = switch (widget) {
    FilledButton() => theme.filledButtonTheme.style,
    TextButton() => theme.textButtonTheme.style,
    OutlinedButton() => theme.outlinedButtonTheme.style,
    IconButton() => theme.iconButtonTheme.style,
    _ => null,
  };
  final shape = (own?.shape ?? themed?.shape)!.resolve(const {});
  return ((shape! as RoundedRectangleBorder).borderRadius as BorderRadius)
      .topLeft
      .x;
}

/// Checks that what floats holds its buttons with the same room on every
/// side, and that its corner is theirs and that room, so that the corners
/// run alongside. [buttons] run from left to right; the last one ends the
/// row.
void expectRoundedAround(
  WidgetTester tester,
  List<Finder> buttons, {
  required double room,
}) {
  final last = buttons.last;
  final surface = find
      .ancestor(of: last, matching: find.byType(Material))
      .first;
  final outer = tester.getRect(surface);
  final corner = buttonCorner(tester, last);
  final height = tester.getSize(last).height;
  for (final button in buttons) {
    final rect = tester.getRect(button);
    expect(buttonCorner(tester, button), corner, reason: '$button');
    expect(rect.height, height, reason: '$button');
    expect(rect.top - outer.top, room, reason: '$button');
  }
  expect(outer.right - tester.getRect(last).right, room);
  final shape =
      tester.widget<Material>(surface).shape! as RoundedRectangleBorder;
  expect((shape.borderRadius as BorderRadius).topLeft.x, corner + room);
}
