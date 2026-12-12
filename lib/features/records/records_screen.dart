import 'record_actions.dart';

import 'package:altranscribe/data/models/transcript_record.dart';

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:altranscribe/shared/ui/motion.dart';

import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/shared/ui/alt_icons.dart';
import 'package:altranscribe/shared/ui/expressive.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';

import 'package:altranscribe/shared/ui/page_layout.dart';
import 'package:altranscribe/shared/ui/tones.dart';
import 'package:altranscribe/app/l10n/localized_issue.dart';
import 'package:altranscribe/shared/ui/confirmation_dialog.dart';

import 'record_detail_dialog.dart';
import 'record_labels.dart';

class RecordsScreen extends StatefulWidget {
  const RecordsScreen({
    super.key,
    required this.controller,
    required this.english,
    required this.query,
    required this.onQueryChanged,
    required this.onTranscribe,
    this.searchFocus,
    this.selected,
    this.onSelect,
  });
  final RealtimeController controller;
  final bool english;
  final String query;
  final ValueChanged<String> onQueryChanged;
  final VoidCallback onTranscribe;

  /// Lets a keyboard shortcut put the cursor in the search field.
  final FocusNode? searchFocus;

  /// The ids of the records picked to be exported together, or null while
  /// none are being picked. Whoever shows the page keeps them, and offers
  /// what can be done with them.
  final Set<String>? selected;
  final ValueChanged<Set<String>>? onSelect;
  @override
  State<RecordsScreen> createState() => _RecordsScreenState();
}

