import 'package:altranscribe/shared/ui/notice.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    'errors are selectable and retryable and warnings are announced',
    (tester) async {
      var retried = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                const AltNotice.warning('System audio is unavailable.'),
                AltNotice.error(
                  'The model could not be loaded.',
                  selectable: true,
                  action: TextButton(
                    onPressed: () => retried++,
                    child: const Text('Retry'),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      expect(find.byType(SelectableText), findsOneWidget);
      await tester.tap(find.text('Retry'));
      expect(retried, 1);
      final problem = tester.getSemantics(
        find.text('System audio is unavailable.'),
      );
      expect(problem.flagsCollection.isLiveRegion, isTrue);
      expect(tester.takeException(), isNull);
    },
  );
}
