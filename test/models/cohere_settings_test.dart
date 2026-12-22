import 'dart:io';

import 'package:altranscribe/app/app.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/models/model_catalog.dart';
import 'package:altranscribe/data/services/transcription/cohere_service.dart';
import 'package:altranscribe/features/settings/model_settings_dialog.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../cloud/cloud_models_test.dart' show SettingsStore;
import '../support/fakes.dart';

/// Installs models and programs without the network or the disk, apart from
/// an empty file where a program would be.
class CohereCatalog extends ModelCatalog {
  CohereCatalog(this.root)
    : super(Directory('${root.path}/models'), packages: ModelCatalog.programs);
  final Directory root;
  static final present = <String>{};

  File program(ProgramPackage package) =>
      File('${programFolder(package)}/${package.executable}');

  @override
  Future<Map<String, ModelAvailability>> scan() async {
    programPaths = {
      for (final package in packages)
        if (present.contains(package.id)) package.id: program(package).path,
    };
    return availability = {
      for (final model in <SpeechModel>[
        ...ModelCatalog.models,
        ...ModelCatalog.cohereModels,
        ...packages,
      ])
        model.id: present.contains(model.id)
            ? ModelAvailability.available
            : ModelAvailability.missing,
    };
  }

  @override
  Future<bool> download(SpeechModel model) async {
    lastDownload = model;
    present.add(model.id);
    if (model is ProgramPackage) program(model).createSync(recursive: true);
    await scan();
    notifyListeners();
    return true;
  }

  @override
  Future<void> remove(SpeechModel model) async {
    present.remove(model.id);
    if (model is ProgramPackage) program(model).deleteSync();
    await scan();
    notifyListeners();
  }
}

void main() {
  const big = 'cohere-transcribe-2-q8', nano = 'cohere-transcribe-2-nano-q8';
  const vulkan = 'crispasr-0.8.59-vulkan', cpu = 'crispasr-0.8.59-cpu';
  late Directory root;
  setUp(() {
    root = Directory.systemTemp.createTempSync('cohere-settings-');
    CohereCatalog.present.clear();
  });
  tearDown(() => root.deleteSync(recursive: true));

  RealtimeController controller(SettingsStore store) {
    final live = testController(
      store: store,
      recordSummarizer: FakeTranslator(),
      catalog: CohereCatalog(root),
    );
    addTearDown(live.dispose);
    return live;
  }

  testWidgets(
    'the model panel downloads Cohere\'s models and program, and puts them to use',
    (tester) async {
      useWindow(tester, const Size(1200, 1400));
      final store = SettingsStore();
      final live = controller(store);
      await live.initialize();
      await tester.pumpWidget(AltranscribeApp(realtime: live));
      await tester.pumpAndSettle();
      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pumpAndSettle();
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      Future<void> open() => tap(find.text('转录模型'));
      await open();
      await tap(find.byKey(const Key('speech-provider-cohere')));

      // Without a model there is nothing to save.
      await tap(find.text('保存'));
      expect(find.text('请先下载一个 Cohere 模型。'), findsOneWidget);
      expect(live.speechProvider, SpeechProvider.whisper);

      // With one, the start page says what is still missing.
      await tap(find.byKey(const Key('download-$nano')));
      await tap(find.text('保存'));
      expect(find.byType(ModelSettingsDialog), findsNothing);
      expect(live.speechProvider, SpeechProvider.cohere);
      expect(live.cohereModel, nano);
      expect(live.engine, isA<CohereService>());
      expect(live.programMissing, isTrue);
      expect(find.text('尚未安装 Cohere 的运行程序'), findsOneWidget);

      // An uninstalled engine can be configured, but an explicit path
      // must actually point to its executable.
      await tap(find.byKey(const Key('choose-program')));
      await tap(find.byKey(const Key('program-custom')));
      await tester.enterText(
        find.byKey(const Key('program-path')),
        '${root.path}/missing.exe',
      );
      await tap(find.text('保存'));
      expect(find.textContaining('找不到 crispasr.exe'), findsOneWidget);
      expect(live.cohereExecutable, isEmpty);
      await tap(find.text('取消'));

      // A downloaded program is used at once where there was none.
      await tap(find.byKey(const Key('choose-program')));
      await tap(find.byKey(const Key('download-$vulkan')));
      expect(live.cohereExecutable, contains(vulkan));
      expect(live.engineExecutable, live.cohereExecutable);
      expect(live.programMissing, isFalse);
      await tap(find.byKey(const Key('download-$cpu')));
      await tap(find.text('保存'));
      expect(live.cohereExecutable, contains(cpu));

      // The choice is there the next time the app starts.
      final restarted = controller(store);
      await restarted.initialize();
      expect(restarted.speechProvider, SpeechProvider.cohere);
      expect(restarted.cohereModel, nano);
      expect(restarted.cohereExecutable, contains(cpu));

      // What is removed is replaced by another of its kind.
      await live.catalog.download(
        ModelCatalog.cohereModels.firstWhere((model) => model.id == big),
      );
      await live.removeModel(ModelCatalog.cohere(nano)!);
      expect(live.cohereModel, big);
      await live.removeModel(
        ModelCatalog.programs.firstWhere((program) => program.id == cpu),
      );
      expect(live.cohereExecutable, contains(vulkan));

      // Whisper's choice of program is its own.
      expect(live.executable, isEmpty);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
