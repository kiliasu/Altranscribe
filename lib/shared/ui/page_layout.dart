import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';

import 'alt_icons.dart';
import 'expressive.dart';
import 'motion.dart';
import 'tones.dart';
import 'press.dart';

/// The spacing scale. Every gap and inset on the pages is one of these
/// steps, so what belongs together stands closer than what does not.
abstract final class AltGap {
  static const xs = 4.0;
  static const s = 8.0;
  static const m = 12.0;
  static const l = 16.0;
  static const xl = 24.0;
  static const xxl = 32.0;
}

/// How far a panel's titles, rows and content stand from its edges.
const altPanelInset = 20.0;

/// Icon sizes: beside text in chips, text buttons and status lines; in a
/// button of its own; leading a row; on the Start button.
abstract final class AltIconSize {
  static const inline = 18.0;
  static const control = 20.0;
  static const lead = 24.0;
  static const hero = 32.0;
}

// Type roles, all from the theme: a page's title is headlineMedium, a
// panel's title titleMedium (pagePanelHeader), a group inside a panel or
// dialog titleSmall (pageGroupTitle), a control's label labelLarge
// (pageFieldLabel), text bodyLarge, and a secondary line bodyMedium
// (pageHint); the last two labels take onSurfaceVariant.

Widget pageStack(List<Widget> children, {double gap = AltGap.l}) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [
    for (var i = 0; i < children.length; i++) ...[
      if (i != 0) SizedBox(height: gap),
      children[i],
    ],
  ],
);

/// Corner radii, from a page's leading panel and whatever floats over the
/// page, through the other panels, down to what sits inside one.
const altHeroRadius = 28.0;
const altPanelRadius = 20.0;
const altInnerRadius = 16.0;

Widget pagePanel(
  BuildContext context,
  Widget child, {
  double radius = altPanelRadius,
  EdgeInsets padding = EdgeInsets.zero,
  Color? color,
}) => Material(
  color: color ?? Theme.of(context).colorScheme.surfaceContainerLow,
  borderRadius: BorderRadius.circular(radius),
  clipBehavior: Clip.antiAlias,
  child: Padding(padding: padding, child: child),
);

Widget pageColumns(
  BuildContext context,
  Widget first,
  Widget second, {
  int firstFlex = 1,
  int secondFlex = 1,
}) => MediaQuery.sizeOf(context).width < 840
    ? pageStack([first, second])
    : IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(flex: firstFlex, child: first),
            const SizedBox(width: AltGap.l),
            Expanded(flex: secondFlex, child: second),
          ],
        ),
      );

Widget pageHint(BuildContext context, String value) => Text(
  value,
  style: Theme.of(context).textTheme.bodyMedium
      ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
);

/// A panel's title, with a text button at its end where it has one. The
/// title stands [altPanelInset] from the panel's top and start edges either
/// way; the button's own padding takes the place of the rest of the inset.
Widget pagePanelHeader(BuildContext context, String title, {Widget? action}) =>
    Padding(
      padding: EdgeInsetsDirectional.fromSTEB(
        altPanelInset,
        AltGap.m,
        action == null ? altPanelInset : AltGap.s,
        0,
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 40),
        child: Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            ?action,
          ],
        ),
      ),
    );

/// The title of a group of controls inside a panel or a dialog.
Widget pageGroupTitle(BuildContext context, String value) =>
    Text(value, style: Theme.of(context).textTheme.titleSmall);

/// The label above a control that has none of its own.
Widget pageFieldLabel(BuildContext context, String value) => Text(
  value,
  style: Theme.of(context).textTheme.labelLarge
      ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
);

