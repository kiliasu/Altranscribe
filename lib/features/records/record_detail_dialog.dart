import 'record_actions.dart';
import 'record_export.dart';

import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/shared/platform/mobile_platform.dart';

import 'package:material_ui/material_ui.dart';
import 'package:altranscribe/shared/ui/notice.dart';

import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/shared/ui/alt_icons.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';

import 'package:altranscribe/shared/ui/page_layout.dart';
import 'package:altranscribe/shared/ui/tones.dart';
import 'package:altranscribe/shared/ui/motion.dart';
import 'package:altranscribe/app/l10n/localized_issue.dart';
import 'package:altranscribe/shared/ui/transcript_tile.dart';

class RecordDetailDialog extends StatelessWidget {
  const RecordDetailDialog({
    super.key,
    required this.live,
    required this.initial,
    required this.english,
  });
  final RealtimeController live;
  final TranscriptRecord initial;
  final bool english;
  String t(String key) => strings[key]![english ? 1 : 0];
  String issue(String value) => localizedIssue(value, english);
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return ListenableBuilder(
      listenable: live,
      builder: (context, _) {
        final record =
            live.records.where((item) => item.id == initial.id).firstOrNull ??
            initial;
        return AlertDialog(
          insetPadding: EdgeInsets.symmetric(
            horizontal: MediaQuery.sizeOf(context).width * .05,
            vertical: 24,
          ),
          constraints: BoxConstraints(
            maxWidth: 640,
            maxHeight: MediaQuery.sizeOf(context).height * .85,
          ),
          titlePadding: const EdgeInsets.fromLTRB(24, 24, 24, 4),
          contentPadding: const EdgeInsets.symmetric(horizontal: 24),
          actionsPadding: const EdgeInsets.fromLTRB(24, 4, 24, 24),
          title: Text(record.displayTitle),
          content: SizedBox(
            width: 592,
            // Lines are built as they scroll into view, so a transcript of
            // an hour opens as quickly as a short one. A short one keeps the
            // dialog no taller than it needs. The text fades out under the
            // title and above the buttons instead of being cut by them.
            child: EdgeFade(
              top: 12,
              bottom: 20,
              color: DialogTheme.of(context).backgroundColor,
              child: CustomScrollView(
                shrinkWrap: record.lines.length < 40,
                slivers: [
                  const SliverToBoxAdapter(child: SizedBox(height: 12)),
                  SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // One line of what it is; its state only where it
                        // is other than saved.
                        Text(
                          [
                            if (record.status != 'completed')
                              t('recordStatus_${record.status}'),
                            record.dateTimeLabel,
                            '${record.lines.length} ${t('segments')}',
                          ].join(' · '),
                          key: const Key('record-meta'),
                          style: text.bodyMedium?.copyWith(
                            color:
                                record.status == 'error' ||
                                    record.status == 'interrupted'
                                ? colors.error
                                : colors.onSurfaceVariant,
                          ),
                        ),
                        if (record.cleanupStatus != 'none') ...[
                          const SizedBox(height: 12),
                          Text(t('cleanup_${record.cleanupStatus}')),
                          if (record.cleanupError != null)
                            Text(issue(record.cleanupError!)),
                        ],
                        if (record.summary != null) ...[
                          const SizedBox(height: 16),
                          pagePanel(
                            context,
                            pageStack([
                              Row(
                                children: [
                                  Icon(
                                    AltIcons.autoAwesome,
                                    size: 16,
                                    color: colors.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    t('generatedSummary'),
                                    style: pageSectionStyle(context),
                                  ),
                                ],
                              ),
                              SelectableText(
                                record.summary!,
                                style: text.bodyMedium?.copyWith(
                                  color: colors.onSurface,
                                ),
                              ),
                            ], gap: 6),
                            radius: AltRadius.inner,
                            padding: const EdgeInsets.all(16),
                            color: colors.fieldTone,
                          ),
                          const SizedBox(height: 16),
                        ],
                        if (record.summaryStatus != 'none' &&
                            record.summaryStatus != 'done') ...[
                          const SizedBox(height: 12),
                          Text(t('summary_${record.summaryStatus}')),
                          if (record.summaryError != null)
                            Text(issue(record.summaryError!)),
                        ],
                        if (record.error != null) ...[
                          AltNotice.error(issue(record.error!)),
                          const SizedBox(height: 12),
                        ],
                        if (record.lines.isEmpty) Text(t('noSpeechRecorded')),
                      ],
                    ),
                  ),
                  SliverList.separated(
                    itemCount: record.lines.length,
                    separatorBuilder: (context, _) =>
                        const SizedBox(height: 12),
                    itemBuilder: (context, index) => TranscriptTile(
                      line: record.lines[index],
                      english: english,
                      compact: true,
                    ),
                  ),
                  // Clear of the fade at the bottom edge.
                  const SliverToBoxAdapter(child: SizedBox(height: 20)),
                ],
              ),
            ),
          ),
          actions: [
            if (record.inputFile != null)
              TextButton.icon(
                key: const Key('open-record-file'),
                onPressed: () => openRecordFile(context, record, english),
                icon: const Icon(AltIcons.folderOpen),
                label: Text(
                  t(MobilePlatform.android ? 'openFile' : 'openFileLocation'),
                ),
              ),
            TextButton.icon(
              key: const Key('export-record'),
              onPressed: record.lines.isEmpty
                  ? null
                  : () => showExportDialog(context, record, english),
              icon: const Icon(AltIcons.download),
              label: Text(t('exportRecord')),
            ),
            TextButton.icon(
              onPressed: live.canEditRecord(record)
                  ? () => showRenameRecordDialog(context, live, record, english)
                  : null,
              icon: const Icon(AltIcons.edit),
              label: Text(t('renameTitle')),
            ),
            TextButton(
              clipBehavior: Clip.none,
              onPressed: () => Navigator.pop(context),
              child: Text(t('done')),
            ),
          ],
        );
      },
    );
  }
}
