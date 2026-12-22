import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:altranscribe/data/services/cloud/cloud_api.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/files/text_cleanup.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';
import '../transcription/transcribe_test.dart' show TwoFiles;
import 'cloud_test.dart' show FixtureHttpClient, MemoryCredentials;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final outcome in ['success', 'failure', 'cancel']) {
    test('a failed Gemini DELETE remains visible after $outcome', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final received = <String>[];
      Object? requestedModel;
      final inference = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/v1beta/interactions') {
          final body = jsonDecode(await utf8.decodeStream(req)) as Map;
          requestedModel = body['model'];
        } else {
          await req.drain<void>();
        }
        received.add('${req.method} $path');
        if (path == '/upload/v1beta/files') {
          req.response.headers.set(
            'x-goog-upload-url',
            'https://generativelanguage.googleapis.com/upload/session',
          );
          req.response.write('{}');
        } else if (path == '/upload/session') {
          req.response.write(
            '{"file":{"name":"files/simulated","state":"ACTIVE","uri":"https://generativelanguage.googleapis.com/v1beta/files/simulated"}}',
          );
        } else if (path == '/v1beta/interactions') {
          inference.complete();
          if (outcome == 'cancel') await release.future;
          if (outcome == 'success') {
            req.response.write(
              '{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"Mock English."}]}]}',
            );
          } else {
            req.response.statusCode = 503;
            req.response.write('{}');
          }
        } else {
          req.response.statusCode = 503;
          req.response.write('{}');
        }
        await req.response.close();
      });
      final live =
          RealtimeController(
              audio: FakeAudio(),
              engine: FakeEngine(),
              translator: FakeTranslator(),
              store: MemoryStore(),
              fileDecoder: TwoFiles(),
              credentials: MemoryCredentials(),
            )
            ..initialized = true
            ..speechProvider = SpeechProvider.gemini
            ..generateSummary = false;
      addTearDown(live.dispose);
      await HttpOverrides.runZoned(() async {
        final run = live.startFiles(
          paths: ['sample.wav'],
          language: 'en',
          summaryLanguage: 'en',
          options: const CleanupOptions(),
        );
        await inference.future.timeout(const Duration(seconds: 4));
        if (outcome == 'cancel') {
          final stopped = live.stopAndSave();
          release.complete();
          await stopped.timeout(const Duration(seconds: 5));
        }
        await run;
      }, createHttpClient: (_) => FixtureHttpClient(server, []));
      expect(received.last, 'DELETE /v1beta/files/simulated');
      expect(live.fileResult!.cloudCleanupWarning, 'cloudFileCleanupFailed');
      expect(live.fileResult!.failedFiles, outcome == 'failure' ? 1 : 0);
      expect(live.fileResult!.cancelled, outcome == 'cancel');
      expect(live.fileResult!.successful, isFalse);
      if (outcome == 'success') {
        expect(requestedModel, 'gemini-transcribe-1');
        expect(live.records.single.lines.single.text, 'Mock English.');
      }
      expect(live.records.single.status, switch (outcome) {
        'success' => 'completed',
        'failure' => 'error',
        _ => 'interrupted',
      });
    });
  }

  test('successful model discovery followed by 503s preserves the transcript and reports each text failure', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final old = LocalLlmService.retryDelays;
    LocalLlmService.retryDelays = List.filled(
      4,
      const Duration(milliseconds: 10),
    );
    addTearDown(() => LocalLlmService.retryDelays = old);
    final urls = <Uri>[];
    server.listen((req) async {
      await req.drain<void>();
      if (req.uri.path == '/v1/models') {
        req.response.write('{"data":[{"id":"gpt-test"}]}');
      } else {
        req.response.statusCode = 503;
        req.response.write('{"error":{"message":"busy"}}');
      }
      await req.response.close();
    });
    final service = LocalLlmService(
      cloudApi: CloudApi(
        MemoryCredentials(),
        clientFactory: () => FixtureHttpClient(server, urls),
      ),
    );
    final live =
        RealtimeController(
            audio: FakeAudio(),
            engine: FakeEngine(),
            translator: service,
            store: MemoryStore(),
            fileDecoder: TwoFiles(),
            credentials: MemoryCredentials(),
          )
          ..initialized = true
          ..translationModel = 'gpt-test'
          ..llmProvider = LlmProvider.openAI
          ..generateSummary = true;
    addTearDown(live.dispose);
    await live.startFiles(
      paths: ['meeting.wav'],
      language: 'en',
      targetLanguage: 'zh',
      summaryLanguage: 'en',
      options: const CleanupOptions(),
    );
    final saved = live.records.single;
    expect(urls.first.path, '/v1/models');
    expect(saved.status, 'completed');
    expect(saved.lines.single.text, isNotEmpty);
    expect(saved.lines.single.translationStatus, 'failed');
    expect(saved.summaryStatus, 'failed');
    expect(saved.cleanupStatus, 'none');
    expect(saved.translationTermsError, isNotNull);
    expect(live.fileResult!.failedTranslations, 1);
    expect(live.fileResult!.termsFailed, isTrue);
    expect(live.fileResult!.summaryFailed, isTrue);
    expect(live.fileResult!.successful, isFalse);
  });
}
