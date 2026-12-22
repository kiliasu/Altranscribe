import 'package:altranscribe/features/records/record_page.dart';
import 'package:altranscribe/shared/ui/page_layout.dart';
import 'package:altranscribe/shared/ui/tones.dart';
import 'package:altranscribe/shared/ui/window_bar.dart';
import 'package:altranscribe/app/l10n/localized_issue.dart';
import 'package:altranscribe/shared/ui/confirmation_dialog.dart';
import 'package:altranscribe/shared/ui/elapsed_text.dart';
import 'package:altranscribe/shared/ui/motion.dart';
import 'package:altranscribe/shared/ui/notice.dart';
import 'package:altranscribe/shared/ui/transcript_tile.dart';
import 'package:altranscribe/shared/ui/transcript_scroll_controller.dart';
import 'package:altranscribe/features/records/batch_export.dart';
import 'package:altranscribe/features/records/records_screen.dart';
import 'package:altranscribe/features/records/record_labels.dart';
import 'package:altranscribe/features/remote/devices_screen.dart';
import 'package:altranscribe/features/settings/settings_screen.dart';
import 'package:altranscribe/data/models/transcript_record.dart';

import 'dart:async';
import 'dart:ui' show AppExitResponse;
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show kBackMouseButton;
import 'package:flutter/rendering.dart' show RenderProxyBox, ScrollDirection;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/app/theme/app_theme.dart';
import 'package:altranscribe/shared/ui/alt_icons.dart';
import 'package:altranscribe/shared/ui/audio_visualizer.dart';
import 'package:altranscribe/shared/ui/expressive.dart';
import 'package:altranscribe/data/services/models/model_catalog.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:altranscribe/features/settings/audio_settings_dialog.dart';
import 'package:altranscribe/features/settings/model_settings_dialog.dart';
import 'package:altranscribe/features/settings/translation_settings_dialog.dart';
import 'package:altranscribe/features/settings/caption_settings_dialog.dart';
import 'package:altranscribe/features/files/file_import_panel.dart';
import 'package:altranscribe/data/services/files/text_cleanup.dart';
import 'package:altranscribe/data/services/files/audio_file_decoder.dart';
import 'package:altranscribe/shared/platform/mobile_platform.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/shared/ui/press.dart';
import 'package:altranscribe/shared/ui/controls.dart';

class AltranscribeHome extends StatefulWidget {
  const AltranscribeHome({
    super.key,
    required this.english,
    required this.themeMode,
    required this.palette,
    required this.reduceMotion,
    required this.onLocale,
    required this.onTheme,
    required this.onPalette,
    required this.onMotion,
    required this.realtime,
  });

  final bool english;
  final ThemeMode themeMode;
  final AppPalette palette;
  final bool reduceMotion;
  final ValueChanged<bool> onLocale;
  final ValueChanged<ThemeMode> onTheme;
  final ValueChanged<AppPalette> onPalette;
  final ValueChanged<bool> onMotion;
  final RealtimeController realtime;

  @override
  State<AltranscribeHome> createState() => _AltranscribeHomeState();
}

