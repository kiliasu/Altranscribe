import 'package:material_ui/material_ui.dart';

import 'motion.dart';
import 'tones.dart';
import 'radius.dart';

/// How a press is shown everywhere in place of ink: a faint shade comes
/// quickly as the pointer arrives, a deeper one at once as it presses, and
/// either leaves gently. Nothing spreads, grows or lifts.
abstract final class AltPress {
  static const hoverIn = Duration(milliseconds: 80);
  static const pressIn = Duration(milliseconds: 50);
  static const out = Duration(milliseconds: 160);
  static const curve = Curves.easeOut;

  /// The time a shade takes to reach its new strength.
  static Duration of(
    BuildContext context, {
    required bool pressed,
    required bool hovered,
  }) => AltMotion.reduced(context)
      ? Duration.zero
      : pressed
      ? pressIn
      : hovered
      ? hoverIn
      : out;
}

/// The keyboard's place: a two-pixel ring in ink, two pixels outside the
/// control and rounded with it. Drawn only when focus came by keyboard.
class AltFocusRing extends StatelessWidget {
  const AltFocusRing({
    super.key,
    required this.visible,
    required this.borderRadius,
    required this.child,
  });
  final bool visible;
  final BorderRadius borderRadius;
  final Widget child;

  @override
  Widget build(BuildContext context) => CustomPaint(
    foregroundPainter: visible
        ? _RingPainter(borderRadius, Theme.of(context).colorScheme.onSurface)
        : null,
    child: child,
  );
}

class _RingPainter extends CustomPainter {
  const _RingPainter(this.radius, this.color);
  final BorderRadius radius;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    // The stroke's middle lies three pixels out: a two-pixel gap, then the
    // two-pixel ring.
    const out = 3.0;
    Radius grow(Radius r) => Radius.elliptical(r.x + out, r.y + out);
    final rect = (Offset.zero & size).inflate(out);
    canvas.drawRRect(
      RRect.fromRectAndCorners(
        rect,
        topLeft: grow(radius.topLeft),
        topRight: grow(radius.topRight),
        bottomLeft: grow(radius.bottomLeft),
        bottomRight: grow(radius.bottomRight),
      ),
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(_RingPainter old) =>
      radius != old.radius || color != old.color;
}

/// Something that can be pressed that is not a button: a row, an entry in
/// the sidebar, a card. It shades as [AltPress] says, rings for the
/// keyboard, and answers Enter and Space as a tap.
class AltTap extends StatefulWidget {
  const AltTap({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.borderRadius = const BorderRadius.all(
      Radius.circular(AltRadius.control),
    ),
    this.selected = false,
    this.fill,
    this.focusNode,
  });
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final BorderRadius borderRadius;

  /// Its colour at rest, such as a field's; the shades lie over it.
  final Color? fill;

  /// Where a menu that opens from it keeps the keyboard, so that Escape
  /// closes the menu and not what holds it.
  final FocusNode? focusNode;

  /// Shaded as chosen, as the page in view is in the sidebar.
  final bool selected;

  @override
  State<AltTap> createState() => _AltTapState();
}

class _AltTapState extends State<AltTap> {
  bool hovered = false;
  bool pressed = false;
  bool focused = false;

  bool get enabled => widget.onTap != null || widget.onLongPress != null;

  void press(bool value) {
    if (pressed != value) setState(() => pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final down = enabled && pressed;
    final over = enabled && hovered;
    final shade = down
        ? colors.pressedTone
        : widget.selected
        ? colors.selectedTone
        : over
        ? colors.hoverTone
        : colors.hoverTone.withValues(alpha: 0);
    final base = widget.fill;
    final fill = base == null ? shade : Color.alphaBlend(shade, base);
    return FocusableActionDetector(
      enabled: enabled,
      focusNode: widget.focusNode,
      mouseCursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
      onShowHoverHighlight: (value) => setState(() => hovered = value),
      onShowFocusHighlight: (value) => setState(() => focused = value),
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            widget.onTap?.call();
            return null;
          },
        ),
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: enabled ? (_) => press(true) : null,
        onTapUp: enabled ? (_) => press(false) : null,
        onTapCancel: enabled ? () => press(false) : null,
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
        child: AltFocusRing(
          visible: focused && enabled,
          borderRadius: widget.borderRadius,
          child: AnimatedContainer(
            duration: AltPress.of(
              context,
              pressed: down,
              hovered: over && !widget.selected,
            ),
            curve: AltPress.curve,
            decoration: BoxDecoration(
              color: fill,
              borderRadius: widget.borderRadius,
            ),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

/// A button's shade, drawn by the button themes in place of ink: [hover]
/// while pointed at, [pressed] while held, and the focus ring.
/// A menu's item, which the keyboard moves through, takes the hover shade
/// for focus instead of a ring ([focusShade]).
///
/// The shade and the ring take the corners of the button's own outline
/// where it has one, and [borderRadius], its theme's, where it has not.
/// A button that clips to its outline cuts the ring off. Text and outlined
/// buttons clip once their theme draws this layer, so each one is made with
/// [Clip.none].
ButtonLayerBuilder altStateLayer({
  required Color hover,
  required Color pressed,
  required BorderRadius borderRadius,
  bool focusShade = false,
}) => (context, states, child) {
  final own = switch (context.widget) {
    ButtonStyleButton(style: ButtonStyle(shape: final shape?)) => shape.resolve(
      states,
    ),
    _ => null,
  };
  final corners = own is RoundedRectangleBorder
      ? own.borderRadius.resolve(Directionality.maybeOf(context))
      : borderRadius;
  final disabled = states.contains(WidgetState.disabled);
  final focused = !disabled && states.contains(WidgetState.focused);
  final down = !disabled && states.contains(WidgetState.pressed);
  final over =
      !disabled &&
      (states.contains(WidgetState.hovered) || (focusShade && focused));
  return AltFocusRing(
    visible: focused && !focusShade,
    borderRadius: corners,
    child: AnimatedContainer(
      duration: AltPress.of(context, pressed: down, hovered: over),
      curve: AltPress.curve,
      decoration: BoxDecoration(
        color: down
            ? pressed
            : over
            ? hover
            : hover.withValues(alpha: 0),
        borderRadius: corners,
      ),
      child: child,
    ),
  );
};

/// A ring around something whose own control takes the keyboard, such as a
/// slider: shown while focus within it came by keyboard.
class AltFocusWithin extends StatefulWidget {
  const AltFocusWithin({
    super.key,
    required this.child,
    this.borderRadius = const BorderRadius.all(
      Radius.circular(AltRadius.small),
    ),
  });
  final Widget child;
  final BorderRadius borderRadius;

  @override
  State<AltFocusWithin> createState() => _AltFocusWithinState();
}

class _AltFocusWithinState extends State<AltFocusWithin> {
  bool focused = false;
  bool keyboard =
      FocusManager.instance.highlightMode == FocusHighlightMode.traditional;

  void _mode(FocusHighlightMode mode) {
    final traditional = mode == FocusHighlightMode.traditional;
    if (traditional != keyboard) setState(() => keyboard = traditional);
  }

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addHighlightModeListener(_mode);
  }

  @override
  void dispose() {
    FocusManager.instance.removeHighlightModeListener(_mode);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onFocusChange: (value) => setState(() => focused = value),
    child: AltFocusRing(
      visible: focused && keyboard,
      borderRadius: widget.borderRadius,
      child: widget.child,
    ),
  );
}
