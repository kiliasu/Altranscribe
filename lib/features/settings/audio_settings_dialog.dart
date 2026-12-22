import 'package:material_ui/material_ui.dart';

import 'package:altranscribe/shared/ui/alt_icons.dart';

import 'package:altranscribe/shared/ui/controls.dart';
import 'package:altranscribe/shared/ui/page_layout.dart';

import 'settings_dialog.dart';

class AudioSettingsDialog extends SettingsDialog {
  const AudioSettingsDialog({
    super.key,
    required super.controller,
    required super.english,
  });
  @override
  State<AudioSettingsDialog> createState() => _AudioSettingsState();
}

class _AudioSettingsState extends SettingsDialogState<AudioSettingsDialog> {
  late String mic = controller.microphoneDevice;
  late String system = controller.systemDevice;
  late bool microphoneDenoise = controller.microphoneDenoise;
  late bool microphoneAutoGain = controller.microphoneAutoGain;
  late bool systemDenoise = controller.systemDenoise;
  late bool systemAutoGain = controller.systemAutoGain;
  List<Map<String, Object?>> devices = [];
  @override
  String get title => 'audioSettings';
  @override
  Future<void> load() async {
    final result = await controller.audio.devices();
    if (mounted) setState(() => devices = result);
  }

  /// The devices of one source to pick from, by name; one that is gone
  /// stays named as unavailable while it is still the choice.
  Widget devicePicker(
    String source,
    String selected,
    ValueChanged<String> onChanged,
  ) {
    final matches = devices
        .where((device) => device['source'] == source)
        .toList();
    final options = <String, String>{
      '': t('systemDefault'),
      if (selected.isNotEmpty &&
          !matches.any((device) => device['id'] == selected))
        selected: t('deviceUnavailable'),
      for (final device in matches)
        device['id'] as String: device['name'] as String,
    };
    final narrow = MediaQuery.sizeOf(context).width < 600;
    return AltRow(
      key: ValueKey('$source-device'),
      name: t('audioDevice'),
      stacked: narrow,
      control: SizedBox(
        width: narrow ? null : 260,
        child: AltSelect<String>(
          expand: true,
          value: selected,
          items: [
            for (final option in options.entries)
              AltSelectItem(option.key, option.value),
          ],
          onChanged: editable ? onChanged : null,
        ),
      ),
    );
  }

  @override
  List<Widget> contents() => [
    // What a phone cannot capture fails silently, so it is said once.
    if (!controller.localInferenceAllowed) ...[
      Text(t('androidSystemAudioHint')),
      gap(),
    ],
    AltSection(
      title: t('microphone'),
      children: [
        devicePicker('microphone', mic, (value) => setState(() => mic = value)),
        AltSwitchRow(
          key: const Key('microphone-denoise'),
          name: t('audioDenoise'),
          on: microphoneDenoise,
          onChanged: editable
              ? (value) => setState(() => microphoneDenoise = value)
              : null,
        ),
        AltSwitchRow(
          key: const Key('microphone-auto-gain'),
          name: t('audioAutoGain'),
          on: microphoneAutoGain,
          onChanged: editable
              ? (value) => setState(() => microphoneAutoGain = value)
              : null,
        ),
      ],
    ),
    gap(),
    AltSection(
      title: t('systemAudio'),
      children: [
        devicePicker(
          'system',
          system,
          (value) => setState(() => system = value),
        ),
        AltSwitchRow(
          key: const Key('system-denoise'),
          name: t('audioDenoise'),
          on: systemDenoise,
          onChanged: editable
              ? (value) => setState(() => systemDenoise = value)
              : null,
        ),
        AltSwitchRow(
          key: const Key('system-auto-gain'),
          name: t('audioAutoGain'),
          on: systemAutoGain,
          onChanged: editable
              ? (value) => setState(() => systemAutoGain = value)
              : null,
        ),
      ],
    ),
    gap(),
    Align(
      alignment: AlignmentDirectional.centerEnd,
      child: TextButton.icon(
        onPressed: busy ? null : () => run(load),
        icon: const Icon(AltIcons.refresh, size: 18),
        label: Text(t('refreshDevices')),
      ),
    ),
  ];
  @override
  Future<void> save() async {
    controller.microphoneDevice = mic;
    controller.systemDevice = system;
    controller.microphoneDenoise = microphoneDenoise;
    controller.microphoneAutoGain = microphoneAutoGain;
    controller.systemDenoise = systemDenoise;
    controller.systemAutoGain = systemAutoGain;
    await controller.saveSettings();
  }
}
