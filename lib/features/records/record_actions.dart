import 'package:material_ui/material_ui.dart';
import 'package:altranscribe/shared/ui/motion.dart';
import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/app/l10n/localized_issue.dart';
import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:altranscribe/shared/ui/controls.dart';
import 'package:altranscribe/shared/ui/confirmation_dialog.dart';

/// Asks for a summary of [record], and says when it is ready or what went
/// wrong, wherever one is by then.
Future<void> summarizeRecord(
  BuildContext context,
  RealtimeController live,
  TranscriptRecord record,
  bool english,
) async {
  String t(String key) => strings[key]![english ? 1 : 0];
  final messenger = ScaffoldMessenger.of(context);
  try {
    await live.generateRecordSummary(record.id, english ? 'en' : 'zh');
    messenger.showSnackBar(SnackBar(content: Text(t('recordSummaryReady'))));
  } catch (e) {
    messenger.showSnackBar(
      SnackBar(content: Text(localizedIssue(e.toString(), english))),
    );
  }
}

Future<void> fillRecordTranslations(
  BuildContext context,
  RealtimeController live,
  TranscriptRecord record,
  bool english,
) async {
  String t(String key) => strings[key]![english ? 1 : 0];
  final messenger = ScaffoldMessenger.of(context);
  // A compatible loopback gateway and Ollama's cloud tags can still
  // forward text off this computer.
  final model = live.sessionLlmModel;
  final localOllama =
      live.llmLocal &&
      live.llmProvider == LlmProvider.ollama &&
      !RegExp(r'[:-]cloud($|[:-])', caseSensitive: false).hasMatch(model);
  if (!localOllama) {
    final provider = live.remoteLlm ? t('remoteHost') : live.llmProvider.label;
    final confirmed = await showAltDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        constraints: const BoxConstraints(maxWidth: 460),
        title: Text(t('fillTranslations')),
        content: Text(
          t('fillTranslationsHint').replaceFirst(
            '{model}',
            model.isEmpty ? provider : '$provider · $model',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t('cancel')),
          ),
          FilledButton(
            key: const Key('confirm-fill'),
            onPressed: () => Navigator.pop(context, true),
            child: Text(t('fillTranslations')),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
  }
  try {
    await live.fillTranslations(record.id);
    messenger.showSnackBar(SnackBar(content: Text(t('translationsFilled'))));
  } catch (e) {
    messenger.showSnackBar(
      SnackBar(content: Text(localizedIssue(e.toString(), english))),
    );
  }
}

/// Deletes [record] once it is confirmed, saying what went wrong if it
/// could not be.
Future<void> deleteRecordAfterAsking(
  BuildContext context,
  RealtimeController live,
  TranscriptRecord record,
  bool english,
) async {
  String t(String key) => strings[key]![english ? 1 : 0];
  final messenger = ScaffoldMessenger.of(context);
  if (!await confirmRemoval(
    context,
    english,
    'deleteRecord',
    '${record.displayTitle}\n${record.dateTimeLabel}\n\n${t('deleteRecordHint')}',
    'confirm-delete',
  )) {
    return;
  }
  try {
    await live.deleteRecord(record.id);
  } catch (e) {
    messenger.showSnackBar(
      SnackBar(content: Text(localizedIssue(e.toString(), english))),
    );
  }
}

Future<void> showRenameRecordDialog(
  BuildContext context,
  RealtimeController live,
  TranscriptRecord record,
  bool english,
) {
  String t(String key) => strings[key]![english ? 1 : 0];
  String issue(String value) => localizedIssue(value, english);
  var title = record.displayTitle;
  String? error;
  var saving = false;
  return showAltDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => StatefulBuilder(
      builder: (context, update) {
        Future<void> save() async {
          if (saving) return;
          update(() {
            saving = true;
            error = null;
          });
          try {
            await live.renameRecord(record.id, title);
            if (context.mounted) Navigator.pop(context);
          } catch (e) {
            if (context.mounted) {
              update(() {
                saving = false;
                error = issue(e.toString());
              });
            }
          }
        }

        return AlertDialog(
          title: Text(t('renameTitle')),
          content: SizedBox(
            width: 440,
            child: AltField(
              label: t('recordTitle'),
              child: TextFormField(
                key: const Key('record-title-input'),
                initialValue: title,
                autofocus: true,
                maxLength: 120,
                enabled: !saving,
                decoration: InputDecoration(errorText: error, counterText: ''),
                onChanged: (value) => title = value,
                onFieldSubmitted: (_) => save(),
              ),
            ),
          ),
          actions: [
            TextButton(
              clipBehavior: Clip.none,
              onPressed: saving ? null : () => Navigator.pop(context),
              child: Text(t('cancel')),
            ),
            FilledButton(
              onPressed: saving ? null : save,
              child: Text(t('save')),
            ),
          ],
        );
      },
    ),
  );
}
