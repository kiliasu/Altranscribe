import 'dart:ui' as ui;

import 'package:altranscribe/app/theme/app_theme.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  /// The colour three pixels left of the button, where the ring runs.
  Future<Color> besideButton(WidgetTester tester) async {
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const Key('frame')),
    );
    final image = (await tester.runAsync(() => boundary.toImage()))!;
    final data = (await tester.runAsync(
      () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
    ))!;
    final at = (20 * image.width + 7) * 4;
    image.dispose();
    return Color.fromARGB(
      data.getUint8(at + 3),
      data.getUint8(at),
      data.getUint8(at + 1),
      data.getUint8(at + 2),
    );
  }

  testWidgets('keyboard focus is visible beyond an outlined button', (
    tester,
  ) async {
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    addTearDown(
      () => FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic,
    );
    final node = FocusNode();
    addTearDown(node.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: altranscribeTheme(Brightness.light),
        home: Center(
          child: RepaintBoundary(
            key: const Key('frame'),
            child: ColoredBox(
              color: Colors.white,
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: OutlinedButton(
                  clipBehavior: Clip.none,
                  focusNode: node,
                  onPressed: () {},
                  child: const Text('开'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    expect(await besideButton(tester), Colors.white);
    node.requestFocus();
    await tester.pumpAndSettle();
    expect(await besideButton(tester), isNot(Colors.white));
  });
}
