import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
