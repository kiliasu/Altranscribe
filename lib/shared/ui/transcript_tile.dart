import 'package:altranscribe/data/models/transcript_record.dart';

import 'package:material_ui/material_ui.dart';

import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/shared/ui/alt_icons.dart';
import 'package:altranscribe/data/services/transcription/transcript_assembler.dart';

import 'package:altranscribe/shared/ui/page_layout.dart';
import 'package:altranscribe/shared/ui/motion.dart';
import 'package:altranscribe/shared/ui/streaming_text.dart';
import 'package:altranscribe/app/l10n/localized_issue.dart';

class TranscriptTile extends StatelessWidget {
  const TranscriptTile({
    super.key,
    required this.line,
    required this.english,
    this.compact = false,
    this.captionSize = 22,
    this.highlight = false,
    this.awaitingTranslation = false,
    this.animateTranslation = true,
    this.streaming = false,
    this.emphasis = 1,
  });
  final TranscriptLine line;
  final bool english;
  final bool compact;
  final double captionSize;
  final bool highlight;
  final bool animateTranslation;

  /// The line is still being recognized or translated in a live session:
  /// what each new result adds fades in.
  final bool streaming;

  /// How strongly the line reads, from 1 down to a receded earlier line.
  /// The text fades rather than the whole row, so no layer is needed.
  final double emphasis;

