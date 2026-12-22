import 'dart:math' as math;

import 'package:flutter/rendering.dart' show RenderProxyBox;
import 'package:material_ui/material_ui.dart';

import 'motion.dart';
import 'tones.dart';
import 'radius.dart';

// Account for the native chip's two-pixel border to keep a 32px height.
const altChipDensity = VisualDensity(vertical: -1);
const altChipIconBounds = BoxConstraints.tightFor(width: 18, height: 18);

// Keep overlay portals (slider value indicators, tooltips) within their
// widget's semantic subtree. Flutter 3.47.3 can otherwise serialize orphan
// nodes, which the Windows bridge reports as "will not be in the tree", when
// the portal opens inside a dialog or a MergeSemantics tile.
// https://github.com/flutter/flutter/issues/190357
Widget withLocalOverlay(Widget child) => Overlay.wrap(
  alwaysSizeToContent: true,
  clipBehavior: Clip.none,
  child: child,
);

Widget sliderWithLocalOverlay(Slider slider) => withLocalOverlay(slider);

// Sampled spring curves and floating elevation.
const altSpatial = _SampledCurve(
  [0, .281, .66, .891, .988, 1.014, 1.013, 1.007, 1.002, 1],
  [0, .1, .2, .3, .4, .5, .6, .7, .8, 1],
);
const altSpatialFast = _SampledCurve([
  0,
  .318,
  .775,
  1.034,
  1.095,
  1.063,
  1.02,
  .997,
  .991,
  .995,
  1,
]);
const altFloatingShadow = [
  BoxShadow(color: Color(0x4D000000), offset: Offset(0, 1), blurRadius: 3),
  BoxShadow(
    color: Color(0x26000000),
    offset: Offset(0, 4),
    blurRadius: 8,
    spreadRadius: 3,
  ),
];

class _SampledCurve extends Curve {
  const _SampledCurve(this.values, [this.stops]);
  final List<double> values;
  final List<double>? stops;
  @override
  double transformInternal(double t) {
    for (var i = 1; i < values.length; i++) {
      final end = stops?[i] ?? i / (values.length - 1);
      if (t <= end) {
        final start = stops?[i - 1] ?? (i - 1) / (values.length - 1);
        return values[i - 1] +
            (values[i] - values[i - 1]) * (t - start) / (end - start);
      }
    }
    return 1;
  }
}

class AltGroupItem {
  const AltGroupItem(this.label, {this.icon, this.key});
  final String label;
  final IconData? icon;
  final Key? key;
}

/// A segmented control: the choices sit on one grey track and the chosen
/// one is raised from it. Where they do not fit side by side, each stands
/// on its own.
class AltButtonGroup extends StatefulWidget {
  const AltButtonGroup({
    super.key,
    required this.items,
    required this.selected,
    required this.onPressed,
    this.height = 36,
    this.stretch = false,
  });
  final List<AltGroupItem> items;
  final Set<int> selected;
  final ValueChanged<int>? onPressed;
  final double height;
  final bool stretch;
  @override
  State<AltButtonGroup> createState() => _AltButtonGroupState();
}

class _AltButtonGroupState extends State<AltButtonGroup> {
  bool get medium => widget.height >= 56;
  double get horizontal => medium
      ? 24.0
      : widget.height <= 32
      ? 12.0
      : 16.0;
  TextStyle labelStyle(BuildContext context) => medium
      ? Theme.of(context).textTheme.titleMedium!
            .copyWith(fontWeight: FontWeight.w500)
      : Theme.of(context).textTheme.labelLarge!;

