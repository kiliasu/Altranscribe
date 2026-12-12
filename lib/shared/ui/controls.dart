import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'alt_icons.dart';
import 'motion.dart';
import 'page_layout.dart';
import 'press.dart';
import 'tones.dart';

/// A switch drawn for this app: a 40 by 24 track, ink when on and a shade
/// of ink when off, with an 18 px disc that slides from end to end. No
/// outline, no growing thumb, no halo; the keyboard gets the focus ring.
class AltSwitch extends StatefulWidget {
  const AltSwitch({super.key, required this.value, required this.onChanged});
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  State<AltSwitch> createState() => _AltSwitchState();
}

class _AltSwitchState extends State<AltSwitch> {
  bool hovered = false;
  bool focused = false;

  bool get enabled => widget.onChanged != null;
  void toggle() => widget.onChanged?.call(!widget.value);

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final on = widget.value;
    final track = on
        ? colors.onSurface
        : colors.onSurface.withValues(alpha: hovered && enabled ? .3 : .22);
    final thumb = on
        ? colors.surface
        : dark
        ? colors.onSurface
        : colors.surfaceContainerLowest;
    final duration = AltMotion.reduced(context)
        ? Duration.zero
        : const Duration(milliseconds: 150);
    return Semantics(
      toggled: on,
      enabled: enabled,
      onTap: enabled ? toggle : null,
      child: FocusableActionDetector(
        enabled: enabled,
        mouseCursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
        onShowHoverHighlight: (value) => setState(() => hovered = value),
        onShowFocusHighlight: (value) => setState(() => focused = value),
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              toggle();
              return null;
            },
          ),
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? toggle : null,
          child: Padding(
            // A little more to aim at than the track itself.
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
            child: AltFocusRing(
              visible: focused && enabled,
              borderRadius: BorderRadius.circular(12),
              child: AnimatedOpacity(
                opacity: enabled ? 1 : .38,
                duration: duration,
                child: AnimatedContainer(
                  duration: duration,
                  curve: Curves.easeOut,
                  width: 40,
                  height: 24,
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: track,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: AnimatedAlign(
                    duration: duration,
                    curve: Curves.easeOut,
                    alignment: on
                        ? AlignmentDirectional.centerEnd
                        : AlignmentDirectional.centerStart,
                    child: AnimatedContainer(
                      duration: duration,
                      width: 18,
                      height: 18,
                      decoration: BoxDecoration(
                        color: thumb,
                        shape: BoxShape.circle,
                        boxShadow: dark
                            ? null
                            : const [
                                BoxShadow(
                                  color: Color(0x29000000),
                                  blurRadius: 2,
                                  offset: Offset(0, 1),
                                ),
                              ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A row with a switch at its end: the whole row turns it, as a setting's
/// row should.
class AltSwitchRow extends StatelessWidget implements AltRowLike {
  const AltSwitchRow({
    super.key,
    required this.name,
    this.value,
    required this.on,
    required this.onChanged,
    this.switchKey,
  });
  final String name;

  /// What it does, under the name.
  final String? value;
  final bool on;
  final ValueChanged<bool>? onChanged;

  /// The switch's own key, for tests that read it.
  final Key? switchKey;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final enabled = onChanged != null;
    // One node for a screen reader: the name, the state and the tap.
    return MergeSemantics(
      child: AltTap(
        onTap: enabled ? () => onChanged!(!on) : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      name,
                      style: text.bodyLarge?.copyWith(
                        color: enabled
                            ? null
                            : colors.onSurface.withValues(alpha: .38),
                      ),
                    ),
                    if (value != null)
                      Text(
                        value!,
                        style: text.bodyMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 16),
              ExcludeFocus(
                child: AltSwitch(
                  key: switchKey,
                  value: on,
                  onChanged: onChanged,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The label above a field, select or slider, and the control under it:
/// labels never float inside the control.
class AltField extends StatelessWidget {
  const AltField({super.key, required this.label, required this.child});
  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(
        label,
        style: Theme.of(context).textTheme.labelLarge
            ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
      ),
      const SizedBox(height: 6),
      child,
    ],
  );
}

/// One of the things an [AltSelect] offers.
class AltSelectItem<T> {
  const AltSelectItem(this.value, this.label);
  final T value;
  final String label;
}

/// A choice of one from a list: a quiet field that names the choice with a
/// small chevron, and a menu of paper below it with the current one ticked.
class AltSelect<T> extends StatefulWidget {
  const AltSelect({
    super.key,
    required this.value,
    required this.items,
    required this.onChanged,
    this.expand = false,
    this.display,
    this.tooltip,
  });
  final T? value;
  final List<AltSelectItem<T>> items;
  final ValueChanged<T>? onChanged;

  /// As wide as it may be, as in a dialog; otherwise as wide as its name.
  final bool expand;

  /// Draws the name in the field its own way, as the languages do while
  /// they swap.
  final Widget Function(BuildContext context, String label)? display;
  final String? tooltip;

  @override
  State<AltSelect<T>> createState() => _AltSelectState<T>();
}

class _AltSelectState<T> extends State<AltSelect<T>> {
  final menu = MenuController();
  final field = GlobalKey();
  final focus = FocusNode(debugLabel: 'AltSelect');
  final items = <FocusNode>[];
  double width = 0;

  @override
  void dispose() {
    focus.dispose();
    for (final node in items) {
      node.dispose();
    }
    super.dispose();
  }

  FocusNode item(int index) {
    while (items.length <= index) {
      items.add(FocusNode(debugLabel: 'AltSelect item'));
    }
    return items[index];
  }

  void toggle() {
    if (menu.isOpen) {
      menu.close();
      return;
    }
    // The menu is at least as wide as the field it opens from, and the
    // field holds the keyboard while it is open, so Escape closes it.
    setState(() => width = field.currentContext?.size?.width ?? 0);
    focus.requestFocus();
    menu.open();
    // The keyboard goes into the menu, onto the current choice, so the
    // arrows move through it; Escape gives it back to the field.
    final current = widget.items.indexWhere(
      (entry) => entry.value == widget.value,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && menu.isOpen && widget.items.isNotEmpty) {
        final node = item(current < 0 ? 0 : current)..requestFocus();
        final context = node.context;
        if (context != null) {
          Scrollable.ensureVisible(context, alignment: .5);
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final enabled = widget.onChanged != null;
    final label =
        widget.items
            .where((item) => item.value == widget.value)
            .firstOrNull
            ?.label ??
        '';
    final name =
        widget.display?.call(context, label) ??
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: text.bodyLarge,
        );
    Widget trigger = AltTap(
      fill: colors.fieldTone,
      focusNode: focus,
      onTap: enabled ? toggle : null,
      child: SizedBox(
        key: field,
        height: 36,
        child: Padding(
          padding: const EdgeInsetsDirectional.only(start: 12, end: 8),
          child: Row(
            mainAxisSize: widget.expand ? MainAxisSize.max : MainAxisSize.min,
            children: [
              if (widget.expand)
                Expanded(child: name)
              else
                Flexible(child: name),
              const SizedBox(width: 6),
              Icon(
                AltIcons.expandMore,
                size: 18,
                color: colors.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
    if (widget.tooltip != null) {
      trigger = Tooltip(message: widget.tooltip, child: trigger);
    }
    final anchor = MenuAnchor(
      controller: menu,
      childFocusNode: focus,
      // A click outside closes the menu alone, not the dialog under it.
      consumeOutsideTap: true,
      alignmentOffset: const Offset(0, 4),
      style: MenuStyle(
        minimumSize: WidgetStatePropertyAll(Size(width, 0)),
        maximumSize: WidgetStatePropertyAll(Size(math.max(width, 480), 320)),
      ),
      menuChildren: [
        for (final (index, entry) in widget.items.indexed)
          MenuItemButton(
            focusNode: item(index),
            onPressed: () => widget.onChanged?.call(entry.value),
            trailingIcon: entry.value == widget.value
                ? const Icon(AltIcons.check, size: 18)
                : null,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: Text(entry.label, overflow: TextOverflow.ellipsis),
            ),
          ),
      ],
      child: trigger,
    );
    return enabled ? anchor : Opacity(opacity: .5, child: anchor);
  }
}

/// A button that opens a short menu of what else can be done.
class AltMenuButton extends StatefulWidget {
  const AltMenuButton({
    super.key,
    required this.items,
    this.tooltip,
    this.icon = AltIcons.moreVert,
    this.enabled = true,
  });
  final List<(String, VoidCallback)> items;
  final String? tooltip;
  final IconData icon;
  final bool enabled;

  @override
  State<AltMenuButton> createState() => _AltMenuButtonState();
}

class _AltMenuButtonState extends State<AltMenuButton> {
  final focus = FocusNode(debugLabel: 'AltMenuButton');
  final first = FocusNode(debugLabel: 'AltMenuButton item');

  @override
  void dispose() {
    focus.dispose();
    first.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MenuAnchor(
    childFocusNode: focus,
    consumeOutsideTap: true,
    alignmentOffset: const Offset(0, 4),
    menuChildren: [
      for (final (index, (label, onTap)) in widget.items.indexed)
        MenuItemButton(
          focusNode: index == 0 ? first : null,
          onPressed: onTap,
          child: Text(label),
        ),
    ],
    builder: (context, menu, _) => IconButton(
      focusNode: focus,
      tooltip: widget.tooltip,
      onPressed: widget.enabled
          ? () {
              if (menu.isOpen) {
                menu.close();
                return;
              }
              focus.requestFocus();
              menu.open();
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && menu.isOpen) first.requestFocus();
              });
            }
          : null,
      icon: Icon(widget.icon, size: 20),
    ),
  );
}

/// One of a few things that can each be on or off, or one chosen among
/// them: a small rounded tag, outlined at rest and shaded when chosen.
class AltChoice extends StatelessWidget {
  const AltChoice({
    super.key,
    required this.label,
    required this.selected,
    required this.onSelected,
    this.icon,
  });
  final String label;
  final bool selected;
  final ValueChanged<bool>? onSelected;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final ink = selected ? colors.onSurface : colors.onSurfaceVariant;
    final enabled = onSelected != null;
    return Semantics(
      selected: selected,
      button: true,
      child: Opacity(
        opacity: enabled ? 1 : .5,
        child: AltTap(
          selected: selected,
          borderRadius: const BorderRadius.all(
            Radius.circular(AltRadius.small),
          ),
          onTap: enabled ? () => onSelected!(!selected) : null,
          child: Container(
            height: 32,
            padding: EdgeInsetsDirectional.only(
              start: icon == null ? 12 : 8,
              end: 12,
            ),
            // The edge stays, clear once chosen, so the tag keeps its size.
            decoration: BoxDecoration(
              border: Border.all(
                color: selected ? Colors.transparent : colors.hairlineTone,
              ),
              borderRadius: BorderRadius.circular(AltRadius.small),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 18, color: ink),
                  const SizedBox(width: 6),
                ],
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: ink,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Something in a list that can be taken out: a small outlined tag with
/// its icon, its name and a cross at its end.
class AltTag extends StatelessWidget {
  const AltTag({
    super.key,
    required this.label,
    required this.onRemove,
    this.icon,
    this.removeKey,
    this.removeTooltip,
  });
  final String label;
  final VoidCallback? onRemove;
  final IconData? icon;
  final Key? removeKey;
  final String? removeTooltip;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      height: 32,
      padding: EdgeInsetsDirectional.only(start: icon == null ? 12 : 8, end: 2),
      decoration: BoxDecoration(
        border: Border.all(color: colors.hairlineTone),
        borderRadius: BorderRadius.circular(AltRadius.small),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 18, color: colors.onSurfaceVariant),
            const SizedBox(width: 6),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelLarge,
            ),
          ),
          IconButton(
            tooltip: removeTooltip,
            style: IconButton.styleFrom(
              minimumSize: const Size(28, 28),
              padding: EdgeInsets.zero,
            ),
            onPressed: onRemove,
            icon: Icon(AltIcons.close, size: 16, key: removeKey),
          ),
        ],
      ),
    );
  }
}

/// One of several chosen by its tag: tags that wrap onto as many lines as
/// they need, the chosen one shaded.
class AltChoices extends StatelessWidget {
  const AltChoices({
    super.key,
    required this.labels,
    required this.selected,
    required this.onSelected,
    this.keys,
  });
  final List<String> labels;
  final int selected;
  final ValueChanged<int>? onSelected;
  final List<Key?>? keys;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 8,
    runSpacing: 8,
    children: [
      for (final (i, label) in labels.indexed)
        AltChoice(
          key: keys?[i],
          label: label,
          selected: i == selected,
          onSelected: onSelected == null ? null : (_) => onSelected!(i),
        ),
    ],
  );
}

/// One choice among several in a list: its radio at the start, a name and
/// what it is beneath, an action at the end, and the whole row choosing.
/// It belongs inside a [RadioGroup].
class AltRadioRow<T> extends StatelessWidget implements AltRowLike {
  const AltRadioRow({
    super.key,
    required this.value,
    required this.title,
    this.subtitle,
    this.trailing,
    this.enabled = true,
  });
  final T value;
  final Widget title;
  final Widget? subtitle;
  final Widget? trailing;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final group = RadioGroup.maybeOf<T>(context);
    final chosen = group?.groupValue == value;
    final ink = enabled
        ? colors.onSurface
        : colors.onSurface.withValues(alpha: .38);
    final row = AltTap(
      onTap: enabled && group != null ? () => group.onChanged(value) : null,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(2, 6, 12, 6),
        child: Row(
          children: [
            ExcludeFocus(
              child: trailing == null
                  ? Radio<T>(value: value, enabled: enabled)
                  : ExcludeSemantics(
                      child: Radio<T>(value: value, enabled: enabled),
                    ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  DefaultTextStyle.merge(
                    style: text.bodyLarge?.copyWith(color: ink),
                    child: title,
                  ),
                  if (subtitle != null)
                    DefaultTextStyle.merge(
                      style: text.bodyMedium?.copyWith(
                        color: enabled
                            ? colors.onSurfaceVariant
                            : colors.onSurfaceVariant.withValues(alpha: .38),
                      ),
                      child: subtitle!,
                    ),
                ],
              ),
            ),
            if (trailing != null) ...[const SizedBox(width: 8), trailing!],
          ],
        ),
      ),
    );
    // One node for a screen reader: the name, the state and the tap; a
    // row with its own buttons keeps them as nodes of their own.
    return trailing == null
        ? MergeSemantics(child: row)
        : Semantics(
            container: true,
            checked: chosen,
            inMutuallyExclusiveGroup: true,
            enabled: enabled,
            child: row,
          );
  }
}

/// A row with a box at its start, the whole row ticking it.
class AltCheckRow extends StatelessWidget implements AltRowLike {
  const AltCheckRow({
    super.key,
    required this.title,
    required this.value,
    required this.onChanged,
    this.boxKey,
  });
  final Widget title;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final Key? boxKey;

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: AltTap(
      onTap: onChanged == null ? null : () => onChanged!(!value),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(2, 4, 12, 4),
        child: Row(
          children: [
            ExcludeFocus(
              child: Checkbox(
                key: boxKey,
                value: value,
                onChanged: onChanged == null
                    ? null
                    : (v) => onChanged!(v ?? false),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: DefaultTextStyle.merge(
                style: Theme.of(context).textTheme.bodyLarge,
                child: title,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

/// A setting set by sliding: its name at the start, then the slider with
/// a step either side where it has them, and the value it is at.
class AltSliderRow extends StatelessWidget implements AltRowLike {
  const AltSliderRow({
    super.key,
    required this.name,
    required this.value,
    required this.slider,
    this.less,
    this.more,
    this.lessIcon,
    this.moreIcon,
    this.lessTooltip,
    this.moreTooltip,
    this.stacked = false,
  });
  final String name;

  /// The value as written, beside the slider.
  final String value;
  final Widget slider;
  final VoidCallback? less, more;
  final IconData? lessIcon, moreIcon;
  final String? lessTooltip, moreTooltip;

  /// The name above the slider, where the row is narrow.
  final bool stacked;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    Widget step(IconData? icon, VoidCallback? onTap, String? tooltip) =>
        icon == null
        ? const SizedBox.shrink()
        : IconButton(
            tooltip: tooltip,
            style: IconButton.styleFrom(minimumSize: const Size(32, 32)),
            onPressed: onTap,
            icon: Icon(icon, size: 18),
          );
    final reading = SizedBox(
      width: 44,
      child: Text(
        value,
        textAlign: TextAlign.end,
        softWrap: false,
        overflow: TextOverflow.visible,
        style: text.labelLarge?.copyWith(
          color: colors.onSurfaceVariant,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
    final track = Row(
      children: [
        step(lessIcon, less, lessTooltip),
        Expanded(child: AltFocusWithin(child: slider)),
        step(moreIcon, more, moreTooltip),
        if (!stacked) reading,
      ],
    );
    final title = Text(name, style: text.bodyLarge);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: stacked
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(child: title),
                    reading,
                  ],
                ),
                track,
              ],
            )
          : Row(
              children: [
                Expanded(child: title),
                const SizedBox(width: 16),
                SizedBox(
                  width:
                      (lessIcon == null ? 0 : 32) +
                      (moreIcon == null ? 0 : 32) +
                      200 +
                      44,
                  child: track,
                ),
              ],
            ),
    );
  }
}

/// The phone's way between the pages: four equal cells along the foot,
/// the page in view in ink with its icon filled, the others quieter.
class AltTabBar extends StatelessWidget {
  /// Its row and the hairline above it.
  static const height = 57.0;

  const AltTabBar({
    super.key,
    required this.selected,
    required this.onSelected,
    required this.items,
  });
  final int selected;
  final ValueChanged<int> onSelected;
  final List<(IconData, String)> items;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border(top: BorderSide(color: colors.hairlineTone)),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: height - 1,
          child: Row(
            children: [
              for (final (i, (icon, label)) in items.indexed)
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Semantics(
                      selected: i == selected,
                      child: AltTap(
                        key: ValueKey('nav-$i'),
                        onTap: () => onSelected(i),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              icon,
                              size: 22,
                              fill: i == selected ? 1 : 0,
                              color: i == selected
                                  ? colors.onSurface
                                  : colors.onSurfaceVariant,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: text.labelSmall?.copyWith(
                                fontSize: 11,
                                letterSpacing: 0,
                                fontWeight: i == selected
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                color: i == selected
                                    ? colors.onSurface
                                    : colors.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
