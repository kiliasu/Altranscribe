import 'package:material_ui/material_ui.dart';

import 'alt_icons.dart';
import 'expressive.dart';
import 'motion.dart';

Widget pageStack(List<Widget> children, {double gap = 16}) => Column(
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
            const SizedBox(width: 16),
            Expanded(flex: secondFlex, child: second),
          ],
        ),
      );

Widget pageHint(BuildContext context, String value) => Text(
  value,
  style: Theme.of(context).textTheme.bodyMedium
      ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
);

Widget pageEmptyState(
  BuildContext context,
  IconData icon,
  String title,
  Widget action,
) => Padding(
  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 48),
  child: Column(
    children: [
      AltBlob(
        icon: icon,
        size: 96,
        iconSize: 44,
        background: Theme.of(context).colorScheme.secondaryContainer,
        foreground: Theme.of(context).colorScheme.onSecondaryContainer,
      ),
      const SizedBox(height: 20),
      Text(
        title,
        style: Theme.of(context).textTheme.headlineSmall,
        textAlign: TextAlign.center,
      ),
      const SizedBox(height: 16),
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
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(20, 10, 12, 10),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Row(
            children: [
              Icon(icon, size: 24, color: colors.onSurfaceVariant),
              const SizedBox(width: 16),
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
              const SizedBox(width: 8),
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
  });
  final String title;
  final List<Widget> children;
  final bool open;
  @override
  State<AltFold> createState() => _AltFoldState();
}

class _AltFoldState extends State<AltFold> {
  late bool open = widget.open;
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
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => open = !open),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.title,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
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
                  children: [const SizedBox(height: 4), ...widget.children],
                )
              : null,
        ),
      ],
    );
  }
}
