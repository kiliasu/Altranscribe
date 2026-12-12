import 'package:material_ui/material_ui.dart';

import 'package:altranscribe/shared/ui/expressive.dart';
import 'package:altranscribe/shared/ui/press.dart';
import 'package:altranscribe/shared/ui/tones.dart';

enum AppPalette { amber, baseline }

ThemeData altranscribeTheme(
  Brightness brightness, {
  AppPalette palette = AppPalette.amber,
}) {
  final dark = brightness == Brightness.dark;
  Color c(int light, int night) => Color(dark ? night : light);
  var colors =
      ColorScheme.fromSeed(
        seedColor: const Color(0xFFF6B849),
        brightness: brightness,
        dynamicSchemeVariant: DynamicSchemeVariant.expressive,
      ).copyWith(
        primary: c(0xFF8E437D, 0xFFFFACE9),
        onPrimary: c(0xFFFFFFFF, 0xFF5A0E4C),
        primaryContainer: c(0xFFFFD7F3, 0xFF742A64),
        onPrimaryContainer: c(0xFF742A64, 0xFFFFD7F3),
        secondary: c(0xFF53643E, 0xFFBBCDA1),
        onSecondary: c(0xFFFEFFFD, 0xFF253512),
        secondaryContainer: c(0xFFD7E9BC, 0xFF3C4C27),
        onSecondaryContainer: c(0xFF3C4C27, 0xFFD7E9BC),
        tertiary: c(0xFF6A5E25, 0xFFD7C687),
        onTertiary: c(0xFFFFFFFE, 0xFF383000),
        tertiaryContainer: c(0xFFF4E2A1, 0xFF51470D),
        onTertiaryContainer: c(0xFF51470D, 0xFFF4E2A1),
        surface: c(0xFFFEF9F0, 0xFF17130A),
        onSurface: c(0xFF1E1B15, 0xFFE7E2D9),
        onSurfaceVariant: c(0xFF4C4639, 0xFFCEC6B6),
        surfaceDim: c(0xFFDEDAD0, 0xFF17130A),
        surfaceBright: c(0xFFFEF9F0, 0xFF3C3932),
        surfaceContainerLowest: c(0xFFFFFFFE, 0xFF120E02),
        surfaceContainerLow: c(0xFFF8F3EA, 0xFF1E1B15),
        surfaceContainer: c(0xFFF2EDE4, 0xFF221F19),
        surfaceContainerHigh: c(0xFFECE8DE, 0xFF2D2A23),
        surfaceContainerHighest: c(0xFFE7E2D9, 0xFF38342D),
        outline: c(0xFF7D7668, 0xFF979081),
        outlineVariant: c(0xFFCEC6B6, 0xFF4C4639),
        inverseSurface: c(0xFF333029, 0xFFE7E2D9),
        onInverseSurface: c(0xFFF5F0E7, 0xFF333029),
        inversePrimary: c(0xFFFFACE9, 0xFF8E437D),
        surfaceTint: c(0xFF8E437D, 0xFFFFACE9),
        error: c(0xFFB3261E, 0xFFF2B8B5),
        onError: c(0xFFFFFFFF, 0xFF601410),
        errorContainer: c(0xFFF9DEDC, 0xFF8C1D18),
        onErrorContainer: c(0xFF852221, 0xFFF9DEDC),
      );
  if (palette == AppPalette.baseline) {
    colors = colors.copyWith(
      primary: c(0xFF6750A4, 0xFFD0BCFF),
      onPrimary: c(0xFFFFFFFF, 0xFF381E72),
      primaryContainer: c(0xFFEADDFF, 0xFF4F378B),
      onPrimaryContainer: c(0xFF4F378B, 0xFFEADDFF),
      secondary: c(0xFF625B71, 0xFFCCC2DC),
      onSecondary: c(0xFFFFFFFF, 0xFF332D41),
      secondaryContainer: c(0xFFE8DEF8, 0xFF4A4458),
      onSecondaryContainer: c(0xFF4A4458, 0xFFE8DEF8),
      tertiary: c(0xFF7D5260, 0xFFEFB8C8),
      onTertiary: c(0xFFFFFFFF, 0xFF492532),
      tertiaryContainer: c(0xFFFFD8E4, 0xFF633B48),
      onTertiaryContainer: c(0xFF633B48, 0xFFFFD8E4),
      surface: c(0xFFFEF7FF, 0xFF141218),
      onSurface: c(0xFF1D1B20, 0xFFE6E0E9),
      onSurfaceVariant: c(0xFF49454F, 0xFFCAC4D0),
      surfaceDim: c(0xFFDED8E1, 0xFF141218),
      surfaceBright: c(0xFFFEF7FF, 0xFF3B383E),
      surfaceContainerLowest: c(0xFFFFFFFF, 0xFF0F0D13),
      surfaceContainerLow: c(0xFFF7F2FA, 0xFF1D1B20),
      surfaceContainer: c(0xFFF3EDF7, 0xFF211F26),
      surfaceContainerHigh: c(0xFFECE6F0, 0xFF2B2930),
      surfaceContainerHighest: c(0xFFE6E0E9, 0xFF36343B),
      outline: c(0xFF79747E, 0xFF938F99),
      outlineVariant: c(0xFFCAC4D0, 0xFF49454F),
      inverseSurface: c(0xFF322F35, 0xFFE6E0E9),
      onInverseSurface: c(0xFFF5EFF7, 0xFF322F35),
      inversePrimary: c(0xFFD0BCFF, 0xFF6750A4),
      surfaceTint: c(0xFF6750A4, 0xFFD0BCFF),
      primaryFixed: const Color(0xFFEADDFF),
      primaryFixedDim: const Color(0xFFD0BCFF),
      onPrimaryFixed: const Color(0xFF21005D),
      onPrimaryFixedVariant: const Color(0xFF4F378B),
      secondaryFixed: const Color(0xFFE8DEF8),
      secondaryFixedDim: const Color(0xFFCCC2DC),
      onSecondaryFixed: const Color(0xFF1D192B),
      onSecondaryFixedVariant: const Color(0xFF4A4458),
      tertiaryFixed: const Color(0xFFFFD8E4),
      tertiaryFixedDim: const Color(0xFFEFB8C8),
      onTertiaryFixed: const Color(0xFF31111D),
      onTertiaryFixedVariant: const Color(0xFF633B48),
    );
  }
  // Tonal buttons are a shade of the surface, so colour stays with the
  // main action.
  colors = colors.copyWith(
    secondaryContainer: colors.surfaceContainerHighest,
    onSecondaryContainer: colors.onSurface,
  );
  TextStyle style(
    double size,
    double height,
    int weight,
    double spacing, {
    bool emphasized = false,
  }) => TextStyle(
    fontFamily: 'RobotoFlex',
    fontFamilyFallback: const ['NotoSansSC'],
    fontSize: size,
    height: height / size,
    fontWeight: FontWeight.values[weight ~/ 100 - 1],
    letterSpacing: spacing,
    color: colors.onSurface,
    fontVariations: emphasized
        ? const [FontVariation('wdth', 110), FontVariation('GRAD', 20)]
        : null,
  );
  final type = TextTheme(
    displayLarge: style(57, 64, 500, -.25, emphasized: true),
    displayMedium: style(45, 52, 500, 0, emphasized: true),
    displaySmall: style(36, 44, 500, 0, emphasized: true),
    headlineLarge: style(32, 40, 500, 0, emphasized: true),
    headlineMedium: style(24, 32, 600, 0),
    headlineSmall: style(24, 32, 500, 0),
    titleLarge: style(22, 28, 700, 0, emphasized: true),
    titleMedium: style(16, 24, 600, .15),
    titleSmall: style(14, 20, 600, .1),
    bodyLarge: style(16, 24, 400, .15),
    bodyMedium: style(14, 20, 400, .1),
    bodySmall: style(12, 16, 400, .4),
    labelLarge: style(14, 20, 500, .1),
    labelMedium: style(12, 16, 500, .5),
    labelSmall: style(11, 16, 500, .5),
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: colors,
    fontFamily: 'RobotoFlex',
    fontFamilyFallback: const ['NotoSansSC'],
    textTheme: type,
    scaffoldBackgroundColor: colors.surface,
    visualDensity: VisualDensity.standard,
    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    // Nothing ripples: a press is a shade that comes and goes
    // (lib/shared/ui/press.dart), drawn by the controls themselves.
    splashFactory: NoSplash.splashFactory,
    splashColor: Colors.transparent,
    highlightColor: Colors.transparent,
    hoverColor: Colors.transparent,
    focusColor: Colors.transparent,
    // What is selected is a shade of grey; the accent is for main actions.
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: colors.surface,
      indicatorColor: colors.selectedTone,
      height: 64,
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => type.labelMedium!.copyWith(
          color: states.contains(WidgetState.selected)
              ? colors.onSurface
              : colors.onSurfaceVariant,
        ),
      ),
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(
          size: 24,
          color: states.contains(WidgetState.selected)
              ? colors.onSurface
              : colors.onSurfaceVariant,
        ),
      ),
    ),
    // Menus are paper with a hairline; their items shade as rows do.
    menuTheme: MenuThemeData(
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(colors.floatTone),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        elevation: const WidgetStatePropertyAll(8),
        shadowColor: WidgetStatePropertyAll(
          Colors.black.withValues(alpha: .35),
        ),
        padding: const WidgetStatePropertyAll(EdgeInsets.all(4)),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: colors.hairlineTone),
          ),
        ),
      ),
    ),
    menuButtonTheme: MenuButtonThemeData(
      style:
          MenuItemButton.styleFrom(
            minimumSize: const Size(0, 36),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            textStyle: type.bodyMedium,
            foregroundColor: colors.onSurface,
            iconColor: colors.onSurfaceVariant,
            overlayColor: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
          ).copyWith(
            backgroundBuilder: altStateLayer(
              hover: colors.hoverTone,
              pressed: colors.pressedTone,
              borderRadius: BorderRadius.circular(8),
              focusShade: true,
            ),
          ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: colors.floatTone,
      surfaceTintColor: Colors.transparent,
      elevation: 4,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: colors.hairlineTone),
      ),
    ),
    cardTheme: CardThemeData(
      elevation: 0,
      color: colors.surfaceContainerLow,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    ),
    dialogTheme: DialogThemeData(
      elevation: 12,
      shadowColor: Colors.black.withValues(alpha: .45),
      barrierColor: const Color(0x52000000),
      backgroundColor: colors.floatTone,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: colors.hairlineTone),
      ),
      titleTextStyle: style(18, 26, 600, 0),
      contentTextStyle: type.bodyMedium?.copyWith(
        color: colors.onSurfaceVariant,
      ),
    ),
    chipTheme: ChipThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      labelStyle: type.labelLarge!.copyWith(
        color: WidgetStateColor.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? colors.onSurface
              : colors.onSurfaceVariant,
        ),
      ),
      iconTheme: IconThemeData(color: colors.onSurfaceVariant, size: 18),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      showCheckmark: true,
      checkmarkColor: colors.onSurface,
      backgroundColor: Colors.transparent,
      selectedColor: colors.selectedTone,
      side: WidgetStateBorderSide.resolveWith(
        // The border stays, clear once chosen, so the chip keeps its size.
        (states) => BorderSide(
          color: states.contains(WidgetState.selected)
              ? Colors.transparent
              : colors.hairlineTone,
        ),
      ),
    ),
    inputDecorationTheme: InputDecorationThemeData(
      filled: true,
      fillColor: colors.fieldTone,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide.none,
      ),
      disabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: colors.onSurface, width: 1.5),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: colors.error, width: 1.5),
      ),
      contentPadding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
    ),
    // Buttons are rounded rectangles, not pills, and shade rather than
    // ripple; the accent's own shade is a touch of its ink.
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(40, 36),
        padding: const EdgeInsets.symmetric(horizontal: 16),
        textStyle: type.labelLarge,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        overlayColor: Colors.transparent,
        backgroundBuilder: altStateLayer(
          hover: colors.onPrimary.withValues(alpha: .08),
          pressed: colors.onPrimary.withValues(alpha: .16),
          borderRadius: BorderRadius.circular(10),
        ),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        minimumSize: const Size(32, 32),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        textStyle: type.labelLarge,
        foregroundColor: colors.onSurface,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        overlayColor: Colors.transparent,
        backgroundBuilder: altStateLayer(
          hover: colors.hoverTone,
          pressed: colors.pressedTone,
          borderRadius: BorderRadius.circular(8),
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(40, 36),
        padding: const EdgeInsets.symmetric(horizontal: 16),
        textStyle: type.labelLarge,
        foregroundColor: colors.onSurface,
        side: BorderSide(color: colors.hairlineTone),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        overlayColor: Colors.transparent,
        backgroundBuilder: altStateLayer(
          hover: colors.hoverTone,
          pressed: colors.pressedTone,
          borderRadius: BorderRadius.circular(10),
        ),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style:
          IconButton.styleFrom(
            minimumSize: const Size(36, 36),
            iconSize: 20,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            foregroundColor: colors.onSurfaceVariant,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
            overlayColor: Colors.transparent,
          ).copyWith(
            backgroundBuilder: altStateLayer(
              hover: colors.hoverTone,
              pressed: colors.pressedTone,
              borderRadius: BorderRadius.circular(8),
            ),
          ),
    ),
    // What is on or chosen reads in the page's ink, not its accent, which
    // is left to the page's main action.
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (states) =>
            states.contains(WidgetState.selected) ? colors.surface : null,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => !states.contains(WidgetState.selected)
            ? null
            : states.contains(WidgetState.disabled)
            ? colors.onSurface.withValues(alpha: .12)
            : colors.onSurface,
      ),
      overlayColor: _inkOverlay(colors),
    ),
    checkboxTheme: CheckboxThemeData(
      fillColor: WidgetStateProperty.resolveWith(
        (states) => !states.contains(WidgetState.selected)
            ? null
            : states.contains(WidgetState.disabled)
            ? colors.onSurface.withValues(alpha: .38)
            : colors.onSurface,
      ),
      checkColor: WidgetStatePropertyAll(colors.surface),
      // The row around a box shades on hover; the box keeps no halo.
      overlayColor: const WidgetStatePropertyAll(Colors.transparent),
      splashRadius: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
      side: WidgetStateBorderSide.resolveWith(
        (states) => BorderSide(
          width: 1.5,
          color: states.contains(WidgetState.selected)
              ? Colors.transparent
              : colors.onSurface.withValues(
                  alpha: states.contains(WidgetState.disabled) ? .2 : .45,
                ),
        ),
      ),
    ),
    radioTheme: RadioThemeData(
      fillColor: WidgetStateProperty.resolveWith(
        (states) =>
            states.contains(WidgetState.selected) &&
                !states.contains(WidgetState.disabled)
            ? colors.onSurface
            : states.contains(WidgetState.disabled)
            ? colors.onSurface.withValues(alpha: .2)
            : colors.onSurface.withValues(alpha: .45),
      ),
      overlayColor: const WidgetStatePropertyAll(Colors.transparent),
      splashRadius: 0,
    ),
    // Progress is a thin line of the accent over a shade of ink.
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: colors.primary,
      linearTrackColor: colors.trackTone,
      circularTrackColor: Colors.transparent,
      linearMinHeight: 3,
      borderRadius: BorderRadius.circular(2),
      trackGap: 0,
      stopIndicatorRadius: 0,
      strokeWidth: 2,
      strokeCap: StrokeCap.round,
    ),
    // A thin track and a round handle; the value is written beside it.
    sliderTheme: SliderThemeData(
      // ignore: deprecated_member_use
      year2023: true,
      trackHeight: 4,
      trackShape: const AltSliderTrack(),
      thumbShape: AltSliderThumb(dark: dark, edge: colors.hairlineTone),
      overlayShape: SliderComponentShape.noOverlay,
      padding: const EdgeInsets.symmetric(
        horizontal: AltSliderThumb.radius,
        vertical: 12,
      ),
      tickMarkShape: SliderTickMarkShape.noTickMark,
      showValueIndicator: ShowValueIndicator.never,
      activeTrackColor: colors.onSurface,
      inactiveTrackColor: colors.onSurface.withValues(alpha: .16),
      disabledActiveTrackColor: colors.onSurface.withValues(alpha: .38),
      disabledInactiveTrackColor: colors.onSurface.withValues(alpha: .12),
      thumbColor: dark ? colors.onSurface : colors.surfaceContainerLowest,
      disabledThumbColor: dark
          ? colors.onSurface.withValues(alpha: .38)
          : colors.surfaceContainerLowest,
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: colors.inverseSurface,
        borderRadius: BorderRadius.circular(6),
      ),
      textStyle: type.bodySmall?.copyWith(
        color: colors.onInverseSurface,
        letterSpacing: 0,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      waitDuration: const Duration(milliseconds: 500),
    ),
    // A message floats as paper, as the session's bar does.
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: colors.floatTone,
      contentTextStyle: type.bodyMedium?.copyWith(color: colors.onSurface),
      actionTextColor: colors.onSurface,
      elevation: 4,
      width: 360,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: colors.hairlineTone),
      ),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thickness: WidgetStateProperty.resolveWith(
        (states) =>
            states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.dragged)
            ? 8
            : 6,
      ),
      radius: const Radius.circular(3),
      crossAxisMargin: 2,
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => colors.onSurface.withValues(
          alpha: states.contains(WidgetState.dragged)
              ? .45
              : states.contains(WidgetState.hovered)
              ? .32
              : .2,
        ),
      ),
      trackVisibility: const WidgetStatePropertyAll(false),
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: colors.onSurface,
      selectionColor: colors.onSurface.withValues(alpha: .16),
      selectionHandleColor: colors.onSurface,
    ),
  );
}

/// The wash under a toggle that is pointed at or pressed, in the page's ink.
WidgetStateProperty<Color?> _inkOverlay(ColorScheme colors) =>
    WidgetStateProperty.resolveWith(
      (states) => states.contains(WidgetState.pressed)
          ? colors.pressedTone
          : states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.focused)
          ? colors.hoverTone
          : null,
    );