  /// The session will translate this line once its text is final. Its
  /// translation space is held from the first word, so the tile does not
  /// grow and shrink as the line moves from recognition to translation.
  final bool awaitingTranslation;
  String t(String key) => strings[key]![english ? 1 : 0];
  String issue(String value) => localizedIssue(value, english);
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final motion =
        !animateTranslation || MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : AltMotion.quick;
    Color fade(Color color) =>
        emphasis >= 1 ? color : color.withValues(alpha: color.a * emphasis);
    final body = text.bodyLarge!.copyWith(
      fontSize: compact ? 16 : captionSize,
      height: compact ? 1.5 : 1.45,
      letterSpacing: compact ? .5 : .2,
      color: fade(text.bodyLarge!.color ?? colors.onSurface),
    );
    final status = line.transcriptionStatus;
    // Passing states are shown in the header, where they take no extra room.
    final settling = status == 'partial' || status == 'streamed';
    final translated = line.displayTranslation?.trim().isNotEmpty == true;
    // Said in the target language already, the words are there once.
    final once = line.once;
    final translating =
        !translated &&
        (line.translationStatus == 'pending' ||
            (awaitingTranslation && line.translationStatus == 'none'));
    final review = line.translationStatus == 'unaligned' && once == null;
    // 'streamed' retains the absence of a provider receipt on disk.
    // It is not an outstanding job once both texts have been saved.
    final received = line.continuous && translated && !line.timingEstimated;
    // Also keep the guidance on older continuous streams and the
    // untimed fallback. There is no need for a paragraph on every row.
    final detail = !received || review || once != null
        ? null
        : switch (status) {
            'streamed' => t('cloudStreamSaved'),
            'done' => t('cloudContinuous'),
            _ => null,
          };
    final tag = status == 'partial'
        ? t('tagRecognizing')
        : review
        ? t('tagReview')
        : status == 'streamed' && !received
        ? t('tagUnconfirmed')
        : translating
        ? t(
            line.translationStatus == 'pending'
                ? 'tagTranslating'
                : 'tagTranslationQueued',
          )
        : null;
    final origin = t(
      line.source == 'file'
          ? 'file'
          : line.source == 'system'
          ? 'systemAudio'
          : 'microphone',
    );
    final time =
        '${line.timingEstimated ? '≈ ' : ''}${Duration(milliseconds: line.startMs).toString().split('.').first}';
    final label = text.labelMedium?.copyWith(
      color: fade(colors.onSurfaceVariant),
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    // With a translation beside it, the line's own text steps back and the
    // translation is what reads first; alone, it is the text itself.
    final paired =
        once == null && (translated || translating || awaitingTranslation);
    final source = paired
        ? body.copyWith(color: fade(colors.onSurfaceVariant))
        : body;
    final Widget translation = translated
        ? StreamingText(
            key: const ValueKey('translation'),
            readableTranscript(line.displayTranslation!),
            active: streaming,
            style: body.copyWith(
              fontWeight: FontWeight.w500,
              color: fade(colors.onSurface),
            ),
          )
        : TranslationPlaceholder(
            key: const Key('translation-placeholder'),
            source: readableTranscript(line.displayText),
            style: body,
            color: fade(colors.onSurface.withValues(alpha: .07)),
            label: t('translating'),
          );
    final header = Text.rich(
      TextSpan(
        children: [
          // Without its icon, the line names its source.
          if (compact) ...[
            TextSpan(text: origin),
            const WidgetSpan(child: SizedBox(width: 10)),
          ],
          TextSpan(text: time),
          if (tag != null) ...[
            const WidgetSpan(child: SizedBox(width: 10)),
            TextSpan(
              text: tag,
              style: TextStyle(color: fade(colors.onSurface)),
            ),
          ],
        ],
      ),
      key: const Key('transcript-status'),
      semanticsLabel: [origin, time, ?tag].join(' '),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: label,
    );
    return AnimatedContainer(
      duration: motion == Duration.zero ? Duration.zero : AltMotion.content,
      curve: AltMotion.contentCurve,
      padding: compact
          ? EdgeInsets.zero
          : const EdgeInsets.symmetric(horizontal: altRowBleed, vertical: 16),
      decoration: BoxDecoration(
        color: highlight
            ? colors.surfaceContainerLow
            : colors.surfaceContainerLow.withValues(alpha: 0),
        borderRadius: BorderRadius.circular(AltRadius.panel),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (!compact) ...[
                Icon(
                  line.source == 'file'
                      ? AltIcons.audioFile
                      : line.source == 'system'
                      ? AltIcons.volumeUp
                      : AltIcons.mic,
                  size: 16,
                  color: fade(colors.onSurfaceVariant),
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: detail == null
                    ? header
                    : Tooltip(message: detail, child: header),
              ),
              if (review && status != 'partial')
                Tooltip(
                  message: t('cloudAlignmentReview'),
                  child: Icon(AltIcons.info, size: 16, color: label?.color),
                ),
            ],
          ),
          SizedBox(height: compact ? 4 : 8),
          if (line.timingEstimated && line.continuous)
            pageHint(context, t('cloudTimedGroups')),
          if (status != 'done' && !settling)
            pageHint(context, t('cloudPartialSaved')),
          StreamingText(
            readableTranscript(once ?? line.displayText),
            style: source,
            active: streaming,
          ),
          if (paired) ...[
            SizedBox(height: compact ? 4 : 8),
            // The placeholder is sized like the text that replaces it; any
            // difference that remains is animated rather than jumped. With
            // reduced motion the switch is immediate.
            if (motion == Duration.zero)
              Opacity(
                opacity: translated || translating ? 1 : 0,
                child: translation,
              )
            else
              AnimatedSize(
                duration: motion,
                curve: AltMotion.quickCurve,
                alignment: Alignment.topLeft,
                child: AnimatedSwitcher(
                  duration: motion,
                  layoutBuilder: (current, previous) => Stack(
                    alignment: Alignment.topLeft,
                    children: [...previous, ?current],
                  ),
                  child: translation,
                ),
              ),
          ],
          // Joined sentences keep their fragments in the original text, one
          // per line.
          if (line.textEdits.isNotEmpty ||
              line.translationEdits.isNotEmpty ||
              line.originalSegments.isNotEmpty)
            AltFold(
              key: PageStorageKey(line),
              title: t('viewOriginals'),
              bleed: false,
              children: [
                // Its own storage key keeps the texts' scroll state apart from
                // the tile's expanded state.
                Column(
                  key: const PageStorageKey('originals'),
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(line.text),
                    if (line.translation != null &&
                        line.translationEdits.isNotEmpty)
                      SelectableText(line.translation!),
                    for (final edit in [
                      ...line.textEdits,
                      ...line.translationEdits,
                    ])
                      Padding(
                        padding: const EdgeInsets.only(top: AltGap.s),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('${edit.from} → ${edit.to}'),
                            Text(
                              t(
                                edit.evidence == 'glossary'
                                    ? 'glossaryEvidence'
                                    : 'repeatedEvidence',
                              ),
                              style: text.bodySmall?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ],
            ),
          if (line.translationStatus == 'interrupted')
            pageHint(context, t('translationInterrupted')),
          if (line.translationStatus == 'failed') ...[
            const SizedBox(height: 8),
            Text(
              '${t('translationFailed')}${line.translationError == null ? '' : '\n${issue(line.translationError!)}'}',
              style: text.bodySmall?.copyWith(color: colors.error),
            ),
          ],
        ],
      ),
    );
  }
}

/// Rounded bars standing in for a translation, one per line the source takes
/// at this width, so the translation usually replaces them without resizing.
class TranslationPlaceholder extends StatelessWidget {
  const TranslationPlaceholder({
    super.key,
    required this.source,
    required this.style,
    required this.color,
    required this.label,
  });
  final String source;
  final TextStyle style;
  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final painter = TextPainter(
        text: TextSpan(text: source, style: style),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout(maxWidth: constraints.maxWidth);
      final lines = painter.computeLineMetrics().length.clamp(1, 4);
      final lineHeight = painter.preferredLineHeight;
      painter.dispose();
      return Semantics(
        label: label,
        container: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < lines; i++)
              SizedBox(
                height: lineHeight,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: FractionallySizedBox(
                    widthFactor: i == lines - 1 ? .55 : .92,
                    child: Container(
                      height: lineHeight * .5,
                      decoration: BoxDecoration(
                        color: color,
                        borderRadius: BorderRadius.circular(6),
                      ),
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
