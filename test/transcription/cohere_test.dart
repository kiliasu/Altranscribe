import 'dart:io';
import 'dart:typed_data';

import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/data/services/files/audio_file_decoder.dart';
import 'package:altranscribe/data/services/files/file_transcriber.dart';
import 'package:altranscribe/data/services/files/pause_cutter.dart';
import 'package:altranscribe/data/services/files/text_cleanup.dart';
import 'package:altranscribe/data/services/models/model_catalog.dart';
import 'package:altranscribe/data/services/transcription/cohere_service.dart';
import 'package:altranscribe/data/services/transcription/local_speech_server.dart';
import 'package:altranscribe/data/services/transcription/whisper_service.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fakes.dart';

class TimedFake extends FakeEngine implements TimedSpeechEngine {
  String? startedWith;
  @override
  Future<void> start(
    String executable,
    String model,
    Directory directory, {
    ComputeMode compute = ComputeMode.automatic,
  }) async {
    startedWith = '$executable $model';
    await super.start(executable, model, directory);
  }

  @override
  Future<TimedTranscript> transcribeTimed(
    Uint8List wave,
    String language,
  ) async {
    languages.add(language);
    // CrispASR nests words in segments and can return an empty segment.
    return LocalSpeechServer.decodeTranscript({
      'text': ' First one. Second one.',
      'segments': [
        {
          'text': 'First one.',
          'words': [
            {'word': 'First', 'start': .1, 'end': .3},
            {'word': 'one.', 'start': .35, 'end': .5},
          ],
        },
        {'text': ''},
        {
          'text': 'Second one.',
          'words': [
            {'word': 'Second', 'start': .9, 'end': 1.2},
            {'word': 'one.', 'start': 1.25, 'end': 1.5},
          ],
        },
      ],
    }, language);
  }
}

class OneFile extends AudioFileDecoder {
  PauseCutter? cutter;
  @override
  Stream<FileAudioChunk> decode(
    String path, {
    int chunkSeconds = 20,
    PauseCutter? cutter,
  }) async* {
    this.cutter = cutter;
    yield FileAudioChunk(Uint8List(64000), 0, 2000);
  }

  @override
  Future<void> cancel() async {}
}

/// The program and the Nano model as the development app downloads them;
/// elsewhere the test that needs them is skipped.
final developer = ModelCatalog(
  Directory('models'),
  programDirectory: Directory('.tools/runtime/app-data/programs'),
);
File realModel() =>
    File(developer.mainFile(ModelCatalog.cohereModels.last)).absolute;
bool get realFiles =>
    realModel().existsSync() &&
    File('build/spike/clip.wav').existsSync() &&
    developer
        .programsFor(ProgramEngine.cohere)
        .any(
          (program) => Directory(developer.programFolder(program)).existsSync(),
        );

