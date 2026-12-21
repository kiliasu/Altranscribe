import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/data/services/cloud/cloud_api.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/features/settings/translation_settings_dialog.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart' hide completion;
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';
import 'online_llm_test.dart' show NamedCredentials, completion;

/// Keep both requests in memory. Even forced transport closure can deliver
/// its error after the next operation has begun.
class _Client extends Fake implements HttpClient {
  _Client(this.begin);
  final Future<String> Function(Uri) begin;
  final requests = <(Uri, _Request)>[];
  bool closed = false;
  @override
  set connectionTimeout(Duration? value) {}
  @override
  set idleTimeout(Duration value) {}
  @override
  void close({bool force = false}) => closed = true;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final result = await begin(url);
    if (closed) throw const SocketException('Closed while connecting');
    final request = _Request(result);
    requests.add((url, request));
    return request;
  }
}

class _Headers extends Fake implements HttpHeaders {
  String? authorization;
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    if (name.toLowerCase() == 'authorization') authorization = value.toString();
  }

  @override
  set contentType(ContentType? value) {}
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.result);
  final String result;
  final body = <int>[];
  @override
  final _Headers headers = _Headers();
  @override
  set followRedirects(bool value) {}
  @override
  void add(List<int> data) => body.addAll(data);
  @override
  Future<HttpClientResponse> close() async => _Response(result);
}

