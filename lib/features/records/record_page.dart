import 'dart:math' as math;

import 'record_actions.dart';
import 'record_export.dart';
import 'record_labels.dart';

import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/shared/platform/mobile_platform.dart';

import 'package:material_ui/material_ui.dart';
import 'package:altranscribe/shared/ui/notice.dart';
import 'package:altranscribe/shared/ui/elapsed_text.dart';

import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/shared/ui/alt_icons.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';

import 'package:altranscribe/shared/ui/controls.dart';
import 'package:altranscribe/shared/ui/expressive.dart';
import 'package:altranscribe/shared/ui/page_layout.dart';
import 'package:altranscribe/shared/ui/tones.dart';
import 'package:altranscribe/shared/ui/motion.dart';
import 'package:altranscribe/app/l10n/localized_issue.dart';
import 'package:altranscribe/shared/ui/transcript_tile.dart';

/// A saved transcript as a page of the library: one line of what it is,
/// how its summary and clean-up went, its summary, then its lines as the
/// session showed them, at the size transcripts are read at. Lines are
/// built as they scroll into view, so an hour opens as quickly as a minute.
class RecordPage extends StatefulWidget {
  const RecordPage({
    super.key,
    required this.live,
    required this.record,
    required this.english,
    required this.captionSize,
    required this.padding,
  });
  final RealtimeController live;
  final TranscriptRecord record;
  final bool english;
  final double captionSize;

  /// The page's room; its end keeps clear of what floats over it.
  final EdgeInsets padding;

  @override
  State<RecordPage> createState() => _RecordPageState();
}

