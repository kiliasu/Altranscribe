import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:altranscribe/shared/ui/alt_icons.dart';
import 'package:altranscribe/shared/ui/expressive.dart';
import 'package:altranscribe/shared/ui/motion.dart';
import 'package:altranscribe/shared/ui/page_layout.dart';
import 'package:altranscribe/data/services/cloud/cloud_api.dart';
import 'package:altranscribe/data/services/translation/translation_context.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/data/services/translation/translation_terms.dart';

import 'settings_dialog.dart';
import 'cloud_key_editor.dart';

import 'package:altranscribe/shared/ui/controls.dart';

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
  final keyEditor = GlobalKey<CloudKeyEditorState>();
  String? get credentialName {
    try {
      return LocalLlmService.compatibleCredentialName(address.text);
    } on FormatException {
      return null;
    }
  }

  List<String> models = [];
  int _listRequest = 0;
  LocalLlmService? _connectionCheck;
  bool connected = false;
  bool _listedDraft = false;
  bool verified = false;

  // A previous successful list or test cannot describe the current request
  // while it is pending or after it failed. Keep the choices for a retry.
  String? get connectionLabel {
    if (busy || error != null) return null;
    if (verified) return t('llmConnectionVerified');
    if (!connected ||
        (keyEditor.currentState?.hasDraft == true) != _listedDraft) {
      return null;
    }
    return t(models.isEmpty ? 'llmNoModels' : 'llmConnected');
  }

  @override
  String get title => 'translationSettings';

  /// A running summary task keeps its service; changing sources must wait.
  @override
  bool get canSave => editable && controller.updatingRecordId == null;
  @override
  void dispose() {
    _connectionCheck?.stop();
    address.dispose();
    modelInput.dispose();
    rules.dispose();
    super.dispose();
  }

  /// Opening, resuming or switching services only reads saved credentials.
  /// On a switch, the previous service's editor may still be mounted.
  @override
  Future<void> load() => listModels(automatic: true);

  CloudKeyEditorState? get _editor {
    if (usingHost) return null;
    final expected = provider.isCloud
        ? provider.cloud.name
        : provider == LlmProvider.openAICompatible
        ? credentialName
        : null;
    final editor = keyEditor.currentState;
    return editor?.widget.credentialName == expected ? editor : null;
  }

  void _keyChanged() => setState(() {
    verified = false;
    if (_listedDraft) {
      models = [];
      connected = false;
    }
  });

  Future<void> listModels({bool automatic = false}) async {
    final request = ++_listRequest;
    final service = provider;
    final endpoint = address.text;
    bool current() =>
        mounted &&
        request == _listRequest &&
        !usingHost &&
        provider == service &&
        address.text == endpoint;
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
      final draft = automatic ? null : _editor?.preview;
      final reader = draft == null
          ? controller.localTranslator
          : LocalLlmService(cloudApi: CloudApi(draft));
      final List<String> result;
      try {
        result = await reader.models(endpoint, provider: service);
      } finally {
        if (draft != null) reader.stop();
      }
      if (current()) {
        setState(() {
          models = result;
          _listedDraft = draft != null;
          connected = true;
        });
      }
    } catch (e) {
      if (!current()) return;
      if (e is SocketException) throw const FormatException('llmUnavailable');
      if (automatic && e is StateError && e.message == 'cloudKeyMissing') {
        return;
      }
      rethrow;
    }
  }

  Future<void> checkConnection() async {
    final route = ModalRoute.of(context);
    final endpoint = address.text;
    final model = selected;
    bool current() =>
        mounted &&
        route?.isCurrent != false &&
        !usingHost &&
        provider == LlmProvider.openAICompatible &&
        address.text == endpoint &&
        selected == model;
    if (!current()) return;
    if (model.isEmpty) {
      throw const FormatException('translationModelMissing');
    }
    // Closing the dialog can overlap a new session. Never prepare or stop
    // the session's translator here. The test sentence itself warms the model.
    final service = _connectionCheck = LocalLlmService(
      cloudApi: CloudApi(_editor?.preview ?? controller.credentials),
    );
    try {
      await service.prepare(endpoint, model, provider: provider);
      if (!current()) return;
      await service.translate('Hello.', 'en', 'zh');
      if (current()) setState(() => verified = true);
    } finally {
      service.stop();
      if (identical(_connectionCheck, service)) _connectionCheck = null;
    }
  }

  String get hostLlmText {
    final info = controller.remoteConnection.info;
    final model = controller.hostLlmModel;
    if (info == null) return t('noRemote');
    if (model == null) return t('hostLlmNone');
    final name = controller.remoteConnection.name;
    if (name.isEmpty) return t('noRemote');
    return t('onHost')
        .replaceFirst('{host}', name)
        .replaceFirst('{name}', '${info['llmProvider']}');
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
        AltRadioRow<bool>(
          key: const Key('llm-source-host'),
          value: true,
          title: Text(t('llmFromHost')),
          subtitle: Text(hostLlmText),
          enabled: editable,
        ),
        AltRadioRow<bool>(
          key: const Key('llm-source-own'),
          value: false,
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
            AltRadioRow<String>(
              key: ValueKey('host-model-$name'),
              value: name,
              title: Text(name),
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
    AltChoices(
      key: const Key('translation-providers'),
      labels: [for (final option in providers) option.label],
      keys: [for (final option in providers) Key('provider-${option.name}')],
      selected: providers.indexOf(provider),
      onSelected: editable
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
        key: keyEditor,
        provider: provider.cloud,
        credentials: controller.credentials,
        english: widget.english,
        enabled: canSave,
        onChanged: _keyChanged,
        onSaved: () => run(load),
      ),
    ] else ...[
      AltField(
        label: t('llmAddress'),
        child: TextField(
          key: const Key('llm-address'),
          controller: address,
          enabled: editable,
          onChanged: (_) => setState(() {
            connected = false;
            verified = false;
            models = [];
            selected = '';
            error = null;
          }),
        ),
      ),
      if (provider == LlmProvider.openAICompatible) ...[
        gap(),
        if (credentialName != null)
          CloudKeyEditor(
            key: keyEditor,
            name: credentialName,
            onChanged: _keyChanged,
            label: t('compatibleKeyLabel'),
            credentials: controller.credentials,
            english: widget.english,
            enabled: canSave,
            onSaved: () => run(load),
          ),
        AltField(
          label: t('translationModel'),
          child: TextField(
            key: const Key('llm-model-input'),
            controller: modelInput,
            enabled: editable,
            onChanged: (_) => setState(() => verified = false),
          ),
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
            clipBehavior: Clip.none,
            key: const Key('llm-check-connection'),
            onPressed: canSave ? () => run(checkConnection) : null,
            child: Text(t('llmCheckConnection')),
          ),
        if (connectionLabel case final label?)
          Text(
            label,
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
          AltRadioRow<String>(
            key: ValueKey('llm-model-$name'),
            title: Text(name),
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
        AltField(
          label: t('translationRules'),
          child: TextField(
            key: const Key('translation-rules'),
            controller: rules,
            enabled: editable,
            minLines: 2,
            maxLines: 6,
          ),
        ),
        gap(),
        pageFieldLabel(context, t('translationContext')),
        AltSwitchRow(
          key: const Key('context-auto'),
          name: t('contextAuto'),
          on: automaticContext,
          onChanged: editable
              ? (value) => setState(() => automaticContext = value)
              : null,
        ),
        AltReveal(
          child: automaticContext
              ? null
              : AltSliderRow(
                  name: t('contextCount'),
                  value: '$contextCount',
                  stacked: MediaQuery.sizeOf(context).width < 600,
                  slider: sliderWithLocalOverlay(
                    Slider(
                      key: const Key('context-count'),
                      value: contextCount.toDouble(),
                      min: 0,
                      max: 20,
                      divisions: 20,
                      onChanged: editable
                          ? (value) =>
                                setState(() => contextCount = value.round())
                          : null,
                    ),
                  ),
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
    await _editor?.savePending();
    if (!mounted) return;
    if (!serviceChanged) {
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
      if (!mounted) return;
      if (!currentModels.contains(selected)) {
        models = currentModels;
        _listedDraft = false;
        connected = true;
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
