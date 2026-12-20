import 'dart:io';

import 'package:altranscribe/data/services/models/model_catalog.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// A tiny two-file model served from loopback, so the multi-file download,
/// verification and resume paths run without the real 650 MB.
class TinyNemotron extends NemotronModel {
  TinyNemotron(this.base, List<ModelFile> files)
    : super(
        'tiny-nemotron',
        'Tiny',
        'Tiny',
        repo: 'test/tiny',
        revision: 'main',
        files: files,
        multilingual: false,
        licenseName: 'Test',
        licenseUrl: 'https://example.test/license',
        modelCard: 'https://example.test/card',
      );
  final Uri base;
  @override
  Uri downloadUri(ModelFile file) => base.resolve(file.name);
}

void main() {
  Future<ModelCatalog> temporaryCatalog() async {
    final directory = await Directory.systemTemp.createTemp(
      'altranscribe-nemotron',
    );
    addTearDown(() => directory.delete(recursive: true));
    final catalog = ModelCatalog(directory);
    addTearDown(catalog.dispose);
    return catalog;
  }

  test(
    'retry replaces only the corrupt member of a multi-file model',
    () async {
      final catalog = await temporaryCatalog();
      final contents = {
        'encoder.int8.onnx': List<int>.generate(5000, (i) => i % 251),
        'decoder.int8.onnx': List<int>.generate(700, (i) => (i * 7) % 253),
      };
      var corruptDecoder = true;
      final requests = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final name = request.uri.pathSegments.last;
        requests.add(name);
        final body = contents[name];
        if (body == null) {
          request.response.statusCode = 404;
        } else {
          final bytes = corruptDecoder && name.startsWith('decoder')
              ? [...body.take(body.length - 1), 0]
              : body;
          request.response.contentLength = bytes.length;
          request.response.add(bytes);
        }
        await request.response.close();
      });
      final tiny = TinyNemotron(Uri.parse('http://127.0.0.1:${server.port}/'), [
        for (final entry in contents.entries)
          ModelFile(
            entry.key,
            entry.value.length,
            sha256.convert(entry.value).toString(),
          ),
      ]);
      expect(await catalog.download(tiny), isFalse);
      expect(catalog.downloadError, 'modelDownloadInvalid');
      final folder = Directory(catalog.folder(tiny));
      expect(File('${folder.path}/encoder.int8.onnx').existsSync(), isTrue);
      expect(File('${folder.path}/decoder.int8.onnx').existsSync(), isFalse);
      expect(folder.listSync().where((f) => f.path.endsWith('.part')), isEmpty);
      corruptDecoder = false;
      requests.clear();
      expect(await catalog.download(tiny), isTrue);
      expect(requests, ['decoder.int8.onnx']);
      expect(
        File('${folder.path}/decoder.int8.onnx').readAsBytesSync(),
        contents['decoder.int8.onnx'],
      );
    },
  );

  test(
    'scan and removal distinguish partial, installed and missing folders',
    () async {
      final catalog = await temporaryCatalog();
      final real = ModelCatalog.nemotronModels.first;
      expect((await catalog.scan())[real.id], ModelAvailability.missing);
      final folder = Directory(catalog.folder(real))
        ..createSync(recursive: true);
      File('${folder.path}/encoder.int8.onnx.part').writeAsBytesSync([1, 2, 3]);
      expect((await catalog.scan())[real.id], ModelAvailability.incomplete);
      for (final file in real.files) {
        // Sparse files keep this cheap: length is what scan checks.
        final target = File('${folder.path}/${file.name}');
        final handle = target.openSync(mode: FileMode.write);
        handle.truncateSync(file.bytes);
        handle.closeSync();
      }
      expect((await catalog.scan())[real.id], ModelAvailability.available);
      await catalog.remove(real);
      expect(folder.existsSync(), isFalse);
      expect(catalog.availability[real.id], ModelAvailability.missing);
    },
  );

  test('folder models and program packages have pinned, verifiable sources', () {
    final digest = matches(RegExp(r'^[0-9a-f]{64}$'));
    expect(ModelCatalog.cohereModels, isNotEmpty);
    expect(ModelCatalog.nemotronModels, isNotEmpty);
    expect(ModelCatalog.transcribeModels, isNotEmpty);
    for (final model in <FolderModel>[
      ...ModelCatalog.cohereModels,
      ...ModelCatalog.nemotronModels,
      ...ModelCatalog.transcribeModels,
    ]) {
      expect(model.revision, matches(RegExp(r'^[0-9a-f]{40}$')));
      expect(model.licenseUrl, startsWith('https://'));
      expect(model.files, isNotEmpty);
      for (final file in model.files) {
        expect(
          model.downloadUri(file).toString(),
          'https://huggingface.co/${model.repo}/resolve/${model.revision}/${file.name}',
        );
        expect(file.sha256, digest, reason: file.name);
      }
    }
    final programs = ModelCatalog.programs;
    expect(programs, isNotEmpty);
    expect(programs.map((p) => p.id).toSet(), hasLength(programs.length));
    for (final program in programs) {
      expect(
        program.url,
        matches(
          RegExp(
            r'^https://github\.com/[^/]+/[^/]+/releases/download/.+\.zip$',
          ),
        ),
      );
      expect(program.sha256, digest, reason: program.id);
    }
  });
}
