import 'dart:convert';
import 'dart:io';

import 'package:altranscribe/app/l10n/localized_issue.dart';
import 'package:altranscribe/data/services/audio/audio_service.dart';
import 'package:altranscribe/data/services/cloud/cloud_api.dart';
import 'package:altranscribe/data/services/cloud/cloud_file_engine.dart';
import 'package:altranscribe/data/services/cloud/cloud_live.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/cloud/credential_store.dart';
import 'package:altranscribe/data/services/files/text_cleanup.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';
import 'cloud_test.dart'
    show FixtureHttpClient, MemoryCredentials, SocketFixture, send, voice;

/// No key saved for any provider.
class NoKeys extends CredentialStore {
  @override
  Future<String> readNamed(String name) async => '';
  @override
  Future<void> writeNamed(String name, String key) async {}
}

CloudLive gemini(SocketFixture fixture, {List<String>? errors}) => CloudLive(
  credentials: MemoryCredentials(),
  provider: SpeechProvider.gemini,
  directTranslation: false,
  source: 'system',
  language: 'en',
  targetLanguage: null,
  connect: fixture.connect,
  onText: (_) {},
  onError: errors?.add ?? (_) {},
);

Matcher failsWith(String issue) => throwsA(
  isA<StateError>().having((error) => error.message, 'message', issue),
);

void main() {
  test('a close names what the user can do something about', () {
    String? issue(String reason, {bool setup = true, int code = 1008}) =>
        CloudLive.closeIssue(code, reason, 'gemini-x', setup: setup);
    // As Google words them.
    expect(
      issue(
        'models/gemini-x is not found for API version v1beta, or is not '
        'supported for bidiGenerateContent. Call ListModels to see the list '
        'of available models and their supported methods.',
      ),
      'cloudModelUnavailable: gemini-x',
    );
    expect(
      issue('API key not valid. Please pass a valid API key.', code: 1007),
      'cloudHttp401',
    );
    expect(
      issue('You exceeded your current quota, please check your plan.'),
      'cloudHttp429',
    );
    expect(issue('The caller does not have permission'), 'cloudHttp403');
    // Closed while setting up for no reason given: no connection.
    expect(issue(''), 'cloudConnectionFailed');
    // Later, such a close is left to the usual handling.
    expect(issue('', setup: false), isNull);
    expect(
      issue('Session closed due to client inactivity.', setup: false),
      isNull,
    );
  });

  for (final (reason, issue) in [
    (
      'models/gemini-transcribe-live-1 is not found for API version v1beta, '
          'or is not supported for bidiGenerateContent.',
      'cloudModelUnavailable: gemini-transcribe-live-1',
    ),
    ('API key not valid. Please pass a valid API key.', 'cloudHttp401'),
    ('', 'cloudConnectionFailed'),
  ]) {
    test('a live connection refused at setup says $issue', () async {
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) socket.close(1008, reason);
      });
      final errors = <String>[];
      await expectLater(
        gemini(fixture, errors: errors).start(),
        failsWith(issue),
      );
      expect(errors, [issue]);
    });
  }

  test('quota that runs out during a session is named as such', () async {
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
      if (event['realtimeInput']?['audio'] != null) {
        socket.close(1011, 'Resource has been exhausted (e.g. check quota).');
      }
    });
    final errors = <String>[];
    final live = gemini(fixture, errors: errors);
    await live.start();
    live.add(voice(1600), 0, 100);
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (errors.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(errors, ['cloudHttp429']);
    live.cancel();
  });

  test('OpenAI names a model it does not have and a key it refuses', () async {
    for (final (code, issue) in [
      ('model_not_found', 'cloudModelUnavailable: gpt-live-transcribe'),
      ('invalid_api_key', 'cloudHttp401'),
    ]) {
      final fixture = await SocketFixture.start((socket, event) {
        send(socket, {
          'type': 'error',
          'error': {'code': code, 'message': 'dummy-test-key'},
        });
      });
      final live = CloudLive(
        credentials: MemoryCredentials(),
        provider: SpeechProvider.openAI,
        directTranslation: false,
        source: 'system',
        language: 'en',
        targetLanguage: null,
        connect: fixture.connect,
        onText: (_) {},
        onError: (_) {},
      );
      await expectLater(live.start(), failsWith(issue));
    }
  });

  test('a file model the provider does not have is named', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await request.drain<void>();
      if (request.uri.path == '/upload/v1beta/files') {
        request.response.headers.set(
          'x-goog-upload-url',
          'https://generativelanguage.googleapis.com/upload/session',
        );
      } else if (request.uri.path == '/v1beta/interactions') {
        request.response.statusCode = 404;
      }
      request.response.write(
        jsonEncode({
          'file': {'name': 'files/own', 'state': 'ACTIVE', 'uri': 'own'},
        }),
      );
      await request.response.close();
    });
    final engine = CloudFileEngine(
      CloudApi(
        MemoryCredentials(),
        clientFactory: () => FixtureHttpClient(server, []),
      ),
      CloudProvider.gemini,
      model: 'gemini-3.5-transcribe',
    );
    await engine.start('', '', Directory('unused'));
    await expectLater(
      engine.transcribe(pcmToWave(voice(1600)), 'en'),
      failsWith('cloudModelUnavailable: gemini-3.5-transcribe'),
    );
    await engine.stop();
  });

  test('without a key or a network, sessions and files say so', () async {
    Future<String?> session(
      CredentialStore credentials, {
      bool files = false,
    }) async {
      final controller = RealtimeController(
        audio: FakeAudio(),
        engine: FakeEngine(),
        store: MemoryStore(),
        catalog: FakeModelCatalog(),
        translator: FakeTranslator(),
        credentials: credentials,
        // As when there is no network.
        cloudSocketConnector: (uri, headers) async =>
            throw const SocketException('Failed host lookup'),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      controller
        ..speechProvider = SpeechProvider.gemini
        ..cloudDirectTranslation = false
        ..generateSummary = false;
      if (files) {
        await controller.startFiles(
          paths: ['missing.wav'],
          language: 'en',
          summaryLanguage: 'en',
          options: const CleanupOptions(),
        );
      } else {
        await controller.start(microphone: true, system: false, language: 'en');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      return controller.error;
    }

    final noKey = await session(NoKeys());
    expect(localizedIssue(noKey!, false), '请先在模型或翻译设置中保存该提供商的 API Key。');
    expect(
      localizedIssue((await session(NoKeys(), files: true))!, true),
      'Save this provider’s API key in model or translation settings first.',
    );
    expect(
      localizedIssue((await session(MemoryCredentials()))!, false),
      '无法连接云端服务，请检查网络和 API Key。',
    );
  });

  test('the unavailable model is named in both languages', () {
    const issue = 'Bad state: cloudModelUnavailable: gemini-4-live-translate';
    expect(
      localizedIssue(issue, false),
      startsWith('云端模型 gemini-4-live-translate 不可用'),
    );
    expect(
      localizedIssue(issue, true),
      startsWith('The cloud model gemini-4-live-translate is not available'),
    );
  });
}
