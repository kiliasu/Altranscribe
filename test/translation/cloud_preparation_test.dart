import 'dart:async';
import 'dart:io';

import 'package:altranscribe/data/services/cloud/cloud_api.dart';
import 'package:altranscribe/data/services/files/text_cleanup.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../cloud/cloud_test.dart' show FixtureHttpClient, MemoryCredentials;
import '../files/file_transcription_test.dart' show FileDecoderFake;
import '../support/fakes.dart';

const _models = '{"data":[{"id":"gpt-test"}]}';
const _response =
    '{"status":"completed","output":[{"type":"message",'
    '"content":[{"type":"output_text","text":"translated"}]}]}';
const _bound = Duration(seconds: 3);

class _SlowCredentials extends MemoryCredentials {
  final started = Completer<void>();
  final first = Completer<String>();
  @override
  Future<String> readNamed(String name) {
    if (started.isCompleted) return super.readNamed(name);
    started.complete();
    return first.future;
  }
}

/// Accept requests but hold one model list open until the test lets it go.
Future<LocalLlmService> _service(
  Completer<void> entered,
  Completer<void> release, {
  int heldList = 1,
  MemoryCredentials? credentials,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final service = LocalLlmService(
    cloudApi: CloudApi(
      credentials ?? MemoryCredentials(),
      clientFactory: () => FixtureHttpClient(server, []),
    ),
  );
  addTearDown(() async {
    if (!release.isCompleted) release.complete();
    service.stop();
    await server.close(force: true);
  });
  var lists = 0;
  server.listen((request) async {
    await request.drain<void>();
    final listing = request.uri.path == '/v1/models';
    if (listing && ++lists == heldList) {
      entered.complete();
      await release.future;
    }
    try {
      request.response.write(listing ? _models : _response);
      await request.response.close();
    } on IOException {
      // The client may have cancelled while the list was held.
    }
  });
  return service;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Cancellation during a key read cannot reopen an old session', () async {
    final store = _SlowCredentials();
    final service = await _service(
      Completer<void>(),
      Completer<void>(),
      heldList: 0,
      credentials: store,
    );
    final pending = service.prepare(
      '',
      'gpt-test',
      provider: LlmProvider.openAI,
    );
    await store.started.future.timeout(_bound);
    service.stop();
    await expectLater(
      pending.timeout(_bound),
      throwsA(
        isA<StateError>().having((e) => e.message, 'reason', 'cloudCancelled'),
      ),
    );
    await service.prepare('', 'gpt-test', provider: LlmProvider.openAI);
    store.first.complete('late-test-key');
    await Future<void>.delayed(Duration.zero);
    expect(await service.translate('Hello', 'en', 'zh'), 'translated');
  });

  for (final files in [true, false]) {
    final kind = files ? 'file' : 'live';
    test('Cancelling $kind startup does not wait for the model list', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final service = await _service(entered, release);
      final engine = FakeEngine();
      final controller =
          RealtimeController(
              audio: FakeAudio(),
              store: MemoryStore(),
              fileDecoder: FileDecoderFake(),
              engine: engine,
              translator: service,
              credentials: MemoryCredentials(),
              catalog: FakeModelCatalog(),
            )
            ..initialized = true
            ..translationModel = 'gpt-test'
            ..llmProvider = LlmProvider.openAI
            ..generateSummary = false;
      addTearDown(controller.dispose);
      final task = files
          ? controller.startFiles(
              paths: ['test.wav'],
              language: 'en',
              targetLanguage: 'zh',
              summaryLanguage: 'en',
              options: const CleanupOptions(),
            )
          : controller.start(
              microphone: true,
              system: false,
              language: 'en',
              targetLanguage: 'zh',
            );
      await entered.future.timeout(_bound);
      await Future.wait([task, controller.stopAndSave()]).timeout(_bound);
      expect(controller.phase, SessionPhase.idle);
      expect(controller.error, isNull);
      expect(engine.starts, 0);
      expect(service.cloudApi!.closed, isTrue);

      // The next user task can start before the old server replies.
      await controller
          .start(
            microphone: true,
            system: false,
            language: 'en',
            targetLanguage: 'zh',
          )
          .timeout(_bound);
      expect(controller.phase, SessionPhase.listening);
      release.complete();
      expect(await service.translate('Hello', 'en', 'zh'), 'translated');
      await controller.stop();
    });
  }

  test(
    'Settings model lists and the running translator have separate lifetimes',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final service = await _service(entered, release, heldList: 2);
      await service.prepare('', 'gpt-test', provider: LlmProvider.openAI);
      final settings = service.models('', provider: LlmProvider.openAI);
      await entered.future.timeout(_bound);
      expect(await service.translate('Hello', 'en', 'zh'), 'translated');
      service.stop();
      release.complete();
      expect(await settings.timeout(_bound), ['gpt-test']);
      expect(service.cloudApi!.closed, isTrue);
    },
  );
}
