import 'dart:io' show Platform;
import 'dart:ui' show AppExitResponse;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/shared/ui/tones.dart';

/// The app's own title bar on Windows: the window runner drops the system
/// caption (windows/runner/window_frame.h) and answers for the strip and
/// its three buttons, whose geometry is fixed on both sides.
const altWindowBarHeight = 40.0;
const altCaptionButtonWidth = 46.0;

/// Whether this window draws its own title bar: the Windows runner says so
/// before the engine starts, so the first frame already has it.
final bool altWindowFrame =
    Platform.isWindows &&
    Platform.environment['ALTRANSCRIBE_WINDOW_FRAME'] == '1';

/// The window's state as the runner reports it: maximized, active, and the
/// caption button under the pointer or held down.
class AltWindowState extends ChangeNotifier {
  AltWindowState._() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'state') _apply(call.arguments);
      if (call.method == 'requestClose' && !_closing) {
        _closing = true;
        try {
          final response = await WidgetsBinding.instance.handleRequestAppExit();
          if (response == AppExitResponse.exit) {
            await _channel.invokeMethod<void>('closeApproved');
          }
        } finally {
          _closing = false;
        }
      }
    });
    _channel
        .invokeMethod<Object?>('state')
        .then(_apply, onError: (Object _) {});
  }

  /// A state that talks to no runner, for tests.
  @visibleForTesting
  AltWindowState.detached();

  static final AltWindowState instance = AltWindowState._();
  static const _channel = MethodChannel('altranscribe/window');

  bool maximized = false;
  bool active = true;

  /// 'minimize', 'maximize', 'close' or '' for none.
  String hover = '';
  String pressed = '';
  bool? _dark;
  bool _closing = false;

  void _apply(Object? state) {
    if (state is! Map) return;
    maximized = state['maximized'] as bool? ?? maximized;
    active = state['active'] as bool? ?? active;
    hover = state['hover'] as String? ?? hover;
    pressed = state['pressed'] as String? ?? pressed;
    notifyListeners();
  }

  void minimize() => _invoke('minimize');
  void toggleMaximize() => _invoke('maximize');
  void close() => _invoke('close');

  /// Updates the state as the runner would, for tests.
  @visibleForTesting
  void report(Map<String, Object?> state) => _apply(state);

  void _invoke(String method, [Object? argument]) =>
      _channel.invokeMethod<void>(method, argument).catchError((Object _) {});

  /// The window's border follows the app's light or dark.
  void followTheme(bool dark) {
    if (_dark == dark) return;
    _dark = dark;
    _invoke('dark', dark);
  }
}

/// The strip across the top of the window: the app's name at the start,
/// the window's buttons at the end, and nothing else. The runner moves the
/// window from the rest of it, and maximizes on a double click.
class AltWindowBar extends StatefulWidget {
  const AltWindowBar({super.key, required this.english, this.state});
  final bool english;

  /// The runner's state; a test passes its own.
  final AltWindowState? state;

  @override
  State<AltWindowBar> createState() => _AltWindowBarState();
}

