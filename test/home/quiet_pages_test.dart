import 'package:altranscribe/app/app.dart';
import 'package:altranscribe/app/l10n/strings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';

void main() {
  setUp(() {
    TestWidgetsFlutterBinding
        .instance
        .platformDispatcher
        .accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
      disableAnimations: true,
    );
  });
  tearDown(() {
    TestWidgetsFlutterBinding.instance.platformDispatcher
        .clearAccessibilityFeaturesTestValue();
  });

  testWidgets(
    'empty and unreadable libraries differ, and privacy opens on demand',
    (tester) async {
      useWindow(tester, const Size(1200, 900));
      final live = fakeController();
      addTearDown(live.dispose);
      await tester.pumpWidget(AltranscribeApp(realtime: live));
      await tester.pumpAndSettle();
      final stored = strings['storedLocally']![0];
      Future<void> open(int page) async {
        await tester.tap(find.byKey(ValueKey('nav-$page')));
        await tester.pumpAndSettle();
      }

      // With nothing saved, the start page has no empty list of recent
      // transcripts, and the library no field to search nothing with.
      expect(find.text(strings['recent']![0]), findsNothing);
      await open(1);
      expect(find.byKey(const Key('record-search')), findsNothing);
      expect(find.text(strings['emptyLibrary']![0]), findsOneWidget);
      live.unreadableRecords = 2;
      live.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.textContaining('有 2 份记录无法读取'), findsOneWidget);
      expect(find.text(strings['emptyLibrary']![0]), findsNothing);

      // Privacy says its piece when it is asked, in its own dialog.
      await open(3);
      final privacy = find.byKey(const ValueKey('settings-privacy'));
      await tester.ensureVisible(privacy);
      await tester.pumpAndSettle();
      expect(find.textContaining(stored), findsNothing);
      await tester.tap(privacy);
      await tester.pumpAndSettle();
      expect(find.textContaining(stored), findsOneWidget);
      await tester.tap(find.text(strings['done']![0]));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