class _RecordPageState extends State<RecordPage> {
  /// The keyboard's place inside the page, taken as it opens, so that the
  /// arrows and the page keys scroll it at once.
  final focus = FocusNode(skipTraversal: true, debugLabel: 'record page');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) focus.requestFocus();
    });
  }

  @override
  void dispose() {
    focus.dispose();
    super.dispose();
  }

  String t(String key) => strings[key]![widget.english ? 1 : 0];
  String issue(String value) => localizedIssue(value, widget.english);

  @override
  Widget build(BuildContext context) {
    final record = widget.record;
    final lines = record.lines;
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final secondary = text.bodyMedium?.copyWith(color: colors.onSurfaceVariant);
    final failed = record.status == 'error' || record.status == 'interrupted';
    final about = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // One line of what it is; its state only where it is other than
        // saved.
        Text(
          recordLine(record, widget.english),
          key: const Key('record-meta'),
          style: failed ? secondary?.copyWith(color: colors.error) : secondary,
        ),
        if (record.captureGaps.isNotEmpty) ...[
          const SizedBox(height: AltGap.s),
          AltNotice.warning(
            [
              for (final gap in record.captureGaps)
                '${durationLabel(Duration(milliseconds: gap.atMs))} ${t(gap.source == 'system' ? 'systemAudio' : 'microphone')}  ${recordStateLabel(gap.issue, widget.english)}',
            ].join('\n'),
          ),
        ],
        if (record.translationTermsError case final error?) ...[
          const SizedBox(height: AltGap.s),
          Text(t('fileTermsFailed'), style: secondary),
          Text(issue(error), style: secondary),
        ],
        if (record.cleanupStatus != 'none') ...[
          const SizedBox(height: AltGap.s),
          Text(
            recordStateLabel('cleanup_${record.cleanupStatus}', widget.english),
            style: secondary,
          ),
          if (record.cleanupError != null)
            Text(issue(record.cleanupError!), style: secondary),
        ],
        if (record.summaryStatus != 'none' &&
            record.summaryStatus != 'done') ...[
          const SizedBox(height: AltGap.s),
          Text(
            recordStateLabel('summary_${record.summaryStatus}', widget.english),
            style: secondary,
          ),
          if (record.summaryError != null)
            Text(issue(record.summaryError!), style: secondary),
        ],
        if (record.error != null) ...[
          const SizedBox(height: AltGap.m),
          AltNotice.error(issue(record.error!)),
        ],
        if (record.summary != null) ...[
          const SizedBox(height: AltGap.l),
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
                  Text(t('generatedSummary'), style: pageSectionStyle(context)),
                ],
              ),
              SelectableText(
                record.summary!,
                key: const Key('record-summary'),
                style: text.bodyMedium?.copyWith(color: colors.onSurface),
              ),
            ], gap: 6),
            radius: AltRadius.inner,
            padding: const EdgeInsets.all(16),
            color: colors.fieldTone,
          ),
        ],
        if (lines.isEmpty) ...[
          const SizedBox(height: AltGap.m),
          Text(t('noSpeechRecorded'), style: secondary),
        ],
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        // The session's column: lines read on the same edges.
        final side = math.max(
          widget.padding.left,
          (constraints.maxWidth - altContentWidth) / 2 - altRowBleed,
        );
        return EdgeFade(
          top: 16,
          child: CustomScrollView(
            key: const Key('record-page'),
            slivers: [
              SliverPadding(
                // Clear of the fade at the top edge until it scrolls.
                padding: EdgeInsets.fromLTRB(side, 16, side, 0),
                sliver: SliverToBoxAdapter(
                  child: Focus(focusNode: focus, child: pageInset(about)),
                ),
              ),
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  side,
                  lines.isEmpty ? 0 : AltGap.l,
                  side,
                  widget.padding.bottom,
                ),
                sliver: SliverList.builder(
                  itemCount: lines.length,
                  itemBuilder: (context, index) => Padding(
                    padding: EdgeInsets.only(
                      bottom: index == lines.length - 1 ? 0 : 4,
                    ),
                    child: TranscriptTile(
                      line: lines[index],
                      english: widget.english,
                      captionSize: widget.captionSize,
                      animateTranslation: false,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// What can be done with a transcript, at the end of its page's title:
/// each as a button where there is room, all in one menu on a phone.
class RecordActions extends StatelessWidget {
  const RecordActions({
    super.key,
    required this.live,
    required this.record,
    required this.english,
    required this.compact,
  });
  final RealtimeController live;
  final TranscriptRecord record;
  final bool english;
  final bool compact;

  String t(String key) => strings[key]![english ? 1 : 0];

  @override
  Widget build(BuildContext context) {
    final editable = live.canEditRecord(record);
    final writing = live.updatingRecordId == record.id;
    final busyAction = live.fillingTranslations(record.id)
        ? 'fill-translations'
        : 'summarize-record';
    final actions = <(String, IconData, String, VoidCallback?)>[
      if (record.canFillTranslations)
        (
          'fill-translations',
          AltIcons.translate,
          t('fillTranslations'),
          editable && live.recordTextAvailable
              ? () => fillRecordTranslations(context, live, record, english)
              : null,
        ),
      if (record.needsSummary)
        (
          'summarize-record',
          AltIcons.autoAwesome,
          t('generateSummary'),
          editable && live.recordTextAvailable && lines && !writing
              ? () => summarizeRecord(context, live, record, english)
              : null,
        ),
      if (record.inputFile != null)
        (
          'open-record-file',
          AltIcons.folderOpen,
          t(MobilePlatform.android ? 'openFile' : 'openFileLocation'),
          () => openRecordFile(context, record, english),
        ),
      (
        'export-record',
        AltIcons.download,
        t('exportRecord'),
        live.canExportRecord(record)
            ? () => showExportDialog(context, record, english)
            : null,
      ),
      (
        'rename-record',
        AltIcons.edit,
        t('renameTitle'),
        editable
            ? () => showRenameRecordDialog(context, live, record, english)
            : null,
      ),
      (
        'delete-record',
        AltIcons.delete,
        t('deleteRecord'),
        editable
            ? () => deleteRecordAfterAsking(context, live, record, english)
            : null,
      ),
    ];
    if (compact) {
      final items = [
        for (final (_, _, label, action) in actions)
          if (action != null) (label, action),
      ];
      // While a summary is written the rest stays at hand.
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (writing)
            const Padding(
              padding: EdgeInsets.all(8),
              child: AltLoading(size: AltIconSize.control),
            ),
          AltMenuButton(
            key: const Key('record-more'),
            tooltip: t('moreActions'),
            enabled: items.isNotEmpty,
            items: items,
          ),
        ],
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final (key, icon, label, action) in actions)
          IconButton(
            key: Key(key),
            tooltip: label,
            onPressed: action,
            icon: writing && key == busyAction
                ? const AltLoading(size: AltIconSize.control)
                : Icon(icon),
          ),
      ],
    );
  }

  bool get lines => record.lines.isNotEmpty;
}
