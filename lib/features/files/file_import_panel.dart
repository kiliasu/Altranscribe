import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/shared/ui/alt_icons.dart';
import 'package:altranscribe/shared/ui/motion.dart';
import 'package:altranscribe/shared/ui/notice.dart';
import 'package:altranscribe/shared/ui/page_layout.dart';
import 'package:altranscribe/shared/ui/tones.dart';
import 'package:altranscribe/data/services/files/audio_file_decoder.dart';
import 'package:altranscribe/data/services/files/media_paths.dart';
import 'package:altranscribe/shared/platform/mobile_platform.dart';
import 'package:altranscribe/shared/ui/press.dart';
import 'package:altranscribe/shared/ui/controls.dart';

/// Asks the panel to open the file picker, as its own button does.
class FilePickRequest extends ChangeNotifier {
  void open() => notifyListeners();
}

class FileImportPanel extends StatefulWidget {
  const FileImportPanel({
    super.key,
    required this.paths,
    required this.onChanged,
    required this.english,
    this.openRequest,
  });
  final List<String> paths;

  /// Null while this queue is being processed, including in the mini view.
  final ValueChanged<List<String>>? onChanged;
  bool get enabled => onChanged != null;
  final bool english;
  final FilePickRequest? openRequest;
  @override
  State<FileImportPanel> createState() => _FileImportPanelState();
}

class _FileImportPanelState extends State<FileImportPanel> {
  bool dragging = false;
  String? error;
  String t(String key) => strings[key]![widget.english ? 1 : 0];

  @override
  void initState() {
    super.initState();
    widget.openRequest?.addListener(choose);
  }

  @override
  void didUpdateWidget(FileImportPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled) dragging = false;
    if (oldWidget.openRequest == widget.openRequest) return;
    oldWidget.openRequest?.removeListener(choose);
    widget.openRequest?.addListener(choose);
  }

  @override
  void dispose() {
    widget.openRequest?.removeListener(choose);
    super.dispose();
  }

  Future<void> addPaths(Iterable<String> paths) async {
    if (!widget.enabled) return;
    final accepted = <String>[];
    final rejected = <String>[];
    for (final path in paths) {
      if (!isSupportedAudioFile(path) ||
          (!isDocumentUri(path) && !await File(path).exists())) {
        rejected.add(mediaFileName(path));
      } else {
        accepted.add(isDocumentUri(path) ? path : File(path).absolute.path);
      }
    }
    if (!mounted || !widget.enabled) return;
    final next = [...widget.paths];
    for (final path in accepted) {
      if (!next.any(
        (old) => MobilePlatform.android
            ? old == path
            : old.replaceAll('\\', '/').toLowerCase() ==
                  path.replaceAll('\\', '/').toLowerCase(),
      )) {
        next.add(path);
      }
    }
    setState(() {
      dragging = false;
      error = rejected.isEmpty
          ? null
          : '${t('unsupportedFile')}: ${rejected.join(', ')}';
    });
    widget.onChanged?.call(next);
  }

  Future<void> choose() async {
    if (!widget.enabled) return;
    try {
      if (MobilePlatform.android) {
        final paths = await MobilePlatform.chooseFiles();
        if (mounted) await addPaths(paths);
        return;
      }
      final files = await openFiles(
        acceptedTypeGroups: [
          XTypeGroup(label: t('file'), extensions: audioFileExtensions),
        ],
      );
      if (mounted) await addPaths(files.map((file) => file.path));
    } catch (e) {
      if (mounted && widget.enabled) setState(() => error = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DropTarget(
      key: const Key('file-drop-target'),
      enable:
          widget.enabled &&
          !MobilePlatform.android &&
          (ModalRoute.of(context)?.isCurrent ?? true),
      onDragEntered: (_) => setState(() => dragging = true),
      onDragExited: (_) {
        if (dragging) setState(() => dragging = false);
      },
      onDragDone: (details) => addPaths(details.files.map((file) => file.path)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // A section of the page: its title and the way to add files.
          Padding(
            padding: const EdgeInsetsDirectional.only(
              start: altRowBleed,
              bottom: AltGap.xs,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 32),
              child: Row(
                children: [
                  Expanded(
                    child: Text(t('file'), style: pageSectionStyle(context)),
                  ),
                  TextButton.icon(
                    key: const Key('choose-files'),
                    onPressed: widget.enabled ? choose : null,
                    icon: const Icon(AltIcons.add, size: AltIconSize.inline),
                    label: Text(t('addFiles')),
                  ),
                ],
              ),
            ),
          ),
          pageInset(
            Material(
              color: dragging ? colors.selectedTone : colors.fieldTone,
              borderRadius: BorderRadius.circular(AltRadius.inner),
              clipBehavior: Clip.antiAlias,
              child: CustomPaint(
                foregroundPainter: _DropOutline(
                  dragging ? colors.onSurfaceVariant : colors.hairlineTone,
                ),
                child: AltTap(
                  onTap: widget.enabled ? choose : null,
                  borderRadius: BorderRadius.circular(AltRadius.inner),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 140),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 20,
                        vertical: 24,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            AltIcons.uploadFile,
                            size: AltIconSize.hero,
                            color: colors.onSurfaceVariant,
                          ),
                          const SizedBox(height: AltGap.m),
                          Text(
                            // A phone has nothing to drag from.
                            t(
                              !widget.enabled
                                  ? 'fileQueueLocked'
                                  : MobilePlatform.android
                                  ? 'tapToChooseFiles'
                                  : 'dropFiles',
                            ),
                            textAlign: TextAlign.center,
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w500),
                          ),
                          if (widget.enabled) ...[
                            const SizedBox(height: 4),
                            Text(
                              t('fileFormats'),
                              textAlign: TextAlign.center,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: colors.onSurfaceVariant),
                            ),
                          ],
                          if (widget.paths.isNotEmpty) ...[
                            const SizedBox(height: 16),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              alignment: WrapAlignment.center,
                              children: [
                                for (var i = 0; i < widget.paths.length; i++)
                                  AltTag(
                                    icon: AltIcons.audioFile,
                                    label: mediaFileName(widget.paths[i]),
                                    removeKey: ValueKey('remove-file-$i'),
                                    removeTooltip: t('removeFile'),
                                    onRemove: widget.enabled
                                        ? () => widget.onChanged?.call(
                                            [...widget.paths]..removeAt(i),
                                          )
                                        : null,
                                  ),
                              ],
                            ),
                          ],
                          AltReveal(
                            child: error == null
                                ? null
                                : Padding(
                                    padding: const EdgeInsets.only(top: 12),
                                    child: AltNotice.error(error!),
                                  ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DropOutline extends CustomPainter {
  _DropOutline(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          (Offset.zero & size).deflate(.5),
          const Radius.circular(AltRadius.inner),
        ),
      );
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    for (final metric in path.computeMetrics()) {
      for (double start = 0; start < metric.length; start += 8) {
        canvas.drawPath(
          metric.extractPath(start, (start + 4).clamp(0, metric.length)),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_DropOutline oldDelegate) => oldDelegate.color != color;
}
