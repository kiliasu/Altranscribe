import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:altranscribe/shared/ui/motion.dart';

import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/app/theme/app_theme.dart';
import 'package:altranscribe/app/version.dart';
import 'package:altranscribe/data/services/logging/app_log.dart';
import 'package:altranscribe/shared/platform/mobile_platform.dart';
import 'package:altranscribe/shared/ui/alt_icons.dart';
import 'package:altranscribe/shared/ui/expressive.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:altranscribe/features/settings/audio_settings_dialog.dart';
import 'package:altranscribe/features/settings/model_settings_dialog.dart';
import 'package:altranscribe/features/settings/translation_settings_dialog.dart';
import 'package:altranscribe/features/settings/caption_settings_dialog.dart';

import 'package:altranscribe/shared/ui/page_layout.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({
    super.key,
    required this.live,
    required this.english,
    required this.themeMode,
    required this.palette,
    required this.reduceMotion,
    required this.onLocale,
    required this.onTheme,
    required this.onPalette,
    required this.onMotion,
    required this.captionSize,
    required this.onCaptionSize,
    required this.modelSummary,
    required this.llmSummary,
    required this.audioSummary,
  });
  final RealtimeController live;
  final bool english;
  final ThemeMode themeMode;
  final AppPalette palette;
  final bool reduceMotion;
  final ValueChanged<bool> onLocale;
  final ValueChanged<ThemeMode> onTheme;
  final ValueChanged<AppPalette> onPalette;
  final ValueChanged<bool> onMotion;
  final double captionSize;
  final ValueChanged<double> onCaptionSize;
  final String modelSummary;
  final String llmSummary;
  final String audioSummary;

  String t(String key) => strings[key]![english ? 1 : 0];
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    Future<void> audioSettings() => showAltDialog<void>(
      context: context,
      builder: (_) => AudioSettingsDialog(controller: live, english: english),
    );

    Future<void> modelSettings() => showAltDialog<void>(
      context: context,
      builder: (_) => ModelSettingsDialog(controller: live, english: english),
    );

    Future<void> translationSettings() => showAltDialog<void>(
      context: context,
      builder: (_) =>
          TranslationSettingsDialog(controller: live, english: english),
    );

    Future<void> captionSettings() => showAltDialog<void>(
      context: context,
      builder: (_) => CaptionSettingsDialog(controller: live, english: english),
    );

    Future<void> privacyDialog() => showAltDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(AltIcons.shield),
        title: Text(t('privacy')),
        content: Text('${t('storedLocally')}\n\n${t('processingPrivacy')}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(t('done')),
          ),
        ],
      ),
    );

    // Windows opens the folder; a phone offers the newest file through the share sheet.
    Future<void> openLogs() async {
      final log = AppLog.instance;
      final directory = log.directory;
      if (directory == null) return;
      try {
        if (MobilePlatform.android) {
          final latest = await log.latest();
          if (latest == null) {
            if (context.mounted) {
              ScaffoldMessenger.of(context)
                  .showSnackBar(SnackBar(content: Text(t('noLogYet'))));
            }
            return;
          }
          await MobilePlatform.shareFile(latest.path, 'text/plain');
        } else {
          await Process.start('explorer.exe', [
            directory.path,
          ], mode: ProcessStartMode.detached);
        }
      } catch (e) {
        log.warn('settings', 'Opening the log folder failed: $e');
      }
    }

    final rows = [
      AltEntryRow(
        key: const ValueKey('settings-audioSettings'),
        icon: AltIcons.headsetMic,
        title: t('audioSettings'),
        value: audioSummary,
        onTap: audioSettings,
      ),
      AltEntryRow(
        key: const ValueKey('settings-modelsEntry'),
        icon: AltIcons.graphicEq,
        title: t('modelsEntry'),
        value: modelSummary,
        onTap: modelSettings,
      ),
      AltEntryRow(
        key: const ValueKey('settings-translationSettings'),
        icon: AltIcons.translate,
        title: t('translationSettings'),
        value: llmSummary,
        onTap: translationSettings,
      ),
    ];
    final link = TextButton.styleFrom(
      textStyle: text.bodySmall,
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 8),
    );
    return pageStack([
      pagePanel(
        context,
        pageStack([
          pagePanelHeader(context, t('modelSettings')),
          ...rows,
          const SizedBox(height: AltGap.s),
        ], gap: 0),
      ),
      pageColumns(
        context,
        pagePanel(
          context,
          // The way to the floating captions keeps to the foot of the panel
          // when it stands beside a taller one.
          Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              pagePanelHeader(context, t('captions')),
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  altPanelInset,
                  AltGap.s,
                  altPanelInset,
                  AltGap.s,
                ),
                child: pageStack([
                  pagePanel(
                    context,
                    pageStack([
                      Text(
                        t('captionPreview'),
                        style: text.bodyLarge?.copyWith(
                          fontSize: captionSize,
                          height: 1.45,
                          letterSpacing: .2,
                        ),
                      ),
                      Text(
                        'Make the conversation clear.',
                        style: text.bodyLarge?.copyWith(
                          fontSize: captionSize,
                          height: 1.45,
                          letterSpacing: .2,
                          fontWeight: FontWeight.w500,
                          color: colors.primary,
                        ),
                      ),
                    ], gap: 6),
                    radius: altInnerRadius,
                    padding: const EdgeInsets.all(altPanelInset),
                    color: colors.surfaceContainerHighest,
                  ),
                  Row(
                    children: [
                      SizedBox(
                        width: AltIconSize.lead,
                        child: Icon(
                          AltIcons.textDecrease,
                          size: AltIconSize.control,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: AltGap.m),
                      Expanded(
                        child: sliderWithLocalOverlay(
                          Slider(
                            key: const Key('caption-size'),
                            value: captionSize,
                            min: 16,
                            max: 36,
                            divisions: 10,
                            label: '${captionSize.round()}',
                            onChanged: onCaptionSize,
                          ),
                        ),
                      ),
                      const SizedBox(width: AltGap.m),
                      SizedBox(
                        width: AltIconSize.lead,
                        child: Icon(
                          AltIcons.textIncrease,
                          size: AltIconSize.lead,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: AltGap.m),
                      SizedBox(
                        width: 28,
                        child: Text(
                          '${captionSize.round()}',
                          textAlign: TextAlign.right,
                          style: text.labelLarge?.copyWith(
                            fontWeight: FontWeight.w700,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                  ),
                ]),
              ),
              Padding(
                padding: const EdgeInsets.only(bottom: AltGap.s),
                child: AltEntryRow(
                  key: const Key('caption-settings'),
                  icon: AltIcons.subtitles,
                  title: t('floatingCaptions'),
                  onTap: captionSettings,
                ),
              ),
            ],
          ),
        ),
        pagePanel(
          context,
          pageStack([
            Text(t('appearance'), style: text.titleMedium),
            pageStack([
              pageFieldLabel(context, t('interfaceLanguage')),
              AltButtonGroup(
                items: const [
                  AltGroupItem('简体中文', key: Key('interface-zh')),
                  AltGroupItem('English', key: Key('interface-en')),
                ],
                selected: {english ? 1 : 0},
                onPressed: (i) => onLocale(i == 1),
              ),
            ], gap: 8),
            pageStack([
              pageFieldLabel(context, t('themeLabel')),
              AltButtonGroup(
                items: [
                  AltGroupItem(t('light'), icon: AltIcons.lightMode),
                  AltGroupItem(t('dark'), icon: AltIcons.darkMode),
                  AltGroupItem(t('system'), icon: AltIcons.brightnessAuto),
                ],
                selected: {
                  themeMode == ThemeMode.light
                      ? 0
                      : themeMode == ThemeMode.dark
                      ? 1
                      : 2,
                },
                onPressed: (i) => onTheme(
                  [ThemeMode.light, ThemeMode.dark, ThemeMode.system][i],
                ),
              ),
            ], gap: 8),
            pageStack([
              pageFieldLabel(context, t('palette')),
              AltButtonGroup(
                items: [
                  AltGroupItem(t('amber'), key: const Key('palette-amber')),
                  AltGroupItem(
                    t('baseline'),
                    key: const Key('palette-baseline'),
                  ),
                ],
                selected: {palette.index},
                onPressed: (i) => onPalette(AppPalette.values[i]),
              ),
            ], gap: 8),
            Row(
              children: [
                Expanded(child: Text(t('reduceMotion'), style: text.bodyLarge)),
                const SizedBox(width: 16),
                Switch(
                  key: const Key('reduce-motion'),
                  value: reduceMotion,
                  onChanged: onMotion,
                ),
              ],
            ),
          ]),
          padding: const EdgeInsets.all(altPanelInset),
        ),
      ),
      Padding(
        padding: const EdgeInsetsDirectional.only(
          start: altPanelInset,
          end: AltGap.m,
        ),
        child: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: AltGap.s,
          children: [
            Text(
              'Altranscribe $appVersion',
              key: const Key('app-version'),
              style: text.bodySmall?.copyWith(color: colors.onSurfaceVariant),
            ),
            TextButton(
              key: const ValueKey('settings-privacy'),
              style: link,
              onPressed: privacyDialog,
              child: Text(t('privacy')),
            ),
            if (AppLog.instance.directory != null)
              TextButton(
                key: const ValueKey('settings-logs'),
                style: link,
                onPressed: openLogs,
                child: Text(t(MobilePlatform.android ? 'shareLog' : 'logs')),
              ),
          ],
        ),
      ),
    ]);
  }
}
