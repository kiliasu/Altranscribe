import 'dart:async';
import 'dart:ui' as ui;

import 'package:altranscribe/app/app.dart';
import 'package:altranscribe/features/settings/caption_settings_dialog.dart';
import 'package:altranscribe/features/settings/translation_settings_dialog.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:altranscribe/shared/platform/mobile_platform.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../files/file_transcription_test.dart' show FileDecoderFake;
import '../support/app_fonts.dart';
import '../support/fakes.dart';

// Mirror the native tree across incremental updates. A parent need not be sent
// again when just its child's value changes; removed nodes need no update.
class _SemanticsBinding extends AutomatedTestWidgetsFlutterBinding {
  final children = <int, List<int>>{};
  final orphans = <String>[];
  String stage = 'application';
  int batches = 0;

  @override
  ui.SemanticsUpdateBuilder createSemanticsUpdateBuilder() => _BuilderSpy(this);

  void accept(Map<int, ({List<int> children, String label})> updates) {
    batches++;
    for (final entry in updates.entries) {
      children[entry.key] = entry.value.children;
    }
    final reachable = <int>{};
    void visit(int id) {
      if (!reachable.add(id)) return;
      for (final child in children[id] ?? <int>[]) {
        visit(child);
      }
    }

    visit(0);
    for (final entry in updates.entries) {
      if (!reachable.contains(entry.key)) {
        orphans.add('$stage: node ${entry.key} "${entry.value.label}"');
      }
    }
    // Native serialization drops detached subtrees. Do not retain their old
    // edges or report nodes omitted from a later batch as new orphans.
    children.removeWhere((id, _) => !reachable.contains(id));
  }
}

