import 'package:material_ui/material_ui.dart';

/// Neutral tones for what is hovered, selected or pressed, for tracks,
/// fields and the hairlines between rows. Each is a shade of the text
/// colour laid over whatever surface is below, so it reads the same on the
/// page, in the sidebar and in a dialog, in either theme. The accent colour
/// is left for the few main actions.
extension AltTones on ColorScheme {
  bool get _dark => brightness == Brightness.dark;
  Color _shade(double light, double dark) =>
      onSurface.withValues(alpha: _dark ? dark : light);
  Color get hoverTone => _shade(.05, .06);
  Color get selectedTone => _shade(.08, .10);
  Color get pressedTone => _shade(.12, .14);
  Color get hairlineTone => _shade(.10, .12);
  Color get fieldTone => _shade(.06, .07);
  Color get trackTone => _shade(.06, .07);

  /// The part of a track that is filled, as a slider's up to its value.
  Color get fillTone => _shade(.42, .72);

  /// The raised part of a segmented control: paper on light, a lighter
  /// shade on dark, where a shadow would not show.
  Color get thumbTone =>
      _dark ? onSurface.withValues(alpha: .16) : surfaceContainerLowest;

  /// What floats over the page, such as the session's bar: paper on light,
  /// a lighter shade on dark, edged with a hairline.
  Color get floatTone => _dark ? surfaceContainerHigh : surfaceContainerLowest;
}
