/// The corner scale, smallest first. What sits inside something else is
/// rounded less by the room between them, so that the two corners run
/// alongside: a floating bar's corner is its buttons' corner and the space
/// around them.
abstract final class AltRadius {
  /// Tags, menu items, small icon and text buttons.
  static const small = 8.0;

  /// Buttons, fields, selects and the segmented control.
  static const control = 10.0;

  /// Start, the buttons on a floating bar or panel, menus and boxes.
  static const large = 12.0;

  /// Dialogs, messages and what sits inside a panel.
  static const inner = 16.0;

  /// A page's panels.
  static const panel = 20.0;

  /// Floating bars: [large] and the 12 px around their buttons.
  static const bar = 24.0;

  /// A page's leading panel, and the corner panel of a session that runs
  /// behind another page: [large] and the 16 px around its buttons.
  static const hero = 28.0;
}
