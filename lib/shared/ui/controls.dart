import 'package:material_ui/material_ui.dart';

import 'motion.dart';
import 'press.dart';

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
class AltSwitchRow extends StatelessWidget {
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
    return AltTap(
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
            AltSwitch(key: switchKey, value: on, onChanged: onChanged),
          ],
        ),
      ),
    );
  }
}
