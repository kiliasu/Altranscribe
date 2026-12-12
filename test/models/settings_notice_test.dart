import 'package:altranscribe/app/app.dart';
import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/features/settings/model_settings_dialog.dart';
import 'package:altranscribe/features/settings/translation_settings_dialog.dart';
import 'package:altranscribe/shared/ui/notice.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';

class _Unavailable extends FakeTranslator {
  @override
  Future<List<String>> models(
    String address, {
    LlmProvider provider = LlmProvider.ollama,
  }) async => throw FormatException('Service error. ' * 300);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    for (final (family, font) in [
      ('RobotoFlex', 'RobotoFlex'),
      ('Roboto', 'Roboto-Regular'),
      ('NotoSansSC', 'NotoSansSC-Regular'),
      ('MaterialSymbolsRounded', 'MaterialSymbolsRounded'),
    ]) {
      await (FontLoader(
        family,
      )..addFont(rootBundle.load('assets/fonts/$font.ttf'))).load();
    }
  });

  for (final (size, scale, english) in [
    (const Size(1186, 813), 1.0, true),
    (const Size(384, 552), 1.0, true),
    (const Size(384, 552), 1.5, false),
  ]) {
    testWidgets(
      'A missing speech model is visible beside Save at $size x$scale',
      (tester) async {
        useWindow(tester, size);
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        String t(String key) => strings[key]![english ? 1 : 0];
        final live = fakeController()
          ..speechProvider = SpeechProvider.transcribe;
        addTearDown(live.dispose);
        live.interface['english'] = english;
        await tester.pumpWidget(AltranscribeApp(realtime: live));
        await tester.pumpAndSettle();
        final entry = find.byKey(const Key('home-speech-model'));
        await tester.ensureVisible(entry);
        await tester.pumpAndSettle();
        await tester.tap(entry);
        await tester.pumpAndSettle();
        expect(find.byType(ModelSettingsDialog), findsOneWidget);
        final save = find.text(t('save')).last;
        await tester.tap(save);
        await tester.pumpAndSettle();
        final error = find.text(t('transcribeModelMissing'));
        expect(error.hitTestable(), findsOneWidget);
        expect(
          tester.getBottomLeft(error).dy,
          lessThan(tester.getTopLeft(save).dy),
        );
        expect(save.hitTestable(), findsOneWidget);
        expect(find.text(t('cancel')).last.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'A long settings error leaves content and both actions reachable',
    (tester) async {
      useWindow(tester, const Size(384, 552));
      final live = testController(
        catalog: FakeModelCatalog(),
        translator: _Unavailable(),
      )..initialized = true;
      addTearDown(live.dispose);
      await showTestDialog(
        tester,
        TranslationSettingsDialog(controller: live, english: true),
      );
      final notice = find.byType(AltNotice);
      expect(notice, findsOneWidget);
      final scroll = find
          .ancestor(of: notice, matching: find.byType(SingleChildScrollView))
          .first;
      expect(tester.getRect(scroll).overlaps(tester.getRect(notice)), isTrue);
      expect(find.text('Save').last.hitTestable(), findsOneWidget);
      final cancel = find.text('Cancel').last;
      expect(cancel.hitTestable(), findsOneWidget);
      final address = find.byKey(const Key('llm-address'));
      await tester.ensureVisible(address);
      await tester.pumpAndSettle();
      expect(address.hitTestable(), findsOneWidget);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      expect(find.byType(TranslationSettingsDialog), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
