import 'dart:io';

import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/data/services/files/transcript_export.dart';
import 'package:altranscribe/features/records/export_storage.dart';
import 'package:altranscribe/features/records/record_export.dart';
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

/// Only the system picker is simulated. All files are real temporary files.
class _SavePicker extends FileSelectorPlatform {
  final choices = <String?>[];
  final prompts = <SaveDialogOptions>[];
  final filters = <XTypeGroup>[];

  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) async {
    prompts.add(options);
    filters.add(acceptedTypeGroups!.single);
    final path = choices.removeAt(0);
    return path == null ? null : FileSaveLocation(path);
  }
}

void main() {
  final record = TranscriptRecord(
    id: 'sample',
    createdAt: DateTime(2026, 12, 1, 9, 30),
    language: 'en',
    title: 'Interview',
    status: 'completed',
    sources: ['microphone'],
    lines: [
      TranscriptLine(
        source: 'microphone',
        startMs: 0,
        endMs: 1000,
        text: 'Hello',
      ),
    ],
  );
  late Directory folder;
  late _SavePicker picker;
  String path(String name) => '${folder.path}${Platform.pathSeparator}$name';
  Future<String?> save([ExportFormat format = ExportFormat.text]) =>
      exportRecord(record, format, ExportMedia.none, true);

  setUp(() async {
    final original = FileSelectorPlatform.instance;
    FileSelectorPlatform.instance = picker = _SavePicker();
    addTearDown(() => FileSelectorPlatform.instance = original);
    folder = await Directory.systemTemp.createTemp('altranscribe-single-');
    addTearDown(() => folder.delete(recursive: true));
  });

  test('cancelling the initial picker writes nothing', () async {
    picker.choices.add(null);
    expect(await save(), isNull);
    expect(await folder.list().toList(), isEmpty);
  });

  for (final format in ExportFormat.values) {
    test(
      'a new stem gets one .${format.extension} without another prompt',
      () async {
        picker.choices.add(path('校订稿'));
        final target = File(path('校订稿.${format.extension}'));
        expect(await save(format), target.path);
        expect(
          picker.prompts.single.suggestedName,
          'Interview.${format.extension}',
        );
        expect(picker.filters.single.extensions, [format.extension]);
        expect(
          await target.readAsBytes(),
          await exportBytes(record, format, ExportMedia.none, true),
        );
        expect(await folder.list().length, 1);
      },
    );
  }

  test('a bare name cannot silently replace the existing .txt', () async {
    final draft = await File(path('review.txt')).writeAsString('edited draft');
    picker.choices.addAll([path('review'), null]);
    expect(await save(), isNull);
    expect(picker.prompts, hasLength(2));
    expect(picker.prompts.last.suggestedName, 'review.txt');
    expect(picker.prompts.last.initialDirectory, draft.parent.path);
    expect(picker.filters.last.extensions, ['txt']);
    expect(await draft.readAsString(), 'edited draft');
    expect(await folder.list().length, 1);
  });

  test(
    'a new choice is checked again, including a different extension',
    () async {
      final first = await File(path('first.txt')).writeAsString('first draft');
      final second = await File(path('second.md.txt'))
          .writeAsString('second draft');
      picker.choices.addAll([path('first'), path('second.md'), path('third')]);
      expect(await save(), path('third.txt'));
      expect(picker.prompts.map((p) => p.suggestedName), [
        'Interview.txt',
        'first.txt',
        'second.md.txt',
      ]);
      expect(await first.readAsString(), 'first draft');
      expect(await second.readAsString(), 'second draft');
      expect(await File(path('third.txt')).readAsString(), contains('Hello'));
      expect(await folder.list().length, 3);
    },
  );

  test('the user can confirm the exact path after a collision', () async {
    final draft = await File(path('review.txt')).writeAsString('edited draft');
    picker.choices.addAll([path('review'), draft.path]);
    expect(await save(), draft.path);
    expect(picker.prompts, hasLength(2));
    expect(await draft.readAsString(), contains('Hello'));
    expect(await folder.list().length, 1);
  });

  test('an explicit mixed-case suffix can replace in one prompt', () async {
    final draft = await File(path('review.TxT')).writeAsString('edited draft');
    picker.choices.add(draft.path);
    expect(await save(), draft.path);
    expect(picker.prompts, hasLength(1));
    expect(await draft.readAsString(), contains('Hello'));
    expect(await folder.list().length, 1);
  });

  test(
    'two simultaneous unconfirmed saves cannot overwrite each other',
    () async {
      final target = File(path('review.txt'));
      Future<bool> claim(String content) => writeExportFile(
        target,
        canReplace: false,
        write: (file) => file.writeAsString(content),
      );
      final results = await Future.wait([claim('first'), claim('second')]);
      expect(results, unorderedEquals([true, false]));
      expect(await target.readAsString(), results.first ? 'first' : 'second');
      expect(await folder.list().length, 1);
    },
  );

  for (final existing in [false, true]) {
    test(
      'a partial write leaves ${existing ? 'the original' : 'no new file'}',
      () async {
        final target = File(path('review.txt'));
        if (existing) await target.writeAsString('edited draft');
        const failure = FileSystemException('Simulated write failure');
        await expectLater(
          writeExportFile(
            target,
            canReplace: existing,
            write: (file) async {
              await file.writeAsString('incomplete');
              throw failure;
            },
          ),
          throwsA(same(failure)),
        );
        if (existing) expect(await target.readAsString(), 'edited draft');
        expect(await folder.list().length, existing ? 1 : 0);
      },
    );
  }

  test('edits made during a replacement require fresh confirmation', () async {
    final draft = await File(path('review.txt')).writeAsString('edited draft');
    final saved = await writeExportFile(
      draft,
      canReplace: true,
      write: (file) async {
        await file.writeAsString('export');
        expect(await draft.readAsString(), 'edited draft');
        await draft.writeAsString('newer edits in another window');
      },
    );
    expect(saved, isFalse);
    expect(await draft.readAsString(), 'newer edits in another window');
    expect(await folder.list().length, 1);
  });

  test(
    'a failed final rename preserves the original and permits a retry',
    () async {
      final draft = await File(path('review.txt'))
          .writeAsString('edited draft');
      await expectLater(
        writeExportFile(
          draft,
          canReplace: true,
          write: (file) async {
            await file.writeAsString('complete');
            await file.delete(); // Simulate a lost staging file before commit.
          },
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(await draft.readAsString(), 'edited draft');
      expect(await folder.list().length, 1);
      picker.choices.add(draft.path);
      expect(await save(), draft.path);
      expect(await draft.readAsString(), contains('Hello'));
      expect(await folder.list().length, 1);
    },
  );
}
