import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:altranscribe/shared/ui/alt_icons.dart';
import 'package:altranscribe/shared/ui/expressive.dart';
import 'package:altranscribe/shared/ui/motion.dart';
import 'package:altranscribe/shared/ui/page_layout.dart';
import 'package:altranscribe/data/services/translation/translation_context.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/data/services/translation/translation_terms.dart';

import 'settings_dialog.dart';
import 'cloud_key_editor.dart';

class TranslationSettingsDialog extends SettingsDialog {
  const TranslationSettingsDialog({
    super.key,
    required super.controller,
    required super.english,
  });
  @override
  State<TranslationSettingsDialog> createState() => _TranslationSettingsState();
}

class _TranslationSettingsState
    extends SettingsDialogState<TranslationSettingsDialog> {
  late LlmProvider provider = controller.llmProvider;

  /// With a host saved, its shared text model and the user's own service
  /// are the two sources, whichever engine recognizes speech.
  late bool fromHost = controller.hostLlm;

  /// One of the host's listed models; empty follows the host's default.
  late String hostModel = controller.remoteLlmModel;
  bool get hostMode => controller.remoteConnection.address.isNotEmpty;
  bool get usingHost => hostMode && fromHost;
  // Phones can still reach online OpenAI-compatible services over HTTPS.
  List<LlmProvider> get providers => LlmProvider.values
      .where(
        (item) =>
            controller.localInferenceAllowed ||
            item.isCloud ||
            item == LlmProvider.openAICompatible,
      )
      .toList();
  late final address = TextEditingController(
    text: controller.translationAddress,
  );
  late final modelInput = TextEditingController(
    text: controller.translationModel,
  );
  late final rules = TextEditingController(text: controller.translationRules);
  late bool automaticContext = controller.translationContext.automatic;
  late int contextCount = controller.translationContext.count;
  String get selected => modelInput.text.trim();
  set selected(String value) => modelInput.text = value;
  final compatibleEditor = GlobalKey<CloudKeyEditorState>();
  String? get credentialName {
    try {
      return LocalLlmService.compatibleCredentialName(address.text);
    } on FormatException {
      return null;
    }
  }

  List<String> models = [];
  bool connected = false;
  bool verified = false;
  @override
  String get title => 'translationSettings';

  /// A running summary task keeps its service; changing sources must wait.
  @override
  bool get canSave => editable && controller.updatingRecordId == null;
  @override
  void dispose() {
    address.dispose();
    modelInput.dispose();
    rules.dispose();
    super.dispose();
  }

  /// Opening the dialog or switching services lists the models quietly:
  /// without a saved key there is nothing to list yet, and the key field
  /// already says so.
  @override
  Future<void> load() => listModels(quietWithoutKey: true);

  Future<void> listModels({bool quietWithoutKey = false}) async {
    if (mounted) {
      setState(() {
        connected = false;
        verified = false;
        models = [];
      });
    }
    // The host's model needs no lookup, and a key check would only confuse.
    if (usingHost) {
      if (controller.remoteConnection.info == null) {
        await controller.probeHost(discover: false);
      }
      return;
    }
    try {
      await compatibleEditor.currentState?.savePending();
      final result = await controller.localTranslator.models(
        address.text,
        provider: provider,
      );
      if (mounted) {
        setState(() {
          models = result;
          connected = true;
        });
      }
    } on SocketException {
      throw const FormatException('llmUnavailable');
    } on StateError catch (e) {
      if (quietWithoutKey && e.message == 'cloudKeyMissing') return;
      rethrow;
    }
  }

  Future<void> checkConnection() async {
    await compatibleEditor.currentState?.savePending();
    if (selected.isEmpty) {
      throw const FormatException('translationModelMissing');
    }
    final service = controller.localTranslator;
    try {
      await service.prepare(address.text, selected, provider: provider);
      await service.translate('Hello.', 'en', 'zh');
      if (mounted) setState(() => verified = true);
    } finally {
      service.stop();
    }
  }

  String get hostLlmText {
    final info = controller.remoteConnection.info;
    final model = controller.hostLlmModel;
    if (info == null) return t('hostLlmUnknown');
    if (model == null) return t('hostLlmNone');
    final name = controller.remoteConnection.name;
    return '${name.isEmpty ? t('noRemote') : name} · ${info['llmProvider']}';
  }

  List<Widget> sourceSection() => [
    RadioGroup<bool>(
      groupValue: fromHost,
      onChanged: (value) {
        if (value == null || !editable || value == fromHost) return;
        setState(() => fromHost = value);
        run(load);
      },
      child: choices([
        RadioListTile<bool>(
          key: const Key('llm-source-host'),
          value: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 8),
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(t('llmFromHost')),
          subtitle: Text(hostLlmText),
          enabled: editable,
        ),
        RadioListTile<bool>(
          key: const Key('llm-source-own'),
          value: false,
          contentPadding: const EdgeInsets.symmetric(horizontal: 8),
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(t('llmOwnService')),
          enabled: editable,
        ),
      ]),
    ),
    if (usingHost && controller.hostLlmModels.isNotEmpty) ...[
      gap(),
      Row(
        children: [
          Expanded(child: pageGroupTitle(context, t('hostModels'))),
          TextButton.icon(
            key: const Key('refresh-host-models'),
            onPressed: busy
                ? null
                : () => run(() => controller.probeHost(discover: false)),
            icon: const Icon(AltIcons.refresh, size: 18),
            label: Text(t('refreshHostModels')),
          ),
        ],
      ),
      RadioGroup<String>(
        groupValue: hostModel.isEmpty
            ? controller.hostLlmModel ?? ''
            : hostModel,
        onChanged: (value) {
          if (value == null || !editable) return;
          setState(
            () => hostModel = value == controller.hostLlmModel ? '' : value,
          );
        },
        child: choices([
          for (final name in controller.hostLlmModels)
            RadioListTile<String>(
              key: ValueKey('host-model-$name'),
              value: name,
              contentPadding: const EdgeInsets.symmetric(horizontal: 8),
              minTileHeight: 56,
              controlAffinity: ListTileControlAffinity.leading,
              title: Text(
                name,
                style: const TextStyle(fontSize: 16, letterSpacing: .5),
              ),
              subtitle: name == controller.hostLlmModel
                  ? Text(t('hostDefaultModel'))
                  : null,
              enabled: editable,
            ),
        ]),
      ),
    ],
  ];

  List<Widget> ownServiceSection() => [
    AltButtonGroup(
      height: 32,
      stretch: true,
      items: [
        for (final option in providers)
          AltGroupItem(option.label, key: Key('provider-${option.name}')),
      ],
      selected: {providers.indexOf(provider)},
      onPressed: editable
          ? (i) {
              final option = providers[i];
              if (provider == option) return;
              setState(() {
                provider = option;
                address.text = option == LlmProvider.ollama
                    ? 'http://127.0.0.1:11434'
                    : 'http://127.0.0.1:1234/v1';
                selected = '';
                verified = false;
              });
              run(load);
            }
          : null,
    ),
    gap(),
    if (provider.isCloud) ...[
      Text(t('cloudTextNotice')),
      CloudKeyEditor(
        key: ValueKey(provider.cloud),
        provider: provider.cloud,
        credentials: controller.credentials,
        english: widget.english,
        enabled: editable,
        onSaved: () => run(load),
      ),
    ] else ...[
      TextField(
        key: const Key('llm-address'),
        controller: address,
        enabled: editable,
        decoration: InputDecoration(labelText: t('llmAddress')),
        onChanged: (_) => setState(() {
          connected = false;
          verified = false;
          models = [];
          selected = '';
          error = null;
        }),
      ),
      if (provider == LlmProvider.openAICompatible) ...[
        gap(),
        if (credentialName != null)
          CloudKeyEditor(
            key: compatibleEditor,
            name: credentialName,
            onChanged: () => setState(() => verified = false),
            label: t('compatibleKeyLabel'),
            credentials: controller.credentials,
            english: widget.english,
            enabled: editable,
            onSaved: () => run(load),
          ),
        TextField(
          key: const Key('llm-model-input'),
          controller: modelInput,
          enabled: editable,
          onChanged: (_) => setState(() => verified = false),
          decoration: InputDecoration(labelText: t('translationModel')),
        ),
      ],
    ],
    const SizedBox(height: 4),
    Wrap(
      spacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        TextButton.icon(
          key: const Key('llm-load-models'),
          onPressed: busy ? null : () => run(listModels),
          icon: const Icon(AltIcons.refresh, size: 18),
          label: Text(t('loadModels')),
        ),
        if (provider == LlmProvider.openAICompatible)
          TextButton(
            key: const Key('llm-check-connection'),
            onPressed: canSave ? () => run(checkConnection) : null,
            child: Text(t('llmCheckConnection')),
          ),
        if (verified || connected)
          Text(
            t(
              verified
                  ? 'llmConnectionVerified'
                  : models.isEmpty
                  ? 'llmNoModels'
                  : 'llmConnected',
            ),
            style: Theme.of(context).textTheme.labelLarge?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
      ],
    ),
    gap(),
    RadioGroup<String>(
      groupValue: selected,
      onChanged: (value) {
        if (value != null && editable) {
          setState(() {
            selected = value;
            verified = false;
          });
        }
      },
      child: choices([
        for (final name in models)
          RadioListTile<String>(
            key: ValueKey('llm-model-$name'),
            contentPadding: const EdgeInsets.symmetric(horizontal: 8),
            minTileHeight: 56,
            controlAffinity: ListTileControlAffinity.leading,
            title: Text(
              name,
              style: const TextStyle(fontSize: 16, letterSpacing: .5),
            ),
            value: name,
            enabled: editable,
          ),
      ]),
    ),
    if (provider != LlmProvider.openAICompatible &&
        connected &&
        selected.isNotEmpty &&
        !models.contains(selected))
      Text(t('translationModelMissing')),
  ];

  @override
  List<Widget> contents() => [
    if (hostMode) ...[...sourceSection(), gap()],
    if (!usingHost) ...ownServiceSection(),
    gap(),
    // Folded while it holds nothing of the user's own.
    AltFold(
      key: const Key('translation-group'),
      title: t('translationToggle'),
      open:
          rules.text.trim().isNotEmpty ||
          !automaticContext ||
          !controller.translationContext.automatic,
      children: [
        // The user's own additions; the translation instructions stay fixed.
        TextField(
          key: const Key('translation-rules'),
          controller: rules,
          enabled: editable,
          minLines: 2,
          maxLines: 6,
          decoration: InputDecoration(
            labelText: t('translationRules'),
            hintText: t('translationRulesExample'),
          ),
        ),
        gap(),
        pageFieldLabel(context, t('translationContext')),
        SwitchListTile(
          key: const Key('context-auto'),
          contentPadding: EdgeInsets.zero,
          title: Text(t('contextAuto')),
          value: automaticContext,
          onChanged: editable
              ? (value) => setState(() => automaticContext = value)
              : null,
        ),
        AltReveal(
          child: automaticContext
              ? null
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    pageSliderLabel(
                      context,
                      t('contextCount'),
                      '$contextCount',
                    ),
                    sliderWithLocalOverlay(
                      Slider(
                        key: const Key('context-count'),
                        value: contextCount.toDouble(),
                        min: 0,
                        max: 20,
                        divisions: 20,
                        label: '$contextCount',
                        onChanged: editable
                            ? (value) =>
                                  setState(() => contextCount = value.round())
                            : null,
                      ),
                    ),
                  ],
                ),
        ),
      ],
    ),
  ];

  void saveTranslationChoices() {
    controller.translationRules = normalizeTranslationRules(rules.text);
    controller.translationContext = TranslationContextPolicy(
      automatic: automaticContext,
      count: contextCount,
    );
  }

  /// Whether the service or its model differs from what is saved. Only
  /// then does saving check them, so the translation requirements and the
  /// earlier lines can be changed while the service is not running.
  bool get serviceChanged =>
      fromHost != controller.hostLlm ||
      (usingHost
          ? hostModel != controller.remoteLlmModel
          : provider != controller.llmProvider ||
                address.text.trim() != controller.translationAddress ||
                selected != controller.translationModel);

  @override
  Future<void> save() async {
    if (!serviceChanged) {
      await compatibleEditor.currentState?.savePending();
      saveTranslationChoices();
      await controller.saveSettings();
      return;
    }
    if (usingHost) {
      if (hostModel.isNotEmpty &&
          !controller.hostLlmModels.contains(hostModel)) {
        throw const FormatException('remoteLlmModelMissing');
      }
      controller.hostLlm = true;
      controller.remoteLlmModel = hostModel;
      saveTranslationChoices();
      await controller.saveSettings();
      return;
    }
    if (provider == LlmProvider.openAICompatible) {
      final base = LocalLlmService.serviceAddress(address.text, provider);
      await compatibleEditor.currentState?.savePending();
      if (selected.isEmpty) {
        throw const FormatException('translationModelMissing');
      }
      if (LocalLlmService.isOnline(base) &&
          (await controller.credentials.readNamed(credentialName!)).isEmpty) {
        throw StateError('cloudKeyMissing');
      }
    } else {
      final List<String> currentModels;
      try {
        currentModels = await controller.localTranslator.models(
          address.text,
          provider: provider,
        );
      } on SocketException {
        throw const FormatException('llmUnavailable');
      }
      if (!currentModels.contains(selected)) {
        throw const FormatException('translationModelMissing');
      }
    }
    controller.hostLlm = fromHost;
    controller.llmProvider = provider;
    controller.translationAddress = address.text.trim();
    controller.translationModel = selected;
    saveTranslationChoices();
    await controller.saveSettings();
  }
}
