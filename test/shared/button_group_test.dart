import 'package:altranscribe/app/app.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';

import 'package:altranscribe/shared/ui/controls.dart';

void main() {
  testWidgets('translation providers stay readable on a phone-sized window', (
    tester,
  ) async {
    useWindow(tester, const Size(390, 844));
    final live = fakeController();
    addTearDown(live.dispose);
    await tester.pumpWidget(AltranscribeApp(realtime: live));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('nav-3')));
    await tester.pumpAndSettle();
    final entry = find.byKey(const ValueKey('settings-translationSettings'));
    await tester.ensureVisible(entry);
    await tester.tap(entry);
    await tester.pumpAndSettle();
    final group = find.ancestor(
      of: find.byKey(const Key('provider-openAI')),
      matching: find.byType(AltChoices),
    );
    expect(tester.getSize(group).height, greaterThan(32));
    for (final label in ['OpenAI compatible', 'Google Gemini']) {
      final painter = TextPainter(
        text: TextSpan(
          text: label,
          style: DefaultTextStyle.of(tester.element(find.text(label))).style,
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      expect(
        tester.getSize(find.text(label)).width,
        greaterThanOrEqualTo(painter.width - 1),
      );
      painter.dispose();
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
