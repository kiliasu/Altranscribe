import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import 'package:altranscribe/app/l10n/localized_issue.dart';
import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/data/services/files/transcript_export.dart';
import 'package:altranscribe/data/services/logging/app_log.dart';
import 'package:altranscribe/shared/platform/mobile_platform.dart';
import 'package:altranscribe/shared/ui/motion.dart';
import 'package:altranscribe/shared/ui/notice.dart';

import 'record_export.dart';

/// What exporting several records came to.
class BatchExport {
  int files = 0;

  /// The files that could not be written, with what went wrong.
  final failures = <(String name, String reason)>[];
}

/// Writes every record in each of the [formats] into [folder], a path or,
/// on Android, the URI of a picked folder. Nothing there is overwritten: a
/// title that is taken, in the folder or by another record, is numbered,
/// the same for all of a record's files; on Android the system numbers each
/// taken name itself. A file that fails is noted and the rest go on.
/// [onProgress] hears of each file and answers whether to go on.
Future<BatchExport> exportRecords(
  List<TranscriptRecord> records,
  Set<ExportFormat> formats,
  ExportMedia media,
  bool english,
  String folder, {
  bool Function(int done, int total)? onProgress,
}) async {
  final result = BatchExport();
  // Windows takes names that differ only in case for the same.
  final taken = <String>{
    if (!MobilePlatform.android)
      await for (final entry in Directory(folder).list())
        entry.path.split(RegExp(r'[/\\]')).last.toLowerCase(),
  };
  final wanted = [
    for (final (format, _) in exportFormats)
      if (formats.contains(format)) format,
  ];
  final total = records.length * wanted.length;
  var done = 0;
  for (final record in records) {
    final title = TranscriptExporter.fileStem(record);
    var stem = title;
    bool free(String stem) => wanted.every(
      (format) => !taken.contains('$stem.${format.extension}'.toLowerCase()),
    );
    for (var number = 2; !free(stem); number++) {
      stem = '$title ($number)';
    }
    for (final format in wanted) {
      if (onProgress?.call(done, total) == false) return result;
      final name = '$stem.${format.extension}';
      taken.add(name.toLowerCase());
      try {
        final bytes = await exportBytes(record, format, switch (media) {
          ExportMedia.link when !canLinkMedia(record) => ExportMedia.none,
          _ => media,
        }, english);
        await _write(folder, name, format.mimeType, bytes);
        result.files++;
      } catch (e) {
        AppLog.instance.warn('records', 'Export of one file failed: $e');
        result.failures.add((name, localizedIssue(e.toString(), english)));
      }
      done++;
    }
  }
  onProgress?.call(done, total);
  AppLog.instance.info(
    'records',
    'Exported ${result.files} of $total files from ${records.length} records',
  );
  return result;
}

Future<void> _write(
  String folder,
  String name,
  String mimeType,
  Uint8List bytes,
) async {
  if (MobilePlatform.android) {
    await MobilePlatform.createDocument(folder, name, mimeType, bytes);
    return;
  }
  final file = File('$folder${Platform.pathSeparator}$name');
  // Refused when something took the name since the folder was read.
  await file.create(exclusive: true);
  try {
    await file.writeAsBytes(bytes, flush: true);
  } catch (_) {
    // Half a transcript would pass for a whole one.
    try {
      await file.delete();
    } on FileSystemException {
      // The disk that refused the file may refuse this too.
    }
    rethrow;
  }
}

/// Shows a folder in Explorer; tests look instead.
@visibleForTesting
Future<void> Function(String folder) openFolder = (folder) =>
    Process.start('explorer.exe', [folder], mode: ProcessStartMode.detached);

/// Asks for formats and a folder, then exports [records]. True once all of
/// them are written.
Future<bool> showBatchExportDialog(
  BuildContext context,
  List<TranscriptRecord> records,
  bool english,
) async {
  final done = await showAltDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _BatchExportDialog(records: records, english: english),
  );
  return done ?? false;
}

class _BatchExportDialog extends StatefulWidget {
  const _BatchExportDialog({required this.records, required this.english});
  final List<TranscriptRecord> records;
  final bool english;
  @override
  State<_BatchExportDialog> createState() => _BatchExportDialogState();
}

class _BatchExportDialogState extends State<_BatchExportDialog> {
  final formats = {ExportFormat.text};
  var media = ExportMedia.none;
  bool busy = false, stopped = false;
  int done = 0, total = 0;

