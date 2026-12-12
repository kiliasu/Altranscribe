import 'package:flutter/services.dart';

/// Use the same glyph widths as the app for wrapping and hit targets.
Future<void> loadAppFonts() async {
  await (FontLoader(
    'MaterialIcons',
  )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  for (final family in ['Roboto', 'NotoSansSC']) {
    final loader = FontLoader(family);
    for (final weight in ['Regular', 'Medium', 'Bold']) {
      loader.addFont(rootBundle.load('assets/fonts/$family-$weight.ttf'));
    }
    await loader.load();
  }
  for (final family in ['RobotoFlex', 'MaterialSymbolsRounded']) {
    await (FontLoader(
      family,
    )..addFont(rootBundle.load('assets/fonts/$family.ttf'))).load();
  }
}
