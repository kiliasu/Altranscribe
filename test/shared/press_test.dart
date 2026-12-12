import 'dart:io';
import 'dart:ui' as ui;

import 'package:altranscribe/app/theme/app_theme.dart';
import 'package:altranscribe/shared/ui/press.dart';
import 'package:altranscribe/shared/ui/radius.dart';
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
    return Color.fromARGB(
      data.getUint8(at + 3),
      data.getUint8(at),
      data.getUint8(at + 1),
      data.getUint8(at + 2),
    );
  }

  final own = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(AltRadius.large),
  );
  final kinds = <String, Widget Function(FocusNode, ButtonStyle?)>{
    'filled': (node, style) => FilledButton(
      focusNode: node,
      style: style,
      onPressed: () {},
      child: const Text('开'),
    ),
    'icon': (node, style) => IconButton(
      focusNode: node,
      style: style,
      onPressed: () {},
      icon: const Icon(Icons.add),
    ),
    // As the app makes them.
    'outlined': (node, style) => OutlinedButton(
      clipBehavior: Clip.none,
      focusNode: node,
      style: style,
      onPressed: () {},
      child: const Text('开'),
    ),
    'text': (node, style) => TextButton(
      clipBehavior: Clip.none,
      focusNode: node,
      style: style,
      onPressed: () {},
      child: const Text('开'),
    ),
  };

  for (final MapEntry(key: kind, value: make) in kinds.entries) {
    testWidgets('with the keyboard on it, the $kind button shows the ring '
        'at the corners of its own outline', (tester) async {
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
                  child: make(
                    node,
                    ButtonStyle(shape: WidgetStatePropertyAll(own)),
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
      final ring = tester.widget<AltFocusRing>(find.byType(AltFocusRing));
      expect(ring.borderRadius, BorderRadius.circular(AltRadius.large));
    });
  }

  test('every text and outlined button is made unclipped, so that its ring '
      'shows', () {
    final call = RegExp(r'\b(TextButton|OutlinedButton(?:\.icon)?)\(');
    final unclipped = RegExp(r'clipBehavior:\s*Clip\.none');
    final missing = <String>[];
    for (final file in Directory('lib').listSync(recursive: true)) {
      if (file is! File || !file.path.endsWith('.dart')) continue;
      final source = file.readAsStringSync();
      for (final match in call.allMatches(source)) {
        if (!unclipped.hasMatch(_arguments(source, match.end - 1))) {
          final line = '\n'.allMatches(source.substring(0, match.start));
          missing.add('${file.path}:${line.length + 1}');
        }
      }
    }
    expect(missing, isEmpty);
  });
}

/// What lies between the bracket at [open] and the one that closes it.
String _arguments(String source, int open) {
  var depth = 0;
  for (var i = open; i < source.length; i++) {
    if (source[i] == '(') depth++;
    if (source[i] == ')' && --depth == 0) {
      return source.substring(open + 1, i);
    }
  }
  return source.substring(open + 1);
}