  /// How a run ended that could not write everything. Running it again
  /// would write the rest a second time, so it only remains to look at what
  /// was written, or close.
  BatchExport? incomplete;
  String? folder;
  String? error;
  String t(String key) => strings[key]![widget.english ? 1 : 0];

  Future<void> export() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final folder = MobilePlatform.android
          ? await MobilePlatform.chooseFolder()
          : await getDirectoryPath(confirmButtonText: t('exportRecord'));
      this.folder = folder;
      if (folder == null) {
        if (mounted) setState(() => busy = false);
        return;
      }
      final result = await exportRecords(
        widget.records,
        formats,
        media,
        widget.english,
        folder,
        onProgress: (done, total) {
          if (mounted) {
            setState(() {
              this.done = done;
              this.total = total;
            });
          }
          return !stopped && mounted;
        },
      );
      if (!mounted) return;
      if (result.failures.isNotEmpty) {
        setState(() {
          busy = false;
          incomplete = result;
        });
        return;
      }
      if (result.files > 0) _saved(result.files, folder);
      Navigator.pop(context, !stopped);
    } catch (e) {
      AppLog.instance.warn('records', 'Batch export failed: $e');
      if (!mounted) return;
      setState(() {
        busy = false;
        error = localizedIssue(e.toString(), widget.english);
      });
    }
  }

  void _saved(int files, String folder) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(t('exportedCount').replaceFirst('{count}', '$files')),
        action: Platform.isWindows
            ? SnackBarAction(
                label: t('openFolder'),
                onPressed: () => openFolder(folder),
              )
            : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final withFiles = widget.records.any((record) => record.inputFile != null);
    final editable = !busy && incomplete == null;
    return AlertDialog(
      title: Text(t('exportSelected')),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(t('exportFormat'), style: text.labelLarge),
              for (final (format, label) in exportFormats)
                CheckboxListTile(
                  key: ValueKey('batch-${format.name}'),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(t(label)),
                  value: formats.contains(format),
                  onChanged: editable
                      ? (chosen) => setState(() {
                          chosen!
                              ? formats.add(format)
                              : formats.remove(format);
                        })
                      : null,
                ),
              if (formats.contains(ExportFormat.html) && withFiles) ...[
                const SizedBox(height: 12),
                Text(t('exportAudio'), style: text.labelLarge),
                exportMediaChoice(
                  media: media,
                  link: widget.records.any(canLinkMedia),
                  english: widget.english,
                  onChanged: (value) {
                    if (editable) setState(() => media = value);
                  },
                ),
              ],
              if (busy && total > 0) ...[
                const SizedBox(height: 16),
                LinearProgressIndicator(value: done / total),
                const SizedBox(height: 8),
                Text(
                  t('exportProgress')
                      .replaceFirst('{done}', '$done')
                      .replaceFirst('{total}', '$total'),
                  key: const Key('batch-progress'),
                ),
              ],
              if (incomplete case BatchExport(
                :final files,
                :final failures,
              )) ...[
                const SizedBox(height: 16),
                AltNotice.error(
                  [
                    t('exportSomeFailed')
                        .replaceFirst('{count}', '${failures.length}'),
                    for (final (name, reason) in failures.take(5))
                      '$name · $reason',
                    if (failures.length > 5) '…',
                    t('exportedCount').replaceFirst('{count}', '$files'),
                  ].join('\n'),
                  key: const Key('batch-failures'),
                  selectable: true,
                ),
              ],
              if (error != null) ...[
                const SizedBox(height: 16),
                AltNotice.error(error!, selectable: true),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (incomplete case BatchExport(:final files)
            when files > 0 && Platform.isWindows && folder != null)
          TextButton(
            key: const Key('batch-open-folder'),
            onPressed: () => openFolder(folder!),
            child: Text(t('openFolder')),
          ),
        TextButton(
          key: const Key('batch-cancel'),
          // While files are written, this stops after the one in hand.
          onPressed: !busy
              ? () => Navigator.pop(context, false)
              : total > 0 && !stopped
              ? () => setState(() => stopped = true)
              : null,
          child: Text(t(incomplete == null ? 'cancel' : 'done')),
        ),
        if (incomplete == null)
          FilledButton(
            key: const Key('batch-export'),
            onPressed: editable && formats.isNotEmpty ? export : null,
            child: Text(t('exportToFolder')),
          ),
      ],
    );
  }
}
