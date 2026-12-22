import 'dart:convert';

import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/features/settings/model_settings_dialog.dart';
import 'package:altranscribe/shared/ui/expressive.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';
import 'cloud_test.dart' show MemoryCredentials;

/// Remembers settings the way the app's own store does, as JSON.
class SettingsStore extends MemoryStore {
  Map<String, dynamic> settings = {};
  @override
  Future<Map<String, dynamic>> loadSettings() async => settings;
  @override
  Future<void> saveSettings(Map<String, Object?> value) async =>
      settings = jsonDecode(jsonEncode(value)) as Map<String, dynamic>;
}

RealtimeController cloudController(SettingsStore store) => testController(
  store: store,
  catalog: FakeModelCatalog(),
  credentials: MemoryCredentials(),
);

const newModels = {
  CloudTask.live: 'gemini-transcribe-live-1',
  CloudTask.translate: 'gemini-4-live-translate',
  CloudTask.file: 'gemini-transcribe-1',
};
const oldModels = {
  CloudTask.live: 'gemini-3.5-transcribe-live',
  CloudTask.translate: 'gemini-3.5-live-translate-preview',
  CloudTask.file: 'gemini-3.5-transcribe',
};

void main() {
  testWidgets('a chosen Gemini model is saved, shown and can be changed back', (
    tester,
  ) async {
    useWindow(tester, const Size(1200, 1600));
    // Bad choices fall back independently, preserving valid old selections.
    final store = SettingsStore()
      ..settings = {
        'speechProvider': 'gemini',
        'cloudDirectTranslation': true,
        'cloudSpeechModels': {
          'gemini.live': 5,
          'gemini.translate': 'gemini-retired-model',
          'gemini.file': oldModels[CloudTask.file],
        },
      };
    final controller = cloudController(store);
    addTearDown(controller.dispose);
    await controller.initialize();
    expect(controller.error, isNull);
    expect(controller.cloudModel(CloudTask.live), newModels[CloudTask.live]);
    expect(
      controller.cloudModel(CloudTask.translate),
      newModels[CloudTask.translate],
    );
    expect(controller.cloudModel(CloudTask.file), oldModels[CloudTask.file]);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) =>
                    ModelSettingsDialog(controller: controller, english: true),
              ),
              child: const Text('Open models'),
            ),
          ),
        ),
      ),
    );
    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.pumpAndSettle();
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    await tap(find.text('Open models'));
    Set<int> picked(CloudTask task) => tester
        .widget<AltButtonGroup>(find.byKey(Key('cloud-model-${task.name}')))
        .selected;
    // OpenAI has one model per task, so there is nothing to pick.
    await tap(find.byKey(const Key('speech-provider-openAI')));
    expect(find.byKey(const Key('cloud-model-live')), findsNothing);
    await tap(find.byKey(const Key('speech-provider-gemini')));

    await tap(find.byKey(Key('cloud-model-${oldModels[CloudTask.live]}')));
    expect(picked(CloudTask.live), {1});
    expect(picked(CloudTask.file), {1});
    expect(picked(CloudTask.translate), {0});
    // Nothing changes before it is saved.
    expect(controller.cloudModel(CloudTask.live), newModels[CloudTask.live]);
    await tap(find.text('Save'));
    expect(controller.cloudModel(CloudTask.live), oldModels[CloudTask.live]);
    expect(controller.cloudModel(CloudTask.file), oldModels[CloudTask.file]);
    expect(
      controller.cloudModel(CloudTask.translate),
      newModels[CloudTask.translate],
    );
    expect(controller.speechBackend, contains('gemini-4-live-translate'));

    // The choice is there the next time the app starts.
    final restarted = cloudController(store);
    addTearDown(restarted.dispose);
    await restarted.initialize();
    expect(restarted.cloudModel(CloudTask.live), oldModels[CloudTask.live]);
    expect(restarted.cloudModel(CloudTask.file), oldModels[CloudTask.file]);

    await tap(find.text('Open models'));
    expect(picked(CloudTask.live), {1});
    await tap(find.byKey(Key('cloud-model-${newModels[CloudTask.live]}')));
    await tap(find.byKey(Key('cloud-model-${newModels[CloudTask.file]}')));
    await tap(find.text('Save'));
    for (final task in CloudTask.values) {
      expect(controller.cloudModel(task), newModels[task]);
    }
    // Back on the defaults, nothing pins today's names.
    expect(store.settings['cloudSpeechModels'], isEmpty);
  });
}
