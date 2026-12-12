import 'package:material_ui/material_ui.dart';
import 'package:altranscribe/shared/ui/notice.dart';
import 'package:altranscribe/shared/ui/motion.dart';
import 'package:altranscribe/shared/ui/page_layout.dart';

import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';

abstract class SettingsDialog extends StatefulWidget {
  const SettingsDialog({
    super.key,
    required this.controller,
    required this.english,
  });
  final RealtimeController controller;
  final bool english;
}

abstract class SettingsDialogState<T extends SettingsDialog> extends State<T>
    with WidgetsBindingObserver {
  bool busy = false;
  String? error;
  RealtimeController get controller => widget.controller;
  bool get allowDuringSession => false;
  bool get editable => !busy && (allowDuringSession || !controller.active);
  bool get canSave => editable;
  String t(String key) => strings[key]![widget.english ? 1 : 0];
  String get title;
  List<Widget> contents();
  Future<void> load();
  Future<void> save();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    run(load);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !busy) run(load);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> run(
    Future<void> Function() operation, {
    bool close = false,
  }) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await operation();
      if (close && mounted) Navigator.pop(context);
    } catch (e) {
      final key = e.toString().replaceFirst(
        RegExp(r'^(FormatException|Bad state):\s*'),
        '',
      );
      if (mounted) {
        setState(
          () => error = strings.containsKey(key) ? t(key) : e.toString(),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget gap() => const SizedBox(height: AltGap.m);

  /// A list to choose from: rows on the dialog itself, hairlines between.
  Widget choices(List<Widget> children) => AltRows(children: children);

  @override
  Widget build(BuildContext context) => AlertDialog(
    insetPadding: EdgeInsets.symmetric(
      horizontal: MediaQuery.sizeOf(context).width * .05,
      vertical: 24,
    ),
    constraints: BoxConstraints(
      maxWidth: 560,
      maxHeight: MediaQuery.sizeOf(context).height * .85,
    ),
    titlePadding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
    // Rows reach 12 px past the text, as on the pages; the rest is inset.
    contentPadding: const EdgeInsets.symmetric(horizontal: 12),
    actionsPadding: const EdgeInsets.fromLTRB(24, 24, 24, 24),
    title: Text(t(title)),
    content: SizedBox(
      width: 512 + 2 * altRowBleed,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: EdgeFade(
              top: 12,
              bottom: 16,
              color: DialogTheme.of(context).backgroundColor,
              scrollAware: true,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final child in [
                      if (controller.active && !allowDuringSession) ...[
                        AltNotice(t('settingsLocked')),
                        gap(),
                      ],
                      ...contents(),
                      if (busy) ...[gap(), const LinearProgressIndicator()],
                    ])
                      altBleeds(child) ? child : pageInset(child),
                  ],
                ),
              ),
            ),
          ),
          // Show failures beside the actions even when the form is long.
          // A verbose service reply scrolls independently of the controls.
          if (error != null) ...[
            gap(),
            pageInset(
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * .2,
                ),
                child: SingleChildScrollView(
                  primary: false,
                  child: AltNotice.error(error!, selectable: true),
                ),
              ),
            ),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        clipBehavior: Clip.none,
        onPressed: () => Navigator.pop(context),
        child: Text(t('cancel')),
      ),
      FilledButton(
        onPressed: canSave ? () => run(save, close: true) : null,
        child: Text(t('save')),
      ),
    ],
  );
}