class _BuilderSpy extends Fake implements ui.SemanticsUpdateBuilder {
  _BuilderSpy(this.binding);
  final _SemanticsBinding binding;
  final delegate = ui.SemanticsUpdateBuilder();
  final updates = <int, ({List<int> children, String label})>{};

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #updateNode) {
      final values = invocation.namedArguments;
      updates[values[#id] as int] = (
        children: List<int>.from(values[#childrenInTraversalOrder] as Iterable),
        label: values[#label] as String,
      );
      return null;
    }
    return super.noSuchMethod(invocation);
  }

  @override
  void updateCustomAction({
    required int id,
    String? label,
    String? hint,
    int overrideId = -1,
  }) => delegate.updateCustomAction(
    id: id,
    label: label,
    hint: hint,
    overrideId: overrideId,
  );

  @override
  ui.SemanticsUpdate build() {
    binding.accept(updates);
    return delegate.build();
  }
}

void main() {
  final binding = _SemanticsBinding();
  setUpAll(loadAppFonts);
  setUp(() {
    binding.children.clear();
    binding.orphans.clear();
    binding.stage = 'application';
    binding.batches = 0;
  });
  testWidgets(
    'dialog sliders keep incremental semantics attached to the root',
    (tester) async {
      useWindow(tester, const Size(1280, 1000));
      final controller = fakeController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(AltranscribeApp(realtime: controller));
      await tester.pumpAndSettle();
      expect(binding.semanticsEnabled, isFalse);
      final semantics = tester.ensureSemantics();
      try {
        await tester.pumpAndSettle();

        Future<void> openDialog(Widget dialog, String stage) async {
          binding.stage = stage;
          unawaited(
            showDialog<void>(
              context: tester.element(find.byType(Scaffold).first),
              builder: (_) => dialog,
            ),
          );
          await tester.pumpAndSettle();
        }

        Future<void> adjust(String key) async {
          binding.stage = key;
          final slider = find.byKey(Key(key));
          await tester.ensureVisible(slider);
          final before = tester.widget<Slider>(slider).value;
          if (key == 'caption-sentences') {
            final controls = <SemanticsNode>[];
            void visit(SemanticsNode node) {
              if (node.getSemanticsData().flagsCollection.isSlider) {
                controls.add(node);
              }
              node.visitChildren((child) {
                visit(child);
                return true;
              });
            }

            visit(tester.getSemantics(slider));
            expect(controls, hasLength(1));
            final data = controls.single.getSemanticsData();
            expect(data.hasAction(ui.SemanticsAction.increase), isTrue);
            expect(data.hasAction(ui.SemanticsAction.decrease), isTrue);
          }
          final gesture = await tester.startGesture(tester.getCenter(slider));
          await tester.pump(const Duration(milliseconds: 50));
          await gesture.moveBy(const Offset(70, 0));
          await tester.pump(const Duration(milliseconds: 100));
          await gesture.up();
          await tester.pumpAndSettle();
          if (key == 'caption-sentences') {
            expect(tester.widget<Slider>(slider).value, isNot(before));
          }
        }

        await openDialog(
          CaptionSettingsDialog(controller: controller, english: true),
          'open captions',
        );
        for (final key in [
          'caption-sentences',
          'caption-opacity',
          'caption-font-size',
        ]) {
          await adjust(key);
        }
        binding.stage = 'close captions';
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();

        await openDialog(
          TranslationSettingsDialog(controller: controller, english: true),
          'open text model',
        );
        binding.stage = 'open translation group';
        await tester.tap(find.byKey(const Key('translation-group')));
        await tester.pumpAndSettle();
        binding.stage = 'enable manual context';
        await tester.ensureVisible(find.byKey(const Key('context-auto')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('context-auto')));
        await tester.pumpAndSettle();
        await adjust('context-count');
        binding.stage = 'close context';
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();

        expect(binding.batches, greaterThan(5));
        expect(binding.orphans, isEmpty, reason: binding.orphans.join('\n'));
      } finally {
        semantics.dispose();
      }
    },
    semanticsEnabled: false,
  );
  for (final narrow in [false, true]) {
    testWidgets(
      'hovering the file bar keeps semantics attached through completion (narrow=$narrow)',
      (tester) async {
        useWindow(
          tester,
          narrow ? const Size(386, 553) : const Size(1186, 813),
        );
        if (narrow) {
          tester.platformDispatcher.textScaleFactorTestValue = 1.5;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        }
        final engine = FakeEngine()..response = Completer<String>();
        final controller =
            RealtimeController(
                audio: FakeAudio(),
                engine: engine,
                store: MemoryStore(),
                translator: FakeTranslator(),
                catalog: FakeModelCatalog(),
                fileDecoder: FileDecoderFake(),
              )
              ..initialized = true
              ..model = r'C:\models\ggml-large-v3-turbo.bin'
              ..generateSummary = false;
        controller.interface.addAll({
          'fileMode': true,
          'translate': false,
          'english': true,
        });
        addTearDown(controller.dispose);
        await tester.pumpWidget(AltranscribeApp(realtime: controller));
        MobilePlatform.importedFiles.value = ['meeting.wav'];
        await tester.pumpAndSettle();
        final semantics = tester.ensureSemantics();
        try {
          await tester.pumpAndSettle();
          final start = find.byKey(const Key('start'));
          final point = tester.getCenter(start);
          final mouse = await tester.createGesture(
            kind: ui.PointerDeviceKind.mouse,
          );
          await mouse.addPointer(location: point);
          addTearDown(mouse.removePointer);
          binding.stage = 'file startup';
          await mouse.down(point);
          await mouse.up();
          await tester.pump();
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 80));
          }
          final stop = find.byKey(const Key('stop'));
          // The mouse is still where Process files was. The new Cancel button
          // appears under it, opening its tooltip without another click.
          expect(tester.getRect(stop).contains(point), isTrue);
          binding.stage = 'file hover';
          await mouse.moveBy(const Offset(1, 0));
          await tester.pump(const Duration(seconds: 1));
          await tester.pump(const Duration(milliseconds: 200));
          final cancel = tester.getSemantics(stop);
          final labels = find.text(
            'Cancel & keep progress',
            findRichText: true,
          );
          expect(labels, findsNWidgets(2));
          final bar = tester.getRect(stop);
          final tip = tester.getRect(labels.last);
          expect(bar.overlaps(tip), isFalse, reason: '$bar vs $tip');
          expect(binding.children, contains(cancel.id));
          binding.stage = 'file completed';
          engine.response!.complete('Finished.');
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 80));
          }
          await tester.pump(const Duration(seconds: 5));
          await tester.pumpAndSettle();
          expect(controller.records.single.status, 'completed');
          expect(binding.children, contains(tester.getSemantics(start).id));
          expect(binding.children, isNot(contains(cancel.id)));
          expect(binding.orphans, isEmpty, reason: binding.orphans.join('\n'));
        } finally {
          semantics.dispose();
        }
      },
      semanticsEnabled: false,
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );
  }
}