class _Response extends StreamView<List<int>> implements HttpClientResponse {
  _Response(String body) : super(Stream.value(utf8.encode(body)));
  @override
  int get statusCode => 200;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Exercise the dialog's own translator, including its real credential lookup
/// and request body, without contacting a provider.
Future<void> checkCompatibleConnection(
  WidgetTester tester, {
  required String endpoint,
  required String key,
  required String model,
}) async {
  final clients = <_Client>[];
  final check = find.byKey(const Key('llm-check-connection'));
  await tester.ensureVisible(check);
  await HttpOverrides.runZoned(
    () async {
      await tester.tap(check);
      await tester.pumpAndSettle();
    },
    createHttpClient: (_) {
      final client = _Client((_) async => completion('测试'));
      clients.add(client);
      return client;
    },
  );
  final client = clients.single;
  expect(client.closed, isTrue);
  final (uri, request) = client.requests.single;
  expect(uri.toString(), '$endpoint/chat/completions');
  expect(request.headers.authorization, 'Bearer $key');
  final body = jsonDecode(utf8.decode(request.body)) as Map;
  expect(body['model'], model);
  expect(body['messages'].last['content'], 'Hello.');
  expect(find.text('Test passed'), findsOneWidget);
}

void main() {
  for (final english in [false, true]) {
    testWidgets(
      'model list, connection and save use the latest localized result (English: $english)',
      (tester) async {
        useWindow(tester, const Size(950, 1000));
        String t(String key) => strings[key]![english ? 1 : 0];
        final error = t('llmHttpError').replaceFirst('{status}', '502');
        final delays = LocalLlmService.retryDelays;
        LocalLlmService.retryDelays = const [];
        addTearDown(() => LocalLlmService.retryDelays = delays);
        final credentials = NamedCredentials();
        final live =
            testController(
                translator: LocalLlmService(cloudApi: CloudApi(credentials)),
                credentials: credentials,
                catalog: FakeModelCatalog(),
              )
              ..initialized = true
              ..llmProvider = LlmProvider.openAICompatible
              ..translationAddress = 'http://127.0.0.1:1234/v1'
              ..translationModel = 'first';
        addTearDown(live.dispose);
        var unavailable = true;
        Future<String> reply(Uri uri) async {
          if (unavailable) throw LlmHttpException(502, 'gateway diagnostic');
          return switch (uri.path) {
            '/v1/models' => '{"data":[{"id":"first"}]}',
            '/v1/chat/completions' => completion('你好'),
            '/api/tags' => '{"models":[{"name":"second"}]}',
            _ => throw StateError('Unexpected request'),
          };
        }

        Future<void> tap(Finder control) async {
          await tester.ensureVisible(control);
          await tester.pumpAndSettle();
          await tester.tap(control);
          await tester.pumpAndSettle();
        }

        void failed() {
          expect(find.text(error), findsOneWidget);
          expect(find.text(t('llmConnected')), findsNothing);
          expect(find.text(t('llmConnectionVerified')), findsNothing);
          expect(find.textContaining('gateway diagnostic'), findsNothing);
        }

        await HttpOverrides.runZoned(() async {
          await showTestDialog(
            tester,
            TranslationSettingsDialog(controller: live, english: english),
          );
          failed();
          final load = find.byKey(const Key('llm-load-models'));
          final name = LocalLlmService.compatibleCredentialName(
            live.translationAddress,
          );
          await tester.enterText(find.byKey(Key('api-key-$name')), 'draft');
          await tap(load);
          failed();
          unavailable = false;
          await tap(load);
          expect(find.text(error), findsNothing);
          expect(find.text(t('llmConnected')), findsOneWidget);
          final check = find.byKey(const Key('llm-check-connection'));
          await tap(check);
          expect(find.text(t('llmConnectionVerified')), findsOneWidget);
          unavailable = true;
          await tap(check);
          failed();
          unavailable = false;
          await tap(check);
          expect(find.text(error), findsNothing);
          expect(find.text(t('llmConnectionVerified')), findsOneWidget);

          expect(credentials.values[name], isNull);
          // Only a changed, listed service rechecks the model on Save.
          await tap(find.byKey(const Key('provider-ollama')));
          await tap(find.byKey(const Key('llm-model-second')));
          unavailable = true;
          await tap(find.text(t('save')).last);
          failed();
          expect(live.translationModel, 'first');
          expect(live.llmProvider, LlmProvider.openAICompatible);
          unavailable = false;
          await tap(find.text(t('save')).last);
          expect(find.byType(TranslationSettingsDialog), findsNothing);
          expect(live.translationModel, 'second');
          expect(live.llmProvider, LlmProvider.ollama);
        }, createHttpClient: (_) => _Client(reply));
      },
    );
  }

  testWidgets(
    'a cancelled connection check cannot stop the next live session',
    (tester) async {
      useWindow(tester, const Size(950, 1000));
      final credentials = NamedCredentials()..values['openAI'] = 'test-only';
      final probe = Completer<String>();
      final startup = Completer<String>();
      var probing = false;
      var starting = false;
      var listing = false;
      late _Client probeClient;
      const models = '{"data":[{"id":"gpt-test"}]}';
      Future<String> reply(Uri url) async {
        if (url.path.endsWith('/chat/completions')) {
          probing = true;
          return probe.future;
        }
        if (url.path == '/v1/models' && starting) {
          listing = true;
          return startup.future;
        }
        return models;
      }

      await HttpOverrides.runZoned(
        () async {
          final service = LocalLlmService(cloudApi: CloudApi(credentials));
          final live =
              testController(
                  translator: service,
                  credentials: credentials,
                  catalog: FakeModelCatalog(),
                )
                ..initialized = true
                ..llmProvider = LlmProvider.openAI
                ..translationModel = 'gpt-test'
                ..generateSummary = false;
          addTearDown(live.dispose);
          await showTestDialog(
            tester,
            TranslationSettingsDialog(controller: live, english: true),
          );
          await tester.tap(find.byKey(const Key('provider-openAICompatible')));
          await tester.pumpAndSettle();
          await tester.enterText(
            find.byKey(const Key('llm-model-input')),
            'test-model',
          );
          final check = find.byKey(const Key('llm-check-connection'));
          await tester.ensureVisible(check);
          await tester.tap(check);
          await tester.pump();
          expect(probing, isTrue);
          await tester.tap(find.text('Cancel').last);
          await tester.pumpAndSettle();
          expect(find.byType(TranslationSettingsDialog), findsNothing);
          expect(probeClient.closed, isTrue);

          starting = true;
          final session = live.start(
            microphone: true,
            system: false,
            language: 'en',
            targetLanguage: 'zh',
          );
          await tester.pump();
          expect(live.phase, SessionPhase.loading);
          expect(listing, isTrue);
          probe.complete(completion('late reply'));
          await tester.pump();
          startup.complete(models);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await session;
          expect(live.error, isNull);
          expect(live.phase, SessionPhase.listening);
          await live.stop();
        },
        createHttpClient: (_) {
          final client = _Client(reply);
          if (!starting) probeClient = client;
          return client;
        },
      );
    },
  );
}