/// A slider's name, with its current value at the other end.
Widget pageSliderLabel(BuildContext context, String label, String value) =>
    Padding(
      padding: const EdgeInsets.only(top: AltGap.s),
      child: Row(
        children: [
          Expanded(child: pageFieldLabel(context, label)),
          Text(
            value,
            style: Theme.of(context).textTheme.labelLarge
                ?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ],
      ),
    );

/// One line of state under an action: an icon, a few words and, where the
/// state can be settled from here, a button. A problem takes the error
/// colour. Lines keep one height with or without their button, so nothing
/// below them moves as it comes and goes.
class AltStatusLine extends StatelessWidget {
  const AltStatusLine({
    super.key,
    required this.message,
    this.icon,
    this.leading,
    this.tint,
    this.problem = false,
    this.action,
    this.centred = true,
  });
  final String message;

  /// Under a button the line is centred; inside a row it starts where the
  /// row's text does.
  final bool centred;
  final IconData? icon;

  /// Stands in place of the icon, as a spinner does while it waits.
  final Widget? leading;
  final Color? tint;
  final bool problem;
  final Widget? action;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 28),
      child: Row(
        mainAxisAlignment: centred
            ? MainAxisAlignment.center
            : MainAxisAlignment.start,
        mainAxisSize: centred ? MainAxisSize.max : MainAxisSize.min,
        children: [
          // A little higher than the middle, where the eye puts the middle
          // of a line of text.
          Padding(
            padding: const EdgeInsets.only(bottom: 1),
            child:
                leading ??
                Icon(
                  icon,
                  size: AltIconSize.inline,
                  color:
                      tint ??
                      (problem ? colors.error : colors.onSurfaceVariant),
                ),
          ),
          const SizedBox(width: AltGap.s),
          Flexible(
            child: Text(
              message,
              textAlign: centred ? TextAlign.center : TextAlign.start,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: problem ? colors.error : colors.onSurfaceVariant,
              ),
            ),
          ),
          if (action != null) ...[const SizedBox(width: AltGap.xs), action!],
        ],
      ),
    );
  }
}

