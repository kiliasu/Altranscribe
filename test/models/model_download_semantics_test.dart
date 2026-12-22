import 'package:altranscribe/app/app.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';
import '../support/semantics_binding.dart';
import 'model_download_ui_test.dart' show DownloadCatalog;

void main() {
  final binding = SemanticsTreeBinding();
  testWidgets(
    'a download in progress keeps its cancel button attached to the tree',
    (tester) async {
      useWindow(tester, const Size(1280, 1000));
      final catalog = DownloadCatalog();
      final controller = fakeController(catalog: catalog);
      addTearDown(controller.dispose);
      await tester.pumpWidget(AltranscribeApp(realtime: controller));
      await tester.pumpAndSettle();
      final semantics = tester.ensureSemantics();
      try {
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('nav-3')));
        await tester.pumpAndSettle();
        final entry = find.byKey(const ValueKey('settings-modelsEntry'));
        await tester.ensureVisible(entry);
        await tester.tap(entry);
        await tester.pumpAndSettle();

        // The mouse clicks "download", and the cancel button then appears
        // right under it, so its tooltip opens while progress keeps arriving.
        binding.stage = 'download';
        final download = find.byKey(const Key('download-tiny'));
        await tester.ensureVisible(download);
        await tester.pumpAndSettle();
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: tester.getCenter(download));
        addTearDown(mouse.removePointer);
        await tester.pump();
        await mouse.down(tester.getCenter(download));
        await mouse.up();
        await tester.pump();
        expect(find.byKey(const Key('cancel-model-download')), findsOneWidget);
        binding.stage = 'hover cancel';
        await mouse.moveBy(const Offset(1, 0));
        await tester.pump(const Duration(seconds: 2));
        expect(find.byType(Tooltip), findsWidgets);
        binding.stage = 'progress';
        for (var i = 0; i < 6; i++) {
          catalog.receivedBytes += 1000000;
          catalog.notifyListeners();
          await tester.pump(const Duration(milliseconds: 100));
        }
        binding.stage = 'leave';
        await mouse.moveTo(Offset.zero);
        await tester.pump(const Duration(seconds: 1));
        catalog.pending!.complete(false);
        await tester.pumpAndSettle();
        expect(binding.batches, isPositive);
        expect(binding.orphans, isEmpty, reason: binding.orphans.join('\n'));
      } finally {
        semantics.dispose();
      }
    },
    semanticsEnabled: false,
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
