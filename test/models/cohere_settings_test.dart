import 'dart:async';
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

/// A download that waits to be let through or failed, halfway along.
class SlowCohereCatalog extends CohereCatalog {
  SlowCohereCatalog(super.root);
  Completer<bool>? pending;
  bool cancelled = false;

  @override
  Future<bool> download(SpeechModel model) async {
    downloadingModel = lastDownload = model;
    downloadError = null;
    cancelled = false;
    downloadStage = DownloadStage.receiving;
    receivedBytes = model.bytes ~/ 2;
    notifyListeners();
    final success = await (pending = Completer<bool>()).future;
    downloadingModel = null;
    if (success) {
      await super.download(model);
    } else {
      // As the real catalog does, only a failure leaves a message.
      if (!cancelled) downloadError = 'modelDownloadFailed';
      notifyListeners();
    }
    return success;
  }

  @override
  void cancelDownload() {
    cancelled = true;
    if (pending?.isCompleted == false) pending!.complete(false);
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
    final live = RealtimeController(
      audio: FakeAudio(),
      engine: FakeEngine(),
      store: store,
      translator: FakeTranslator(),
      recordSummarizer: FakeTranslator(),
      catalog: CohereCatalog(root),
    );
    addTearDown(live.dispose);
    return live;
  }

  testWidgets(
    'the model panel downloads Cohere\'s models and program, and puts them to use',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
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
      expect(find.textContaining('适合转录文件'), findsOneWidget);
      expect(find.textContaining('2.31 GB · 未下载'), findsOneWidget);
      expect(find.textContaining('504 MB · 未下载'), findsOneWidget);
      expect(find.text('许可证: Apache 2.0'), findsNWidgets(2));
      expect(find.text('CrispASR 0.8.59 · MIT'), findsNWidgets(3));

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

      // A downloaded program is used at once where there was none.
      await tap(find.byKey(const Key('choose-program')));
      await tap(find.byKey(const Key('download-$vulkan')));
      expect(live.cohereExecutable, contains(vulkan));
      expect(live.engineExecutable, live.cohereExecutable);
      expect(live.programMissing, isFalse);
      await tap(find.byKey(const Key('download-$cpu')));
      await tap(find.text('保存'));
      expect(live.cohereExecutable, contains(cpu));
      expect(find.text('尚未安装 Cohere 的运行程序'), findsNothing);
      expect(find.textContaining('Cohere Transcribe 2.0 · Nano'), findsWidgets);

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
      await open();
      await tap(find.byKey(const Key('speech-provider-whisper')));
      expect(find.byKey(const Key('program-$vulkan')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets('a path that leads nowhere is refused for Cohere too', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    CohereCatalog.present.add(big);
    final live = controller(SettingsStore());
    await live.initialize();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ModelSettingsDialog(controller: live, english: true),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    await tap(find.byKey(const Key('speech-provider-cohere')));
    await tap(find.byKey(const Key('program-custom')));
    await tester.enterText(
      find.byKey(const Key('program-path')),
      '${root.path}/none.exe',
    );
    await tap(find.text('Save'));
    expect(find.textContaining('crispasr.exe was not found'), findsOneWidget);
    expect(live.speechProvider, SpeechProvider.whisper);
    expect(live.cohereExecutable, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
    'a Cohere download shows its size and progress, and can be cancelled or fail',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final catalog = SlowCohereCatalog(root);
      final live = RealtimeController(
        audio: FakeAudio(),
        engine: FakeEngine(),
        store: SettingsStore(),
        translator: FakeTranslator(),
        recordSummarizer: FakeTranslator(),
        catalog: catalog,
      );
      addTearDown(live.dispose);
      await live.initialize();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ModelSettingsDialog(controller: live, english: true),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pump();
        await tester.tap(finder);
        await tester.pump();
      }

      await tap(find.byKey(const Key('speech-provider-cohere')));
      await tester.pumpAndSettle();
      expect(find.textContaining('504 MB · Not downloaded'), findsOneWidget);
      await tap(find.byKey(const Key('download-$nano')));
      expect(find.byKey(const Key('model-download-progress')), findsOneWidget);
      expect(find.text('252.2 MB / 504 MB'), findsOneWidget);
      // Only one download at a time.
      expect(
        tester
            .widget<TextButton>(find.byKey(const Key('download-$big')))
            .onPressed,
        isNull,
      );
      await tap(find.byKey(const Key('cancel-model-download')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('model-download-progress')), findsNothing);
      expect(find.byKey(const Key('model-download-error')), findsNothing);
      expect(live.catalog.availability[nano], ModelAvailability.missing);

      // A failure says what to do, under the list it belongs to.
      await tap(find.byKey(const Key('download-$vulkan')));
      catalog.pending!.complete(false);
      await tester.pumpAndSettle();
      expect(
        find.text('Download failed. Check your connection and retry.'),
        findsOneWidget,
      );
      expect(
        tester.getTopLeft(find.byKey(const Key('model-download-error'))).dy,
        greaterThan(tester.getTopLeft(find.text('CrispASR program')).dy),
      );
      expect(live.cohereExecutable, isEmpty);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  test('the models are pinned files of one revision', () {
    expect(ModelCatalog.cohereModels.map((model) => model.id), [big, nano]);
    for (final model in ModelCatalog.cohereModels) {
      final file = model.files.single;
      expect(model.revision, matches(RegExp(r'^[0-9a-f]{40}$')));
      expect(file.sha256, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(
        model.downloadUri(file).toString(),
        'https://huggingface.co/${model.repo}/resolve/${model.revision}/${file.name}',
      );
      expect(model.modelCard, startsWith('https://huggingface.co/CohereLabs/'));
    }
    final builds = ModelCatalog.programs
        .where((program) => program.engine == ProgramEngine.cohere)
        .toList();
    // A search for an installed program prefers a build for the GPU.
    expect(builds.map((program) => program.variant), [
      'NVIDIA GPU',
      'GPU · Vulkan',
      'CPU',
    ]);
  });
}
