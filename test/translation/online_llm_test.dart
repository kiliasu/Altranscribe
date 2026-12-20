import 'dart:convert';
import 'dart:io';

import 'package:altranscribe/app/l10n/localized_issue.dart';
import 'package:altranscribe/data/services/cloud/cloud_api.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/cloud/credential_store.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/data/services/translation/translation_context.dart';
import 'package:altranscribe/data/services/files/text_cleanup.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../cloud/cloud_test.dart' show FixtureHttpClient, MemoryCredentials;
import '../support/fakes.dart';

class NamedCredentials extends CredentialStore {
  final values = <String, String>{};
  @override
  Future<String> readNamed(String name) async => values[name] ?? '';
  @override
  Future<void> writeNamed(String name, String key) async => values[name] = key;
}

String completion(String content, {String finish = 'stop'}) => jsonEncode({
  'choices': [
    {
      'message': {'content': content},
      'finish_reason': finish,
    },
  ],
});

void main() {
  test(
    'model listing never passes gateway pages or application errors to the UI',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var status = 502;
      var body = '<html>\n' * 18;
      var malformed = false;
      server.listen((request) async {
        request.response.statusCode = status;
        request.response.add([...utf8.encode(body), if (malformed) 0xff]);
        await request.response.close();
      });
      final llm = LocalLlmService();
      addTearDown(llm.stop);
      Future<String> failure() async {
        try {
          await llm.models('http://127.0.0.1:${server.port}');
        } catch (e) {
          return e.toString();
        }
        fail('Expected the listing to fail');
      }

      final code = await failure();
      expect(code, 'llmHttpError: 502');
      expect(
        localizedIssue('HttpException: LLM 502: $body', false),
        localizedIssue(code, false),
      );
      // A gateway may return a page in a different encoding. Its status
      // still determines retries and the message shown to the user.
      malformed = true;
      expect(await failure(), code);
      status = 401;
      expect(await failure(), 'cloudHttp401');
      status = 200;
      expect(await failure(), 'FormatException: llmInvalidResponse');
      malformed = false;
      body = jsonEncode({'error': 'server diagnostic'});
      expect(await failure(), 'FormatException: llmServiceError');
    },
  );
  test(
    'a truncated error page cannot replace the status with a request URL',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      const status = 502;
      var recovered = false;
      server.listen((request) async {
        await request.drain<void>();
        if (recovered) {
          request.response.write('{"data":[{"id":"gpt-test"}]}');
          await request.response.close();
          return;
        }
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.write(
          'HTTP/1.1 $status Error\r\nContent-Length: 1024\r\n'
          'Connection: close\r\n\r\nshort',
        );
        await socket.close();
      });
      final session = CloudApi(
        MemoryCredentials(),
        clientFactory: () => FixtureHttpClient(server, []),
      );
      await session.prepare(CloudProvider.openAI);
      final service = LocalLlmService(cloudApi: session);
      addTearDown(service.stop);
      await expectLater(
        service.models('http://127.0.0.1:${server.port}'),
        throwsA(
          isA<LlmHttpException>()
              .having((e) => e.toString(), 'issue', 'llmHttpError: $status')
              .having((e) => e.message, 'diagnostic', isNot(contains('short'))),
        ),
      );
      await expectLater(
        service.models('', provider: LlmProvider.openAI),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'issue',
            'cloudHttp$status',
          ),
        ),
      );
      // A failed listing and its retry must leave an active session usable.
      recovered = true;
      expect(await service.models('', provider: LlmProvider.openAI), ['gpt-test']);
      final response = await session.send('GET', '/v1/models');
      expect(response.statusCode, 200);
      await response.drain<void>();
      final issue = localizedIssue('Bad state: cloudHttp502', false);
      expect(issue, contains('HTTP 502'));
      expect(issue, contains('云端'));
      expect(localizedIssue('cloudHttp401', true), isNot(contains('401')));
    },
  );

  test(
    'address policy keeps keys off plain HTTP and Ollama on this machine',
    () {
      Uri address(String value, LlmProvider provider) =>
          LocalLlmService.serviceAddress(value, provider);
      expect(
        address(
          'https://openrouter.ai/api/v1/',
          LlmProvider.openAICompatible,
        ).toString(),
        'https://openrouter.ai/api/v1',
      );
      expect(
        () => address('http://example.com/v1', LlmProvider.openAICompatible),
        throwsFormatException,
      );
      expect(
        () => address(
          'https://user:pw@openrouter.ai/v1',
          LlmProvider.openAICompatible,
        ),
        throwsFormatException,
      );
      expect(
        () => address('https://api.example.com/v1', LlmProvider.ollama),
        throwsFormatException,
      );
      expect(
        () => address('http://127.0.0.1:11434/custom', LlmProvider.ollama),
        throwsFormatException,
      );
      expect(LocalLlmService.isOnline(Uri.parse('https://a.example')), isTrue);
      expect(LocalLlmService.isOnline(Uri.parse('http://127.0.0.1')), isFalse);
    },
  );

  test(
    'compatible services get the saved key and keep the address prefix',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final paths = <String>[];
      final auth = <String?>[];
      final chats = <Map>[];
      server.listen((request) async {
        paths.add(request.uri.path);
        auth.add(request.headers.value('authorization'));
        if (request.uri.path.endsWith('/chat/completions')) {
          chats.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map);
        }
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          request.uri.path.endsWith('/models')
              ? '{"data":[{"id":"m1"}]}'
              : completion(' 你好 '),
        );
        await request.response.close();
      });
      final address = 'http://127.0.0.1:${server.port}/api/v1';
      final credentials = NamedCredentials()
        ..values[LocalLlmService.compatibleCredentialName(address)] =
            'compat-test-key'
        ..values[compatibleKeyName] = 'legacy-key';

      final keyed = LocalLlmService(cloudApi: CloudApi(credentials));
      expect(
        await keyed.models(address, provider: LlmProvider.openAICompatible),
        ['m1'],
      );
      await keyed.prepare(
        address,
        'm1',
        provider: LlmProvider.openAICompatible,
      );
      expect(
        await keyed.translate(
          'Hello',
          'en',
          'zh',
          context: const [TranslationContext('Earlier', '之前')],
        ),
        '你好',
      );
      final data = jsonDecode(chats.single['messages'][1]['content'] as String);
      expect(data['current_text'], 'Hello');
      expect(data['context'].single['original'], 'Earlier');
      expect(keyed.backend, 'OpenAI compatible');
      keyed.stop();
      expect(paths, ['/api/v1/models', '/api/v1/chat/completions']);
      expect(auth.toSet(), {'Bearer compat-test-key'});

      paths.clear();
      auth.clear();
      final anonymous = LocalLlmService(cloudApi: CloudApi(credentials));
      await anonymous.prepare(
        '$address/other',
        'm1',
        provider: LlmProvider.openAICompatible,
      );
      await anonymous.translate('Hello', 'en', 'zh');
      anonymous.stop();
      expect(auth.toSet(), {null});
      expect(
        LocalLlmService.compatibleCredentialName('$address/'),
        LocalLlmService.compatibleCredentialName(address),
      );
      expect(
        LocalLlmService.compatibleCredentialName('https://other.example/v1'),
        LocalLlmService.compatibleCredentialName('https://other.example'),
      );
      await expectLater(
        anonymous.models(
          'https://other.example/v1',
          provider: LlmProvider.openAICompatible,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'cloudKeyMissing',
          ),
        ),
      );
    },
  );

  test(
    'the shared host translators carry the saved compatible-service key',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final auth = <String?>[];
      server.listen((request) async {
        auth.add(request.headers.value('authorization'));
        request.response.headers.contentType = ContentType.json;
        request.response.write(completion('你好'));
        await request.response.close();
      });
      final address = 'http://127.0.0.1:${server.port}/v1';
      final credentials = NamedCredentials()
        ..values[LocalLlmService.compatibleCredentialName(address)] =
            'compat-test-key';
      final audio = FakeAudio();
      final live = testController(
        audio: audio,
        recordSummarizer: FakeTranslator(),
        catalog: FakeModelCatalog(),
        credentials: credentials,
      )..initialized = true;
      addTearDown(live.dispose);
      await live.sharedHost.translator.prepare(
        address,
        'm1',
        provider: LlmProvider.openAICompatible,
      );
      expect(
        await live.sharedHost.translator.translate('Hello', 'en', 'zh'),
        '你好',
      );
      live.sharedHost.translator.stop();
      // The warm-up at prepare carries the same key.
      expect(auth, isNotEmpty);
      expect(auth.toSet(), {'Bearer compat-test-key'});
    },
  );

  test(
    'simultaneous refusals step down once and reuse the supported setting',
    () async {
      LocalLlmService.forgetReasoningSettings();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final efforts = <Object?>[];
      final budgets = <Object?>[];
      var reasoning = '';
      server.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        efforts.add(body['reasoning_effort']);
        budgets.add(body['max_tokens']);
        final refused = body['reasoning_effort'] == 'none';
        request.response.statusCode = refused ? 400 : 200;
        request.response.write(
          jsonEncode(
            refused
                ? {
                    'error': {
                      'message':
                          "Unsupported value: 'reasoning_effort' does not "
                          "support 'none' with this model.",
                    },
                  }
                : {
                    'choices': [
                      {
                        'message': {
                          'content': '你好',
                          'reasoning_content': reasoning,
                        },
                        'finish_reason': 'stop',
                      },
                    ],
                  },
          ),
        );
        await request.response.close();
      });
      final service = LocalLlmService();
      addTearDown(service.stop);
      await service.prepare(
        'http://127.0.0.1:${server.port}/v1',
        'hybrid',
        provider: LlmProvider.openAICompatible,
      );
      final answers = await Future.wait([
        for (var i = 0; i < RealtimeController.translationSlots; i++)
          service.translate('Hello', 'en', 'zh'),
      ]);
      expect(answers, everyElement('你好'));
      expect(
        efforts.where((effort) => effort == 'none'),
        hasLength(RealtimeController.translationSlots),
      );
      expect(
        efforts.where((effort) => effort != 'none'),
        List.filled(RealtimeController.translationSlots, 'minimal'),
      );

      // Later requests reuse the fallback. A reasoning reply needs more room.
      efforts.clear();
      budgets.clear();
      reasoning = 'The user wants Chinese.';
      await service.translate('Hello', 'en', 'zh');
      await service.translate('Hello', 'en', 'zh');
      expect(efforts, ['minimal', 'minimal']);
      expect(budgets.last, greaterThan(budgets.first as int));
    },
  );

  test('manual models work without listing access', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var listingStatus = 401;
    final paths = <String>[];
    server.listen((request) async {
      paths.add(request.uri.path);
      await request.drain<void>();
      final listing = request.uri.path.endsWith('/models');
      request.response.statusCode = listing ? listingStatus : 200;
      request.response.write(
        listing ? '{"error":"No listing access"}' : completion('你好'),
      );
      await request.response.close();
    });
    final service = LocalLlmService();
    addTearDown(service.stop);
    final address = 'http://127.0.0.1:${server.port}/v1';
    await expectLater(
      service.models(address, provider: LlmProvider.openAICompatible),
      throwsA(
        isA<LlmHttpException>().having((e) => e.statusCode, 'status', 401),
      ),
    );
    listingStatus = 404;
    expect(
      await service.models(address, provider: LlmProvider.openAICompatible),
      isEmpty,
    );
    paths.clear();
    await service.prepare(
      address,
      'manual-model',
      provider: LlmProvider.openAICompatible,
    );
    expect(await service.translate('Hello', 'en', 'zh'), '你好');
    expect(paths, ['/v1/chat/completions']);
  });

  test('local compatible servers are asked not to think', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final switches = <Object?>[];
    var rejectSwitch = false;
    var reply = '<think>The user wants Chinese.</think>\n你好';
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      switches.add(body['chat_template_kwargs']);
      final rejected = rejectSwitch && body['chat_template_kwargs'] != null;
      request.response.statusCode = rejected ? 400 : 200;
      request.response.write(
        rejected
            ? '{"error":"Unrecognized request argument: chat_template_kwargs"}'
            : completion(reply),
      );
      await request.response.close();
    });
    final service = LocalLlmService();
    addTearDown(service.stop);
    final address = 'http://127.0.0.1:${server.port}/v1';
    await service.prepare(
      address,
      'hybrid',
      provider: LlmProvider.openAICompatible,
    );
    // Reasoning returned in the content never reaches the transcript.
    expect(await service.translate('Hello', 'en', 'zh'), '你好');
    expect(switches, [
      {'enable_thinking': false},
    ]);

    rejectSwitch = true;
    reply = '你好';
    switches.clear();
    expect(await service.translate('Hello', 'en', 'zh'), '你好');
    expect(await service.translate('Hello', 'en', 'zh'), '你好');
    // One rejection turns the switch off for this server.
    expect(switches, [
      {'enable_thinking': false},
      null,
      null,
    ]);

    // Reasoning without an answer counts as no answer: a short fragment keeps
    // its text, a sentence reports the failure.
    reply = '<think>Still weighing the options';
    expect(await service.translate('Hello', 'en', 'zh'), 'Hello');
    await expectLater(
      service.translate(
        'Hello there, this sentence is long enough to need a translation.',
        'en',
        'zh',
      ),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          'translationEmpty',
        ),
      ),
    );
  });

  test('cleanup retries only unsupported formats, once, and still validates edits', () async {
    const unsupported = 'This response_format type is unavailable now';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final formats = <String>[];
    var rejection = 422;
    var message = unsupported;
    var rejectObject = false;
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      final format = body['response_format']['type'] as String;
      formats.add(format);
      final rejected = format == 'json_schema' || rejectObject;
      request.response.statusCode = rejected ? rejection : 200;
      const proposed =
          '{"edits":['
          '{"category":"correction","from":"Pythno","to":"Python","confidence":"high"},'
          '{"category":"correction","from":"10","to":"20","confidence":"high"}]}';
      request.response.write(
        rejected
            ? jsonEncode({
                'error': {'message': message},
              })
            : completion(proposed),
      );
      await request.response.close();
    });
    final service = LocalLlmService();
    addTearDown(service.stop);
    Future<void> prepare() => service.prepare(
      'http://127.0.0.1:${server.port}/v1',
      'm1',
      provider: LlmProvider.openAICompatible,
    );
    Future<CleanupResult> cleanup() => service.cleanUp([
      'Pythno has 10 items.',
    ], const CleanupOptions(corrections: true, spellings: ['Python', '20']));
    await prepare();
    expect((await cleanup()).texts, ['Python has 10 items.']);
    expect((await cleanup()).texts, ['Python has 10 items.']);
    expect(formats, ['json_schema', 'json_object', 'json_object']);
    for (final failure in [
      (400, unsupported, true),
      (401, unsupported, false),
      (400, 'Unknown model', false),
    ]) {
      (rejection, message, rejectObject) = failure;
      await prepare();
      formats.clear();
      // A complete refusal can carry details for format negotiation.
      // Neither the UI nor diagnostics should receive that response body.
      await expectLater(
        cleanup(),
        throwsA(
          isA<LlmHttpException>()
              .having((e) => e.statusCode, 'status', rejection)
              .having((e) => e.message, 'message', isNot(contains(message)))
              .having((e) => e.toString(), 'diagnostic', isNot(contains(message))),
        ),
      );
      expect(
        formats,
        rejectObject ? ['json_schema', 'json_object'] : ['json_schema'],
      );
    }
  });

  test(
    'DeepSeek uses the output budget for translation and summary, not thinking',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final urls = <Uri>[];
      final bodies = <Map>[];
      var truncated = false;
      server.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        bodies.add(body);
        final thinking =
            urls.last.host == 'api.deepseek.com' &&
            (body['thinking'] as Map?)?['type'] != 'disabled';
        final summary = body['messages'][0]['content'].startsWith(
          'Create a factual title',
        );
        final content = thinking
            ? ''
            : summary
            ? '{"title":"Amplifiers","summary":"Input impedance matters."}'
            : '输入阻抗很重要。';
        request.response.write(
          completion(
            content,
            finish: thinking || truncated ? 'length' : 'stop',
          ),
        );
        await request.response.close();
      });
      final credentials = NamedCredentials();
      for (final host in ['api.deepseek.com', 'compatible.example']) {
        credentials.values[LocalLlmService.compatibleCredentialName(
              'https://$host/v1',
            )] =
            'test-key';
      }
      await HttpOverrides.runZoned(() async {
        final service = LocalLlmService(cloudApi: CloudApi(credentials));
        addTearDown(service.stop);
        await service.prepare(
          'https://api.deepseek.com/v1',
          'deepseek-flash',
          provider: LlmProvider.openAICompatible,
        );
        expect(
          await service.translate('The input impedance matters.', 'en', 'zh'),
          '输入阻抗很重要。',
        );
        expect(
          (await service.summarize([
            'The input impedance matters.',
          ], 'en')).title,
          'Amplifiers',
        );
        truncated = true;
        await expectLater(
          service.translate('Long answer', 'en', 'zh'),
          throwsFormatException,
        );
        truncated = false;
        await service.prepare(
          'https://compatible.example/v1',
          'other-model',
          provider: LlmProvider.openAICompatible,
        );
        await service.translate('Hello', 'en', 'zh');
        expect(bodies.last.containsKey('thinking'), isFalse);
      }, createHttpClient: (_) => FixtureHttpClient(server, urls));
    },
  );
}
