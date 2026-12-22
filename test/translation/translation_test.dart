import 'package:altranscribe/data/models/transcript_record.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:altranscribe/data/services/translation/translation_context.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/data/services/transcription/whisper_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';
import '../transcription/realtime_test.dart' show until;

/// A record store whose writes wait for [gate].
class GatedStore extends MemoryStore {
  Completer<void>? gate;
  @override
  Future<void> save(TranscriptRecord record) async {
    await gate?.future;
    await super.save(record);
  }
}

void main() {
  test(
    'overload queues no duplicate work and recovers skipped rows on stop',
    () async {
      final controller = fakeController();
      addTearDown(controller.dispose);
      final translator = controller.translator as FakeTranslator;
      translator.response = Completer<String>();
      await controller.start(
        microphone: false,
        system: true,
        language: 'en',
        targetLanguage: 'zh',
      );
      // Lines in every slot, eight windows waiting, and one too many.
      const windows = RealtimeController.translationSlots + 8 + 1;
      for (int i = 0; i < windows; i++) {
        (controller.audio as FakeAudio).events.add(chunk('system', i * 2000));
        await until(() => controller.record!.lines.length > i);
      }
      expect(controller.phase, SessionPhase.listening);
      // While blocked, the remaining requests must queue, not start.
      expect(translator.calls, hasLength(3));
      expect(
        controller.record!.lines.last.translationError,
        'translationTooSlow',
      );
      expect(controller.pendingTranslations, windows - 1);
      translator.response!.complete('译文');
      await controller.stop();
      expect(controller.record!.lines.length, windows);
      expect(
        controller.record!.lines
            .where((line) => line.translationStatus == 'done')
            .length,
        windows,
      );
      expect(translator.calls, hasLength(windows));
      expect(controller.record!.lines.last.translationError, isNull);
    },
  );

  test('GPU detection requires a model GPU backend, not a loaded DLL', () {
    expect(
      WhisperService.gpuBackendFromLog(
        'load_backend: loaded CUDA backend from ggml-cuda.dll',
      ),
      isNull,
    );
    expect(
      WhisperService.gpuBackendFromLog(
        'whisper_backend_init_gpu: using CUDA0 backend\nload_backend: loaded CPU backend',
      ),
      'CUDA0',
    );
    expect(
      WhisperService.gpuBackendFromLog(
        'whisper_backend_init_gpu: using Vulkan0 backend',
      ),
      'Vulkan0',
    );
  });

  test('ASR and translation run through a slow save and stop persists both languages', () async {
    final store = GatedStore();
    final translator = FakeTranslator();
    final controller = testController(
      store: store,
      translator: translator,
      recordSummarizer: FakeTranslator(),
      catalog: FakeModelCatalog(),
    )..initialized = true;
    addTearDown(controller.dispose);
    expect(controller.llmCheck, isNull);
    translator.response = Completer<String>();
    controller.translationRules = 'Use a formal tone.';
    await controller.start(
      microphone: true,
      system: true,
      language: 'en',
      targetLanguage: 'zh',
    );
    store.gate = Completer<void>();
    (controller.audio as FakeAudio).events.addAll([
      chunk('system', 2000),
      chunk('microphone', 0),
    ]);
    await until(() => translator.calls.length == 2);
    expect(controller.record!.lines.map((line) => line.translationStatus), [
      'pending',
      'pending',
    ]);
    expect(controller.pending, 0);
    expect(controller.pendingTranslations, 2);
    final stopped = controller.stop();
    expect(controller.phase, SessionPhase.stopping);
    translator.response!.complete('这是译文。');
    await until(
      () => controller.record!.lines.every(
        (line) => line.translationStatus == 'done',
      ),
    );
    store.gate!.complete();
    await stopped;
    expect(controller.llmCheck!.state, LlmCheckState.ready);
    final record = (await store.loadRecords()).single;
    expect(record.status, 'completed');
    expect(record.targetLanguage, 'zh');
    expect(record.lines.map((line) => line.source), ['microphone', 'system']);
    expect(record.lines.every((line) => line.translation == '这是译文。'), isTrue);
    expect(
      record.lines.every((line) => line.translationStatus == 'done'),
      isTrue,
    );
    expect(
      translator.calls.every((call) => call.$2 == 'en' && call.$3 == 'zh'),
      isTrue,
    );
    // Live captions use the session rules without a separate preparation call.
    expect(translator.preparationCalls, isEmpty);
    expect(translator.rules, everyElement('Use a formal tone.'));
  });

  test(
    'failed translation preserves original and does not stop transcription',
    () async {
      final controller = fakeController();
      addTearDown(controller.dispose);
      (controller.translator as FakeTranslator).failure = 'Service unavailable';
      await controller.start(
        microphone: true,
        system: false,
        language: 'en',
        targetLanguage: 'zh',
      );
      (controller.audio as FakeAudio).events.add(chunk('microphone', 0));
      await until(
        () =>
            controller.record!.lines.isNotEmpty &&
            controller.record!.lines.first.translationStatus == 'failed',
      );
      expect(controller.phase, SessionPhase.listening);
      expect(controller.error, isNull);
      final translator = controller.translator as FakeTranslator;
      translator.failure = null;
      (controller.audio as FakeAudio).finalEvents.add(
        chunk('microphone', 3200),
      );
      await controller.stop();
      final saved = controller.records.single;
      expect(saved.lines, hasLength(2));
      expect(saved.lines.first.text, isNotEmpty);
      expect(saved.lines.first.translation, isNull);
      expect(
        saved.lines.first.translationError,
        contains('Service unavailable'),
      );
      expect(translator.calls, hasLength(2), reason: 'no automatic re-billing');
      final recovered = controller.recordSummarizer as FakeTranslator;
      recovered.response = Completer<String>()..complete('补回首句');
      await controller.fillTranslations(saved.id);
      await controller.fillTranslations(saved.id);
      final lines = (await controller.store.loadRecords()).single.lines;
      expect(recovered.calls.single.$1, saved.lines.first.text);
      expect(lines.map((line) => line.translation), ['补回首句', '测试译文']);
      expect(lines.first.translationError, isNull);
    },
  );

  test('same-language output does not call the translation model', () async {
    final controller = fakeController()..generateSummary = false;
    addTearDown(controller.dispose);
    await controller.start(
      microphone: true,
      system: false,
      language: 'zh',
      targetLanguage: 'zh',
    );
    (controller.audio as FakeAudio).finalEvents.add(chunk('microphone', 0));
    await controller.stop();
    final translator = controller.translator as FakeTranslator;
    expect(translator.prepared, 0);
    expect(translator.calls, isEmpty);
    expect(
      controller.record!.lines.single.translation,
      controller.record!.lines.single.text,
    );
  });

  test('Ollama loads the model at prepare and gives a level to a model that reasons anyway', () async {
    LocalLlmService.forgetReasoningSettings();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final chats = <Map>[];
    server.listen((request) async {
      Object body = {};
      if (request.uri.path == '/api/tags') {
        body = {
          'models': [
            {'name': 'gpt-oss:20b'},
          ],
        };
      } else if (request.uri.path == '/api/chat') {
        final sent = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        chats.add(sent);
        body = {
          'message': {
            'content': '你好',
            // gpt-oss reasons although think is false.
            if (sent['think'] == false) 'thinking': 'The user wants Chinese.',
          },
          'done': true,
          'done_reason': 'stop',
        };
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body));
      await request.response.close();
    });
    final service = LocalLlmService(warmUp: true);
    addTearDown(service.stop);
    await service.prepare('http://127.0.0.1:${server.port}', 'gpt-oss:20b');
    await until(() => chats.isNotEmpty);
    // The warm-up loads the model without asking for anything, with the
    // context later requests ask for, so the first line does not reload it.
    expect(chats.first['messages'], isEmpty);
    expect(chats.first['keep_alive'], '30m');
    final loaded = (chats.first['options'] as Map)['num_ctx'];
    chats.clear();
    await service.translate('Hello', 'en', 'zh');
    await service.translate('Hello', 'en', 'zh');
    expect(chats.map((chat) => chat['think']), [false, 'low']);
    expect(chats.first['keep_alive'], '30m');
    expect(chats.map((chat) => (chat['options'] as Map)['num_ctx']), [
      loaded,
      loaded,
    ]);
  });

  test('Ollama adapter uses installed models and returns only complete translations', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final service = LocalLlmService();
    addTearDown(() async {
      service.stop();
      await server.close(force: true);
    });
    final address = 'http://127.0.0.1:${server.port}';
    final requests = <Map<String, dynamic>>[];
    bool incomplete = false;
    server.listen((request) async {
      Object body;
      switch (request.uri.path) {
        case '/api/tags':
          body = {
            'models': [
              {'name': 'local-model'},
            ],
          };
        case '/api/ps':
          body = {
            'models': [
              {'name': 'local-model', 'size_vram': 1024},
            ],
          };
        case '/api/chat':
          requests.add(
            jsonDecode(
              await request.cast<List<int>>().transform(utf8.decoder).join(),
            ) as Map<String, dynamic>,
          );
          body = {
            'message': {'content': '你好，世界。'},
            'done': true,
            'done_reason': incomplete ? 'length' : 'stop',
          };
        default:
          request.response.statusCode = 404;
          body = {'error': 'Unexpected path'};
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body));
      await request.response.close();
    });
    expect(await service.models(address), ['local-model']);
    await service.prepare(address, 'local-model');
    expect(
      await service.translate(
        'Hello world.',
        'en',
        'zh',
        context: const [TranslationContext('Good morning.', '早上好。')],
      ),
      '你好，世界。',
    );
    // Where the model runs is checked beside the request, not before showing it.
    await until(() => service.backend == 'GPU · Ollama');
    expect(requests.single['stream'], false);
    final messages = requests.single['messages'] as List;
    final data = jsonDecode(messages[1]['content'] as String);
    expect(data['current_text'], 'Hello world.');
    expect(data['context'].single['translation'], '早上好。');
    incomplete = true;
    await expectLater(
      service.translate('Hello world.', 'en', 'zh'),
      throwsFormatException,
    );
    await expectLater(
      service.prepare(address, 'missing-model'),
      throwsFormatException,
    );
  });
}