Widget pageEmptyState(
  BuildContext context,
  IconData icon,
  String title,
  Widget action,
) => Padding(
  padding: EdgeInsets.fromLTRB(
    AltGap.l,
    (MediaQuery.sizeOf(context).height * .2).clamp(48, 240),
    AltGap.l,
    AltGap.xxl + AltGap.l,
  ),
  child: Column(
    children: [
      AltBlob(
        icon: icon,
        size: 96,
        iconSize: 44,
        background: Theme.of(context).colorScheme.fieldTone,
        foreground: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
      const SizedBox(height: AltGap.xl),
      Text(
        title,
        style: Theme.of(context).textTheme.headlineSmall,
        textAlign: TextAlign.center,
      ),
      const SizedBox(height: AltGap.l),
      action,
    ],
  ),
);

/// A row that opens a setting: what it is above what it is set to, and a
/// chevron for the way in. Without a value the name stands alone.
class AltEntryRow extends StatelessWidget {
  const AltEntryRow({
    super.key,
    required this.icon,
    required this.title,
    this.value,
    required this.onTap,
    this.footer,
  });
  final IconData icon;
  final String title;
  final String? value;
  final VoidCallback? onTap;

  /// Something that belongs to the value, such as a download's progress.
  final Widget? footer;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return AltTap(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          altPanelInset,
          10,
          AltGap.m,
          10,
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Row(
            children: [
              Icon(
                icon,
                size: AltIconSize.lead,
                color: colors.onSurfaceVariant,
              ),
              const SizedBox(width: AltGap.l),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (value == null)
                      Text(title, style: text.bodyLarge)
                    else ...[
                      Text(
                        title,
                        style: text.labelMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      Text(value!, style: text.bodyLarge),
                    ],
                    ?footer,
                  ],
                ),
              ),
              const SizedBox(width: AltGap.s),
              Icon(AltIcons.chevronRight, color: colors.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );
  }
}

/// Settings that stay folded away until they are wanted. The title opens
/// and closes them; they also open by themselves once [open] turns true,
/// as when something in them needs attention.
class AltFold extends StatefulWidget {
  const AltFold({
    super.key,
    required this.title,
    required this.children,
    this.open = false,
    this.bleed = true,
  });
  final String title;
  final List<Widget> children;
  final bool open;

  /// Reaching past the text as rows do; off inside something already set
  /// on the text, as a transcript line.
  final bool bleed;
  @override
  State<AltFold> createState() => _AltFoldState();
}

class _AltFoldState extends State<AltFold> {
  late bool open =
      (PageStorage.maybeOf(context)?.readState(context) as bool?) ??
      widget.open;

  void toggle() {
    setState(() => open = !open);
    PageStorage.maybeOf(context)?.writeState(context, open);
  }

  @override
  void didUpdateWidget(AltFold old) {
    super.didUpdateWidget(old);
    if (widget.open && !old.open) open = true;
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          expanded: open,
          child: AltTap(
            onTap: toggle,
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: widget.bleed ? altRowBleed : 0,
                vertical: 10,
              ),
              child: Row(
                children: [
                  Expanded(child: pageGroupTitle(context, widget.title)),
                  AnimatedRotation(
                    turns: open ? .5 : 0,
                    duration: AltMotion.reduced(context)
                        ? Duration.zero
                        : AltMotion.quick,
                    curve: AltMotion.quickCurve,
                    child: Icon(
                      AltIcons.expandMore,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        AltReveal(
          child: open
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(height: AltGap.xs),
                    // Rows reach past the text as the title row does.
                    for (final child in widget.children)
                      !widget.bleed || altBleeds(child)
                          ? child
                          : pageInset(child),
                  ],
                )
              : null,
        ),
      ],
    );
  }
}

/// The width of what is read on a page: one column, centred right of the
/// sidebar, with titles, rows and text on its left edge.
const altContentWidth = 720.0;

/// How far a row's hover and selection reach past the text on each side,
/// so the fill is wider than what it holds.
const altRowBleed = 12.0;

/// The room above and below a row's text, which a block standing among
/// rows keeps as well.
const altRowPadding = 10.0;

/// A page's content in the column, with room for rows to reach past it.
Widget pageColumn(Widget child) => Align(
  alignment: Alignment.topCenter,
  child: ConstrainedBox(
    constraints: const BoxConstraints(
      maxWidth: altContentWidth + 2 * altRowBleed,
    ),
    child: child,
  ),
);

/// Content that is not a row, set on the column's text edge.
Widget pageInset(Widget child) => Padding(
  padding: const EdgeInsets.symmetric(horizontal: altRowBleed),
  child: child,
);

/// Something that stands in a section as a row does: on the rows' edges,
/// with the rows' room above and below, so the gaps read the same.
Widget pageBlock(Widget child) => Padding(
  padding: const EdgeInsets.symmetric(
    horizontal: altRowBleed,
    vertical: altRowPadding,
  ),
  child: child,
);

/// Builds its child knowing whether the pointer is over it or focus is
/// within it, for what shows only then, such as a row's actions.
class AltHover extends StatefulWidget {
  const AltHover({super.key, required this.builder});
  final Widget Function(BuildContext context, bool active) builder;
  @override
  State<AltHover> createState() => _AltHoverState();
}

class _AltHoverState extends State<AltHover> {
  bool hovered = false;
  bool focused = false;
  @override
  Widget build(BuildContext context) => Listener(
    // A touch has no hover: pressing shows what passing over would, and
    // it stays shown, as there is no leaving to hide it again.
    onPointerDown: (event) {
      if (event.kind == PointerDeviceKind.touch && !hovered) {
        setState(() => hovered = true);
      }
    },
    child: MouseRegion(
      onEnter: (_) => setState(() => hovered = true),
      onExit: (_) => setState(() => hovered = false),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: (value) => setState(() => focused = value),
        child: widget.builder(context, hovered || focused),
      ),
    ),
  );
}

/// The title over a group of rows: small, set apart by weight, not colour.
TextStyle? pageSectionStyle(BuildContext context) =>
    Theme.of(context).textTheme.labelLarge?.copyWith(
      fontSize: 13,
      height: 20 / 13,
      fontWeight: FontWeight.w600,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );

