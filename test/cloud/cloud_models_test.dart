import 'dart:convert';
import 'dart:io';

import 'package:altranscribe/data/services/audio/audio_service.dart';
import 'package:altranscribe/data/services/cloud/cloud_api.dart';
import 'package:altranscribe/data/services/cloud/cloud_file_engine.dart';
import 'package:altranscribe/data/services/cloud/cloud_live.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/features/settings/model_settings_dialog.dart';
import 'package:altranscribe/shared/ui/expressive.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';
import 'cloud_test.dart' show FixtureHttpClient, MemoryCredentials, voice;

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
  test('the new Gemini models are the defaults and the 3.5 ones stay', () {
    for (final task in CloudTask.values) {
      expect(SpeechProvider.gemini.models(task).map((model) => model.id), [
        newModels[task],
        oldModels[task],
      ]);
      expect(SpeechProvider.gemini.modelFor(task).id, newModels[task]);
      expect(
        SpeechProvider.gemini.modelFor(task, oldModels[task]).id,
        oldModels[task],
      );
      // A name the app does not know never reaches the provider.
      expect(
        SpeechProvider.gemini.modelFor(task, 'gemini-unknown').id,
        newModels[task],
      );
    }
  });

  test('a choice that cannot be read leaves its task on the default', () async {
    final store = SettingsStore()
      ..settings = {
        'speechProvider': 'gemini',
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
  });

  test('both generations are asked for with the same live setup', () {
    Map<String, Object?> setup(String? model, {required bool direct}) =>
        CloudLive(
              credentials: MemoryCredentials(),
              provider: SpeechProvider.gemini,
              model: model,
              directTranslation: direct,
              source: 'system',
              language: 'zh',
              targetLanguage: 'en',
              onText: (_) {},
              onError: (_) {},
            ).setup()['setup']!
            as Map<String, Object?>;
    for (final (task, direct) in [
      (CloudTask.live, false),
      (CloudTask.translate, true),
    ]) {
      final latest = setup(null, direct: direct);
      final earlier = setup(oldModels[task], direct: direct);
      expect(latest.remove('model'), 'models/${newModels[task]}');
      expect(earlier.remove('model'), 'models/${oldModels[task]}');
      expect(latest, earlier);
    }
  });

  for (final model in [null, oldModels[CloudTask.file]]) {
    test('files go to ${model ?? newModels[CloudTask.file]}', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      Map<String, dynamic>? sent;
      server.listen((request) async {
        final path = request.uri.path;
        if (path == '/v1beta/interactions') {
          sent = jsonDecode(
            await utf8.decodeStream(request),
          ) as Map<String, dynamic>;
          request.response.write(
            jsonEncode({
              'status': 'completed',
              'steps': [
                {
                  'type': 'model_output',
                  'content': [
                    {'type': 'text', 'text': 'Hello.'},
                  ],
                },
              ],
            }),
          );
        } else {
          await request.drain<void>();
          if (path == '/upload/v1beta/files') {
            request.response.headers.set(
              'x-goog-upload-url',
              'https://generativelanguage.googleapis.com/upload/session',
            );
          }
          request.response.write(
            jsonEncode({
              'file': {'name': 'files/own', 'state': 'ACTIVE', 'uri': 'own'},
            }),
          );
        }
        await request.response.close();
      });
      final engine = CloudFileEngine(
        CloudApi(
          MemoryCredentials(),
          clientFactory: () => FixtureHttpClient(server, []),
        ),
        CloudProvider.gemini,
        model: model,
      );
      await engine.start('', '', Directory('unused'));
      expect(await engine.transcribe(pcmToWave(voice(1600)), 'en'), 'Hello.');
      expect(sent!['model'], model ?? newModels[CloudTask.file]);
      expect(engine.backend, 'Google Gemini · ${sent!['model']}');
      await engine.stop();
    });
  }

  testWidgets('a chosen Gemini model is saved, shown and can be changed back', (
    tester,
  ) async {
    useWindow(tester, const Size(1200, 1600));
    // Settings written before there was a choice follow the new default.
    final store = SettingsStore()
      ..settings = {'speechProvider': 'gemini', 'cloudDirectTranslation': true};
    final controller = cloudController(store);
    addTearDown(controller.dispose);
    await controller.initialize();
    for (final task in CloudTask.values) {
      expect(controller.cloudModel(task), newModels[task]);
    }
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
    for (final task in CloudTask.values) {
      expect(picked(task), {0});
    }
    // Each model goes by its own name, with no word about its age.
    for (final label in [
      'Transcribe Live 1',
      '3.5 Transcribe Live',
      '4 Live Translate',
      '3.5 Live Translate',
      'Transcribe 1',
      '3.5 Transcribe',
    ]) {
      expect(find.text(label), findsOneWidget);
    }
    // Engines go by their names; the remote host is what it is.
    expect(find.textContaining('On device'), findsNothing);
    expect(find.text('Remote host'), findsOneWidget);
    // Nor does a raw model name repeat the choice beside it.
    for (final task in CloudTask.values) {
      expect(find.text(newModels[task]!), findsNothing);
    }
    // OpenAI has one model per task, so there is nothing to pick.
    await tap(find.byKey(const Key('speech-provider-openAI')));
    expect(find.byKey(const Key('cloud-model-live')), findsNothing);
    await tap(find.byKey(const Key('speech-provider-gemini')));

    await tap(find.byKey(Key('cloud-model-${oldModels[CloudTask.live]}')));
    await tap(find.byKey(Key('cloud-model-${oldModels[CloudTask.file]}')));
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