class _AltranscribeHomeState extends State<AltranscribeHome>
    with SingleTickerProviderStateMixin {
  int page = 0;
  bool minimized = false;
  int sessionShape = math.Random().nextInt(AltLoading.shapeCount);
  bool get confirmingDiscard => live.discardConfirmationPending;
  String recordQuery = '';

  /// The records picked in the library to be exported together, by id; null
  /// while none are being picked.
  Set<String>? picked;

  /// The transcript open as the library's page of it, by id; null while
  /// the library shows its list.
  String? recordId;

  /// How many transcripts have been opened: each opening starts at its
  /// top.
  int recordOpenings = 0;

  /// The transcript whose page was just closed, see
  /// [RecordsScreen.returnTo].
  String? closedRecord;

  /// The transcript the library shows as a page, while it still exists.
  TranscriptRecord? get libraryRecord => page != 1 || recordId == null
      ? null
      : live.records.where((record) => record.id == recordId).firstOrNull;
  bool get showSession =>
      session && !live.backgroundFinishing && !minimized && page == 0;
  bool get narrow => MediaQuery.sizeOf(context).width < 840;

  /// How far above the window's foot the bars float: above the tab bar on
  /// a phone.
  double get floatBottom => narrow ? 72 : 20;

  /// The height of what floats over a page's end, the picking bar and the
  /// corner a running session is kept in, as last laid out.
  double floating = 0;
  bool fileMode = false;
  bool microphone = true;
  bool systemAudio = false;
  bool translate = true;
  bool get directTranslation =>
      live.cloudSpeech && live.cloudDirectTranslation && translate && !fileMode;

  /// Whether the running session translates by speech directly: as its
  /// record says, or until the record exists, as it was started.
  bool get sessionDirect => live.record?.directTranslation ?? directTranslation;
  bool get automaticLanguage =>
      live.cloudSpeech && (live.cloudAutoLanguage || directTranslation);
  RealtimeController get live => widget.realtime;
  bool get session => live.active;

  /// Start and what stands in its way stay at the start page's foot unless
  /// a live session runs, whose corner panel then stands for it.
  bool get startFoot => !session || live.backgroundFinishing;

  /// The session's bar drops its level meter, backlog and text-size buttons
  /// where the room beside the sidebar is short, as it does on a phone.
  bool get tightBar =>
      narrow || MediaQuery.sizeOf(context).width - railWidth - 32 < 660;
  bool get paused => live.phase == SessionPhase.paused;
  bool get sharing => live.sharedHost.running;
  String sourceLanguage = 'English';
  String targetLanguage = '简体中文';
  late final swapAnimation = AnimationController(
    vsync: this,
    duration: AltMotion.spring,
    value: 1,
  );
  int swapCount = 0;
  String? previousSource, previousTarget;
  double captionSize = 22;
  final fileOptions = <bool>[false, false, false, false];
  List<String> filePaths = [];
  final openFiles = FilePickRequest();
  final searchFocus = FocusNode();

  /// The way back from a transcript's page; whether it had the keyboard
  /// when pressed says how the page was left.
  final closeRecordFocus = FocusNode(debugLabel: 'close record');
  String preferredSpellings = '';
  final scrollBucket = PageStorageBucket();
  late final sessionScroll = TranscriptScrollController(
    following: () => followLatest && followArmed,
  );
  bool followLatest = true;
  bool followScheduled = false;

  /// The next layout may move to the end: the transcript changed, the page
  /// was entered or following was turned on. Other layouts, such as rows
  /// built while the user scrolls, keep the reading position.
  bool followArmed = false;

  /// The reader is scrolling the transcript by hand.
  bool userScrolling = false;

  /// How many lines of [shownRecord] the session page had built. A line
  /// beyond them rises in when it first appears; one the reader scrolls
  /// back to does not.
  int shownLines = 0;
  String? shownRecord;

  /// The live panel has scrolled out of view. Its shapes and waves then
  /// stop moving, so a long session draws frames only when text changes.
  final panelHidden = ValueNotifier<bool>(false);
  final panelKey = GlobalKey();

  /// The transcript a session just saved, acknowledged for a moment.
  TranscriptRecord? acknowledged;
  Timer? acknowledgeTimer;
  bool wasSession = false;
  int transcriptRevision = -1;
  String? anchorRecord;

  AppLifecycleListener? _lifecycle;
  bool _exitPrompt = false;

  Future<AppExitResponse> _requestExit() async {
    if (_exitPrompt) return AppExitResponse.cancel;
    if (!live.hasUnfinishedWork) return AppExitResponse.exit;
    _exitPrompt = true;
    var waiting = false;
    var failed = false;
    try {
      final exit = await showAltDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => StatefulBuilder(
          builder: (context, update) {
            final recording =
                live.active &&
                !live.processingFiles &&
                live.phase != SessionPhase.stopping;
            Future<void> finish() async {
              update(() => waiting = true);
              var saved = false;
              try {
                saved = await live.finishForExit();
              } catch (_) {
                // Stay open on failure so the user can inspect the result.
              }
              if (!context.mounted ||
                  ModalRoute.of(context)?.isCurrent != true) {
                return;
              }
              if (saved) {
                Navigator.pop(context, true);
              } else {
                update(() {
                  waiting = false;
                  failed = true;
                });
              }
            }

            return AlertDialog(
              constraints: const BoxConstraints(maxWidth: 480),
              title: Text(t(waiting ? 'exitSaving' : 'exitActive')),
              content: Text(t(failed ? 'exitFailed' : 'exitRisk')),
              actions: [
                TextButton(
                  key: const Key('exit-now'),
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(
                    t('exitNow'),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
                TextButton(
                  key: const Key('exit-cancel'),
                  onPressed: () => Navigator.pop(context, false),
                  child: Text(t('cancel')),
                ),
                if (!failed)
                  FilledButton(
                    key: const Key('exit-finish'),
                    onPressed: waiting ? null : finish,
                    child: Text(t(recording ? 'exitStop' : 'exitFinish')),
                  ),
              ],
            );
          },
        ),
      );
      return exit == true ? AppExitResponse.exit : AppExitResponse.cancel;
    } finally {
      _exitPrompt = false;
    }
  }

  @override
  void initState() {
    super.initState();
    if (altWindowFrame) {
      _lifecycle = AppLifecycleListener(onExitRequested: _requestExit);
    }
    restoreChoices();
    live.addListener(refresh);
    live.sharedHost.addListener(refresh);
    MobilePlatform.importedFiles.addListener(importMobileFiles);
    WidgetsBinding.instance.addPostFrameCallback((_) => importMobileFiles());
    wasSession = session;
    scheduleFollow();
  }

  static String languageName(Object? code, String fallback) =>
      languageCodes.entries
          .where((entry) => entry.value == code)
          .map((entry) => entry.key)
          .firstOrNull ??
      fallback;

  /// The screen opens with what was chosen last time.
  void restoreChoices() {
    final saved = live.interface;
    fileMode = saved['fileMode'] == true;
    microphone = saved['microphone'] as bool? ?? true;
    systemAudio = saved['systemAudio'] as bool? ?? false;
    translate = saved['translate'] as bool? ?? true;
    sourceLanguage = languageName(saved['source'], 'English');
    targetLanguage = languageName(saved['target'], '简体中文');
    captionSize = ((saved['textSize'] as num?)?.toDouble() ?? 22)
        .clamp(16, 36)
        .toDouble();
    final options = saved['fileOptions'];
    if (options is List && options.length == fileOptions.length) {
      for (var i = 0; i < options.length; i++) {
        fileOptions[i] = options[i] == true;
      }
    }
    preferredSpellings = saved['spellings'] as String? ?? '';
  }

  /// Every choice made on this screen is kept for the next run. Nothing is
  /// written while they are unchanged.
  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    live
      ..remember('fileMode', fileMode)
      ..remember('microphone', microphone)
      ..remember('systemAudio', systemAudio)
      ..remember('translate', translate)
      ..remember('source', languageCodes[sourceLanguage])
      ..remember('target', languageCodes[targetLanguage])
      ..remember('textSize', captionSize)
      ..remember('fileOptions', fileOptions)
      ..remember('spellings', preferredSpellings);
  }

  void refresh() {
    if (!mounted) return;
    sessionScroll.captureAnchor();
    if (anchorRecord != live.record?.id) {
      sessionScroll.resetAnchors();
      anchorRecord = live.record?.id;
    }
    if (session && !wasSession) {
      acknowledgeTimer?.cancel();
      acknowledged = null;
      sessionShape = math.Random().nextInt(AltLoading.shapeCount);
      followLatest = true;
      minimized = false;
    }
    final contentChanged = transcriptRevision != live.transcriptRevision;
    transcriptRevision = live.transcriptRevision;
    final ended = wasSession && !session;
    wasSession = session;
    // Lines that arrive while the page is away appear without rising in.
    if (!showSession && live.record?.id == shownRecord) {
      shownLines = live.record?.lines.length ?? 0;
    }
    setState(() {});
    if (contentChanged) scheduleFollow();
    if (ended) {
      final completed = live.fileResult?.transcribedPaths;
      if (completed != null) {
        filePaths = filePaths
            .where((path) => !completed.contains(path))
            .toList();
      }
      acknowledgeSession();
    }
    // Following moves the view during layout, which reports no scroll.
    WidgetsBinding.instance.addPostFrameCallback((_) => checkPanel());
  }

  void checkPanel() {
    if (!mounted) return;
    if (!showSession || !sessionScroll.hasClients) {
      panelHidden.value = false;
      return;
    }
    final box = panelKey.currentContext?.findRenderObject();
    final height = box is RenderBox && box.hasSize
        ? box.size.height
        : double.infinity;
    panelHidden.value = sessionScroll.offset > height + 24;
  }

  /// A finished session or file run ends with a checkmark where its bar
  /// was, and the way to the transcript it saved.
  void acknowledgeSession() {
    final record = live.record;
    final saved = live.records
        .where((item) => item.id == record?.id)
        .firstOrNull;
    if (saved == null ||
        saved.status != 'completed' ||
        live.error != null ||
        live.fileResult?.successful == false) {
      return;
    }
    acknowledgeTimer?.cancel();
    setState(() => acknowledged = saved);
    acknowledgeTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => acknowledged = null);
    });
  }

  Widget acknowledgement(TranscriptRecord saved) {
    final notice = recordingNotice(saved, widget.english);
    final label = saved.inputFile == null
        ? t('sessionSaved')
        : live.fileCount > 1
        ? t('filesDone').replaceFirst('{count}', '${live.fileCount}')
        : t('fileDone');
    return DecoratedBox(
      key: ValueKey(saved.id),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AltRadius.inner),
        boxShadow: altFloatingShadow,
      ),
      child: Material(
        color: colors.floatTone,
        // A message, rounded as one: its button's corner and the 8 px
        // around it.
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AltRadius.inner),
          side: BorderSide(color: colors.hairlineTone),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              DrawnCheckmark(
                key: const Key('session-saved'),
                size: 24,
                color: colors.onSurface,
                checkColor: colors.surface,
              ),
              const SizedBox(width: 12),
              Flexible(
                child: Text(
                  notice ??
                      t('savedTitle')
                          .replaceFirst('{label}', label)
                          .replaceFirst('{title}', saved.displayTitle),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.labelLarge,
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                key: const Key('open-saved'),
                clipBehavior: Clip.none,
                onPressed: () {
                  acknowledgeTimer?.cancel();
                  setState(() => acknowledged = null);
                  showRecord(saved);
                },
                child: Text(t('openRecord')),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void importMobileFiles() {
    final paths = MobilePlatform.importedFiles.value;
    if (!mounted || paths.isEmpty) return;
    MobilePlatform.importedFiles.value = [];
    setState(() {
      filePaths = {...filePaths, ...paths.where(isSupportedAudioFile)}.toList();
      if (!session) {
        fileMode = true;
        page = 0;
      }
    });
    if (paths.any((path) => !isSupportedAudioFile(path))) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t('unsupportedFile'))));
    }
  }

  void scheduleFollow() {
    if (!followLatest || !showSession) return;
    followArmed = true;
    if (followScheduled) return;
    followScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      followScheduled = false;
      if (mounted && showSession && followLatest && sessionScroll.hasClients) {
        if ((sessionScroll.offset - sessionScroll.position.maxScrollExtent)
                .abs() >
            .1) {
          sessionScroll.jumpTo(sessionScroll.position.maxScrollExtent);
        }
      }
      // The jump's own layout may still correct the end of a list whose
      // length was estimated; after that frame, positions are kept again.
      WidgetsBinding.instance.addPostFrameCallback((_) => followArmed = false);
      WidgetsBinding.instance.ensureVisualUpdate();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// Back to the latest line, however far away it is, following again.
  void jumpToLatest() {
    setState(() => followLatest = true);
    if (sessionScroll.hasClients) {
      sessionScroll.jumpTo(sessionScroll.position.maxScrollExtent);
    }
    scheduleFollow();
  }

  /// Scrolling away from the end by hand stops following, and reaching the
  /// end again follows once more. Only the reader's own scrolling counts:
  /// new text and the jumps that follow it move the view without a
  /// direction.
  bool onScroll(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    if (notification is ScrollUpdateNotification) checkPanel();
    if (notification is UserScrollNotification) {
      sessionScroll.releaseAnchor();
      userScrolling = notification.direction != ScrollDirection.idle;
    }
    if (!showSession || notification is! ScrollUpdateNotification) {
      return false;
    }
    if (!userScrolling && notification.dragDetails == null) return false;
    final metrics = notification.metrics;
    final distance = metrics.maxScrollExtent - metrics.pixels;
    if (followLatest && distance > 48) {
      setState(() => followLatest = false);
    } else if (!followLatest && distance < 8) {
      setState(() => followLatest = true);
    }
    return false;
  }

  /// A transcript's page belongs to the library: leaving the library, or
  /// choosing it again, goes back to the list. Left by the keyboard
  /// ([byKeyboard]), the transcript's row takes the keyboard's place again;
  /// a pointer leaves no ring behind.
  void selectPage(int value, {bool byKeyboard = false}) {
    final open = libraryRecord?.id;
    setState(() {
      if (value != page) picked = null;
      recordId = null;
      closedRecord = value == 1 && byKeyboard ? open : null;
      page = value;
    });
    if (open != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => closedRecord = null);
    }
    scheduleFollow();
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    live.removeListener(refresh);
    live.sharedHost.removeListener(refresh);
    MobilePlatform.importedFiles.removeListener(importMobileFiles);
    swapAnimation.dispose();
    sessionScroll.dispose();
    panelHidden.dispose();
    openFiles.dispose();
    searchFocus.dispose();
    closeRecordFocus.dispose();
    acknowledgeTimer?.cancel();
    super.dispose();
  }

  static const languageCodes = {
    'English': 'en',
    '简体中文': 'zh',
    '日本語': 'ja',
    '한국어': 'ko',
  };

  /// Opens a transcript as the library's page of it, from wherever it was
  /// chosen: its row, the sidebar, the start page or the saved mark.
  void showRecord(TranscriptRecord record) => setState(() {
    page = 1;
    picked = null;
    recordId = record.id;
    closedRecord = null;
    recordOpenings++;
  });

  Future<void> audioSettings() => showAltDialog<void>(
    context: context,
    builder: (_) =>
        AudioSettingsDialog(controller: live, english: widget.english),
  );

  Future<void> modelSettings() => showAltDialog<void>(
    context: context,
    builder: (_) =>
        ModelSettingsDialog(controller: live, english: widget.english),
  );

  Future<void> translationSettings() => showAltDialog<void>(
    context: context,
    builder: (_) =>
        TranslationSettingsDialog(controller: live, english: widget.english),
  );

  Future<void> captionSettings() => showAltDialog<void>(
    context: context,
    builder: (_) =>
        CaptionSettingsDialog(controller: live, english: widget.english),
  );

  Duration get navigationDuration =>
      widget.reduceMotion || MediaQuery.disableAnimationsOf(context)
      ? Duration.zero
      : AltMotion.quick;

  Widget captionToggle(
    String key, {
    bool compact = false,
    ButtonStyle? style,
  }) => compact
      ? IconButton(
          key: Key(key),
          style: style,
          tooltip: keyed(t('floatingCaptions'), 'Ctrl+Shift+C'),
          isSelected: live.captionsVisible,
          selectedIcon: const Icon(AltIcons.subtitles, fill: 1),
          onPressed: () => live.setCaptionsVisible(!live.captionsVisible),
          icon: const Icon(AltIcons.subtitles),
        )
      : AltChoice(
          key: Key(key),
          selected: live.captionsVisible,
          icon: live.captionsVisible ? AltIcons.check : AltIcons.subtitles,
          label: t('floatingCaptions'),
          onSelected: live.setCaptionsVisible,
        );

  String issue(String value) => localizedIssue(value, widget.english);

  /// File lines wait for the entire transcript before translation can start.
  /// Hold their translation space throughout that wait as well.
  bool awaitingTranslation(TranscriptLine line) {
    final current = live.record;
    return live.active &&
        current != null &&
        current.targetLanguage != null &&
        current.targetLanguage != current.language &&
        !current.directTranslation &&
        (live.processingFiles || line.transcriptionStatus == 'partial') &&
        line.translationStatus != 'done';
  }

  String t(String key) => strings[key]![widget.english ? 1 : 0];

  /// A label with the keys that do the same, where there is a keyboard.
  String keyed(String label, String keys) =>
      MobilePlatform.android ? label : '$label ($keys)';
  ColorScheme get colors => Theme.of(context).colorScheme;
  TextTheme get text => Theme.of(context).textTheme;

  static const pageKeys = ['transcribe', 'library', 'devices', 'settings'];
  static const pageIcons = [
    AltIcons.subtitles,
    AltIcons.history,
    AltIcons.devices,
    AltIcons.tune,
  ];

  @override
  Widget build(BuildContext context) {
    final pageContent = switch (page) {
      0 => showSession ? const SizedBox.shrink() : transcribePage(),
      1 => RecordsScreen(
        controller: live,
        english: widget.english,
        query: recordQuery,
        onQueryChanged: (value) => setState(() => recordQuery = value),
        onTranscribe: () => setState(() {
          page = 0;
          fileMode = false;
        }),
        onOpen: showRecord,
        returnTo: closedRecord,
        searchFocus: searchFocus,
        selected: picked,
        onSelect: (value) => setState(() => picked = value),
      ),
      2 => DevicesScreen(live: live, english: widget.english),
      _ => SettingsScreen(
        live: live,
        english: widget.english,
        themeMode: widget.themeMode,
        palette: widget.palette,
        reduceMotion: widget.reduceMotion,
        onLocale: widget.onLocale,
        onTheme: widget.onTheme,
        onPalette: widget.onPalette,
        onMotion: widget.onMotion,
        captionSize: captionSize,
        onCaptionSize: (value) => setState(() => captionSize = value),
        modelSummary: modelSummary,
        llmSummary: llmSummary,
        audioSummary: audioSummary,
      ),
    };
    final bottom = floatBottom;
    final side = narrow ? 16.0 : railWidth + 16;
    final scaffold = Scaffold(
      body: SafeArea(
        top: false,
        child: Stack(
          children: [
            Column(
              children: [
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (!narrow) navigationRail(),
                      Expanded(
                        child: Column(
                          children: [
                            SizedBox(height: MediaQuery.paddingOf(context).top),
                            pageHeader(),
                            Expanded(child: pageBody(pageContent)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                if (narrow)
                  AltTabBar(
                    selected: page,
                    onSelected: selectPage,
                    items: [
                      for (var i = 0; i < pageKeys.length; i++)
                        (pageIcons[i], t(pageKeys[i])),
                    ],
                  ),
              ],
            ),
            Positioned(
              left: side,
              right: 16,
              bottom: bottom,
              child: Center(child: sessionDock()),
            ),
            Positioned(
              left: side,
              right: 16,
              bottom: bottom + 76,
              child: Center(child: jumpToLatestButton()),
            ),
            // The picking bar stands above the corner a running session is
            // kept in, however tall that is.
            Positioned(
              left: side,
              right: 16,
              bottom: bottom,
              child: _HeightReport(
                onHeight: (height) {
                  if (mounted && height != floating) {
                    setState(() => floating = height);
                  }
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Center(
                      child: AltPresence(
                        child: page == 1 && picked != null
                            ? selectionBar()
                            : null,
                      ),
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: Padding(
                        padding: EdgeInsets.only(right: narrow ? 0 : 8),
                        child: miniDock(),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
    return PopScope(
      canPop: !MobilePlatform.android || (!showSession && page == 0),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop || !MobilePlatform.android) return;
        if (libraryRecord != null) {
          selectPage(1);
        } else if (page == 1 && picked != null) {
          setState(() => picked = null);
        } else if (showSession) {
          setState(() => minimized = true);
        } else {
          selectPage(0);
        }
      },
      // The keys work wherever the focus is on the page, and from the
      // start; a dialog over it keeps them to itself.
      child: CallbackShortcuts(
        bindings: shortcuts,
        child: Focus(
          autofocus: true,
          skipTraversal: true,
          includeSemantics: false,
          // A mouse's back button does what the arrow before the title does.
          child: Listener(
            onPointerDown: (event) {
              if (event.buttons & kBackMouseButton == 0) return;
              if (libraryRecord != null) {
                selectPage(1);
              } else if (showSession) {
                setState(() => minimized = true);
              }
            },
            child: scaffold,
          ),
        ),
      ),
    );
  }

  /// The keyboard's way through the app, as the Mac app has it: the pages
  /// by number, the session with Shift, the text size as a browser zooms.
  Map<ShortcutActivator, VoidCallback> get shortcuts {
    void resize(double? step) => setState(
      () => captionSize = step == null
          ? 22
          : (captionSize + step).clamp(16, 36).toDouble(),
    );
    final capturing =
        !live.processingFiles &&
        (paused || live.phase == SessionPhase.listening);
    return {
      if (libraryRecord != null)
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            selectPage(1, byKeyboard: true)
      else if (page == 1 && picked != null)
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            setState(() => picked = null),
      for (final (i, key) in const [
        LogicalKeyboardKey.digit1,
        LogicalKeyboardKey.digit2,
        LogicalKeyboardKey.digit3,
        LogicalKeyboardKey.digit4,
      ].indexed)
        SingleActivator(key, control: true): () =>
            selectPage(i, byKeyboard: true),
      const SingleActivator(LogicalKeyboardKey.keyF, control: true): () {
        selectPage(1);
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => searchFocus.requestFocus(),
        );
      },
      const SingleActivator(LogicalKeyboardKey.keyO, control: true): () {
        if (session) return;
        setState(() {
          page = 0;
          fileMode = true;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) => openFiles.open());
      },
      const SingleActivator(
        LogicalKeyboardKey.keyR,
        control: true,
        shift: true,
      ): () {
        if (!canStart) return;
        if (page != 0) setState(() => page = 0);
        startSession();
      },
      const SingleActivator(
        LogicalKeyboardKey.keyP,
        control: true,
        shift: true,
      ): () {
        if (capturing && !live.pausePending && !confirmingDiscard) {
          live.togglePause();
        }
      },
      const SingleActivator(
        LogicalKeyboardKey.keyS,
        control: true,
        shift: true,
      ): () {
        if (capturing && !confirmingDiscard) stopSession();
      },
      const SingleActivator(
        LogicalKeyboardKey.keyC,
        control: true,
        shift: true,
      ): () {
        if (session && !live.processingFiles) {
          live.setCaptionsVisible(!live.captionsVisible);
        }
      },
      for (final key in const [
        LogicalKeyboardKey.equal,
        LogicalKeyboardKey.numpadAdd,
      ]) ...{
        SingleActivator(key, control: true): () => resize(2),
        SingleActivator(key, control: true, shift: true): () => resize(2),
      },
      for (final key in const [
        LogicalKeyboardKey.minus,
        LogicalKeyboardKey.numpadSubtract,
      ])
        SingleActivator(key, control: true): () => resize(-2),
      const SingleActivator(LogicalKeyboardKey.digit0, control: true): () =>
          resize(null),
    };
  }

  static const railWidth = 240.0;

  Widget navigationRail() => SizedBox(
    width: railWidth,
    child: ColoredBox(
      color: colors.surfaceContainerLow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(height: MediaQuery.paddingOf(context).top),
          // The window's own bar names the app; elsewhere the sidebar does.
          if (altWindowFrame)
            const SizedBox(height: AltGap.xs)
          else
            SizedBox(
              height: 56,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text('Altranscribe', style: text.titleMedium),
                ),
              ),
            ),
          for (var i = 0; i < pageKeys.length - 1; i++) railItem(i),
          if (live.records.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, AltGap.xs),
              child: Text(t('recent'), style: pageSectionStyle(context)),
            ),
            Expanded(
              child: ListView.builder(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                itemCount: math.min(live.records.length, 50),
                itemBuilder: (context, i) => railRecord(live.records[i]),
              ),
            ),
          ] else
            const Spacer(),
          railItem(pageKeys.length - 1),
          const SizedBox(height: AltGap.s),
        ],
      ),
    ),
  );

  /// A transcript in the sidebar: its title, opening it.
  Widget railRecord(TranscriptRecord record) => AltTap(
    key: ValueKey('rail-${record.id}'),
    onTap: () => showRecord(record),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Text(
        record.displayTitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: text.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
      ),
    ),
  );

  Widget railItem(int i) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
    child: Semantics(
      selected: i == page,
      // The page in view is a shade of grey, as in current desktop
      // apps; the accent is kept for what the page asks one to do.
      child: AltTap(
        key: ValueKey('nav-$i'),
        selected: i == page,
        onTap: () => selectPage(i),
        child: SizedBox(
          height: 40,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Icon(
                  pageIcons[i],
                  size: 20,
                  fill: i == page ? 1 : 0,
                  color: i == page ? colors.onSurface : colors.onSurfaceVariant,
                ),
                const SizedBox(width: 12),
                Text(
                  t(pageKeys[i]),
                  style: text.labelLarge?.copyWith(
                    color: i == page
                        ? colors.onSurface
                        : colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  /// The page's title. A session, and a transcript opened in the library,
  /// put the way back before it and what can be done after it; both come
  /// and go with them, and the title of one page fades into the next. The
  /// header keeps one height, so nothing below it moves.
  Widget pageHeader() {
    final quick = AltMotion.reduced(context) ? AltMotion.fade : AltMotion.quick;
    final record = libraryRecord;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        narrow ? 16 : 24,
        altWindowFrame ? 4 : 18,
        narrow ? 16 : 24,
        6,
      ),
      child: pageColumn(
        pageInset(
          SizedBox(
            height: 40,
            child: Row(
              children: [
                // The arrow's stroke, not its button, lines up with the
                // page's text below it.
                Transform.translate(
                  offset: const Offset(-11, 0),
                  child: AltReveal(
                    axis: Axis.horizontal,
                    child: showSession || record != null
                        ? Padding(
                            padding: const EdgeInsets.only(right: 2),
                            child: record != null
                                ? IconButton(
                                    key: const Key('close-record'),
                                    focusNode: closeRecordFocus,
                                    tooltip: t('back'),
                                    onPressed: () => selectPage(
                                      1,
                                      byKeyboard:
                                          closeRecordFocus.hasPrimaryFocus,
                                    ),
                                    icon: const Icon(AltIcons.arrowBack),
                                  )
                                : IconButton(
                                    key: const Key('minimize-session'),
                                    tooltip: t('minimize'),
                                    onPressed: () =>
                                        setState(() => minimized = true),
                                    icon: const Icon(AltIcons.arrowBack),
                                  ),
                          )
                        : null,
                  ),
                ),
                Expanded(
                  child: AnimatedSwitcher(
                    duration: quick,
                    layoutBuilder: (current, previous) => Stack(
                      alignment: Alignment.centerLeft,
                      children: [...previous, ?current],
                    ),
                    child: Text(
                      record?.displayTitle ?? t(pageKeys[page]),
                      key: ValueKey(record?.id ?? 'page-$page'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.headlineMedium,
                    ),
                  ),
                ),
                AltPresence(
                  distance: 0,
                  child: record != null
                      ? RecordActions(
                          live: live,
                          record: record,
                          english: widget.english,
                          compact: narrow,
                        )
                      : showSession && !live.processingFiles
                      ? narrow
                            ? Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  captionToggle(
                                    'session-captions',
                                    compact: true,
                                  ),
                                  discardButton(),
                                ],
                              )
                            : captionToggle('session-captions')
                      : page == 0 && !showSession
                      ? AltButtonGroup(
                          key: const Key('mode'),
                          items: [
                            AltGroupItem(t('live'), icon: AltIcons.mic),
                            AltGroupItem(t('file'), icon: AltIcons.folderOpen),
                          ],
                          selected: {fileMode ? 1 : 0},
                          onPressed: session
                              ? null
                              : (i) => setState(() => fileMode = i == 1),
                        )
                      : null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The room around a page. Its end keeps 20 px clear of what floats over
  /// it, however tall that is.
  EdgeInsets get pagePadding => EdgeInsets.fromLTRB(
    narrow ? 16 : 24,
    8,
    narrow ? 16 : 24,
    math.max(
      32,
      floating == 0
          ? 0
          : floatBottom - (narrow ? AltTabBar.height : 0) + floating + 20,
    ),
  );

  /// The page itself. One page fades out as the next fades in.
  Widget pageBody(Widget content) => PageStorage(
    bucket: scrollBucket,
    child: NotificationListener<ScrollNotification>(
      onNotification: onScroll,
      child: AltPageSwitcher(
        page:
            'page-transition-$page${showSession ? '-session' : ''}'
            '${libraryRecord == null ? '' : '-record-$recordOpenings'}',
        // The session's page holds the transcript's keys and its scroll
        // controller, which the page after it may need at once.
        lingers: !showSession,
        child: showSession
            ? sessionBody(narrow)
            // The library builds only the rows in view.
            : page == 0
            ? Column(
                key: const ValueKey('start-page'),
                children: [
                  Expanded(
                    // What scrolls on under Start fades out rather than
                    // being cut off at its edge.
                    child: ShaderMask(
                      blendMode: BlendMode.dstIn,
                      shaderCallback: (bounds) => LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: const [Colors.white, Color(0x00FFFFFF)],
                        stops: [
                          startFoot ? 1 - 24 / math.max(bounds.height, 24) : 1,
                          1,
                        ],
                      ).createShader(bounds),
                      child: SingleChildScrollView(
                        key: const PageStorageKey('page-0'),
                        padding: pagePadding,
                        child: pageColumn(content),
                      ),
                    ),
                  ),
                  if (startFoot) startArea(),
                ],
              )
            : libraryRecord != null
            ? RecordPage(
                key: PageStorageKey('record-$recordOpenings'),
                live: live,
                record: libraryRecord!,
                english: widget.english,
                captionSize: captionSize,
                padding: pagePadding,
              )
            : page == 1
            ? CustomScrollView(
                key: const PageStorageKey('page-1'),
                slivers: [
                  SliverPadding(
                    padding: pagePadding,
                    sliver: SliverLayoutBuilder(
                      builder: (context, constraints) => SliverPadding(
                        padding: EdgeInsets.symmetric(
                          horizontal: math.max(
                            0,
                            (constraints.crossAxisExtent -
                                    altContentWidth -
                                    2 * altRowBleed) /
                                2,
                          ),
                        ),
                        sliver: content,
                      ),
                    ),
                  ),
                ],
              )
            : SingleChildScrollView(
                key: PageStorageKey('page-$page'),
                padding: pagePadding,
                child: pageColumn(content),
              ),
      ),
    ),
  );

  /// A floating bar: paper edged with a hairline and lifted by a shadow,
  /// its corner its buttons' corner and the 12 px around them.
  Widget floatingBar({
    Key? key,
    Clip clipBehavior = Clip.none,
    required Widget child,
  }) => DecoratedBox(
    key: key,
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(AltRadius.bar),
      boxShadow: altFloatingShadow,
    ),
    child: Material(
      color: colors.floatTone,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AltRadius.bar),
        side: BorderSide(color: colors.hairlineTone),
      ),
      clipBehavior: clipBehavior,
      child: child,
    ),
  );

  /// What sits on a floating bar or the corner panel: 40 px high, rounded
  /// as Start is.
  static final barButtonShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(AltRadius.large),
  );
  static final barIconStyle = IconButton.styleFrom(
    fixedSize: const Size(40, 40),
    shape: barButtonShape,
  );

  /// What floats at the bottom of the session's page: its bar while the
  /// session runs. It rises in and lifts away as Start takes its place.
  Widget sessionDock() => AltPresence(
    // The mouse can stay over a button as the session ends. Its tooltip
    // must leave the semantics tree with the bar, including during the fade.
    child: showSession ? withLocalOverlay(sessionToolbar()) : null,
  );

  /// What the records picked in the library are for, within reach however
  /// far down the list the picking has got.
  Widget selectionBar() {
    final records = [
      for (final record in live.records)
        if (picked?.contains(record.id) == true && live.canExportRecord(record))
          record,
    ];
    return floatingBar(
      key: const Key('selection-bar'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 12, 12),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                t('recordsSelected')
                    .replaceFirst('{count}', '${records.length}'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: text.labelLarge,
              ),
            ),
            const SizedBox(width: 16),
            FilledButton.icon(
              key: const Key('export-selected'),
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 40),
                shape: barButtonShape,
              ),
              onPressed: records.isEmpty
                  ? null
                  : () async {
                      final done = await showBatchExportDialog(
                        context,
                        records,
                        widget.english,
                      );
                      if (done && mounted) setState(() => picked = null);
                    },
              icon: const Icon(AltIcons.download, size: 20),
              label: Text(t('exportRecord')),
            ),
            const SizedBox(width: 4),
            IconButton(
              key: const Key('end-selection'),
              style: barIconStyle,
              tooltip: t('endSelection'),
              onPressed: () => setState(() => picked = null),
              icon: const Icon(AltIcons.close),
            ),
          ],
        ),
      ),
    );
  }

  /// A session that runs while another page is open, in the corner.
  Widget miniDock() => AltPresence(
    child: session && !live.backgroundFinishing && !showSession
        ? Padding(padding: const EdgeInsets.only(top: 12), child: miniSession())
        : null,
  );

  /// The speech model chosen, by its name; a remote host's by the host's.
  String get modelSummary {
    if (live.remoteProcessing) {
      final host = live.remoteConnection.name;
      return host.isEmpty
          ? t('noRemote')
          : t('onHost')
                .replaceFirst('{host}', host)
                .replaceFirst('{name}', remoteModelName);
    }
    return speechModelName;
  }

  /// The model a host serves, as the catalog calls its file.
  String get remoteModelName {
    final file = live.sessionModel.split(RegExp(r'[/\\]')).last;
    final model = ModelCatalog.models
        .where((item) => item.filename == file)
        .firstOrNull;
    return model == null ? file : 'Whisper ${model.label}';
  }

  /// A model that runs on this computer or at a provider, as it is called.
  String get speechModelName {
    if (live.speechProvider == SpeechProvider.nemotron) {
      return 'Nemotron ${ModelCatalog.nemotron(live.nemotronModel)?.shortLabel ?? live.nemotronModel}';
    }
    if (live.transcribeSpeech) return 'Nemotron 3.5 Transcribe';
    if (live.cohereSpeech) {
      return 'Cohere Transcribe 2.0 ${ModelCatalog.cohere(live.cohereModel)?.shortLabel ?? live.cohereModel}';
    }
    if (live.cloudSpeech) {
      return '${live.speechProvider.label} ${cloudModelName(cloudTask)}';
    }
    final filename = live.model.split(RegExp(r'[/\\]')).last;
    final model = ModelCatalog.models
        .where((item) => item.filename == filename)
        .firstOrNull;
    if (model != null) return 'Whisper ${model.label}';
    return filename.isEmpty ? t('noModelConfigured') : filename;
  }

  /// What a hosted model is used for on the start page, or in the session.
  CloudTask get cloudTask => (session ? live.processingFiles : fileMode)
      ? CloudTask.file
      : (session ? sessionDirect : directTranslation)
      ? CloudTask.translate
      : CloudTask.live;

  /// A hosted model by the name its picker gives it. A session's is the
  /// one its record names, found whatever it is used for.
  String cloudModelName(CloudTask task) {
    final id = session
        ? live.record?.speechModel ?? live.cloudModel(task)
        : live.cloudModel(task);
    for (final each in CloudTask.values) {
      for (final model in live.speechProvider.models(each)) {
        if (model.id == id) return model.label;
      }
    }
    return live.speechProvider.modelFor(task, id).label;
  }

  /// What a session transcribes with, by name, and lighter, where it runs:
  /// this computer's GPU or CPU, a host, or a provider.
  (String, String?) get speechChip {
    if (live.cloudSpeech) {
      return (cloudModelName(cloudTask), live.speechProvider.label);
    }
    if (live.remoteProcessing) {
      final host = live.remoteConnection.name;
      return (remoteModelName, host.isEmpty ? null : host);
    }
    final backend = live.speechBackend;
    return (
      speechModelName,
      backend.startsWith('GPU')
          ? 'GPU'
          : backend.startsWith('CPU')
          ? 'CPU'
          : null,
    );
  }

  /// The text model, by name, and lighter, where it runs.
  (String, String?) get llmChip {
    if (live.remoteLlm) {
      final host = live.remoteConnection.name;
      final model = live.sessionLlmModel;
      return (
        model.isEmpty ? t('remoteHostLlm') : model,
        host.isEmpty ? null : host,
      );
    }
    final provider = live.llmProvider.label;
    final cpu = live.translator.backend.startsWith('CPU');
    final model = live.translationModel;
    if (model.isEmpty) return (provider, cpu ? 'CPU' : null);
    return (
      model,
      cpu ? afterComma(provider, 'CPU', widget.english) : provider,
    );
  }

  /// The chosen on-device model is not on disk, for example after removal.
  bool get localModelMissing {
    final available = live.catalog.availability;
    if (available.isEmpty || live.remoteProcessing || live.cloudSpeech) {
      return false;
    }
    if (live.speechProvider == SpeechProvider.nemotron) {
      return available[live.nemotronModel] != ModelAvailability.available;
    }
    if (live.transcribeSpeech) {
      return available[live.transcribeModel] != ModelAvailability.available;
    }
    if (live.cohereSpeech) {
      return available[live.cohereModel] != ModelAvailability.available;
    }
    final model = ModelCatalog.models
        .where((item) => live.model == live.catalog.path(item))
        .firstOrNull;
    return model != null && available[model.id] != ModelAvailability.available;
  }

  /// Progress of a model download, shown outside the model settings too.
  Widget? downloadProgress() {
    final catalog = live.catalog;
    final model = catalog.downloadingModel;
    if (model == null) return null;
    final waiting =
        catalog.downloadStage == DownloadStage.retrying ||
        (catalog.downloadStage == DownloadStage.connecting &&
            catalog.receivedBytes == 0);
    // A program is unpacked once it has arrived.
    final unpacking = catalog.downloadStage == DownloadStage.installing;
    final name =
        model is NemotronModel ||
            model is TranscribeModel ||
            model is CohereModel ||
            model is ProgramPackage
        ? model.label
        : 'Whisper ${model.label}';
    return Column(
      key: const Key('home-model-download'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 6),
        LinearProgressIndicator(
          value: waiting
              ? null
              : unpacking
              ? catalog.installProgress
              : catalog.receivedBytes / model.bytes,
        ),
        const SizedBox(height: 4),
        DefaultTextStyle.merge(
          style: text.bodySmall?.copyWith(color: colors.onSurfaceVariant),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  t('downloadingName').replaceFirst('{name}', name),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 12),
              Text(
                catalog.downloadStage == DownloadStage.retrying
                    ? t('modelRetrying')
                    : waiting
                    ? t('modelConnecting')
                    : unpacking
                    ? t('programUnpacking')
                    : '${catalog.receivedBytes * 100 ~/ model.bytes}%',
                style: const TextStyle(
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// The text model chosen, by its name; a host's by the host's.
  String get llmSummary {
    if (live.remoteLlm) {
      final host = live.remoteConnection.name;
      final model = live.sessionLlmModel;
      return model.isEmpty || host.isEmpty
          ? t('remoteHostLlm')
          : t('onHost')
                .replaceFirst('{host}', host)
                .replaceFirst('{name}', model);
    }
    final provider = live.llmProvider.label;
    final model = live.translationModel;
    return model.isEmpty
        ? afterComma(provider, t('noModelConfigured'), widget.english)
        : '$provider $model';
  }

  String get audioSummary =>
      live.microphoneDevice.isEmpty && live.systemDevice.isEmpty
      ? t('systemDefault')
      : t('selectedDevices');

  /// A recent transcript: its title over its day, length and lines.
  Widget infoRow(
    IconData icon,
    String title,
    String subtitle,
    VoidCallback onTap,
  ) => AltTap(
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        altPanelInset,
        AltGap.s,
        AltGap.m,
        AltGap.s,
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 40),
        child: Row(
          children: [
            Icon(icon, size: AltIconSize.lead, color: colors.onSurfaceVariant),
            const SizedBox(width: AltGap.l),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodyLarge,
                  ),
                  Text(
                    subtitle,
                    style: text.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: AltGap.s),
            Icon(AltIcons.chevronRight, color: colors.onSurfaceVariant),
          ],
        ),
      ),
    ),
  );

  /// The page that starts a run: where the audio comes from, the
  /// languages, what is done with the text, and the models. Start stands
  /// at the foot of the page, where a session's bar later takes its place.
  Widget transcribePage() => pageStack(gap: AltGap.xxl, [
    // While a live session runs, the foot gives way to its corner panel
    // and what went wrong shows at the top instead.
    if (!startFoot && (live.error != null || warningMessage != null))
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: notices(),
      ),
    // A live session's sources and a file run's queue take each other's
    // place.
    AltSwap(
      child: fileMode
          ? FileImportPanel(
              key: const ValueKey('files'),
              paths: filePaths,
              english: widget.english,
              openRequest: session ? null : openFiles,
              onChanged: session
                  ? null
                  : (paths) => setState(() => filePaths = paths),
            )
          : AltSection(
              key: const ValueKey('sources'),
              title: t('sources'),
              action: IconButton(
                key: const Key('home-audio-devices'),
                tooltip: t('audioSettings'),
                onPressed: audioSettings,
                icon: const Icon(
                  AltIcons.headsetMic,
                  size: AltIconSize.control,
                ),
              ),
              children: [
                // Two sources that are each on or off, not one choice.
                pageBlock(
                  Wrap(
                    spacing: AltGap.s,
                    runSpacing: AltGap.s,
                    children: [
                      for (final (key, label, icon, on) in [
                        (
                          'microphone',
                          t('microphone'),
                          AltIcons.mic,
                          microphone,
                        ),
                        (
                          'system-audio',
                          t('systemAudio'),
                          AltIcons.volumeUp,
                          systemAudio,
                        ),
                      ])
                        AltChoice(
                          key: Key(key),
                          icon: icon,
                          label: label,
                          selected: on,
                          onSelected: session
                              ? null
                              : (value) => setState(() {
                                  if (key == 'microphone') {
                                    microphone = value;
                                  } else {
                                    systemAudio = value;
                                  }
                                }),
                        ),
                    ],
                  ),
                ),
              ],
            ),
    ),
    AltSection(
      title: t('languages'),
      children: [
        pageBlock(languageChoices()),
        AltRow(
          name: t('translationToggle'),
          control: AltSwitch(
            key: const Key('translate-chip'),
            value: translate,
            onChanged: session
                ? null
                : (value) => setState(() => translate = value),
          ),
        ),
        AltRow(
          name: t('summaryShort'),
          control: AltSwitch(
            key: const Key('generate-summary'),
            value: live.generateSummary,
            onChanged: live.initialized && !session
                ? live.setGenerateSummary
                : null,
          ),
        ),
        if (fileMode)
          AltRow(
            name: t('refine'),
            control: AltSwitch(
              key: const Key('refine'),
              value: fileOptions.any((v) => v),
              onChanged: session
                  ? null
                  : (value) => setState(() {
                      for (var i = 0; i < fileOptions.length; i++) {
                        // Joining sentences requires its own explicit opt-in.
                        fileOptions[i] = value && i < 3;
                      }
                    }),
            ),
          ),
        AltReveal(
          child: fileMode && fileOptions.any((v) => v)
              ? pageInset(
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Each keeps its width as it turns on or off, so the
                      // others stay where they are.
                      Wrap(
                        spacing: AltGap.s,
                        runSpacing: AltGap.s,
                        children: [
                          for (var i = 0; i < fileOptions.length; i++)
                            AltChoice(
                              key: ValueKey('file-option-$i'),
                              icon: fileOptions[i]
                                  ? AltIcons.check
                                  : AltIcons.add,
                              label: t(
                                const [
                                  'unifyNames',
                                  'unifyTerms',
                                  'correctWords',
                                  'mergeSentences',
                                ][i],
                              ),
                              selected: fileOptions[i],
                              onSelected: session
                                  ? null
                                  : (value) =>
                                        setState(() => fileOptions[i] = value),
                            ),
                        ],
                      ),
                      const SizedBox(height: AltGap.m),
                      AltField(
                        label: t('preferredSpellings'),
                        child: TextFormField(
                          key: const Key('preferred-spellings'),
                          enabled: !session,
                          initialValue: preferredSpellings,
                          minLines: 2,
                          maxLines: 4,
                          maxLength: 1000,
                          decoration: InputDecoration(
                            helperText: t('spellingsHint'),
                            helperMaxLines: 3,
                            counterText: '',
                          ),
                          onChanged: (value) {
                            preferredSpellings = value;
                            live.remember('spellings', value);
                          },
                        ),
                      ),
                    ],
                  ),
                )
              : null,
        ),
      ],
    ),
    ListenableBuilder(
      listenable: live.catalog,
      builder: (context, _) => AltSection(
        title: t('engine'),
        children: [
          AltRow(
            key: const Key('home-speech-model'),
            name: t('modelsEntry'),
            value: localModelMissing
                ? afterComma(modelSummary, t('model_missing'), widget.english)
                : modelSummary,
            onTap: modelSettings,
            footer: AltReveal(child: downloadProgress()),
          ),
          AltRow(
            key: const Key('home-text-model'),
            name: t('translationSettings'),
            value: llmSummary,
            onTap: translationSettings,
            // Whether the text model is ready, where the text model is named.
            footer: AltReveal(
              child: llmNeeded && !live.backgroundFinishing
                  ? Padding(
                      padding: const EdgeInsets.only(top: AltGap.xs),
                      child: llmStatus(),
                    )
                  : null,
            ),
          ),
        ],
      ),
    ),
    // A wide window keeps the recent transcripts in its sidebar.
    if (narrow)
      AltReveal(
        child: live.records.isEmpty
            ? null
            : AltSection(
                title: t('recent'),
                action: TextButton(
                  clipBehavior: Clip.none,
                  onPressed: () => selectPage(1),
                  child: Text(t('all')),
                ),
                children: [
                  for (final record in live.records.take(3))
                    AltRow(
                      key: ValueKey(record.id),
                      name: record.displayTitle,
                      value: recordLine(record, widget.english),
                      onTap: () => showRecord(record),
                    ),
                ],
              ),
      ),
  ]);

  /// Start, with what stands in the way of it and what went wrong just
  /// above it, where the eye is after pressing it.
  Widget startArea() => Padding(
    padding: EdgeInsets.fromLTRB(
      narrow ? 16 : 24,
      AltGap.s,
      narrow ? 16 : 24,
      narrow ? 16 : 24,
    ),
    child: pageColumn(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // A diagnostic cannot take the whole panel away from the user.
          if (live.error != null || warningMessage != null)
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .22,
              ),
              child: SingleChildScrollView(
                key: ValueKey((live.error, warningMessage)),
                primary: false,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: notices(),
                ),
              ),
            ),
          // The saved mark belongs to the page the session ran on; the
          // library lists the saved transcript itself.
          AltReveal(
            child: acknowledged == null
                ? null
                : Padding(
                    padding: const EdgeInsets.only(bottom: AltGap.m),
                    child: Center(child: acknowledgement(acknowledged!)),
                  ),
          ),
          speechStatus(),
          const SizedBox(height: AltGap.s),
          Center(child: startButton()),
        ],
      ),
    ),
  );

  String? get warningMessage {
    final batch = live.fileResult;
    final messages = [
      if (batch?.cloudCleanupWarning case final warning?) issue(warning),
      if (batch != null) ...[
        if (batch.failedFiles > 0)
          t(batch.failedFiles == 1 ? 'fileOneFailed' : 'fileSomeFailed')
              .replaceFirst('{count}', '${batch.failedFiles}'),
        if (batch.failedTranslations > 0)
          t(
            batch.failedTranslations == 1
                ? 'fileOneTranslationFailed'
                : 'fileTranslationFailures',
          ).replaceFirst('{count}', '${batch.failedTranslations}'),
        if (batch.summaryFailed) t('summaryFailed'),
        if (batch.refinementFailed) t('cleanup_failed'),
        if (batch.termsFailed) t('fileTermsFailed'),
      ],
      if (live.warning case final warning?) issue(warning),
    ];
    return messages.isEmpty ? null : messages.join('\n');
  }

  /// What went wrong and what to look out for, where the start page shows
  /// them: above Start, or at the top while a live session runs.
  List<Widget> notices() => [
    AltReveal(
      child: live.error == null
          ? null
          : Padding(
              padding: const EdgeInsets.only(bottom: AltGap.s),
              child: AltNotice.error(
                issue(live.error!),
                key: const Key('home-error'),
              ),
            ),
    ),
    AltReveal(
      child: warningMessage == null
          ? null
          : Padding(
              padding: const EdgeInsets.only(bottom: AltGap.s),
              child: AltNotice.warning(
                warningMessage!,
                key: const Key('home-warning'),
              ),
            ),
    ),
  ];

  Widget languageChoices() => Wrap(
    spacing: AltGap.s,
    runSpacing: AltGap.s,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      if (automaticLanguage)
        OutlinedButton(
          clipBehavior: Clip.none,
          onPressed: null,
          child: Text(t('cloudAutoLanguage')),
        )
      else
        languagePicker(
          t('sourceLanguage'),
          sourceLanguage,
          (v) => setState(() => sourceLanguage = v!),
          const Key('source-language'),
        ),
      if (translate) ...[
        IconButton(
          key: const Key('swap-languages'),
          tooltip: t('swap'),
          onPressed: session || automaticLanguage
              ? null
              : () {
                  if (swapAnimation.isAnimating) return;
                  setState(() {
                    previousSource = sourceLanguage;
                    previousTarget = targetLanguage;
                    final old = sourceLanguage;
                    sourceLanguage = targetLanguage;
                    targetLanguage = old;
                    swapCount++;
                  });
                  if (!MediaQuery.disableAnimationsOf(context)) {
                    swapAnimation.forward(from: 0);
                  }
                },
          icon: AnimatedRotation(
            turns: swapCount * .5,
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : AltMotion.spring,
            curve: altSpatial,
            child: const Icon(AltIcons.swapHoriz),
          ),
        ),
        languagePicker(
          t('targetLanguage'),
          targetLanguage,
          (v) => setState(() => targetLanguage = v!),
          const Key('target-language'),
        ),
      ],
    ],
  );

  Widget languagePicker(
    String label,
    String value,
    ValueChanged<String?> onChanged,
    Key key,
  ) => AltSelect<String>(
    key: key,
    tooltip: label,
    value: value,
    items: [
      for (final language in languageCodes.keys)
        AltSelectItem(language, language),
    ],
    onChanged: session ? null : onChanged,
    // While the two swap, each name fades out and the other fades in.
    display: (context, _) => AnimatedBuilder(
      animation: swapAnimation,
      builder: (context, _) {
        final progress = swapAnimation.value;
        final opacity = progress < .45
            ? 1 - altSpatial.transform(progress / .45).clamp(0.0, 1.0)
            : progress < .55
            ? 0.0
            : altSpatial.transform((progress - .55) / .45).clamp(0.0, 1.0);
        final previous = key == const Key('source-language')
            ? previousSource
            : previousTarget;
        return Opacity(
          opacity: opacity,
          child: Transform.scale(
            scale: .85 + .15 * opacity,
            alignment: AlignmentDirectional.centerStart,
            child: Text(
              progress < .48 ? previous ?? value : value,
              style: text.bodyLarge,
            ),
          ),
        );
      },
    ),
  );

  /// No local speech model has been chosen yet, as on a first run.
  bool get modelUnconfigured =>
      !live.remoteProcessing &&
      !live.cloudSpeech &&
      !live.transcribeSpeech &&
      !live.cohereSpeech &&
      live.speechProvider != SpeechProvider.nemotron &&
      live.model.isEmpty;

  /// The speech side of starting: sources or files, and the model. What
  /// stands in the way reads as a problem with the way to settle it; a
  /// status that changes fades into the next.
  Widget speechStatus() => ListenableBuilder(
    listenable: live.catalog,
    builder: (context, _) {
      final noSource = !fileMode && !microphone && !systemAudio;
      final unset = modelUnconfigured || localModelMissing;
      // With its model in place, the engine may still lack its program.
      final noProgram = !unset && live.programMissing;
      final (
        IconData icon,
        Color tint,
        String message,
      ) = live.backgroundFinishing || live.waitingForGpu
          ? (
              AltIcons.schedule,
              colors.onSurfaceVariant,
              t('backgroundFinishingHint'),
            )
          : noSource
          ? (AltIcons.error, colors.error, t('noSource'))
          : live.remoteHostMissing
          ? (AltIcons.error, colors.error, t('noRemote'))
          : unset
          ? (
              AltIcons.error,
              colors.error,
              modelUnconfigured
                  ? t('noSpeechModel')
                  : afterComma(
                      modelSummary,
                      t('model_missing'),
                      widget.english,
                    ),
            )
          : noProgram
          ? (
              AltIcons.error,
              colors.error,
              t(
                live.transcribeSpeech
                    ? 'noTranscribeProgram'
                    : live.cohereSpeech
                    ? 'noCohereProgram'
                    : 'noWhisperProgram',
              ),
            )
          : fileMode && filePaths.isEmpty
          ? (AltIcons.info, colors.onSurfaceVariant, t('addFilesFirst'))
          : (
              AltIcons.checkCircle,
              colors.onSurfaceVariant,
              fileMode
                  ? '${filePaths.length} ${t('filesInQueue')}'
                  : modelSummary,
            );
      // Ready says nothing here: the models' rows name what will run.
      final ready = icon == AltIcons.checkCircle;
      return AltReveal(
        child: ready
            ? null
            : AnimatedSwitcher(
                key: const Key('speech-status'),
                duration: AltMotion.reduced(context)
                    ? AltMotion.fade
                    : AltMotion.quick,
                child: AltStatusLine(
                  key: ValueKey('$message ${icon.codePoint}'),
                  icon: icon,
                  tint: tint,
                  problem: tint == colors.error,
                  message: message,
                  action:
                      live.remoteHostMissing &&
                          !noSource &&
                          !live.backgroundFinishing
                      ? TextButton(
                          clipBehavior: Clip.none,
                          key: const Key('choose-host'),
                          style: TextButton.styleFrom(
                            visualDensity: altChipDensity,
                          ),
                          onPressed: session ? null : () => selectPage(2),
                          child: Text(t('connectHost')),
                        )
                      : (unset || noProgram) &&
                            !noSource &&
                            !live.backgroundFinishing
                      ? TextButton(
                          clipBehavior: Clip.none,
                          key: Key(unset ? 'choose-model' : 'choose-program'),
                          style: TextButton.styleFrom(
                            visualDensity: altChipDensity,
                          ),
                          onPressed: session ? null : modelSettings,
                          child: Text(
                            t(unset ? 'chooseModel' : 'chooseProgram'),
                          ),
                        )
                      : null,
                ),
              ),
      );
    },
  );

  /// Translation, the title and summary, or file cleanup call the text model.
  bool get llmNeeded =>
      live.generateSummary ||
      (translate && !directTranslation && sourceLanguage != targetLanguage) ||
      (fileMode && fileOptions.any((v) => v));

  /// One line of the text model's status, with an optional button.
  Widget llmNote(
    IconData icon,
    String message, {
    Color? tint,
    Widget? action,
  }) => AltStatusLine(
    key: ValueKey('note $message'),
    centred: false,
    icon: icon,
    tint: tint,
    message: message,
    action: action,
  );

  /// Whether the text model is loaded, with a way to load it before starting.
  /// While Transcribe would share the GPU with a local text model, files
  /// load the model after transcription, and live sessions translate after
  /// stopping or estimate the GPU memory. Online models need no loading.
  /// One status fades into the next where it stands.
  Widget llmStatus() => AnimatedSwitcher(
    key: const Key('llm-status'),
    duration: AltMotion.reduced(context) ? AltMotion.fade : AltMotion.quick,
    // It starts where the row's text does.
    layoutBuilder: (current, previous) => Stack(
      alignment: AlignmentDirectional.centerStart,
      children: [...previous, ?current],
    ),
    child: llmStatusRow(),
  );

  Widget llmStatusRow() {
    if (live.llmSharesGpu) {
      if (fileMode) return llmNote(AltIcons.schedule, t('llmAfterTranscribe'));
      if (live.liveLlm == LiveLlm.shared) {
        return live.sharedGpuFits
            ? llmNote(
                AltIcons.memory,
                t('gpuEstimate')
                    .replaceFirst('{need}', gigabytes(live.sharedGpuNeed!))
                    .replaceFirst('{total}', gigabytes(live.gpuTotal!)),
              )
            : llmNote(
                AltIcons.warning,
                issue(live.sharedGpuWarning),
                tint: colors.error,
              );
      }
      if (live.liveLlm == LiveLlm.afterStop) {
        return llmNote(
          AltIcons.schedule,
          t('llmTranslateAfterStop'),
          action: TextButton(
            clipBehavior: Clip.none,
            key: const Key('set-live-cloud'),
            style: TextButton.styleFrom(visualDensity: altChipDensity),
            onPressed: session ? null : translationSettings,
            child: Text(t('setCloudModel')),
          ),
        );
      }
    }
    // An online model needs no loading; the engines name it.
    if (live.llmOnline) return llmNote(AltIcons.cloud, t('cloudModel'));
    final check = live.llmCheck;
    final state = check?.state;
    final failed = state == LlmCheckState.failed;
    final ready = state == LlmCheckState.ready;
    final message = switch (state) {
      null => t('llmUnchecked'),
      LlmCheckState.checking => t('llmChecking'),
      LlmCheckState.ready => t('llmReady'),
      LlmCheckState.failed =>
        '${t('llmCheckFailed')}${t('colon')}${issue(check!.error!)}',
    };
    return AltStatusLine(
      key: ValueKey('check ${state?.name}'),
      centred: false,
      leading: state == LlmCheckState.checking
          ? AltLoading(size: AltIconSize.inline, shape: sessionShape)
          : null,
      icon: failed
          ? AltIcons.error
          : ready
          ? AltIcons.checkCircle
          : AltIcons.memory,
      problem: failed,
      message: message,
      action: state == LlmCheckState.checking
          ? null
          : TextButton(
              clipBehavior: Clip.none,
              key: const Key('llm-prepare'),
              style: TextButton.styleFrom(visualDensity: altChipDensity),
              onPressed: session || !live.initialized ? null : live.checkLlm,
              child: Text(
                t(
                  state == null
                      ? 'llmPrepare'
                      : failed
                      ? 'llmRetry'
                      : 'llmCheckAgain',
                ),
              ),
            ),
    );
  }

  /// The page's one accented action, as wide as a phone allows and of a
  /// set width on a desktop, at the place the session's bar takes after it.
  Widget startButton() => FilledButton.icon(
    key: const Key('start'),
    style: FilledButton.styleFrom(
      minimumSize: Size(narrow ? double.infinity : 320, 48),
      padding: const EdgeInsets.symmetric(horizontal: AltGap.xl),
      iconSize: AltIconSize.control,
      textStyle: text.titleSmall,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AltRadius.large),
      ),
    ),
    onPressed: canStart ? startSession : null,
    icon: Icon(fileMode ? AltIcons.folderOpen : AltIcons.playArrow),
    label: Text(t(fileMode ? 'startFiles' : 'start')),
  );

  bool get canStart =>
      !session &&
      live.initialized &&
      !live.removingModel &&
      !live.waitingForGpu &&
      !live.remoteHostMissing &&
      !modelUnconfigured &&
      !localModelMissing &&
      !live.programMissing &&
      (fileMode ? filePaths.isNotEmpty : microphone || systemAudio);

  /// Starts what the page is set up for: a live session or the file queue.
  void startSession() {
    setState(() => minimized = false);
    if (fileMode) {
      live.startFiles(
        paths: filePaths,
        language: languageCodes[sourceLanguage]!,
        targetLanguage: translate ? languageCodes[targetLanguage] : null,
        summaryLanguage: widget.english ? 'en' : 'zh',
        options: CleanupOptions(
          names: fileOptions[0],
          terms: fileOptions[1],
          corrections: fileOptions[2],
          mergeSentences: fileOptions[3],
          spellings: preferredSpellings
              .split(RegExp(r'[,，\n]'))
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty)
              .toSet()
              .toList(),
        ),
      );
    } else {
      live.start(
        microphone: microphone,
        system: systemAudio,
        language: languageCodes[sourceLanguage]!,
        targetLanguage: translate ? languageCodes[targetLanguage] : null,
        summaryLanguage: widget.english ? 'en' : 'zh',
      );
    }
  }

  String get sessionTitle => t(switch (live.phase) {
    SessionPhase.loading => 'loadingModel',
    SessionPhase.stopping =>
      live.generatingSummary ? 'generatingSummary' : 'stopping',
    SessionPhase.paused => 'paused',
    SessionPhase.fileProcessing => live.fileTask?.stage ?? 'fileTranscribing',
    _ => 'listening',
  });

  Future<void> discardSession() async {
    var ownsConfirmation = false;
    try {
      ownsConfirmation = await live.beginDiscardConfirmation();
      if (!ownsConfirmation) return;
      if (!mounted || !paused) return;
      final confirmed = await confirmRemoval(
        context,
        widget.english,
        'discardSession',
        t('discardSessionHint'),
        'confirm-discard',
      );
      if (confirmed && mounted && paused) {
        await live.discard();
        if (live.error != null) throw StateError(live.error!);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(issue(e.toString()))));
      }
    } finally {
      if (ownsConfirmation) live.endDiscardConfirmation();
    }
  }

  Future<void> stopSession() async {
    try {
      await live.stopAndSave();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(issue(e.toString()))));
      }
    }
  }

  /// On a phone the bar has the width to itself, and discarding sits at
  /// the top of the page instead.
  Widget sessionToolbar() => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      // While the bar narrows with the window, it fits the room it has.
      Flexible(child: sessionControls()),
      if (!live.processingFiles && !narrow) ...[
        const SizedBox(width: 12),
        discardButton(),
      ],
    ],
  );

  Widget discardButton() {
    final button = IconButton(
      key: const Key('discard-session'),
      tooltip: t('discardSession'),
      style: (narrow ? const ButtonStyle() : barIconStyle).copyWith(
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? colors.onSurface.withValues(alpha: .38)
              : colors.error,
        ),
      ),
      onPressed:
          (paused || live.phase == SessionPhase.listening) &&
              !live.pausePending &&
              !confirmingDiscard
          ? discardSession
          : null,
      icon: const Icon(AltIcons.delete),
    );
    // Beside the session's bar it is a bar of its own; in a phone's header,
    // one of the header's buttons.
    return narrow
        ? button
        : floatingBar(
            child: Padding(padding: const EdgeInsets.all(12), child: button),
          );
  }

  /// The input levels of all sources at once, loudest first.
  List<double> get levelSamples {
    final lists = live.levelHistory.values.where((list) => list.isNotEmpty);
    if (lists.isEmpty) return const [];
    if (lists.length == 1) return lists.first;
    final length = lists.map((list) => list.length).reduce(math.max);
    return [
      for (var i = 0; i < length; i++)
        lists
            .map((list) {
              final j = list.length - length + i;
              return j < 0 ? 0.0 : list[j];
            })
            .reduce(math.max),
    ];
  }

  /// What the session is doing, at the bar's leading edge, where it stays
  /// in view however far the transcript has grown: a pulsing dot, the time
  /// spent listening and the input level while capturing, otherwise a
  /// spinner and the stage.
  Widget sessionStatus() {
    final phase = live.phase;
    final foreground = colors.onSurface;
    final label = text.labelLarge?.copyWith(color: foreground);
    if (phase == SessionPhase.listening || phase == SessionPhase.paused) {
      final pending = live.pendingTranslations;
      return Row(
        key: const ValueKey('capturing'),
        mainAxisSize: MainAxisSize.min,
        children: [
          PulsingDot(
            color: paused ? colors.onSurfaceVariant : recordingRed,
            pulsing: !paused,
          ),
          if (live.sourceNotice ?? live.warning case final notice?) ...[
            const SizedBox(width: 6),
            Tooltip(
              message: issue(notice),
              child: Icon(
                live.reconnecting ? AltIcons.refresh : AltIcons.warning,
                color: colors.onSurfaceVariant,
                size: 14,
              ),
            ),
          ],
          const SizedBox(width: 10),
          // A clock that ticks every second stays still between ticks;
          // only counts that change now and then roll.
          ElapsedText.reading(
            () => live.listened,
            key: const Key('session-clock'),
            label: durationLabel,
            style: label?.copyWith(
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          if (!tightBar) ...[
            const SizedBox(width: 14),
            ListenableBuilder(
              listenable: live.levelRevision,
              builder: (context, _) => LevelMeter(
                samples: paused ? const [] : levelSamples,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
          // Lines waiting for their translation show only as a backlog:
          // one in flight comes and goes with every sentence. The count
          // keeps its place, so the bar and its buttons never shift. A
          // phone's bar has no room for it; the lines say it themselves.
          if (!tightBar && translate && !sessionDirect)
            Padding(
              padding: const EdgeInsets.only(left: 14),
              child: SizedBox(
                width: 42,
                child: AnimatedOpacity(
                  key: const Key('pending-translations'),
                  opacity: pending >= 2 ? 1 : 0,
                  duration: AltMotion.reduced(context)
                      ? AltMotion.fade
                      : AltMotion.quick,
                  child: Tooltip(
                    message: t('pendingCount')
                        .replaceFirst('{count}', '$pending'),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(AltIcons.translate, size: 16, color: foreground),
                        const SizedBox(width: 4),
                        RollingText('${math.max(pending, 2)}', style: label),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    }
    return Row(
      key: ValueKey('working $phase'),
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox.square(
          dimension: 16,
          child: CircularProgressIndicator(strokeWidth: 2, color: foreground),
        ),
        const SizedBox(width: 10),
        Flexible(
          child: Text(
            sessionTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: label,
          ),
        ),
      ],
    );
  }

  /// The floating bar. Its status and its controls change with the
  /// session's stage, and the bar takes the new width smoothly.
  Widget sessionControls() {
    final capturing =
        live.phase == SessionPhase.listening ||
        live.phase == SessionPhase.paused;
    final buttonWidth = tightBar ? 40.0 : 48.0;
    final button = IconButton.styleFrom(
      fixedSize: Size(buttonWidth, 40),
      shape: barButtonShape,
    );
    Widget sizeControls() => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          style: button,
          key: const Key('caption-smaller'),
          tooltip: keyed(t('smallerCaptions'), 'Ctrl+-'),
          onPressed: captionSize > 16
              ? () => setState(() => captionSize -= 2)
              : null,
          icon: const Icon(AltIcons.textDecrease),
        ),
        const SizedBox(width: 4),
        IconButton(
          style: button,
          key: const Key('caption-larger'),
          tooltip: keyed(t('largerCaptions'), 'Ctrl++'),
          onPressed: captionSize < 36
              ? () => setState(() => captionSize += 2)
              : null,
          icon: const Icon(AltIcons.textIncrease),
        ),
        const SizedBox(width: 8),
      ],
    );
    final stop = FilledButton.icon(
      key: const Key('stop'),
      style: FilledButton.styleFrom(
        minimumSize: const Size(0, 40),
        shape: barButtonShape,
      ),
      onPressed: live.phase == SessionPhase.stopping || confirmingDiscard
          ? null
          : stopSession,
      icon: const Icon(AltIcons.stop, size: 20),
      label: Text(
        t(
          live.processingFiles
              ? 'cancelFile'
              : live.phase == SessionPhase.loading
              ? 'cancel'
              : 'stop',
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
    // Let the actual scaled Cancel button take its width first. Only show
    // the pair of size buttons when both still fit beside it.
    Widget fileControls(BuildContext context, BoxConstraints room) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: LayoutBuilder(
            builder: (_, left) => left.maxWidth >= 2 * buttonWidth + 4 + 8
                ? sizeControls()
                : const SizedBox.shrink(),
          ),
        ),
        ConstrainedBox(
          constraints: room.loosen(),
          child: Tooltip(
            message: t('cancelFile'),
            excludeFromSemantics: true,
            child: stop,
          ),
        ),
      ],
    );
    return floatingBar(
      // While its width changes, what it holds stays inside its ends.
      clipBehavior: Clip.antiAlias,
      // A size animation that took no time would change its own layout
      // while laying out; with reduced motion it is only short.
      child: AnimatedSize(
        duration: AltMotion.reduced(context)
            ? AltMotion.fade
            : AltMotion.content,
        curve: AltMotion.contentCurve,
        child: SizedBox(
          height: 64,
          child: Padding(
            // 12 px around what it holds, as its corner has.
            padding: EdgeInsets.only(
              left: live.processingFiles ? 12 : (tightBar ? 16 : 20),
              right: 12,
            ),
            child: live.processingFiles
                ? LayoutBuilder(builder: fileControls)
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Short of room, the status shortens before a button
                      // is cut.
                      Flexible(
                        child: AnimatedSwitcher(
                          duration: AltMotion.content,
                          transitionBuilder: AltMotion.rise,
                          layoutBuilder: (current, previous) => Stack(
                            alignment: Alignment.centerLeft,
                            children: [...previous, ?current],
                          ),
                          child: sessionStatus(),
                        ),
                      ),
                      SizedBox(width: tightBar ? 12 : 16),
                      if (capturing) ...[
                        IconButton(
                          style: button,
                          key: const Key('pause'),
                          tooltip: keyed(
                            t(paused ? 'resume' : 'pause'),
                            'Ctrl+Shift+P',
                          ),
                          onPressed: !live.pausePending && !confirmingDiscard
                              ? live.togglePause
                              : null,
                          icon: AnimatedSwitcher(
                            duration: AltMotion.quick,
                            child: Icon(
                              paused ? AltIcons.playArrow : AltIcons.pause,
                              key: ValueKey(paused),
                              color: colors.onSurface,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                      ],
                      if (!tightBar)
                        sizeControls()
                      else
                        const SizedBox(width: 8),
                      stop,
                    ],
                  ),
          ),
        ),
      ),
    );
  }

  /// Appears above the bar once the reader has scrolled away from the
  /// latest line, and takes them back to it.
  Widget jumpToLatestButton() => AltPresence(
    child: !showSession || followLatest || (live.record?.lines.isEmpty ?? true)
        ? null
        : FilledButton.tonalIcon(
            key: const Key('jump-to-latest'),
            style: FilledButton.styleFrom(
              backgroundColor: colors.floatTone,
              foregroundColor: colors.onSurface,
              side: BorderSide(color: colors.hairlineTone),
              elevation: 3,
              shadowColor: colors.shadow,
              minimumSize: const Size(0, 40),
              shape: barButtonShape,
              backgroundBuilder: altStateLayer(
                hover: colors.hoverTone,
                pressed: colors.pressedTone,
                borderRadius: BorderRadius.circular(AltRadius.large),
              ),
            ),
            onPressed: jumpToLatest,
            icon: const Icon(AltIcons.arrowDownward, size: 18),
            label: Text(t('jumpToLatest')),
          ),
  );

  void restoreSession() {
    setState(() {
      page = 0;
      minimized = false;
    });
    scheduleFollow();
  }

  /// The latest line's one text, where its translation only repeats it.
  String? get latestOnce => live.record?.lines.lastOrNull?.once;

  Widget miniSession() => SizedBox(
    width: math.min(480, MediaQuery.sizeOf(context).width - 48),
    child: DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AltRadius.hero),
        boxShadow: altFloatingShadow,
      ),
      child: Material(
        color: colors.floatTone,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AltRadius.hero),
          side: BorderSide(color: colors.hairlineTone),
        ),
        clipBehavior: Clip.antiAlias,
        child: AltTap(
          key: const Key('restore-session'),
          borderRadius: BorderRadius.circular(AltRadius.hero),
          onTap: restoreSession,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    sessionMark(),
                    const SizedBox(width: 12),
                    Expanded(child: Text(sessionTitle, style: text.titleSmall)),
                    const SizedBox(width: 8),
                    if (!live.processingFiles)
                      captionToggle(
                        'mini-captions',
                        compact: true,
                        style: barIconStyle,
                      ),
                    if (!live.processingFiles)
                      IconButton(
                        key: const Key('mini-pause'),
                        style: barIconStyle,
                        tooltip: t(paused ? 'resume' : 'pause'),
                        onPressed:
                            (paused || live.phase == SessionPhase.listening) &&
                                !live.pausePending &&
                                !confirmingDiscard
                            ? live.togglePause
                            : null,
                        icon: Icon(
                          paused ? AltIcons.playArrow : AltIcons.pause,
                        ),
                      ),
                    if (!live.processingFiles) const SizedBox(width: 8),
                    IconButton(
                      key: const Key('mini-open'),
                      style: barIconStyle,
                      tooltip: t('liveSession'),
                      onPressed: restoreSession,
                      icon: const Icon(AltIcons.openInFull),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                twoLines(
                  Text(
                    latestOnce ??
                        live.record?.lines.lastOrNull?.displayText ??
                        t('waitingSpeech'),
                    key: const Key('mini-transcript'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodyMedium?.copyWith(
                      color:
                          live.record?.targetLanguage != null &&
                              latestOnce == null
                          ? colors.onSurfaceVariant
                          : colors.onSurface,
                    ),
                  ),
                ),
                if (live.record?.targetLanguage != null) ...[
                  const SizedBox(height: 6),
                  twoLines(
                    Text(
                      latestOnce != null
                          ? ''
                          : live.record?.lines.lastOrNull?.displayTranslation ??
                                t(switch (live
                                    .record
                                    ?.lines
                                    .lastOrNull
                                    ?.translationStatus) {
                                  'failed' => 'translationFailed',
                                  'interrupted' => 'translationInterrupted',
                                  _ => 'translationPending',
                                }),
                      key: const Key('mini-translation'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    ),
  );

  /// [line] with the room of two lines, so that the corner panel keeps its
  /// height, and what stands above it its place, as lines of one or two
  /// come and go.
  Widget twoLines(Text line) => Stack(
    children: [
      Visibility(
        visible: false,
        maintainSize: true,
        maintainAnimation: true,
        maintainState: true,
        child: Text('\n', maxLines: 2, style: line.style),
      ),
      line,
    ],
  );

  /// What the session is doing, as a mark beside its name: a red dot that
  /// beats while it listens, a still grey one while paused, a turning ring
  /// while it prepares or finishes.
  Widget sessionMark() => SizedBox.square(
    dimension: 16,
    child: Center(
      child: switch (live.phase) {
        SessionPhase.listening => const PulsingDot(color: recordingRed),
        SessionPhase.paused => PulsingDot(
          color: colors.onSurfaceVariant,
          pulsing: false,
        ),
        _ => const AltLoading(size: 16),
      },
    ),
  );

  String elapsedLabel(Duration duration) {
    final seconds = duration.inSeconds.clamp(0, 999999999);
    final minutes = (seconds ~/ 60).toString().padLeft(2, '0');
    return '$minutes:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  /// The file being processed: which one, its stage and how far it has
  /// come, at what speed and with which models. It stays above the
  /// transcript as that grows, so the progress never scrolls away.
  Widget fileProgressPanel() {
    final task = live.fileTask;
    final record = live.record;
    final stage = task?.stage ?? 'fileTranscribing';
    final fraction = fileProgress;
    final failures =
        stage == 'fileTranslating' && (task?.failedTranslations ?? 0) > 0;
    final muted = text.bodySmall?.copyWith(color: colors.onSurfaceVariant);
    final icon = switch (stage) {
      'fileTranslating' || 'fileCleaningTranslation' => AltIcons.translate,
      'generatingSummary' => AltIcons.autoAwesome,
      'fileCleaning' || 'filePreparingText' => AltIcons.spellcheck,
      _ => AltIcons.graphicEq,
    };
    final translating =
        record?.targetLanguage != null &&
        record?.targetLanguage != record?.language;
    return pageInset(
      pageStack([
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Expanded(
              child: Text(
                record?.displayTitle ?? t('file'),
                style: text.titleMedium,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (live.fileCount > 1)
              Text(
                t('fileNumber')
                    .replaceFirst('{index}', '${live.fileNumber}')
                    .replaceFirst('{count}', '${live.fileCount}'),
                style: muted,
              ),
          ],
        ),
        pageStack([
          Row(
            children: [
              AnimatedSwitcher(
                duration: AltMotion.quick,
                child: Icon(
                  icon,
                  key: ValueKey(icon),
                  size: 20,
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: AnimatedSwitcher(
                  duration: AltMotion.quick,
                  transitionBuilder: AltMotion.rise,
                  layoutBuilder: (current, previous) => Stack(
                    alignment: Alignment.centerLeft,
                    children: [...previous, ?current],
                  ),
                  child: Text(
                    sessionTitle,
                    key: ValueKey(sessionTitle),
                    style: text.labelLarge,
                  ),
                ),
              ),
              if (fraction != null && !failures)
                RollingText(
                  '${(fraction * 100).floor()}%',
                  style: text.labelLarge?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
            ],
          ),
          TweenAnimationBuilder<double>(
            tween: Tween(end: fraction ?? 0),
            duration: AltMotion.reduced(context)
                ? Duration.zero
                : AltMotion.content,
            curve: AltMotion.contentCurve,
            builder: (context, value, _) => LinearProgressIndicator(
              key: const Key('file-progress'),
              value: fraction == null ? null : value,
              semanticsLabel: failures ? fileProgressParts.$1 : null,
            ),
          ),
          if (task != null)
            Row(
              children: [
                Expanded(
                  child: ElapsedText(
                    key: const Key('file-progress-label'),
                    since: task.stageStarted,
                    label: (_) => fileProgressParts.$1,
                    style: muted?.copyWith(
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                ElapsedText(
                  key: const Key('file-time-left'),
                  since: task.stageStarted,
                  label: (_) => fileProgressParts.$2 ?? '',
                  style: muted?.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
        ], gap: 8),
        Wrap(
          spacing: 16,
          runSpacing: 6,
          children: [
            metaItem(AltIcons.memory, speechChip.$1, quiet: speechChip.$2),
            if (translating)
              metaItem(
                AltIcons.translate,
                t('translateTo').replaceFirst('{language}', targetLanguage),
                quiet: llmChip.$1,
              ),
            if (live.generateSummary)
              metaItem(
                AltIcons.autoAwesome,
                t('summaryShort'),
                quiet: translating ? null : llmChip.$1,
              ),
          ],
        ),
        if (live.record?.cleanupError != null)
          AltNotice.error(issue(live.record!.cleanupError!)),
        if (live.error != null) AltNotice.error(issue(live.error!)),
      ], gap: 14),
    );
  }

  /// The session's page: the live panel then one row per line, or a file's
  /// progress fixed above the transcript it produces. Rows are built only
  /// near the screen, so a thousand lines cost no more to update than ten.
  /// While a live session follows its latest line, the earlier ones recede
  /// and what each new result adds fades in.
  Widget sessionBody(bool narrow) => LayoutBuilder(
    builder: (context, constraints) {
      final side = math.max(
        narrow ? 16.0 : 24.0,
        (constraints.maxWidth - altContentWidth) / 2 - altRowBleed,
      );
      final record = live.record;
      final lines = record?.lines ?? const <TranscriptLine>[];
      final keys = record == null
          ? const <GlobalKey>[]
          : sessionScroll.keysFor(record.id, lines);
      final indexes = {for (final (index, key) in keys.indexed) key: index};
      final files = live.processingFiles;
      final capturing =
          !files &&
          (live.phase == SessionPhase.listening ||
              live.phase == SessionPhase.paused);
      if (shownRecord != record?.id) {
        shownRecord = record?.id;
        shownLines = 0;
      }
      final arrivedFrom = shownLines;
      shownLines = lines.length;
      final reduced = AltMotion.reduced(context);
      Widget row(BuildContext context, int index) {
        final latest = index == lines.length - 1;
        final receded = capturing && followLatest && !latest;
        return Padding(
          key: keys[index],
          padding: EdgeInsets.only(bottom: latest ? 0 : 4),
          child: AltRise(
            animate: session && index >= arrivedFrom,
            child: TweenAnimationBuilder<double>(
              tween: Tween(end: receded ? .72 : 1),
              duration: reduced ? AltMotion.fade : AltMotion.settle,
              curve: AltMotion.contentCurve,
              builder: (context, emphasis, _) => TranscriptTile(
                line: lines[index],
                english: widget.english,
                captionSize: captionSize,
                awaitingTranslation: awaitingTranslation(lines[index]),
                animateTranslation: !files,
                streaming: capturing && latest,
                emphasis: emphasis,
              ),
            ),
          ),
        );
      }

      final list = EdgeFade(
        top: 16,
        bottom: 120,
        bottomClear: 64,
        child: CustomScrollView(
          key: PageStorageKey('page-$page-$showSession-$fileMode'),
          controller: sessionScroll,
          slivers: [
            if (!files)
              SliverPadding(
                // Clear of the fade at the top edge until it scrolls.
                padding: EdgeInsets.fromLTRB(side, 16, side, 0),
                sliver: SliverToBoxAdapter(
                  child: ValueListenableBuilder<bool>(
                    key: panelKey,
                    valueListenable: panelHidden,
                    builder: (context, hidden, child) =>
                        TickerMode(enabled: !hidden, child: child!),
                    child: sessionPanel(),
                  ),
                ),
              ),
            SliverPadding(
              padding: EdgeInsets.fromLTRB(side, files ? 8 : 16, side, 120),
              sliver: SliverList(
                delegate: SliverChildBuilderDelegate(
                  row,
                  childCount: lines.length,
                  findChildIndexCallback: (key) => indexes[key],
                ),
              ),
            ),
          ],
        ),
      );
      return files
          ? Column(
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(side, 8, side, 0),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: constraints.maxHeight * .65,
                    ),
                    child: SingleChildScrollView(
                      primary: false,
                      child: fileProgressPanel(),
                    ),
                  ),
                ),
                Expanded(child: list),
              ],
            )
          : list;
    },
  );

  /// How far the file has come in its current stage: the audio transcribed,
  /// then the translation attempts. Null while a stage has no measure.
  double? get fileProgress {
    final task = live.fileTask;
    final record = live.record;
    if (task == null || record == null) return null;
    switch (task.stage) {
      case 'fileTranscribing':
        // The first piece says nothing until it returns; the text below
        // the bar shows how much audio has been read meanwhile.
        final total = task.durationMs;
        if (total == null || total <= 0 || task.processedMs == 0) return null;
        return (task.processedMs / total).clamp(0, 1).toDouble();
      case 'fileTranslating':
        if (record.lines.isEmpty) return null;
        return task.processedTranslations / record.lines.length;
      default:
        return null;
    }
  }

  /// How far the file has come in its stage, and once there is enough to go
  /// on, about how long is left.
  (String, String?) get fileProgressParts {
    final task = live.fileTask;
    final record = live.record;
    if (task == null) return ('', null);
    final now = DateTime.now();
    final measured = task.progressAt?.difference(task.stageStarted);
    final parts = <String>[];
    Duration? left;
    if (task.stage == 'fileTranslating' && record != null) {
      final processed = task.processedTranslations;
      final total = record.lines.length;
      parts.add(
        t(task.failedTranslations == 0 ? 'translatedOf' : 'translationAttempts')
            .replaceFirst('{processed}', '$processed')
            .replaceFirst('{done}', '${task.translatedLines}')
            .replaceFirst('{failed}', '${task.failedTranslations}')
            .replaceFirst('{total}', '$total'),
      );
      if (processed >= 3 && measured != null && measured.inMilliseconds > 0) {
        left =
            measured * ((total - processed) / processed) -
            now.difference(task.progressAt!);
      }
    } else if (task.stage == 'fileTranscribing') {
      final processed = Duration(milliseconds: task.processedMs);
      final total = task.durationMs == null
          ? null
          : Duration(milliseconds: task.durationMs!);
      parts.add(
        total == null
            ? '${t('processedAudio')} ${durationLabel(processed)}'
            : t('processedOf')
                  .replaceFirst('{done}', durationLabel(processed))
                  .replaceFirst('{total}', durationLabel(total)),
      );
      if (processed.inSeconds >= 5 &&
          measured != null &&
          measured.inMilliseconds >= 1000) {
        final speed = processed.inMilliseconds / measured.inMilliseconds;
        if (total != null) {
          left =
              (total - processed) * (1 / speed) -
              now.difference(task.progressAt!);
        }
      }
    }
    return (
      parts.firstOrNull ?? '',
      left != null && left.inSeconds >= 1
          ? t('timeLeft').replaceFirst('{time}', durationLabel(left))
          : null,
    );
  }

  /// A quiet line of what something runs on: its icon and its name, then
  /// lighter, where it runs or what it uses.
  Widget metaItem(IconData icon, String value, {String? quiet}) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(icon, size: 16, color: colors.onSurfaceVariant),
      const SizedBox(width: 6),
      Flexible(
        child: Text.rich(
          TextSpan(
            text: value,
            children: [
              if (quiet != null) ...[
                const WidgetSpan(child: SizedBox(width: 6)),
                TextSpan(
                  text: quiet,
                  style: TextStyle(color: colors.onSurfaceVariant),
                ),
              ],
            ],
          ),
          style: text.bodySmall?.copyWith(color: colors.onSurface),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    ],
  );

  /// The head of a live session's page, on the page itself: its state and
  /// languages, what it runs on, and each source's level, over a line that
  /// moves while it listens.
  Widget sessionPanel() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      pageInset(
        pageStack([
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: 16,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  sessionMark(),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        AnimatedSwitcher(
                          duration: AltMotion.quick,
                          transitionBuilder: AltMotion.rise,
                          layoutBuilder: (current, previous) => Stack(
                            alignment: Alignment.centerLeft,
                            children: [...previous, ?current],
                          ),
                          child: Text(
                            sessionTitle,
                            key: ValueKey(sessionTitle),
                            style: text.titleMedium,
                          ),
                        ),
                        // The bar below keeps the time; the languages stay here.
                        Text(
                          '${live.record?.language == 'auto' ? t('cloudAutoLanguage') : sourceLanguage}${translate ? ' → $targetLanguage' : ''}',
                          style: text.bodyMedium?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              // The sources name themselves beside their levels below.
              Wrap(
                spacing: 16,
                runSpacing: 4,
                children: [
                  metaItem(
                    AltIcons.memory,
                    speechChip.$1,
                    quiet: speechChip.$2,
                  ),
                  if ((translate && !sessionDirect) || live.generateSummary)
                    metaItem(AltIcons.translate, llmChip.$1, quiet: llmChip.$2),
                ],
              ),
            ],
          ),
          for (final source in [
            for (final source in live.record?.sources ?? const <String>[])
              if (!live.sourceEnded(source)) source,
          ])
            Row(
              children: [
                SizedBox(
                  width: 96,
                  child: Text(
                    t(source == 'system' ? 'systemAudio' : 'microphone'),
                    style: text.labelLarge?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: ListenableBuilder(
                    listenable: live.levelRevision,
                    builder: (context, _) => AudioLevelHistory(
                      key: ValueKey('level-history-$source'),
                      samples: live.levelHistory[source] ?? const [],
                      running: live.phase == SessionPhase.listening,
                      label:
                          '${t(source == 'system' ? 'systemAudio' : 'microphone')} · ${t('volumeHistory')}',
                      color: colors.onSurfaceVariant.withValues(alpha: .7),
                    ),
                  ),
                ),
              ],
            ),
          Divider(height: 1, thickness: 1, color: colors.hairlineTone),
        ], gap: 12),
      ),
      AltReveal(
        child: live.warning == null && live.sourceNotice == null
            ? null
            : Padding(
                padding: const EdgeInsets.only(top: 12),
                child: AltNotice.warning(
                  issue(live.sourceNotice ?? live.warning!),
                ),
              ),
      ),
      AltReveal(
        child: live.error == null
            ? null
            : Padding(
                padding: const EdgeInsets.only(top: 12),
                child: AltNotice.error(issue(live.error!)),
              ),
      ),
      // It gives way to the first line.
      AltReveal(
        child: live.record?.lines.isEmpty ?? true
            ? Padding(
                padding: const EdgeInsets.fromLTRB(24, 40, 24, 24),
                child: Text(
                  t('waitingSpeech'),
                  textAlign: TextAlign.center,
                  style: text.bodyLarge?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              )
            : null,
      ),
    ],
  );
}

/// Tells [onHeight] the height its child takes, after a frame that changed
/// it, so that what keeps clear of the child can make room.
class _HeightReport extends SingleChildRenderObjectWidget {
  const _HeightReport({required this.onHeight, required super.child});
  final ValueChanged<double> onHeight;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderHeightReport(onHeight);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderHeightReport renderObject,
  ) => renderObject.onHeight = onHeight;
}

class _RenderHeightReport extends RenderProxyBox {
  _RenderHeightReport(this.onHeight);
  ValueChanged<double> onHeight;
  double? reported;

  @override
  void performLayout() {
    super.performLayout();
    final height = size.height;
    if (height == reported) return;
    reported = height;
    WidgetsBinding.instance.addPostFrameCallback((_) => onHeight(height));
  }
}
