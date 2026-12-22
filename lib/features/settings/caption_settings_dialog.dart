import 'package:material_ui/material_ui.dart';
import 'package:altranscribe/shared/ui/tones.dart';

import 'package:altranscribe/shared/ui/expressive.dart';
import 'package:altranscribe/shared/ui/page_layout.dart';
import 'package:altranscribe/data/models/caption_preferences.dart';

import 'package:altranscribe/shared/ui/controls.dart';

import 'settings_dialog.dart';

class CaptionSettingsDialog extends SettingsDialog {
  const CaptionSettingsDialog({
    super.key,
    required super.controller,
    required super.english,
  });
  @override
  State<CaptionSettingsDialog> createState() => _CaptionSettingsState();
}

class _CaptionSettingsState extends SettingsDialogState<CaptionSettingsDialog> {
  late CaptionPreferences value = controller.captionPreferences;
  @override
  bool get allowDuringSession => true;
  @override
  String get title => 'floatingCaptions';
  @override
  Future<void> load() async {}
  @override
  Future<void> save() => controller.setCaptionPreferences(value);
  @override
  List<Widget> contents() {
    final colors = Theme.of(context).colorScheme;
    final narrow = MediaQuery.sizeOf(context).width < 600;
    String fontName(String font) => switch (font) {
      'RobotoFlex' => 'Roboto Flex',
      'NotoSansSC' => 'Noto Sans SC',
      _ => font,
    };
    return [
      // A small copy of the caption window: its background, at its opacity.
      Container(
        key: const Key('caption-sample'),
        padding: const EdgeInsets.all(AltGap.l),
        decoration: BoxDecoration(
          color: colors.surfaceContainer.withValues(alpha: value.opacity),
          borderRadius: BorderRadius.circular(AltRadius.large),
          border: Border.all(color: colors.hairlineTone),
        ),
        child: Text(
          t('captionSample'),
          style: TextStyle(
            fontFamily: value.font,
            fontFamilyFallback: const ['NotoSansSC'],
            fontSize: value.fontSize,
            height: 1.4,
            color: colors.onSurface,
          ),
        ),
      ),
      gap(),
      AltRows(
        children: [
          AltSliderRow(
            name: t('captionSentences'),
            value: '${value.sentences}',
            stacked: narrow,
            slider: sliderWithLocalOverlay(
              Slider(
                key: const Key('caption-sentences'),
                value: value.sentences.toDouble(),
                min: 1,
                max: 8,
                divisions: 7,
                onChanged: editable
                    ? (n) => setState(
                        () => value = value.copyWith(sentences: n.round()),
                      )
                    : null,
              ),
            ),
          ),
          AltSwitchRow(
            key: const Key('caption-original'),
            name: t('captionOriginal'),
            on: value.original,
            onChanged: editable && (!value.original || value.translation)
                ? (on) => setState(() => value = value.copyWith(original: on))
                : null,
          ),
          AltSwitchRow(
            key: const Key('caption-translation'),
            name: t('captionTranslation'),
            on: value.translation,
            onChanged: editable && (!value.translation || value.original)
                ? (on) =>
                      setState(() => value = value.copyWith(translation: on))
                : null,
          ),
          AltSliderRow(
            name: t('captionOpacity'),
            value: '${(value.opacity * 100).round()}%',
            stacked: narrow,
            slider: sliderWithLocalOverlay(
              Slider(
                key: const Key('caption-opacity'),
                value: value.opacity,
                min: .4,
                max: 1,
                onChanged: editable
                    ? (n) => setState(() => value = value.copyWith(opacity: n))
                    : null,
              ),
            ),
          ),
          AltSliderRow(
            name: t('subtitleSize'),
            value: '${value.fontSize.round()}',
            stacked: narrow,
            slider: sliderWithLocalOverlay(
              Slider(
                key: const Key('caption-font-size'),
                value: value.fontSize,
                min: 14,
                max: 48,
                divisions: 17,
                onChanged: editable
                    ? (n) => setState(() => value = value.copyWith(fontSize: n))
                    : null,
              ),
            ),
          ),
          AltRow(
            name: t('captionFont'),
            stacked: narrow,
            control: SizedBox(
              width: narrow ? null : 236,
              child: AltSelect<String>(
                key: const Key('caption-font'),
                expand: true,
                value: value.font,
                items: [
                  for (final font in CaptionPreferences.fonts)
                    AltSelectItem(font, fontName(font)),
                ],
                onChanged: editable
                    ? (font) =>
                          setState(() => value = value.copyWith(font: font))
                    : null,
              ),
            ),
          ),
        ],
      ),
    ];
  }
}