  @override
  Widget build(BuildContext context) {
    final style = labelStyle(context);
    final widths = <double>[];
    for (final item in widget.items) {
      final painter = TextPainter(
        text: TextSpan(text: item.label, style: style),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout();
      widths.add(
        painter.width +
            horizontal * 2 +
            (item.icon == null ? 0 : (medium ? 32 : 28)),
      );
      painter.dispose();
    }
    final count = widget.items.length;
    final natural = widths.fold(0.0, math.max);
    return _GroupSizing(
      widths: widths,
      height: widget.height,
      stretch: widget.stretch,
      child: LayoutBuilder(
        builder: (context, constraints) {
          // Equal segments would cut long labels off on a phone; standalone
          // pills that wrap onto further lines keep every label readable.
          if (!_GroupSizing.fits(widths, constraints.maxWidth)) {
            return Wrap(
              spacing: _GroupSizing.spacing,
              runSpacing: _GroupSizing.spacing,
              children: [
                for (var i = 0; i < count; i++)
                  SizedBox(
                    height: widget.height,
                    child: button(context, i, false),
                  ),
              ],
            );
          }
          final width = widget.stretch
              ? constraints.maxWidth
              : math.min(
                  constraints.maxWidth,
                  natural * count + 2 * _GroupSizing.inset,
                );
          return SizedBox(
            width: width,
            height: widget.height,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.trackTone,
                borderRadius: BorderRadius.circular(AltRadius.control),
              ),
              child: Padding(
                padding: const EdgeInsets.all(_GroupSizing.inset),
                child: Row(
                  children: [
                    for (var i = 0; i < count; i++)
                      Expanded(child: button(context, i, true)),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// One segment; [connected] segments sit on the shared track.
  Widget button(BuildContext context, int i, bool connected) {
    final count = widget.items.length;
    final selected = widget.selected.contains(i);
    // Fill and label change together. A button's own animation would snap
    // the fill but fade the label, flashing low-contrast text for a moment.
    return TweenAnimationBuilder<double>(
      tween: Tween(end: selected ? 1 : 0),
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : AltMotion.quick,
      curve: AltMotion.quickCurve,
      builder: (context, progress, _) =>
          segment(context, i, connected, count, selected, progress),
    );
  }

  Widget segment(
    BuildContext context,
    int i,
    bool connected,
    int count,
    bool selected,
    double progress,
  ) {
    final colors = Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    // On the track the unchosen are bare; standing alone, each has the track.
    final fill = Color.lerp(
      connected ? colors.thumbTone.withValues(alpha: 0) : colors.trackTone,
      connected ? colors.thumbTone : colors.selectedTone,
      progress,
    )!;
    final ink = Color.lerp(
      colors.onSurfaceVariant,
      colors.onSurface,
      progress,
    )!;
    final label = labelStyle(
      context,
    ).copyWith(fontWeight: progress > .5 ? FontWeight.w600 : FontWeight.w500);
    return Semantics(
      selected: selected,
      child: FilledButton(
        key: widget.items[i].key,
        onPressed: widget.onPressed == null ? null : () => widget.onPressed!(i),
        style: ButtonStyle(
          minimumSize: WidgetStatePropertyAll(
            Size(0, widget.height - (connected ? 2 * _GroupSizing.inset : 0)),
          ),
          padding: WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: connected ? 8 : horizontal),
          ),
          backgroundColor: WidgetStatePropertyAll(fill),
          foregroundColor: WidgetStatePropertyAll(ink),
          overlayColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.pressed)
                ? colors.pressedTone
                : states.contains(WidgetState.hovered)
                ? colors.hoverTone
                : null,
          ),
          // The raised choice casts a faint shadow where the page is light.
          elevation: WidgetStatePropertyAll(
            connected && !dark && selected ? 1 : 0,
          ),
          shadowColor: const WidgetStatePropertyAll(Color(0x1F000000)),
          textStyle: WidgetStatePropertyAll(label),
          tapTargetSize: connected ? null : MaterialTapTargetSize.shrinkWrap,
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(
                connected ? AltRadius.small : AltRadius.control,
              ),
            ),
          ),
        ),
        child: Row(
          mainAxisSize: connected ? MainAxisSize.max : MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (widget.items[i].icon != null) ...[
              Icon(
                widget.items[i].icon,
                size: medium ? 24 : 20,
                fill: selected ? 1 : 0,
                color: ink,
              ),
              const SizedBox(width: 8),
            ],
            Flexible(
              child: Text(
                widget.items[i].label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: ink),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Answers intrinsic size queries for a group from its measured labels, so
/// the LayoutBuilder inside never has to be measured speculatively.
class _GroupSizing extends SingleChildRenderObjectWidget {
  const _GroupSizing({
    required this.widths,
    required this.height,
    required this.stretch,
    required Widget super.child,
  });
  final List<double> widths;
  final double height;
  final bool stretch;
  static const spacing = 4.0;

  /// The track's margin around the choices.
  static const inset = 3.0;

  static double connectedWidth(List<double> widths) =>
      widths.fold(0.0, math.max) * widths.length + 2 * inset;
  static bool fits(List<double> widths, double width) =>
      !width.isFinite || connectedWidth(widths) <= width;
  static double wrappedHeight(
    List<double> widths,
    double height,
    double width,
  ) {
    var rows = 1;
    var used = 0.0;
    for (final item in widths) {
      if (used > 0 && used + spacing + item > width) {
        rows++;
        used = item;
      } else {
        used = used == 0 ? item : used + spacing + item;
      }
    }
    return rows * height + (rows - 1) * spacing;
  }

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderGroupSizing(widths, height, stretch);
  @override
  void updateRenderObject(
    BuildContext context,
    _RenderGroupSizing renderObject,
  ) => renderObject
    ..widths = widths
    ..height = height
    ..stretch = stretch;
}

class _RenderGroupSizing extends RenderProxyBox {
  _RenderGroupSizing(this.widths, this.height, this.stretch);
  List<double> widths;
  double height;
  bool stretch;
  double heightFor(double width) => _GroupSizing.fits(widths, width)
      ? height
      : _GroupSizing.wrappedHeight(widths, height, width);
  @override
  double computeMinIntrinsicWidth(double height) => widths.fold(0.0, math.max);
  @override
  double computeMaxIntrinsicWidth(double height) =>
      _GroupSizing.connectedWidth(widths);
  @override
  double computeMinIntrinsicHeight(double width) => heightFor(width);
  @override
  double computeMaxIntrinsicHeight(double width) => heightFor(width);
  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final width = stretch && constraints.maxWidth.isFinite
        ? constraints.maxWidth
        : constraints.constrainWidth(_GroupSizing.connectedWidth(widths));
    return Size(width, constraints.constrainHeight(heightFor(width)));
  }
}

class AltBlob extends StatelessWidget {
  const AltBlob({
    super.key,
    required this.icon,
    this.size = 64,
    this.iconSize = 32,
    this.background,
    this.foreground,
  });
  final IconData icon;
  final double size, iconSize;
  final Color? background, foreground;
  @override
  Widget build(BuildContext context) => ClipPath(
    clipper: const _BlobClipper(),
    child: ColoredBox(
      color: background ?? Theme.of(context).colorScheme.fieldTone,
      child: SizedBox.square(
        dimension: size,
        child: Icon(
          icon,
          size: iconSize,
          color: foreground ?? Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    ),
  );
}

class _BlobClipper extends CustomClipper<Path> {
  const _BlobClipper();
  @override
  Path getClip(Size size) => Path()
    ..addRRect(
      RRect.fromRectAndCorners(
        Offset.zero & size,
        topLeft: Radius.elliptical(size.width * .44, size.height * .52),
        topRight: Radius.elliptical(size.width * .56, size.height * .44),
        bottomRight: Radius.elliptical(size.width * .52, size.height * .56),
        bottomLeft: Radius.elliptical(size.width * .48, size.height * .48),
      ),
    );
  @override
  bool shouldReclip(_BlobClipper oldClipper) => false;
}

/// Work under way: a ring with a gap that turns, in the quiet ink, or in
/// [color] where it stands on an accent.
class AltLoading extends StatefulWidget {
  const AltLoading({super.key, this.size = 40, this.shape = 0, this.color});
  final double size;

  /// Kept for the callers that picked one of the old turning shapes.
  final int shape;
  final Color? color;
  static const shapeCount = 7;
  @override
  State<AltLoading> createState() => _AltLoadingState();
}

class _AltLoadingState extends State<AltLoading> {
  final pace = AltPace();
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Still with reduced motion, and while its part of the screen is out
    // of view.
    pace.run(
      !MediaQuery.disableAnimationsOf(context) &&
          TickerMode.valuesOf(context).enabled,
    );
  }

  @override
  void dispose() {
    pace.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: Localizations.localeOf(context).languageCode == 'zh'
        ? '正在处理'
        : 'Processing',
    // Its own layer: the turning shape never repaints the page around it,
    // and each step only paints, without building anything.
    child: RepaintBoundary(
      child: SizedBox.square(
        dimension: widget.size,
        child: CustomPaint(
          painter: _RingPainter(
            pace,
            widget.color ?? Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    ),
  );
}

/// A slider's track: four pixels, round-ended, in ink up to the value and
/// in a shade of ink beyond it, with no gap at the handle and no end dot.
class AltSliderTrack extends RoundedRectSliderTrackShape {
  const AltSliderTrack();
  @override
  void paint(
    PaintingContext context,
    Offset offset, {
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required Animation<double> enableAnimation,
    required TextDirection textDirection,
    required Offset thumbCenter,
    Offset? secondaryOffset,
    bool isDiscrete = false,
    bool isEnabled = false,
    double additionalActiveTrackHeight = 2,
  }) => super.paint(
    context,
    offset,
    parentBox: parentBox,
    sliderTheme: sliderTheme,
    enableAnimation: enableAnimation,
    textDirection: textDirection,
    thumbCenter: thumbCenter,
    secondaryOffset: secondaryOffset,
    isDiscrete: isDiscrete,
    isEnabled: isEnabled,
    additionalActiveTrackHeight: 0,
  );
}

/// A slider's handle: a sixteen-pixel disc, paper edged with a hairline
/// and a slight shadow on light, ink on dark, a little larger while held.
class AltSliderThumb extends SliderComponentShape {
  const AltSliderThumb({required this.dark, required this.edge});
  final bool dark;
  final Color edge;
  static const radius = 8.0;

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) =>
      const Size.fromRadius(radius);

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    final canvas = context.canvas;
    final disc = Path()
      ..addOval(
        Rect.fromCircle(
          center: center,
          radius: radius * (1 + .12 * activationAnimation.value),
        ),
      );
    if (!dark) canvas.drawShadow(disc, const Color(0xFF000000), 1.5, false);
    canvas.drawPath(
      disc,
      Paint()
        ..color = Color.lerp(
          sliderTheme.disabledThumbColor,
          sliderTheme.thumbColor,
          enableAnimation.value,
        )!,
    );
    if (!dark) {
      canvas.drawPath(
        disc,
        Paint()
          ..color = edge
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1,
      );
    }
  }
}

/// Three quarters of a ring, two pixels wide with round ends, turning once
/// in 900 ms.
class _RingPainter extends CustomPainter {
  _RingPainter(this.pace, this.color) : super(repaint: pace);
  final AltPace pace;
  final Color color;
  static const _turn = 900000;

  @override
  void paint(Canvas canvas, Size size) {
    final progress = pace.elapsed.inMicroseconds % _turn / _turn;
    const stroke = 2.0;
    final rect = (Offset.zero & size).deflate(
      stroke / 2 + size.shortestSide * .1,
    );
    canvas.drawArc(
      rect,
      progress * math.pi * 2,
      math.pi * 1.5,
      false,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(_RingPainter old) => color != old.color;
}
