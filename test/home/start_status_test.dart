import 'package:altranscribe/app/app.dart';
import 'package:altranscribe/data/services/models/model_catalog.dart';
import 'package:altranscribe/features/settings/model_settings_dialog.dart';
import 'package:altranscribe/shared/platform/mobile_platform.dart';
import 'package:altranscribe/shared/ui/alt_icons.dart';
import 'package:altranscribe/shared/ui/notice.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';

import 'package:altranscribe/shared/ui/controls.dart';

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

  IconData statusIcon(WidgetTester tester) => tester
      .widget<Icon>(
        find
            .descendant(
              of: find.byKey(const Key('speech-status')),
              matching: find.byType(Icon),
            )
            .first,
      )
      .icon!;

  testWidgets('the line under Start says what stands in the way, and how to '
      'settle it', (tester) async {
    useWindow(tester, const Size(1200, 900));
    final live = fakeController()..model = '';
    addTearDown(live.dispose);
    await tester.pumpWidget(AltranscribeApp(realtime: live));
    await tester.pumpAndSettle();

    // Start waits while the line beneath it names a problem.
    bool startable() =>
        tester.widget<FilledButton>(find.byKey(const Key('start'))).onPressed !=
        null;

    // A first run has no speech model: a problem, with the way to one.
    expect(find.text('尚未选择转录模型'), findsOneWidget);
    expect(statusIcon(tester), AltIcons.error);
    expect(startable(), isFalse);
    await tester.tap(find.byKey(const Key('choose-model')));
    await tester.pumpAndSettle();
    expect(find.byType(ModelSettingsDialog), findsOneWidget);
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();

    // With a model the line goes: the models' rows say what will run.
    live
      ..model = r'C:\models\ggml-large-v3-turbo.bin'
      ..notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('choose-model')), findsNothing);
    expect(find.byKey(const Key('speech-status')), findsNothing);
    expect(startable(), isTrue);

    // No source: a problem again.
    await tester.tap(find.byKey(const Key('microphone')));
    await tester.pumpAndSettle();
    expect(statusIcon(tester), AltIcons.error);
    expect(find.text('至少开启一个音频来源。'), findsOneWidget);
    expect(startable(), isFalse);
    await tester.tap(find.byKey(const Key('microphone')));
    await tester.pumpAndSettle();

    // Files: nothing queued is a remark, not a tick; then the count.
    await tester.tap(find.text('文件').first);
    await tester.pumpAndSettle();
    expect(find.text('先添加文件'), findsOneWidget);
    expect(statusIcon(tester), AltIcons.info);
    expect(startable(), isFalse);
    MobilePlatform.importedFiles.value = ['talk.wav', 'notes.mp3'];
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('speech-status')), findsNothing);
    expect(startable(), isTrue);

    // A model that is no longer on disk stops Start as well.
    live.catalog.availability = await live.catalog.scan();
    live
      ..model = live.catalog.path(
        ModelCatalog.models.firstWhere((model) => model.id == 'tiny'),
      )
      ..notifyListeners();
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(const Key('speech-status')),
        matching: find.textContaining('未下载'),
      ),
      findsOneWidget,
    );
    expect(startable(), isFalse);
    live
      ..model = r'C:\models\ggml-large-v3-turbo.bin'
      ..notifyListeners();
    await tester.pumpAndSettle();
    expect(startable(), isTrue);
    await tester.tap(find.text('实时').first);
    await tester.pumpAndSettle();

    // A failure and a warning show as notices in the panel that holds
    // Start, where the eye is, and go when they are settled.
    final panel = find
        .ancestor(
          of: find.byKey(const Key('start')),
          matching: find.byType(Material),
        )
        .first;
    live
      ..error = 'The speech model could not be loaded.'
      ..warning = 'System audio is unavailable.'
      ..notifyListeners();
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: panel, matching: find.byType(AltNotice)),
      findsNWidgets(2),
    );
    expect(
      tester.widget<AltNotice>(find.byKey(const Key('home-error'))).tone,
      NoticeTone.error,
    );
    expect(
      tester.widget<AltNotice>(find.byKey(const Key('home-warning'))).tone,
      NoticeTone.warning,
    );
    live
      ..error = null
      ..warning = null
      ..notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byType(AltNotice), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a missing host blocks Start and offers the Devices page', (
    tester,
  ) async {
    useWindow(tester, const Size(386, 553));
    final live = fakeController()..useRemote = true;
    addTearDown(live.dispose);
    await tester.pumpWidget(AltranscribeApp(realtime: live));
    await tester.pumpAndSettle();
    expect(
      tester.widget<FilledButton>(find.byKey(const Key('start'))).onPressed,
      isNull,
    );
    await tester.tap(find.byKey(const Key('choose-host')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('start')), findsNothing);
    expect(live.useRemote, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('translation is one switch, and the languages follow it', (
    tester,
  ) async {
    useWindow(tester, const Size(1200, 900));
    final live = fakeController();
    addTearDown(live.dispose);
    await tester.pumpWidget(AltranscribeApp(realtime: live));
    await tester.pumpAndSettle();
    bool translating() =>
        tester.widget<AltSwitch>(find.byKey(const Key('translate-chip'))).value;
    expect(translating(), isTrue);
    expect(find.byKey(const Key('target-language')), findsOneWidget);
    // Off, the languages keep only the language spoken.
    await tester.tap(find.byKey(const Key('translate-chip')));
    await tester.pumpAndSettle();
    expect(translating(), isFalse);
    expect(find.byKey(const Key('target-language')), findsNothing);
    // Refinement is offered for files only, below the others.
    expect(find.byKey(const Key('refine')), findsNothing);
    final before = tester.getTopLeft(find.byKey(const Key('generate-summary')));
    await tester.tap(find.text('文件').first);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('refine')), findsOneWidget);
    expect(
      tester.getTopLeft(find.byKey(const Key('refine'))).dy,
      greaterThan(before.dy),
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