class _AltWindowBarState extends State<AltWindowBar> {
  AltWindowState get state => widget.state ?? AltWindowState.instance;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    state.followTheme(Theme.of(context).brightness == Brightness.dark);
  }

  String t(String key) => strings[key]![widget.english ? 1 : 0];

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final narrow = MediaQuery.sizeOf(context).width < 840;
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        // An inactive window's bar steps back, as the system's would.
        final ink = state.active
            ? colors.onSurface
            : colors.onSurface.withValues(alpha: .38);
        // Above the pages' own Material, so it brings its text style.
        return Material(
          type: MaterialType.transparency,
          child: SizedBox(
            height: altWindowBarHeight,
            child: Row(
              children: [
                SizedBox(width: narrow ? 16 : 20),
                Text(
                  'Altranscribe',
                  style: TextStyle(
                    fontFamily: 'RobotoFlex',
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: ink,
                  ),
                ),
                const Spacer(),
                _CaptionButton(
                  key: const Key('window-minimize'),
                  glyph: _Glyph.minimize,
                  label: t('windowMinimize'),
                  hover: state.hover == 'minimize',
                  pressed: state.pressed == 'minimize',
                  ink: ink,
                  onTap: state.minimize,
                ),
                _CaptionButton(
                  key: const Key('window-maximize'),
                  glyph: state.maximized ? _Glyph.restore : _Glyph.maximize,
                  label: t(
                    state.maximized ? 'windowRestore' : 'windowMaximize',
                  ),
                  hover: state.hover == 'maximize',
                  pressed: state.pressed == 'maximize',
                  ink: ink,
                  onTap: state.toggleMaximize,
                ),
                _CaptionButton(
                  key: const Key('window-close'),
                  glyph: _Glyph.close,
                  label: t('windowClose'),
                  hover: state.hover == 'close',
                  pressed: state.pressed == 'close',
                  ink: ink,
                  onTap: state.close,
                  danger: true,
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

enum _Glyph { minimize, maximize, restore, close }

/// One of the window's buttons. With a mouse the runner owns it and says
/// when it is hovered or held; a screen reader or a test taps it here.
class _CaptionButton extends StatelessWidget {
  const _CaptionButton({
    super.key,
    required this.glyph,
    required this.label,
    required this.hover,
    required this.pressed,
    required this.ink,
    required this.onTap,
    this.danger = false,
  });
  final _Glyph glyph;
  final String label;
  final bool hover, pressed, danger;
  final Color ink;
  final VoidCallback onTap;

  /// The close button's red, as Windows has it.
  static const closeRed = Color(0xFFC42B1C);

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final lit = hover || pressed;
    final fill = !lit
        ? Colors.transparent
        : danger
        ? closeRed.withValues(alpha: pressed ? .9 : 1)
        : pressed
        ? colors.pressedTone
        : colors.hoverTone;
    final glyphInk = danger && lit
        ? Colors.white.withValues(alpha: pressed ? .7 : 1)
        : ink;
    return Semantics(
      button: true,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          // The fill comes at once and fades as the pointer leaves.
          duration: lit ? Duration.zero : const Duration(milliseconds: 160),
          curve: Curves.easeOut,
          width: altCaptionButtonWidth,
          height: altWindowBarHeight,
          color: fill,
          child: CustomPaint(painter: _GlyphPainter(glyph, glyphInk)),
        ),
      ),
    );
  }
}

/// The buttons' glyphs: 10 px, a hairline stroke, on whole pixels.
class _GlyphPainter extends CustomPainter {
  const _GlyphPainter(this.glyph, this.color);
  final _Glyph glyph;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const box = 10.0;
    final origin = Offset(
      ((size.width - box) / 2).roundToDouble(),
      ((size.height - box) / 2).roundToDouble(),
    );
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..isAntiAlias = glyph == _Glyph.close;
    // Half a pixel in, so a one-pixel stroke falls on whole pixels.
    final o = origin + const Offset(.5, .5);
    switch (glyph) {
      case _Glyph.minimize:
        canvas.drawLine(
          o + const Offset(0, box / 2),
          o + const Offset(box, box / 2),
          paint,
        );
      case _Glyph.maximize:
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            o & const Size(box - 1, box - 1),
            const Radius.circular(1.5),
          ),
          paint..isAntiAlias = true,
        );
      case _Glyph.restore:
        paint.isAntiAlias = true;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            (o + const Offset(0, 2)) & const Size(7, 7),
            const Radius.circular(1.5),
          ),
          paint,
        );
        canvas.drawPath(
          Path()
            ..moveTo(o.dx + 2, o.dy + 2)
            ..lineTo(o.dx + 2, o.dy + 1)
            ..arcToPoint(
              Offset(o.dx + 3, o.dy),
              radius: const Radius.circular(1),
            )
            ..lineTo(o.dx + 8, o.dy)
            ..arcToPoint(
              Offset(o.dx + 9, o.dy + 1),
              radius: const Radius.circular(1),
            )
            ..lineTo(o.dx + 9, o.dy + 6)
            ..arcToPoint(
              Offset(o.dx + 8, o.dy + 7),
              radius: const Radius.circular(1),
            )
            ..lineTo(o.dx + 7, o.dy + 7),
          paint,
        );
      case _Glyph.close:
        canvas
          ..drawLine(o, o + const Offset(box - 1, box - 1), paint)
          ..drawLine(
            o + const Offset(box - 1, 0),
            o + const Offset(0, box - 1),
            paint,
          );
    }
  }

  @override
  bool shouldRepaint(_GlyphPainter old) =>
      glyph != old.glyph || color != old.color;
}