class _RecordsScreenState extends State<RecordsScreen> {
  RealtimeController get live => widget.controller;
  ColorScheme get colors => Theme.of(context).colorScheme;
  TextTheme get text => Theme.of(context).textTheme;
  String t(String key) => strings[key]![widget.english ? 1 : 0];
  String issue(String value) => localizedIssue(value, widget.english);
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: live,
    builder: (context, _) => libraryPage(),
  );
  Future<void> generateRecordSummary(TranscriptRecord record) async {
    try {
      await live.generateRecordSummary(record.id, widget.english ? 'en' : 'zh');
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t('recordSummaryReady'))));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(issue(e.toString()))));
    }
  }

  Future<void> deleteRecord(TranscriptRecord record) async {
    if (!await confirmRemoval(
          context,
          widget.english,
          'deleteRecord',
          '${record.displayTitle}\n${record.dateTimeLabel}\n\n${t('deleteRecordHint')}',
          'confirm-delete',
        ) ||
        !mounted) {
      return;
    }
    try {
      await live.deleteRecord(record.id);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(issue(e.toString()))));
      }
    }
  }

  Future<void> renameRecord(TranscriptRecord record) =>
      showRenameRecordDialog(context, live, record, widget.english);

  Future<void> showRecord(TranscriptRecord record) => showAltDialog<void>(
    context: context,
    builder: (_) => RecordDetailDialog(
      live: live,
      initial: record,
      english: widget.english,
    ),
  );

  /// The transcripts found for [shownQuery] among [searched]. Reading every
  /// line of every transcript is done once per search and library: a
  /// running session rebuilds this page several times a second.
  List<TranscriptRecord>? found;
  List<TranscriptRecord>? searched;
  int searchedCount = 0;
  String foundQuery = '';

  /// The search the list was last built for; rows move only when the
  /// library itself changes, not at every keystroke.
  String shownQuery = '';

  List<TranscriptRecord> matching(String query) {
    final all = live.records;
    if (query.isEmpty) return all;
    if (found != null &&
        foundQuery == query &&
        identical(searched, all) &&
        searchedCount == all.length) {
      return found!;
    }
    foundQuery = query;
    searched = all;
    searchedCount = all.length;
    return found = all
        .where(
          (record) =>
              '${record.displayTitle} ${record.dateTimeLabel} ${record.summary ?? ''}'
                  .toLowerCase()
                  .contains(query) ||
              record.lines.any(
                (line) => '${line.displayText} ${line.displayTranslation ?? ''}'
                    .toLowerCase()
                    .contains(query),
              ),
        )
        .toList();
  }

  void toggle(TranscriptRecord record) {
    final selected = {...?widget.selected};
    if (!selected.remove(record.id)) selected.add(record.id);
    widget.onSelect?.call(selected);
  }

  /// One transcript: the whole row opens it, and what else can be done
  /// with it sits at its end, behind one button where the row is narrow.
  /// With a pointer the buttons show as it passes over the row. While
  /// records are being picked, the row picks instead, with a box at its
  /// start.
  Widget recordRow(
    TranscriptRecord record,
    bool compact, {
    bool first = false,
  }) {
    final editable = live.canEditRecord(record);
    final summarizing = live.updatingRecordId == record.id;
    final selecting = widget.selected != null;
    final picked = selecting && widget.selected!.contains(record.id);
    // A transcript without text has nothing to export.
    final exportable = record.lines.isNotEmpty;
    final pointer = const {
      TargetPlatform.windows,
      TargetPlatform.macOS,
      TargetPlatform.linux,
    }.contains(Theme.of(context).platform);
    // Hidden buttons take no taps, so a touch there opens the row.
    Widget actions(bool shown) => IgnorePointer(
      ignoring: pointer && !shown && !summarizing,
      child: AnimatedOpacity(
        opacity: !pointer || shown || summarizing ? 1 : 0,
        duration: AltMotion.reduced(context) ? AltMotion.fade : AltMotion.quick,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (record.needsSummary)
              IconButton(
                key: ValueKey('summarize-${record.id}'),
                tooltip: t('generateSummary'),
                onPressed: editable && record.lines.isNotEmpty
                    ? () => generateRecordSummary(record)
                    : null,
                icon: summarizing
                    ? const AltLoading(size: AltIconSize.control)
                    : const Icon(
                        AltIcons.autoAwesome,
                        size: AltIconSize.control,
                      ),
              ),
            IconButton(
              key: ValueKey('rename-${record.id}'),
              tooltip: t('renameTitle'),
              onPressed: editable ? () => renameRecord(record) : null,
              icon: const Icon(AltIcons.edit, size: AltIconSize.control),
            ),
            IconButton(
              key: ValueKey('delete-${record.id}'),
              tooltip: t('deleteRecord'),
              onPressed: editable ? () => deleteRecord(record) : null,
              icon: const Icon(AltIcons.delete, size: AltIconSize.control),
            ),
          ],
        ),
      ),
    );
    final more = summarizing
        ? const Padding(
            padding: EdgeInsets.all(10),
            child: AltLoading(size: AltIconSize.control),
          )
        : PopupMenuButton<String>(
            key: ValueKey('more-${record.id}'),
            tooltip: t('moreActions'),
            enabled: editable,
            icon: const Icon(AltIcons.moreVert, size: AltIconSize.control),
            onSelected: (action) => switch (action) {
              'summary' => generateRecordSummary(record),
              'rename' => renameRecord(record),
              _ => deleteRecord(record),
            },
            itemBuilder: (_) => [
              if (record.needsSummary && record.lines.isNotEmpty)
                PopupMenuItem(
                  value: 'summary',
                  child: Text(t('generateSummary')),
                ),
              PopupMenuItem(value: 'rename', child: Text(t('renameTitle'))),
              PopupMenuItem(value: 'delete', child: Text(t('deleteRecord'))),
            ],
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!first)
          Divider(
            height: 1,
            thickness: 1,
            indent: altRowBleed,
            endIndent: altRowBleed,
            color: colors.hairlineTone,
          ),
        AltHover(
          builder: (context, shown) => Material(
            color: picked ? colors.selectedTone : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              hoverColor: colors.hoverTone,
              highlightColor: colors.pressedTone,
              onTap: !selecting
                  ? () => showRecord(record)
                  : exportable
                  ? () => toggle(record)
                  : null,
              onLongPress: !selecting && exportable && widget.onSelect != null
                  ? () => toggle(record)
                  : null,
              child: Padding(
                padding: EdgeInsetsDirectional.fromSTEB(
                  altRowBleed,
                  altRowPadding,
                  compact ? AltGap.xs : AltGap.s,
                  altRowPadding,
                ),
                child: Row(
                  children: [
                    AltReveal(
                      axis: Axis.horizontal,
                      child: selecting
                          ? Padding(
                              padding: const EdgeInsetsDirectional.only(
                                end: AltGap.s,
                              ),
                              child: Checkbox(
                                key: ValueKey('select-${record.id}'),
                                semanticLabel: record.displayTitle,
                                value: picked,
                                onChanged: exportable
                                    ? (_) => toggle(record)
                                    : null,
                              ),
                            )
                          : null,
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            record.displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: text.bodyLarge,
                          ),
                          Text(
                            recordLine(record, widget.english),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: text.bodyMedium?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (!selecting) ...[
                      const SizedBox(width: AltGap.s),
                      compact ? more : actions(shown),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// The library as slivers: only the rows in view are built, however
  /// many transcripts there are.
  Widget libraryPage() {
    final query = widget.query.trim().toLowerCase();
    final records = matching(query);
    // A phone's row has room for the title and one button.
    final compact = MediaQuery.sizeOf(context).width < 600;
    // A transcript that is saved or deleted makes or gives up its room;
    // while a search narrows the list, rows only come and go.
    final moving = query == shownQuery;
    shownQuery = query;
    const gap = SliverToBoxAdapter(child: SizedBox(height: AltGap.l));
    return SliverMainAxisGroup(
      slivers: [
        if (live.records.isNotEmpty) ...[
          SliverToBoxAdapter(
            child: Row(
              children: [
                Expanded(child: searchField()),
                if (widget.onSelect != null) ...[
                  const SizedBox(width: 8),
                  selectButton(records),
                ],
              ],
            ),
          ),
          gap,
          AltFlow.sliver(
            animate: moving,
            items: [
              for (final (i, record) in records.indexed)
                AltFlowItem(
                  ValueKey(record.id),
                  (_) => recordRow(record, compact, first: i == 0),
                ),
            ],
          ),
        ],
        if (live.records.isEmpty)
          SliverToBoxAdapter(
            child: pageEmptyState(
              context,
              AltIcons.history,
              t('emptyLibrary'),
              FilledButton.tonalIcon(
                style: FilledButton.styleFrom(minimumSize: const Size(160, 56)),
                onPressed: widget.onTranscribe,
                icon: const Icon(AltIcons.add),
                label: Text(t('transcribe')),
              ),
            ),
          ),
        if (live.records.isNotEmpty && records.isEmpty) ...[
          gap,
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(AltGap.xxl),
              child: Text(
                t('noSearchResults'),
                textAlign: TextAlign.center,
                style: text.bodyLarge?.copyWith(color: colors.onSurfaceVariant),
              ),
            ),
          ),
        ],
      ],
    );
  }

  /// Starts picking records; then picks all that are shown, or none of
  /// them, so a search can gather what belongs together.
  Widget selectButton(List<TranscriptRecord> shown) {
    final selected = widget.selected;
    final ids = {
      for (final record in shown)
        if (record.lines.isNotEmpty) record.id,
    };
    final all = selected != null && ids.isNotEmpty && selected.containsAll(ids);
    return TextButton(
      key: const Key('select-records'),
      onPressed: selected == null
          ? () => widget.onSelect!({})
          : ids.isEmpty
          ? null
          : () => widget.onSelect!(
              all ? selected.difference(ids) : selected.union(ids),
            ),
      child: Text(
        t(
          selected == null
              ? 'selectRecords'
              : all
              ? 'selectNone'
              : 'selectAll',
        ),
      ),
    );
  }

  Widget searchField() => SizedBox(
    height: 56,
    child: TextFormField(
      key: const Key('record-search'),
      focusNode: widget.searchFocus,
      initialValue: widget.query,
      onChanged: widget.onQueryChanged,
      decoration: InputDecoration(
        hintText: t('searchRecords'),
        prefixIcon: const Icon(AltIcons.search),
        fillColor: colors.surfaceContainerHigh,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(999),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(999),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(999),
          borderSide: BorderSide(color: colors.primary),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 16,
        ),
      ),
    ),
  );
}