void main() {
  test('the program\'s log names what the model runs on', () {
    String? device(String backend) => CohereService.deviceFromLog(
      'ggml_cuda_init: found 1 CUDA devices\n'
      'cohere_v2: encoder 48 x d=1280, decoder 8 x d=1024 (8/4 heads), '
      'vocab 16384, 14 languages, backend $backend\r\n'
      'cohere_v2: options: direct_conv=1\n',
    );
    expect(device('CUDA0'), 'GPU · CUDA');
    expect(device('Vulkan0'), 'GPU · Vulkan');
    expect(device('CPU'), 'CPU');
    expect(CohereService.deviceFromLog('crispasr-server: loading'), isNull);
  });

  test(
    'the server listens on this computer only and keeps its key out of sight',
    () {
      final service = CohereService(FakeAudio());
      final arguments = service.arguments('model.gguf', 4321);
      expect(arguments[arguments.indexOf('--host') + 1], '127.0.0.1');
      expect(arguments[arguments.indexOf('--port') + 1], '4321');
      expect(arguments[arguments.indexOf('--backend') + 1], 'cohere_v2');
      expect(arguments.join(' '), isNot(contains('key')));
      expect(service.keyVariable, 'CRISPASR_API_KEYS');
    },
  );

  test('nothing starts without the program or the model', () async {
    final folder = Directory.systemTemp.createTempSync('cohere');
    addTearDown(() => folder.deleteSync(recursive: true));
    final service = CohereService(FakeAudio());
    final program = File('${folder.path}/crispasr.exe')..writeAsStringSync('');
    Future<String> failure(String executable) async {
      try {
        await service.start(executable, '${folder.path}/none.gguf', folder);
      } on FormatException catch (error) {
        return error.message;
      }
      return '';
    }

    expect(await failure('${folder.path}/none.exe'), 'cohereProgramMissing');
    expect(await failure(program.path), 'cohereModelMissing');
  });

  test('a file keeps the times of its own words', () async {
    final engine = TimedFake();
    final decoder = OneFile();
    final controller =
        RealtimeController(
            audio: FakeAudio(),
            engine: FakeEngine(),
            cohere: engine,
            store: MemoryStore(),
            translator: FakeTranslator(),
            recordSummarizer: FakeTranslator(),
            catalog: FakeModelCatalog(),
            fileDecoder: decoder,
          )
          ..initialized = true
          ..generateSummary = false
          ..cohereExecutable = 'crispasr.exe'
          ..cohereModel = ModelCatalog.cohereModels.last.id
          ..speechProvider = SpeechProvider.cohere;
    addTearDown(controller.dispose);
    expect(controller.engine, same(engine));
    // It leaves the GPU to a local text model, as Whisper does.
    expect(controller.llmSharesGpu, isFalse);
    await controller.startFiles(
      paths: ['one.wav'],
      language: 'en',
      targetLanguage: 'zh',
      summaryLanguage: 'zh',
      options: const CleanupOptions(),
    );
    expect(controller.error, isNull);
    expect(engine.startedWith, startsWith('crispasr.exe '));
    expect(engine.languages, ['en']);
    expect(decoder.cutter!.maxMs, 120000);
    final record = (await controller.store.loadRecords()).single;
    expect(record.status, 'completed');
    expect(record.speechProvider, 'cohere');
    expect(record.lines.map((line) => line.text), [
      'First one.',
      'Second one.',
    ]);
    expect(record.lines.map((line) => (line.startMs, line.endMs)), [
      (100, 500),
      (900, 1500),
    ]);
    expect(record.lines.map((line) => line.translation), ['测试译文', '测试译文']);
  });

  test(
    'the real program transcribes a clip with word times',
    () async {
      final folder = Directory.systemTemp.createTempSync('cohere-real');
      final service = CohereService(FakeAudio());
      addTearDown(() async {
        await service.stop();
        folder.deleteSync(recursive: true);
      });
      await developer.scan();
      await service.start(
        developer.installedProgram(ProgramEngine.cohere)!,
        realModel().path,
        folder,
      );
      final result = await service.transcribeTimed(
        File('build/spike/clip.wav').readAsBytesSync(),
        'en',
      );
      expect(result.text, isNotEmpty);
      expect(result.words.length, greaterThan(10));
      var last = 0;
      for (final word in result.words) {
        expect(word.startMs, greaterThanOrEqualTo(last));
        expect(word.endMs, greaterThanOrEqualTo(word.startMs));
        last = word.startMs;
      }
      expect(service.backend, endsWith('CrispASR'));
    },
    skip: !realFiles,
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'the real program writes Chinese as Chinese, each line in its own time',
    () async {
      final folder = Directory.systemTemp.createTempSync('cohere-zh');
      final service = CohereService(FakeAudio());
      addTearDown(() async {
        await service.stop();
        folder.deleteSync(recursive: true);
      });
      await developer.scan();
      await service.start(
        developer.installedProgram(ProgramEngine.cohere)!,
        realModel().path,
        folder,
      );
      final record = TranscriptRecord(
        id: 'zh',
        createdAt: DateTime(2026, 12, 11),
        language: 'zh',
        sources: ['file'],
        inputFile: chineseClip().path,
        lines: [],
      );
      expect(
        await FileTranscriber(FfmpegAudioDecoder()).transcribe(
          record: record,
          engine: service,
          store: MemoryStore(),
          onChanged: () {},
        ),
        isTrue,
      );
      final line = record.lines.single;
      expect(line.text, '不要问你的国家能为你做什么，而要问你能为你的国家做什么。');
      expect(line.timingEstimated, isFalse);
      expect(line.startMs, lessThan(500));
      expect(line.endMs, inInclusiveRange(4000, 4800));
    },
    skip: !realFiles || !chineseClip().existsSync(),
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

/// A Chinese sentence spoken by a person, as sherpa-onnx publishes it with
/// its multilingual Nemotron model.
File chineseClip() => File(
  '.tools/sherpa-onnx/models/'
  'sherpa-onnx-nemotron-3.5-asr-streaming-0.6b-560ms-int8-2026-06-11/'
  'test_wavs/zh.wav',
);