/// A group of rows on the page's surface, without a card around it: a
/// What a section draws hairlines between: its rows of any kind.
abstract interface class AltRowLike {}

/// Rows with a hairline between one and the next, and nothing around them:
/// a section without a title, as in a dialog.
class AltRows extends StatelessWidget {
  const AltRows({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => AltSection(children: children);
}

/// A dialog's body, laid out as the pages are: rows reach the dialog's
/// 12 px padding and the rest lines up with their text. The dialog's own
/// content padding is 12 px at the sides for it.
Widget altDialogBody(List<Widget> children) => Column(
  mainAxisSize: MainAxisSize.min,
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [
    for (final child in children) altBleeds(child) ? child : pageInset(child),
  ],
);

/// The content padding a dialog with [altDialogBody] has.
const altDialogPadding = EdgeInsets.fromLTRB(12, 16, 12, 8);

/// Whether [child] reaches past the text column as rows do, or sits on it.
bool altBleeds(Widget child) =>
    child is AltRowLike ||
    child is AltSection ||
    child is AltRows ||
    // A group of radio rows.
    child is RadioGroup ||
    (child is AltFold && child.bleed);

/// title with what can be done to the group at its end, then the rows,
/// with a hairline between one row and the next.
class AltSection extends StatelessWidget {
  const AltSection({
    super.key,
    this.title,
    this.action,
    required this.children,
  });
  final String? title;
  final Widget? action;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) {
    final hairline = Divider(
      height: 1,
      thickness: 1,
      indent: altRowBleed,
      endIndent: altRowBleed,
      color: Theme.of(context).colorScheme.hairlineTone,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (title != null)
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(
              altRowBleed,
              0,
              0,
              AltGap.xs,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 32),
              // The action keeps to the title's line while there is room
              // for both, and moves under the title where there is not.
              child: action == null
                  ? Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: Text(title!, style: pageSectionStyle(context)),
                    )
                  : Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: AltGap.s,
                      children: [
                        Text(title!, style: pageSectionStyle(context)),
                        action!,
                      ],
                    ),
            ),
          ),
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0 &&
              children[i - 1] is AltRowLike &&
              children[i] is AltRowLike)
            hairline,
          children[i],
        ],
      ],
    );
  }
}

/// One setting or entry: its name at the start, what it is set to under
/// the name, and its control at the end, or a chevron where the row opens
/// something. Where the control needs the width, as a segmented control
/// on a phone, the name stands above it instead.
class AltRow extends StatelessWidget implements AltRowLike {
  const AltRow({
    super.key,
    required this.name,
    this.value,
    this.control,
    this.onTap,
    this.footer,
    this.stacked = false,
  });
  final String name;
  final String? value;
  final Widget? control;
  final VoidCallback? onTap;

  /// Something that belongs under the value, such as a download's progress.
  final Widget? footer;
  final bool stacked;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final label = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(name, style: text.bodyLarge),
        if (value != null)
          Text(
            value!,
            style: text.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
          ),
      ],
    );
    final line = stacked && control != null
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              label,
              const SizedBox(height: AltGap.s),
              control!,
            ],
          )
        : Row(
            children: [
              Expanded(child: label),
              if (control != null) ...[
                const SizedBox(width: AltGap.l),
                control!,
              ] else if (onTap != null) ...[
                const SizedBox(width: AltGap.s),
                Icon(
                  AltIcons.chevronRight,
                  size: AltIconSize.control,
                  color: colors.onSurfaceVariant,
                ),
              ],
            ],
          );
    // What belongs under the row runs beneath it, so the control or
    // chevron stays level with the name.
    final content = footer == null
        ? line
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [line, footer!],
          );
    final body = Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: altRowBleed,
        vertical: altRowPadding,
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 32),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: content,
        ),
      ),
    );
    if (onTap == null) return body;
    return AltTap(onTap: onTap, child: body);
  }
}
