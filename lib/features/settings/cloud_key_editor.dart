import 'package:material_ui/material_ui.dart';
import 'package:altranscribe/shared/ui/notice.dart';

import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/cloud/credential_store.dart';
import 'package:altranscribe/shared/ui/controls.dart';

/// Saves one API key: a fixed cloud provider's, or a named key such as the one
/// for an OpenAI-compatible service.
class CloudKeyEditor extends StatefulWidget {
  const CloudKeyEditor({
    super.key,
    this.provider,
    this.name,
    this.label,
    required this.credentials,
    required this.english,
    required this.enabled,
    this.onSaved,
    this.onChanged,
  }) : assert(provider != null || name != null);
  final CloudProvider? provider;
  final String? name;
  final String? label;
  final CredentialStore credentials;
  final bool english, enabled;
  final Future<void> Function()? onSaved;
  final VoidCallback? onChanged;
  String get credentialName => name ?? provider!.name;
  @override
  State<CloudKeyEditor> createState() => CloudKeyEditorState();
}

class CloudKeyEditorState extends State<CloudKeyEditor> {
  final input = TextEditingController();
  int _readRequest = 0;
  bool configured = false, busy = false;
  bool get hasDraft => input.text.trim().isNotEmpty;
  String get keyHint {
    if (!configured) return t('cloudKeyNotSaved');
    return t(hasDraft ? 'cloudKeyDraft' : 'cloudKeySaved');
  }

  String? error;
  String t(String key) => strings[key]![widget.english ? 1 : 0];
  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void didUpdateWidget(CloudKeyEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.credentialName != widget.credentialName) {
      input.clear();
      configured = false;
      error = null;
      load();
    }
  }

  Future<void> load() async {
    final name = widget.credentialName;
    final request = ++_readRequest;
    bool current() =>
        mounted && request == _readRequest && name == widget.credentialName;
    try {
      final value = (await widget.credentials.readNamed(name)).isNotEmpty;
      if (current()) setState(() => configured = value);
    } catch (_) {
      if (current()) setState(() => error = t('cloudKeyReadFailed'));
    }
  }

  /// Used by the containing dialog before saving or checking its configuration.
  Future<void> savePending() async {
    if (!hasDraft) return;
    if (busy) throw StateError('cloudKeySavePending');
    await persist(input.text);
  }

  Future<void> persist(String value) async {
    final name = widget.credentialName;
    _readRequest++;
    await widget.credentials.writeNamed(name, value);
    if (!mounted || name != widget.credentialName) return;
    input.clear();
    await load();
  }

  Future<void> save({bool remove = false}) async {
    if (!widget.enabled || busy || (!remove && !hasDraft)) {
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    final name = widget.credentialName;
    try {
      await persist(remove ? '' : input.text);
      if (!mounted || name != widget.credentialName) return;
      widget.onChanged?.call();
      if (!remove) await widget.onSaved?.call();
    } catch (_) {
      if (mounted && name == widget.credentialName) {
        setState(() => error = t('cloudKeySaveFailed'));
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AltField(
          label: widget.label ?? '${widget.provider!.label} API Key',
          child: TextField(
            key: Key('api-key-${widget.credentialName}'),
            controller: input,
            onChanged: (_) {
              setState(() {});
              widget.onChanged?.call();
            },
            obscureText: true,
            enableSuggestions: false,
            autocorrect: false,
            enabled: widget.enabled && !busy,
            decoration: InputDecoration(helperText: keyHint, helperMaxLines: 3),
          ),
        ),
        Wrap(
          spacing: 8,
          children: [
            TextButton(
              clipBehavior: Clip.none,
              onPressed: widget.enabled && !busy ? save : null,
              child: Text(t('cloudSaveKey')),
            ),
            if (configured)
              TextButton(
                clipBehavior: Clip.none,
                onPressed: widget.enabled && !busy
                    ? () => save(remove: true)
                    : null,
                child: Text(t('cloudRemoveKey')),
              ),
          ],
        ),
        if (error != null) ...[
          const SizedBox(height: 8),
          AltNotice.error(error!, selectable: true),
        ],
      ],
    ),
  );
}
