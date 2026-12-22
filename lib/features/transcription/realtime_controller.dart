import 'package:altranscribe/data/models/transcript_record.dart';
import 'package:altranscribe/data/services/logging/app_log.dart';

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:altranscribe/data/services/files/audio_file_decoder.dart';
import 'package:altranscribe/data/services/files/android_audio_decoder.dart';
import 'package:altranscribe/data/services/files/pause_cutter.dart';
import 'package:altranscribe/shared/platform/environment.dart';
import 'package:altranscribe/shared/platform/mobile_platform.dart';
import 'package:altranscribe/data/services/files/file_transcriber.dart';
import 'package:altranscribe/data/services/files/text_cleanup.dart';
import 'package:altranscribe/data/services/cloud/cloud_api.dart';
import 'package:altranscribe/data/services/request_delivery.dart';
import 'package:altranscribe/data/services/cloud/cloud_file_engine.dart';
import 'package:altranscribe/data/services/cloud/cloud_live.dart';
import 'package:altranscribe/data/services/cloud/cloud_live_session.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/data/services/cloud/credential_store.dart';

import 'package:altranscribe/data/services/audio/audio_service.dart';
import 'package:altranscribe/data/services/transcription/chinese_script.dart';
import 'package:altranscribe/data/repositories/record_store.dart';
import 'package:altranscribe/data/services/transcription/cohere_service.dart';
import 'package:altranscribe/data/services/transcription/local_speech_server.dart';
import 'package:altranscribe/data/services/transcription/nemotron_engine.dart';
import 'package:altranscribe/data/services/transcription/transcribe_service.dart';
import 'package:altranscribe/data/services/transcription/whisper_service.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/data/services/translation/translation_context.dart';
import 'package:altranscribe/data/services/translation/translation_terms.dart';
import 'package:altranscribe/data/services/transcription/transcript_assembler.dart';
import 'package:altranscribe/data/models/caption_preferences.dart';
import 'package:altranscribe/data/services/models/model_catalog.dart';
import 'package:altranscribe/data/services/remote/discovery.dart';
import 'package:altranscribe/data/services/remote/paired_devices.dart';
import 'package:altranscribe/data/services/remote/remote_protocol.dart';
import 'package:altranscribe/data/services/remote/remote_services.dart';
import 'package:altranscribe/data/services/remote/shared_host.dart';

enum SessionPhase { idle, loading, listening, paused, stopping, fileProcessing }

enum LlmCheckState { checking, ready, failed }

/// How a live session translates: as usual, or, while the local text model
/// would share the GPU with Transcribe, once the session stops or beside
/// Transcribe as the user chose.
enum LiveLlm { own, afterStop, shared }

/// Whole gigabytes as GPU memory is usually quoted (GiB).
String gigabytes(int bytes) => (bytes / (1 << 30)).toStringAsFixed(0);

/// What preparing the text model found: whether it answers, and why not.
class LlmCheck {
  const LlmCheck(this.state, {this.error});
  final LlmCheckState state;
  final String? error;
}

class RealtimeController extends ChangeNotifier {
  RealtimeController({
    required this.audio,
    required SpeechEngine engine,
    required this.store,
    TranslationService? translator,
    TranslationService? recordSummarizer,
    ModelCatalog? catalog,
    AudioFileDecoder? fileDecoder,
    CredentialStore? credentials,
    this.cloudSocketConnector,
    SharedHost? sharedHost,
    NemotronEngine? nemotron,
    SpeechEngine? transcribe,
    SpeechEngine? cohere,
    SpeechDetector? speechDetector,
  }) : localEngine = engine,
       _providedHost = sharedHost,
       _providedNemotron = nemotron,
       _providedTranscribe = transcribe,
       _providedCohere = cohere,
       _providedDetector = speechDetector,
       credentials = credentials ?? WindowsCredentialStore(store.directory),
       localTranslator =
           translator ??
           LocalLlmService(
             cloudApi: CloudApi(
               credentials ?? WindowsCredentialStore(store.directory),
             ),
             warmUp: true,
           ),
       fileDecoder =
           fileDecoder ??
           (MobilePlatform.android
               ? AndroidAudioDecoder()
               : FfmpegAudioDecoder()),
       localRecordSummarizer =
           recordSummarizer ??
           LocalLlmService(
             cloudApi: CloudApi(
               credentials ?? WindowsCredentialStore(store.directory),
             ),
           ),
       catalog =
           catalog ??
           ModelCatalog(
             Directory(
               environmentValue('ALTRANSCRIBE_MODELS_DIR') ??
                   '${store.directory.path}/models',
             ),
             // Programs stay with the app's data wherever the models are.
             programDirectory: Directory('${store.directory.path}/programs'),
           );
  factory RealtimeController.local() {
    final audio = PlatformAudioService();
    return RealtimeController(
      audio: audio,
      engine: WhisperService(audio),
      store: RecordStore.local(),
    );
  }
  final AudioService audio;
  final SpeechEngine localEngine;
  final NemotronEngine? _providedNemotron;

  /// The on-device streaming engine; it loads its model per session.
  late final NemotronEngine nemotronEngine =
      _providedNemotron ?? NemotronEngine();
  final _nemotronLive = <String, NemotronLive>{};

  /// Which Nemotron model a session uses, by catalog id.
  String nemotronModel = ModelCatalog.nemotronModels.first.id;
  final SpeechEngine? _providedTranscribe;

  /// Nemotron 3.5 Transcribe in a NeMo-Speech.cpp server; Windows only.
  late final SpeechEngine transcribeEngine =
      _providedTranscribe ?? TranscribeService(audio);

  /// Which Transcribe model a session uses, by catalog id.
  String transcribeModel = ModelCatalog.transcribeModels.first.id;

  /// The NeMo-Speech.cpp program that serves Transcribe.
  String transcribeExecutable = '';
  final SpeechEngine? _providedCohere;

  /// Cohere Transcribe 2 in a CrispASR server; Windows only.
  late final SpeechEngine cohereEngine =
      _providedCohere ?? CohereService(audio);

  /// Which Cohere model a session uses, by catalog id.
  String cohereModel = ModelCatalog.cohereModels.first.id;

  /// The CrispASR program that serves Cohere Transcribe.
  String cohereExecutable = '';
  SpeechEngine get engine => remoteProcessing
      ? remoteEngine
      : switch (speechProvider) {
          SpeechProvider.nemotron => nemotronEngine,
          SpeechProvider.transcribe => transcribeEngine,
          SpeechProvider.cohere => cohereEngine,
          _ => localEngine,
        };
  bool get nemotronSpeech =>
      !remoteProcessing && speechProvider == SpeechProvider.nemotron;
  bool get transcribeSpeech =>
      !remoteProcessing && speechProvider == SpeechProvider.transcribe;
  bool get cohereSpeech =>
      !remoteProcessing && speechProvider == SpeechProvider.cohere;

  /// The model argument for `engine.start`: a Whisper or Cohere file, a
  /// Nemotron folder or the Transcribe decoder.
  String get engineModel => nemotronSpeech
      ? catalog.folder(
          ModelCatalog.nemotron(nemotronModel) ??
              ModelCatalog.nemotronModels.first,
        )
      : transcribeSpeech
      ? catalog.mainFile(
          ModelCatalog.transcribe(transcribeModel) ??
              ModelCatalog.transcribeModels.first,
        )
      : cohereSpeech
      ? catalog.mainFile(
          ModelCatalog.cohere(cohereModel) ?? ModelCatalog.cohereModels.first,
        )
      : model;

  /// The program argument for `engine.start`.
  String get engineExecutable => transcribeSpeech
      ? transcribeExecutable
      : cohereSpeech
      ? cohereExecutable
      : executable;

  /// The engine in use starts a program of its own, and that program is not
  /// on disk: none was downloaded or entered yet, or it has been moved
  /// since. Looked up when the settings load or change, not while drawing.
  bool programMissing = false;

  void _checkProgram() {
    final current = engine;
    programMissing =
        !cloudSpeech &&
        (current is WhisperService || current is LocalSpeechServer) &&
        !File(engineExecutable).existsSync();
  }

  /// The program an engine runs: the one set, or, when none is set or it is
  /// no longer there, one downloaded in the app.
  String _programOr(String current, ProgramEngine engine) =>
      current.isNotEmpty && File(current).existsSync()
      ? current
      : catalog.installedProgram(engine) ?? current;

  /// Puts downloaded programs to use where an engine has none on disk.
  /// True when that changed a setting.
  bool _adoptPrograms() {
    final whisper = _programOr(executable, ProgramEngine.whisper);
    final transcribe = _programOr(
      transcribeExecutable,
      ProgramEngine.transcribe,
    );
    final cohere = _programOr(cohereExecutable, ProgramEngine.cohere);
    final changed =
        whisper != executable ||
        transcribe != transcribeExecutable ||
        cohere != cohereExecutable;
    executable = whisper;
    transcribeExecutable = transcribe;
    cohereExecutable = cohere;
    return changed;
  }

  final SpeechDetector? _providedDetector;
  SpeechDetector? _bundledDetector;

  /// Shared by file splitting and the interpreter's untranscribed audio
  /// tail. The bundled model is read only on first use.
  Future<Float32List> _detectSpeech(Uint8List pcm) async {
    final detector =
        _providedDetector ??
        (_bundledDetector ??= sileroDetector(
          (await rootBundle.load('assets/models/ggml-silero-v5.1.2.bin')).buffer
              .asUint8List(),
        ));
    return detector(pcm);
  }

  /// How a file is cut for the session's engine: Whisper hears 30 seconds
  /// at a time, Transcribe up to an hour (55 minutes, as NVIDIA cuts long
  /// recordings). Cohere's program takes any length; two minutes at a time
  /// show progress where it runs on the CPU. Each piece ends in a pause;
  /// other engines keep their fixed windows.
  PauseCutter? get _fileCutter => cloudSpeech || nemotronSpeech
      ? null
      : transcribeSpeech
      ? PauseCutter(
          maxMs: 55 * 60000,
          searchMs: 5 * 60000,
          detector: _detectSpeech,
        )
      : cohereSpeech
      ? PauseCutter(maxMs: 120000, searchMs: 30000, detector: _detectSpeech)
      : PauseCutter(maxMs: 30000, searchMs: 12000, detector: _detectSpeech);
  final RecordStore store;
  final TranslationService localTranslator;
  final TranslationService localRecordSummarizer;
  TranslationService get translator =>
      remoteLlm ? remoteTranslator : localTranslator;
  TranslationService get recordSummarizer =>
      remoteLlm ? remoteSummarizer : localRecordSummarizer;
  final SharedHost? _providedHost;
  late final sharedHost =
      _providedHost ??
      SharedHost(
        engine: WhisperService(audio),
        // Shared services read the saved compatible-service key, as local
        // translation does.
        translator: LocalLlmService(
          cloudApi: CloudApi(credentials),
          warmUp: true,
        ),
        createTranslator: () =>
            LocalLlmService(cloudApi: CloudApi(credentials), warmUp: true),
        // Phones never host, so their registry stays in memory.
        devices: PairedDevices(
          file: MobilePlatform.android
              ? null
              : File('${store.directory.path}/devices.json'),
        ),
      );
  final remoteConnection = RemoteConnection();

  /// Health of the saved host, refreshed while someone is watching it.
  HostStatus hostStatus = HostStatus.unknown;
  DateTime? hostSeen;
  Timer? _hostTimer;
  int _hostWatchers = 0;

  /// Bumped whenever the saved host changes: a probe of the previous host
  /// that answers late is dropped instead of written over the new one.
  int _hostGeneration = 0;
  int? _probingGeneration;
  late final remoteEngine = RemoteSpeechEngine(remoteConnection);
  late final remoteTranslator = RemoteTranslationService(remoteConnection);
  late final remoteSummarizer = RemoteTranslationService(remoteConnection);
  bool useRemote = MobilePlatform.android;

  /// With a host saved, its shared text model handles translation, cleanup,
  /// titles and summaries, whichever engine recognizes speech, unless the
  /// user chose their own service under Translation.
  bool hostLlm = true;
  bool get localInferenceAllowed => !MobilePlatform.android;
  bool get remoteProcessing =>
      useRemote && speechProvider == SpeechProvider.whisper;
  // A forgotten host must not silently switch the destination for audio.
  bool get remoteHostMissing =>
      remoteProcessing && remoteConnection.address.isEmpty;
  bool get remoteLlm => hostLlm && remoteConnection.address.isNotEmpty;

  /// One of the host's listed models to use instead of its default.
  String remoteLlmModel = '';

  /// The host's default text model, if it shares one.
  String? get hostLlmModel => remoteConnection.info?['llmModel'] as String?;

  /// Every text model the host offers, the default first.
  List<String> get hostLlmModels {
    final listed = remoteConnection.info?['llmModels'];
    if (listed is List) return listed.cast<String>();
    final fallback = hostLlmModel;
    return fallback == null ? const [] : [fallback];
  }

  /// What the active translator is prepared with.
  String get _llmAddress =>
      remoteLlm ? remoteConnection.address : translationAddress;
  String get _llmModel => remoteLlm ? remoteLlmModel : translationModel;
  String get sessionModel => remoteProcessing
      ? (remoteConnection.info?['model'] as String? ?? 'Whisper')
      : nemotronSpeech
      ? (ModelCatalog.nemotron(nemotronModel)?.label ?? nemotronModel)
      : transcribeSpeech
      ? (ModelCatalog.transcribe(transcribeModel)?.label ?? transcribeModel)
      : cohereSpeech
      ? (ModelCatalog.cohere(cohereModel)?.label ?? cohereModel)
      : model.split(RegExp(r'[/\\]')).last;
  String get sessionLlmModel => remoteLlm
      ? (remoteLlmModel.isNotEmpty ? remoteLlmModel : hostLlmModel ?? '')
      : translationModel;
  String get sessionLlmProvider => remoteLlm ? 'remote' : llmProvider.name;

  /// The user chose to run the local text model beside Transcribe in live
  /// sessions anyway.
  bool liveLocalLlm = false;

  /// The user's own text service runs on this computer.
  bool get _ownLlmLocal {
    if (llmProvider.isCloud) return false;
    try {
      return !LocalLlmService.isOnline(
        LocalLlmService.serviceAddress(translationAddress, llmProvider),
      );
    } on FormatException {
      return true;
    }
  }

  /// Transcribe and the local text model would share the GPU, where both
  /// do not fit.
  bool get llmSharesGpu => transcribeSpeech && !remoteLlm && _ownLlmLocal;

  /// The text model runs online, so there is nothing to load beforehand.
  bool get llmOnline => !remoteLlm && !_ownLlmLocal;

  /// The text model runs on this computer.
  bool get llmLocal => !remoteLlm && _ownLlmLocal;

  /// How the next live session translates.
  LiveLlm get liveLlm => !llmSharesGpu
      ? LiveLlm.own
      : liveLocalLlm
      ? LiveLlm.shared
      : LiveLlm.afterStop;

  /// What a live session with Transcribe and the local text model would
  /// use of the GPU, and the GPU's size, in bytes; null when unknown.
  int? sharedGpuNeed;
  int? gpuTotal;
  Future<int?> Function() gpuTotalMemory = nvidiaTotalMemory;

  /// Estimates [sharedGpuNeed] from Transcribe's files and the size the
  /// local server lists for the text model, with room for its context.
  Future<void> estimateSharedGpu() async {
    if (liveLlm != LiveLlm.shared) return;
    final speech =
        ModelCatalog.transcribe(transcribeModel) ??
        ModelCatalog.transcribeModels.first;
    final text = await localTranslator.modelBytes(
      translationAddress,
      translationModel,
      provider: llmProvider,
    );
    gpuTotal = await gpuTotalMemory();
    sharedGpuNeed = text == null
        ? null
        : speech.bytes +
              TranscribeService.liveHeadroomBytes +
              text +
              1000000000;
    _notify();
  }

  /// The estimate leaves room on the GPU.
  bool get sharedGpuFits {
    final need = sharedGpuNeed, total = gpuTotal;
    return need != null && total != null && need <= total * .95;
  }

  /// The warning for a live session whose text model shares the GPU with
  /// Transcribe: with the estimate when it is known.
  String get sharedGpuWarning {
    final need = sharedGpuNeed, total = gpuTotal;
    return need == null || total == null
        ? 'llmSharesGpu'
        : 'gpuMemoryShort: ${gigabytes(need)} ${gigabytes(total)}';
  }

  /// This live session translates once it stops and Transcribe has left the
  /// GPU.
  bool _deferForSession = false;

  /// The text model the next task would use.
  String get _llmKey => remoteLlm
      ? 'remote ${remoteConnection.address} $remoteLlmModel'
      : '${llmProvider.name} $translationAddress $translationModel';
  LlmCheck? _llmCheck;
  String _llmCheckKey = '';
  DateTime _llmUsedAt = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void>? _llmChecking;
  Future<void>? _llmPrepareStep;
  int _tasksStarted = 0;

  /// Ollama unloads a model 30 minutes after it was last used.
  static const _llmLoadedFor = Duration(minutes: 25);

  /// The last check of the text model, while its settings still apply and a
  /// model it loaded is likely still loaded.
  LlmCheck? get llmCheck {
    final check = _llmCheck;
    if (check == null || _llmCheckKey != _llmKey) return null;
    if (check.state == LlmCheckState.ready &&
        DateTime.now().difference(_llmUsedAt) > _llmLoadedFor) {
      return null;
    }
    return check;
  }

  /// Loads the text model and translates a test line, so translation keeps up
  /// from the first sentence of the next session. A session that starts
  /// meanwhile joins this preparation instead of restarting it.
  Future<void> checkLlm() => _llmChecking ??= _checkLlm().whenComplete(() {
    _llmChecking = null;
    _llmPrepareStep = null;
  });

  Future<void> _checkLlm() async {
    if (active || !initialized) return;
    final key = _llmKey;
    final tasks = _tasksStarted;
    _llmCheckKey = key;
    _llmCheck = const LlmCheck(LlmCheckState.checking);
    _notify();
    try {
      final step = _llmPrepareStep = translator.prepare(
        _llmAddress,
        _llmModel,
        provider: llmProvider,
      );
      await step;
      // The reply waits for the model to load.
      await translator.translate('Hello.', 'en', 'zh');
      _llmReady(key);
    } catch (e) {
      if (tasks == _tasksStarted) {
        _llmCheck = LlmCheck(
          LlmCheckState.failed,
          error: e is SocketException || e is TimeoutException
              ? 'llmUnavailable'
              : e.toString(),
        );
      } else if (_llmCheck?.state == LlmCheckState.checking) {
        // A task that started meanwhile closed the connection when it ended.
        _llmCheck = null;
      }
      AppLog.instance.warn('translation', 'LLM check failed: $e');
    }
    _notify();
  }

  void _llmReady(String key) {
    _llmCheckKey = key;
    _llmCheck = const LlmCheck(LlmCheckState.ready);
    _llmUsedAt = DateTime.now();
  }

  /// Prepares the translator for a task, joining a check of the same model
  /// that is still loading instead of cutting its connection.
  Future<void> _prepareTranslator() {
    final step = _llmPrepareStep;
    if (step != null && _llmChecking != null && _llmCheckKey == _llmKey) {
      return step;
    }
    return translator.prepare(_llmAddress, _llmModel, provider: llmProvider);
  }

  static String _textFailure(Object error) =>
      error is SocketException ||
          error is TimeoutException ||
          (error is HttpException && error is! LlmHttpException)
      ? 'llmUnavailable'
      : error.toString();

  // A prepare checks credentials/models only. Share one retry between
  // new lines, never call prepare over a client translating other rows.
  final _sincePrepareFailure = Stopwatch();
  Future<void>? _retryingText;
  bool _temporaryTextIssue = false;
  bool _stoppingOffline = false;
  final _unsent = <TranscriptLine>{};

  Future<void> _retryText() {
    if (_retryingText != null) return _retryingText!;
    if (!_temporaryTextIssue ||
        _cancelled ||
        _sincePrepareFailure.elapsed < const Duration(seconds: 2)) {
      return Future.value();
    }
    return _retryingText = _prepareText().whenComplete(
      () => _retryingText = null,
    );
  }

  /// Optional text work never owns the speech session. In particular a
  /// failed prepare must not leave a previous client available for this job.
  Future<void> _prepareText() async {
    _textReady = false;
    _temporaryTextIssue = false;
    try {
      await _prepareTranslator();
      _textReady = true;
      if (warning == _textIssue) warning = null;
      _textIssue = null;
    } catch (e) {
      _textIssue = _textFailure(e);
      final issue = switch (e) {
        StateError(:final message) => message,
        FormatException(:final message) => message,
        _ => _textIssue,
      };
      _temporaryTextIssue =
          issue == 'llmUnavailable' ||
          issue == 'remoteUnavailable' ||
          issue == 'cloudConnectionFailed' ||
          (issue?.startsWith('cloudHttp5') ?? false) ||
          (e is LlmHttpException && e.statusCode >= 500);
      if (_temporaryTextIssue) {
        _sincePrepareFailure
          ..reset()
          ..start();
      }
      if (!_stoppingOffline) warning ??= _textIssue;
      translator.stop();
    }
  }

  /// Unloads the user's local text model before Transcribe starts, so the
  /// speech model gets the GPU memory a prepared or earlier model holds.
  Future<void> _releaseLocalLlm() async {
    if (!llmSharesGpu) return;
    await translator.release(
      translationAddress,
      translationModel,
      provider: llmProvider,
    );
    if (_llmCheckKey == _llmKey) _llmCheck = null;
  }

  final ModelCatalog catalog;
  final AudioFileDecoder fileDecoder;
  final CredentialStore credentials;
  final CloudSocketConnector? cloudSocketConnector;
  SpeechProvider speechProvider = SpeechProvider.whisper;
  bool cloudDirectTranslation = true;
  bool cloudAutoLanguage = true;
  bool get cloudSpeech => speechProvider.isCloud;

  /// The hosted models chosen in place of a default, by provider and task.
  /// Where nothing is noted the default applies, also once it changes.
  final _cloudModels = <String, String>{};
  static String _cloudTask(SpeechProvider provider, CloudTask task) =>
      '${provider.name}.${task.name}';

  /// The hosted model [provider] uses for [task].
  String cloudModel(CloudTask task, [SpeechProvider? provider]) {
    final service = provider ?? speechProvider;
    return service.modelFor(task, _cloudModels[_cloudTask(service, task)]).id;
  }

  void chooseCloudModel(SpeechProvider provider, CloudTask task, String id) {
    final key = _cloudTask(provider, task);
    if (provider.modelFor(task, id).id == provider.modelFor(task).id) {
      _cloudModels.remove(key);
    } else {
      _cloudModels[key] = id;
    }
  }

  String _liveCloudModel(bool direct) =>
      cloudModel(direct ? CloudTask.translate : CloudTask.live);
  String get speechBackend => cloudSpeech
      ? '${speechProvider.label} · ${record?.speechModel ?? (processingFiles ? cloudModel(CloudTask.file) : _liveCloudModel(cloudDirectTranslation))}'
      : engine.backend;

  /// The text model a session uses, as its engine chip names it: the chosen
  /// provider and model, and a note when a local service says the model
  /// runs on the CPU.
  String get llmBackend {
    if (remoteLlm) return remoteTranslator.backend;
    final model = translationModel.isEmpty ? '' : ' · $translationModel';
    final note = translator.backend.startsWith('CPU') ? ' · CPU' : '';
    return '${llmProvider.label}$model$note';
  }

  final _cloudLive = <String, CloudLiveSession>{};
  final _cloudLines = <String, TranscriptLine>{};
  final _cloudFinalized = <String>{};

  /// Sentence lines each finished streaming segment produced, by segment id.
  final _finalLines = <String, List<TranscriptLine>>{};
  Timer? _saveTimer;
  CloudFileEngine? _cloudFile;
  bool _directForSession = false;
  FileTranscriber? fileTask;
  FileBatchResult? fileResult;
  // The Windows wall clock can return the same instant repeatedly.
  // A queued record must have its own key before either pass writes it.
  int _lastRecordTime = 0;
  String _newRecordId(DateTime now) {
    _lastRecordTime = math.max(now.microsecondsSinceEpoch, _lastRecordTime + 1);
    return 'session-$_lastRecordTime';
  }

  // Transcribe does a speech pass over the batch before its text pass.
  // These transcripts still have a writer, even while a later file runs.
  final _awaitingText = <String, (FileTranscriber, TranscriptRecord)>{};
  Future<void>? _fileProcessing;
  int fileNumber = 0;
  int fileCount = 0;
  bool get processingFiles => fileTask != null;
  SessionPhase phase = SessionPhase.idle;
  String executable = '';
  String model = '';
  ComputeMode computeMode = ComputeMode.automatic;
  String translationAddress = 'http://127.0.0.1:11434';
  String translationModel = '';
  String translationRules = defaultTranslationRules;
  LlmProvider llmProvider = MobilePlatform.android
      ? LlmProvider.openAI
      : LlmProvider.ollama;
  bool generateSummary = true;
  bool get _autoSummary =>
      generateSummary &&
      (sessionLlmModel.trim().isNotEmpty ||
          (remoteLlm && remoteConnection.info == null));
  bool generatingSummary = false;
  final _editing = <String>{};
  final _pendingText = <String, TranscriptRecord>{};
  Future<void> _backgroundWork = Future.value();
  int _failedWrites = 0;
  String? get updatingRecordId =>
      _editing.firstOrNull ?? _pendingText.keys.firstOrNull;
  bool writingRecord(String id) =>
      _editing.contains(id) || _pendingText.containsKey(id);
  bool get summarizingInBackground => _pendingText.isNotEmpty;
  Future<void> _recordClientFree = Future.value();
  int _localRecordTasks = 0;
  bool get waitingForGpu => transcribeSpeech && _localRecordTasks > 0;
  bool get recordTextAvailable => !active || !llmSharesGpu;
  String? _textIssue;
  bool _textReady = false;
  int transcriptRevision = 0;
  int _recordEditRevision = 0;
  String microphoneDevice = '';
  String systemDevice = '';
  bool microphoneDenoise = true;
  bool microphoneAutoGain = true;
  bool systemDenoise = false;
  bool systemAutoGain = false;
  String? error;
  String? warning;
  bool initialized = false;
  bool recognizing = false;
  bool translating = false;
  double lastTranslationSeconds = 0;
  bool pausePending = false;
  bool discardConfirmationPending = false;
  bool captionsVisible = false;
  CaptionPreferences captionPreferences = const CaptionPreferences();
  TranslationContextPolicy translationContext =
      const TranslationContextPolicy();
  double lastInferenceSeconds = 0;
  final levels = <String, double>{};
  // Native meters report RMS every 200 ms: 76 points span about 15 seconds.
  static const levelHistorySamples = 76;
  final levelHistory = <String, List<double>>{};

  /// Counts level updates. Input levels arrive many times a second for as
  /// long as a session lasts; the meters listen here, so a new level never
  /// rebuilds the rest of the screen.
  final levelRevision = ValueNotifier<int>(0);
  final readySources = <String>{};
  final _recovering = <String>{};
  final _switching = <String>{};
  String? _lostSource;

  String? get sourceNotice {
    if (phase != SessionPhase.listening && phase != SessionPhase.paused) {
      return null;
    }
    if (reconnecting) return 'cloudRecovering';
    if (_switching.isNotEmpty) return 'audioSwitching';
    return error == null ? _lostSource : null;
  }

  final _ended = <String, Future<void>>{};
  bool get reconnecting => _recovering.isNotEmpty;
  bool sourceEnded(String source) => _ended.containsKey(source);
  List<TranscriptRecord> records = [];
  int unreadableRecords = 0;
  TranscriptRecord? record;
  final _queue = Queue<Map<String, Object?>>();
  TranscriptAssembler _sentences = TranscriptAssembler();
  Timer? _timer;
  Future<void>? _polling;
  Future<void>? _processing;
  final _translationQueue = Queue<(TranscriptRecord, List<TranscriptLine>)>();

  /// Lines taken from [_translationQueue] in order, waiting for a free slot.
  final _lineQueue = Queue<(TranscriptRecord, TranscriptLine)>();
  int _translationsRunning = 0;

  /// When each line was queued, for the session's timing summary.
  final _queuedAt = <TranscriptLine, DateTime>{};
  final _translationWaits = <double>[];
  final _translationTimes = <double>[];

  /// Lines translated at once. A burst of sentences then waits about one
  /// request rather than one per sentence; each line still starts in order.
  static const translationSlots = 3;

  /// An online service answers several requests as fast as one, within
  /// limits counted per minute that a session stays far below.
  static const cloudTranslationSlots = 6;

  /// A file's lines are all known in advance, so more go out together.
  static const cloudFileTranslationSlots = 8;
  int get liveTranslationSlots =>
      llmOnline ? cloudTranslationSlots : translationSlots;
  int get fileTranslationSlots =>
      llmOnline ? cloudFileTranslationSlots : translationSlots;

  /// Completes once no line is being translated or waiting to be.
  Completer<void>? _translationsDone;
  Future<void>? get _translations => _translationsDone?.future;
  Future<void>? _starting;
  Future<void>? _stopping;
  Completer<void>? _savedStop;
  bool backgroundFinishing = false;
  bool _cancelled = false;
  bool _receivedAudio = false;
  bool _discarding = false;
  bool _disposed = false;
  bool get active => phase != SessionPhase.idle;

  /// A speech model is being deleted; no session may start meanwhile.
  bool removingModel = false;
  int get pending => _queue.length + (recognizing ? 1 : 0);
  int get pendingTranslations =>
      _translationQueue.fold<int>(0, (count, item) => count + item.$2.length) +
      _lineQueue.length +
      _translationsRunning;

  /// Time this session has spent listening. It holds while the session is
  /// paused, as the transcript's own times do.
  Duration get listened => _listening.elapsed;
  final _listening = Stopwatch();

  void _notify() {
    if (phase == SessionPhase.listening) {
      _listening.start();
    } else {
      _listening.stop();
    }
    if (!active) captionsVisible = false;
    if (!_disposed) notifyListeners();
  }

  Future<void> initialize() async {
    try {
      await store.initialize();
      final settings = await store.loadSettings();
      speechProvider =
          SpeechProvider.values
              .where((value) => value.name == settings['speechProvider'])
              .firstOrNull ??
          SpeechProvider.whisper;
      cloudDirectTranslation =
          settings['cloudDirectTranslation'] as bool? ?? true;
      cloudAutoLanguage = settings['cloudAutoLanguage'] as bool? ?? true;
      // A choice that cannot be read leaves its task on the default.
      _cloudModels
        ..clear()
        ..addAll({
          for (final MapEntry(:key, :value)
              in (settings['cloudSpeechModels'] as Map? ?? const {}).entries)
            if (key is String && value is String) key: value,
        });
      useRemote = settings['useRemote'] == true;
      remoteLlmModel = settings['remoteLlmModel'] as String? ?? '';
      if (!localInferenceAllowed &&
          (speechProvider == SpeechProvider.whisper ||
              speechProvider == SpeechProvider.transcribe ||
              speechProvider == SpeechProvider.cohere)) {
        speechProvider = SpeechProvider.whisper;
        useRemote = true;
      }
      // A host used to lend its text model only while it recognized speech;
      // older settings keep their own service with any other engine.
      hostLlm =
          settings['hostLlm'] as bool? ??
          ((settings['remoteLlm'] as bool? ?? true) && remoteProcessing);
      remoteConnection.address = settings['remoteAddress'] as String? ?? '';
      remoteConnection.name = settings['remoteName'] as String? ?? '';
      remoteConnection.hostId = settings['remoteHostId'] as String? ?? '';
      if (remoteConnection.address.isNotEmpty) {
        remoteConnection.token = await credentials.readNamed('remote-host');
      }
      if (localInferenceAllowed) await sharedHost.devices.load();
      final root = environmentValue('ALTRANSCRIBE_WHISPER_DIR');
      executable =
          environmentValue('ALTRANSCRIBE_WHISPER_EXECUTABLE') ??
          settings['executable'] as String? ??
          (root == null ? '' : '$root/build/bin/whisper-server.exe');
      model =
          settings['model'] as String? ??
          (root == null ? '' : '$root/models/ggml-large-v3-turbo.bin');
      final available = await catalog.scan();
      final selectedName = model.split(RegExp(r'[/\\]')).last;
      final localModel = ModelCatalog.models
          .where(
            (item) =>
                item.filename == selectedName &&
                available[item.id] == ModelAvailability.available,
          )
          .firstOrNull;
      final defaultModel = ModelCatalog.models
          .where((item) => available[item.id] == ModelAvailability.available)
          .firstOrNull;
      if (localModel != null) {
        model = catalog.path(localModel);
      } else if (model.isEmpty && defaultModel != null) {
        model = catalog.path(defaultModel);
      }
      final compute =
          environmentValue('ALTRANSCRIBE_COMPUTE_MODE') ??
          settings['computeMode'];
      computeMode =
          ComputeMode.values
              .where((mode) => mode.name == compute)
              .firstOrNull ??
          ComputeMode.automatic;
      nemotronModel =
          ModelCatalog.nemotron(settings['nemotronModel'] as String? ?? '')
              ?.id ??
          nemotronModel;
      transcribeModel =
          ModelCatalog.transcribe(settings['transcribeModel'] as String? ?? '')
              ?.id ??
          transcribeModel;
      liveLocalLlm = settings['liveLocalLlm'] as bool? ?? false;
      final savedTranscribe = settings['transcribeExecutable'] as String? ?? '';
      transcribeExecutable =
          environmentValue('ALTRANSCRIBE_NEMO_SPEECH_EXECUTABLE') ??
          (savedTranscribe.isNotEmpty
              ? savedTranscribe
              : TranscribeService.installedProgram() ?? '');
      cohereModel =
          ModelCatalog.cohere(settings['cohereModel'] as String? ?? '')?.id ??
          cohereModel;
      cohereExecutable = settings['cohereExecutable'] as String? ?? '';
      _adoptPrograms();
      translationAddress =
          settings['translationAddress'] as String? ?? translationAddress;
      llmProvider =
          LlmProvider.values
              .where((item) => item.name == settings['llmProvider'])
              .firstOrNull ??
          LlmProvider.ollama;
      if (!localInferenceAllowed && llmProvider == LlmProvider.ollama) {
        llmProvider = LlmProvider.openAI;
      }
      if (settings['compatibleKeysScoped'] != true &&
          llmProvider == LlmProvider.openAICompatible &&
          settings['translationAddress'] is String) {
        // Bind the old key only to the address it was saved with.
        String? name;
        try {
          name = LocalLlmService.compatibleCredentialName(translationAddress);
        } on FormatException {
          // An invalid old address needs to be corrected before adding a key.
        }
        if (name != null) {
          final legacy = await credentials.readNamed(compatibleKeyName);
          if (legacy.isNotEmpty) {
            if ((await credentials.readNamed(name)).isEmpty) {
              await credentials.writeNamed(name, legacy);
            }
            await credentials.writeNamed(compatibleKeyName, '');
          }
        }
      }
      generateSummary = settings['generateSummary'] as bool? ?? true;
      captionPreferences = CaptionPreferences.fromJson(
        settings['captions'] as Map? ?? {},
      );
      translationContext = TranslationContextPolicy.fromJson(
        settings['translationContext'] as Map? ?? {},
      );
      translationRules = normalizeTranslationRules(
        settings['translationRules'] as String?,
      );
      translationModel =
          environmentValue('ALTRANSCRIBE_TRANSLATION_MODEL') ??
          settings['translationModel'] as String? ??
          '';
      microphoneDevice = settings['microphoneDevice'] as String? ?? '';
      systemDevice = settings['systemDevice'] as String? ?? '';
      microphoneDenoise = settings['microphoneDenoise'] as bool? ?? true;
      microphoneAutoGain = settings['microphoneAutoGain'] as bool? ?? true;
      systemDenoise = settings['systemDenoise'] as bool? ?? false;
      systemAutoGain = settings['systemAutoGain'] as bool? ?? false;
      await _reloadRecords();
      if ((settings.isEmpty && root != null) ||
          environmentValue('ALTRANSCRIBE_WHISPER_EXECUTABLE') != null ||
          environmentValue('ALTRANSCRIBE_TRANSLATION_MODEL') != null) {
        await saveSettings();
      }
      _checkProgram();
    } catch (e, s) {
      AppLog.instance.error('settings', e, s);
      error = e.toString();
    }
    initialized = true;
    _notify();
    // A saved host's model details are only known after one look at it.
    if (remoteConnection.address.isNotEmpty) unawaited(probeHost());
    unawaited(estimateSharedGpu());
  }

  /// What the interface remembers between runs: its language and look, and
  /// the languages, sources and options last chosen. Read before the first
  /// frame, so the app opens the way it was left.
  late final Map<String, Object?> interface = Map<String, Object?>.of(
    (store.loadSettingsSync()['interface'] as Map?)?.cast<String, Object?>() ??
        const {},
  );

  /// Keeps one of the interface's choices. It is written with the other
  /// settings once those have been loaded; earlier it would replace them
  /// with defaults, so it waits for the next save.
  void remember(String key, Object? value) {
    if (jsonEncode(interface[key]) == jsonEncode(value)) return;
    // The form mutates its list in place. Comparing against that same list
    // would lose every change after the first save.
    interface[key] = value is List ? List.unmodifiable(value) : value;
    if (!initialized || _disposed) return;
    unawaited(
      store.saveSettings(_settings()).catchError((Object e) {
        AppLog.instance.warn('settings', 'Interface choice not saved: $e');
      }),
    );
  }

  Future<void> saveSettings() async {
    await store.saveSettings(_settings());
    _checkProgram();
    _notify();
    unawaited(estimateSharedGpu());
  }

  Map<String, Object?> _settings() => {
    'interface': interface,
    'executable': executable,
    'model': model,
    'computeMode': computeMode.name,
    'nemotronModel': nemotronModel,
    'transcribeModel': transcribeModel,
    'transcribeExecutable': transcribeExecutable,
    'liveLocalLlm': liveLocalLlm,
    'cohereModel': cohereModel,
    'cohereExecutable': cohereExecutable,
    'translationAddress': translationAddress,
    'translationModel': translationModel,
    'llmProvider': llmProvider.name,
    'compatibleKeysScoped': true,
    'generateSummary': generateSummary,
    'captions': captionPreferences.toJson(),
    'translationContext': translationContext.toJson(),
    'translationRules': translationRules,
    'microphoneDevice': microphoneDevice,
    'systemDevice': systemDevice,
    'microphoneDenoise': microphoneDenoise,
    'microphoneAutoGain': microphoneAutoGain,
    'systemDenoise': systemDenoise,
    'systemAutoGain': systemAutoGain,
    'speechProvider': speechProvider.name,
    'cloudDirectTranslation': cloudDirectTranslation,
    'cloudAutoLanguage': cloudAutoLanguage,
    'cloudSpeechModels': Map.of(_cloudModels),
    'useRemote': useRemote,
    'hostLlm': hostLlm,
    'remoteLlmModel': remoteLlmModel,
    'remoteAddress': remoteConnection.address,
    'remoteName': remoteConnection.name,
    'remoteHostId': remoteConnection.hostId,
  };

  Future<void> setGenerateSummary(bool value) async {
    if (active) return;
    generateSummary = value;
    _notify();
    try {
      await saveSettings();
    } catch (e) {
      error = e.toString();
      _notify();
    }
  }

  /// Bumped when a host connection starts or is given up, so only the newest
  /// attempt takes effect.
  int _connectAttempt = 0;

  /// Gives up a host connection still in progress, as when its dialog closes.
  void cancelHostConnection() => _connectAttempt++;

  /// A connection that answers after it was given up, or after a session or
  /// file task started, must not switch the engine under that task.
  void _stillWanted(int attempt) {
    if (attempt != _connectAttempt) {
      throw const FormatException('remoteCancelled');
    }
    if (active || updatingRecordId != null) throw StateError('recordBusy');
  }

  Future<void> connectRemote(
    String address,
    String token,
    String name, {
    String hostId = '',
  }) async {
    if (active || updatingRecordId != null) throw StateError('recordBusy');
    await _connectRemote(address, token, name, hostId, ++_connectAttempt);
  }

  Future<void> _connectRemote(
    String address,
    String token,
    String name,
    String hostId,
    int attempt,
  ) async {
    final candidate = RemoteConnection(
      address: address,
      token: token,
      name: name,
      hostId: hostId,
    );
    final client = RemoteClient(candidate);
    try {
      final info = await client.connect();
      _stillWanted(attempt);
      await credentials.writeNamed('remote-host', token);
      try {
        _stillWanted(attempt);
      } catch (_) {
        // The saved credential stays with the host that stays saved.
        await credentials.writeNamed('remote-host', remoteConnection.token);
        rethrow;
      }
      _hostGeneration++;
      remoteConnection.address = remoteUri(address).toString();
      remoteConnection.token = token.trim();
      remoteConnection.name = name.trim().isEmpty
          ? candidate.info!['name'] as String
          : name.trim();
      remoteConnection.hostId = candidate.hostId;
      remoteConnection.info = candidate.info;
      hostStatus = info['busy'] == true ? HostStatus.busy : HostStatus.online;
      hostSeen = DateTime.now();
      useRemote = true;
      speechProvider = SpeechProvider.whisper;
      // A model chosen on another host may not be offered here.
      if (!hostLlmModels.contains(remoteLlmModel)) remoteLlmModel = '';
      // Connecting means using the host, for text too when it shares a model.
      if (info['llmModel'] is String) hostLlm = true;
      await saveSettings();
      _scheduleHostProbes();
    } finally {
      client.close();
    }
  }

  String get deviceName => MobilePlatform.android
      ? MobilePlatform.deviceName
      : Platform.localHostname;

  /// Trades a pairing code shown on the host for this device's own token,
  /// then connects. [name] is what this device calls the host.
  Future<void> pairWithHost(
    String address,
    String code, {
    String name = '',
  }) async {
    if (active || updatingRecordId != null) throw StateError('recordBusy');
    final attempt = ++_connectAttempt;
    final client = RemoteClient(RemoteConnection(address: address));
    final grant = await client.pair(
      code,
      deviceName,
      MobilePlatform.android ? 'android' : 'windows',
    );
    AppLog.instance.info('remote', 'Paired with host ${grant['hostId']}');
    _stillWanted(attempt);
    await _connectRemote(
      address,
      grant['token'] as String,
      name.trim().isEmpty ? grant['name'] as String? ?? '' : name,
      grant['hostId'] as String,
      attempt,
    );
  }

  /// Pairs from a scanned or pasted invite.
  Future<void> pairWithInvite(String text) async {
    final invite = PairingInvite.parse(text);
    await pairWithHost(invite.address, invite.code, name: invite.name);
  }

  Future<void> forgetHost() async {
    if (active || updatingRecordId != null) throw StateError('recordBusy');
    _hostGeneration++;
    remoteConnection
      ..address = ''
      ..token = ''
      ..name = ''
      ..hostId = ''
      ..info = null;
    remoteLlmModel = '';
    hostStatus = HostStatus.unknown;
    hostSeen = null;
    _scheduleHostProbes();
    await credentials.writeNamed('remote-host', '');
    await saveSettings();
  }

  /// Hosts answering on the local network right now.
  Future<List<DiscoveredHost>> findHosts() => discoverHosts();

  /// Keeps the saved host's status fresh while a page shows it.
  void watchHost(bool watching) {
    _hostWatchers = math.max(0, _hostWatchers + (watching ? 1 : -1));
    _scheduleHostProbes();
  }

  void _scheduleHostProbes() {
    final wanted = _hostWatchers > 0 && remoteConnection.address.isNotEmpty;
    if (wanted && _hostTimer == null) {
      _hostTimer = Timer.periodic(
        const Duration(seconds: 20),
        (_) => probeHost(),
      );
      unawaited(probeHost());
    } else if (!wanted) {
      _hostTimer?.cancel();
      _hostTimer = null;
    }
  }

  /// One health check of the saved host. When it is silent, discovery may
  /// offer a new address for the same identity; that address is adopted only
  /// after the host there proves it holds this device's credential. Answers
  /// are kept only while the saved host is still the one that was probed.
  Future<void> probeHost({bool discover = true}) async {
    final generation = _hostGeneration;
    if (_probingGeneration == generation ||
        _disposed ||
        remoteConnection.address.isEmpty ||
        remoteConnection.token.isEmpty) {
      return;
    }
    _probingGeneration = generation;
    final saved = RemoteConnection(
      address: remoteConnection.address,
      token: remoteConnection.token,
      name: remoteConnection.name,
      hostId: remoteConnection.hostId,
    );
    bool current() => !_disposed && generation == _hostGeneration;
    var changed = false;
    try {
      final info = await _probeAddress(saved.address, saved);
      if (!current()) return;
      changed = _adoptHostInfo(info);
    } catch (_) {
      if (!current()) return;
      hostStatus = HostStatus.offline;
      if (discover && saved.hostId.isNotEmpty) {
        final found = await _findHost(saved.hostId);
        if (found != null && found.address != saved.address && current()) {
          try {
            final info = await _probeAddress(found.address, saved);
            if (!current()) return;
            remoteConnection.address = found.address;
            _adoptHostInfo(info);
            changed = true;
            AppLog.instance.info(
              'remote',
              'Host ${remoteConnection.name} answered from ${found.address}',
            );
          } catch (e) {
            AppLog.instance.warn(
              'remote',
              'Ignored ${found.address}, which claims to be the saved host: $e',
            );
          }
        }
      }
    } finally {
      if (_probingGeneration == generation) _probingGeneration = null;
    }
    if (changed) await saveSettings();
    _notify();
  }

  /// Connects to [address] with the saved host's credential and identity.
  Future<Map<String, dynamic>> _probeAddress(
    String address,
    RemoteConnection saved,
  ) async {
    final client = RemoteClient(
      RemoteConnection(
        address: address,
        token: saved.token,
        name: saved.name,
        hostId: saved.hostId,
      ),
    );
    try {
      return await client.connect();
    } finally {
      client.close();
    }
  }

  /// Records what the saved host reported; true when its name changed.
  bool _adoptHostInfo(Map<String, dynamic> info) {
    remoteConnection.info = info;
    if (info['hostId'] is String) {
      remoteConnection.hostId = info['hostId'] as String;
    }
    hostStatus = info['busy'] == true ? HostStatus.busy : HostStatus.online;
    hostSeen = DateTime.now();
    // The host owns its name; a rename on its sharing panel shows up here.
    final reported = (info['name'] as String? ?? '').trim();
    if (reported.isEmpty || reported == remoteConnection.name) return false;
    remoteConnection.name = reported;
    return true;
  }

  Future<DiscoveredHost?> _findHost(String hostId) async {
    try {
      return (await discoverHosts())
          .where((host) => host.id == hostId)
          .firstOrNull;
    } catch (_) {
      return null;
    }
  }

  void setCaptionsVisible(bool value) {
    captionsVisible =
        value && active && !processingFiles && !backgroundFinishing;
    _notify();
  }

  /// Downloads a speech model or an engine's program. On Android a
  /// foreground service keeps it going with the screen off or the app in the
  /// background, and shows progress. A program is put to use at once where
  /// its engine has none.
  Future<bool> downloadModel(SpeechModel model, {required bool english}) async {
    // The catalog takes the download before anything is awaited, so a second
    // request is refused here and never touches this one's service.
    if (catalog.downloadingModel != null) throw StateError('modelDownloadBusy');
    final download = catalog.download(model);
    var shown = '';
    void mirror() {
      if (catalog.downloadingModel != model) return;
      final stage = catalog.downloadStage.name;
      final key = '$stage ${catalog.receivedBytes * 100 ~/ model.bytes}';
      if (key == shown) return;
      shown = key;
      unawaited(
        MobilePlatform.modelDownload(
          'progress',
          stage: stage,
          received: catalog.receivedBytes,
          total: model.bytes,
        ),
      );
    }

    MobilePlatform.onDownloadCancel = catalog.cancelDownload;
    catalog.addListener(mirror);
    try {
      await MobilePlatform.modelDownload(
        'start',
        title: model.label,
        total: model.bytes,
        english: english,
      );
      final done = await download;
      if (done && model is ProgramPackage && _adoptPrograms()) {
        // Should the settings not be written, the program still serves
        // this run, and is found again the next time the app starts.
        try {
          await saveSettings();
        } catch (e) {
          AppLog.instance.warn('settings', 'Program choice not saved: $e');
        }
      }
      _checkProgram();
      _notify();
      return done;
    } finally {
      catalog.removeListener(mirror);
      MobilePlatform.onDownloadCancel = null;
      await MobilePlatform.modelDownload('stop');
    }
  }

  /// Deletes a downloaded speech model or program. When it was the chosen
  /// one, another downloaded one of the same kind takes its place.
  Future<void> removeModel(SpeechModel model) async {
    if (active || removingModel) throw StateError('settingsLocked');
    removingModel = true;
    _notify();
    try {
      final ranWhisper = catalog.programAt(executable) == model;
      final ranTranscribe = catalog.programAt(transcribeExecutable) == model;
      final ranCohere = catalog.programAt(cohereExecutable) == model;
      await catalog.remove(model);
      final available = catalog.availability;
      bool ready(SpeechModel item) =>
          available[item.id] == ModelAvailability.available;
      if (model is ProgramPackage) {
        // The engine that ran it runs another downloaded build, or none.
        final other = catalog.installedProgram(model.engine) ?? '';
        if (ranWhisper || ranTranscribe || ranCohere) {
          if (ranWhisper) executable = other;
          if (ranTranscribe) transcribeExecutable = other;
          if (ranCohere) cohereExecutable = other;
          await saveSettings();
        } else {
          _checkProgram();
        }
      } else if (model is NemotronModel && nemotronModel == model.id) {
        final other = ModelCatalog.nemotronModels.where(ready).firstOrNull;
        if (other != null) {
          nemotronModel = other.id;
          await saveSettings();
        }
      } else if (model is CohereModel && cohereModel == model.id) {
        final other = ModelCatalog.cohereModels.where(ready).firstOrNull;
        if (other != null) {
          cohereModel = other.id;
          await saveSettings();
        }
      } else if (model is WhisperModel && this.model == catalog.path(model)) {
        final other = ModelCatalog.models.where(ready).firstOrNull;
        if (other != null) {
          this.model = catalog.path(other);
          await saveSettings();
        }
      }
    } finally {
      removingModel = false;
      _notify();
    }
  }

  Future<void> setCaptionPreferences(CaptionPreferences value) async {
    captionPreferences = value;
    await saveSettings();
  }

  Future<bool> beginDiscardConfirmation() async {
    if (discardConfirmationPending ||
        pausePending ||
        (phase != SessionPhase.listening && phase != SessionPhase.paused)) {
      return false;
    }
    discardConfirmationPending = true;
    _notify();
    try {
      if (phase == SessionPhase.listening) await togglePause();
      if (phase == SessionPhase.paused) return true;
    } catch (_) {
      endDiscardConfirmation();
      rethrow;
    }
    endDiscardConfirmation();
    return false;
  }

  void endDiscardConfirmation() {
    discardConfirmationPending = false;
    _notify();
  }

  bool _hasWriter(TranscriptRecord item) =>
      (active && record?.id == item.id) ||
      _awaitingText.containsKey(item.id) ||
      writingRecord(item.id);

  bool canEditRecord(TranscriptRecord item) => !_hasWriter(item);

  bool canExportRecord(TranscriptRecord item) =>
      item.canExport && !_hasWriter(item);

  TranscriptRecord _editableRecord(String id) {
    final item = records.where((item) => item.id == id).firstOrNull;
    if (item == null) throw StateError('recordNotFound');
    if (!canEditRecord(item)) throw StateError('recordBusy');
    return item.copy();
  }

  Future<void> _saveRecordEdit(TranscriptRecord updated) async {
    try {
      await store.save(updated);
    } catch (_) {
      _failedWrites++;
      rethrow;
    }
    _publishRecordEdit(updated);
  }

  void _publishRecordEdit(TranscriptRecord updated) {
    _recordEditRevision++;
    if (_pendingText.containsKey(updated.id)) {
      _pendingText[updated.id] = updated;
    }
    records = records
        .map((item) => item.id == updated.id ? updated : item)
        .toList();
    if (record?.id == updated.id &&
        (!active || _pendingText.containsKey(updated.id))) {
      record = updated;
    }
    _notify();
  }

  Future<void> _reloadRecords() async {
    // A record edit may finish while stopping a session reads the library.
    // Do not replace its new title with an older disk snapshot.
    while (true) {
      final revision = _recordEditRevision;
      final loaded = await store.loadLibrary();
      if (revision == _recordEditRevision) {
        unreadableRecords = loaded.unreadable;
        records = [
          for (final item in loaded.records)
            if (backgroundFinishing && item.id == record?.id)
              record!
            else
              _pendingText[item.id] ?? _awaitingText[item.id]?.$2 ?? item,
        ];
        return;
      }
    }
  }

  Future<void> renameRecord(String id, String title) async {
    final name = title.trim();
    if (name.isEmpty) throw const FormatException('titleRequired');
    if (name.runes.length > 120) throw const FormatException('titleTooLong');
    final updated = _editableRecord(id)..title = name;
    _editing.add(id);
    _notify();
    try {
      await _saveRecordEdit(updated);
    } finally {
      _editing.remove(id);
      _notify();
    }
  }

  Future<void> _deleteStoredRecord(String id) async {
    await store.delete(id);
    _recordEditRevision++;
    records = records.where((item) => item.id != id).toList();
    if (record?.id == id) record = null;
  }

  Future<void> deleteRecord(String id) async {
    _editableRecord(id);
    _editing.add(id);
    _notify();
    try {
      await _deleteStoredRecord(id);
    } finally {
      _editing.remove(id);
      _notify();
    }
  }

  // A second prepare() stops the previous connection. Reserve this client
  // synchronously across both automatic summaries and manual text work,
  // including when an edit starts during the final speech snapshot.
  Future<void> _withRecordClient(
    Future<void> Function(
      TranslationService client,
      Future<void> Function() prepare,
    )
    run,
  ) async {
    final client = recordSummarizer;
    final address = _llmAddress;
    final modelName = _llmModel;
    final provider = llmProvider;
    final local = llmLocal;
    final before = _recordClientFree;
    final done = Completer<void>();
    _recordClientFree = done.future;
    if (local) _localRecordTasks++;
    _notify();
    try {
      await before;
      if (_disposed) return;
      await run(
        client,
        () => client.prepare(address, modelName, provider: provider),
      );
    } finally {
      if (local) _localRecordTasks--;
      done.complete();
      client.stop();
    }
  }

  final _filling = <String>{};
  bool fillingTranslations(String id) => _filling.contains(id);

  /// Manual repair can use a different service, but never overwrites
  /// existing text or a provisional pairing under review.
  Future<void> fillTranslations(String id) async {
    final saved = _editableRecord(id);
    if (!saved.canFillTranslations) return;
    if (!recordTextAvailable) throw StateError('recordBusy');
    _editing.add(id);
    try {
      await _writeRecordText(
        saved,
        missing: saved.lines.where((line) => line.needsTranslation).toSet(),
      );
    } finally {
      _editing.remove(id);
      _notify();
    }
  }

  Future<void> generateRecordSummary(String id, String language) async {
    final updated = _editableRecord(id);
    if (!updated.needsSummary) return;
    if (updated.lines.every((line) => line.text.trim().isEmpty)) {
      throw const FormatException('noSpeechRecorded');
    }
    if (!recordTextAvailable) throw StateError('recordBusy');
    _editing.add(id);
    try {
      await _writeRecordText(updated, language: language);
    } finally {
      _editing.remove(id);
      _notify();
    }
  }

  // One writer owns this record through both stages. Capture its model,
  // policy and selected rows before waiting for any previous text work.
  // A new recording can then use its own client without losing this one.
  Future<void> _writeRecordText(
    TranscriptRecord saved, {
    String? language,
    Set<TranscriptLine> missing = const {},
    bool background = false,
  }) async {
    final context = translationContext;
    final parallel = background ? 1 : fileTranslationSlots;
    final selected = <TranscriptLine>{};
    TranscriptLine copy(TranscriptLine line) {
      if (!missing.contains(line) || !line.needsTranslation) return line;
      final clone = TranscriptLine.fromJson(line.toJson());
      selected.add(clone);
      return clone;
    }

    final updated = saved.copy(
      editedLines: missing.isEmpty ? null : saved.lines.map(copy).toList(),
    );
    if (language != null) {
      updated.summaryStatus = 'pending';
      updated.summaryError = null;
      updated.summaryLanguage = language;
      updated.summaryProvider = sessionLlmProvider;
      updated.summaryModel = sessionLlmModel;
    }
    final id = saved.id;
    if (selected.isNotEmpty) _filling.add(id);
    try {
      await _withRecordClient((client, prepare) async {
        if (!background && language != null) {
          await _saveRecordEdit(updated.copy());
        }
        var writingLines = false;
        try {
          if (language != null || updated.targetLanguage != updated.language) {
            await prepare();
          }
          if (selected.isNotEmpty) {
            writingLines = true;
            await FileTranscriber(fileDecoder).fillMissing(
              record: updated,
              translator: client,
              store: store,
              context: context,
              parallel: parallel,
              include: selected.contains,
              stopOnFailure: background,
              onChanged: () {},
            );
            writingLines = false;
            _filling.remove(id);
            _clearTextWarning(updated);
            _publishRecordEdit(updated.copy());
            if (!background && updated.canFillTranslations) {
              throw StateError('translationFailed');
            }
          }
          if (language == null) return;
          final result = await client.summarize(
            updated.lines.map((line) => line.displayText).toList(),
            language,
          );
          if (updated.title?.trim().isNotEmpty != true) {
            updated.title = result.title;
          }
          updated.summary = result.summary;
          updated.summaryStatus = 'done';
        } catch (e) {
          if (writingLines) {
            // Earlier checkpoints may contain paid translations. Do not
            // unlock a stale snapshot for a retry, rename or summary.
            _failedWrites++;
            final checkpoint = (await store.loadRecords())
                .where((item) => item.id == id)
                .firstOrNull;
            if (checkpoint != null) _publishRecordEdit(checkpoint);
          } else if (language != null) {
            updated.summaryStatus = 'failed';
            updated.summaryError = _textFailure(e);
            await _saveRecordEdit(updated);
          }
          rethrow;
        }
        await _saveRecordEdit(updated);
      });
    } on SocketException {
      throw const FormatException('llmUnavailable');
    } on TimeoutException {
      throw const FormatException('llmUnavailable');
    } finally {
      _filling.remove(id);
    }
  }

  void _queueRecordText(TranscriptRecord current, Set<TranscriptLine> missing) {
    final id = current.id;
    final summary = current.summaryStatus == 'pending';
    _pendingText[id] = current;
    _backgroundWork =
        _writeRecordText(
              current,
              language: summary ? current.summaryLanguage : null,
              missing: missing,
              background: true,
            )
            .catchError((Object e) {
              if (record?.id == id) {
                warning = summary ? 'summaryFailed' : 'translationFailed';
              }
            })
            .whenComplete(() {
              _pendingText.remove(id);
              _notify();
            });
  }

  Future<void> startFiles({
    required List<String> paths,
    required String language,
    String? targetLanguage,
    required String summaryLanguage,
    required CleanupOptions options,
  }) {
    if (active ||
        waitingForGpu ||
        removingModel ||
        !initialized ||
        remoteHostMissing ||
        paths.isEmpty) {
      return Future.value();
    }
    _tasksStarted++;
    _textReady = false;
    _textIssue = null;
    _cancelled = false;
    _stoppingOffline = false;
    error = warning = null;
    record = null;
    fileResult = FileBatchResult(paths.length);
    fileTask = FileTranscriber(fileDecoder, batch: fileResult);
    fileNumber = 0;
    fileCount = paths.length;
    phase = SessionPhase.loading;
    transcriptRevision++;
    _notify();
    final future = _runFiles(
      List.of(paths),
      cloudSpeech && cloudAutoLanguage ? 'auto' : language,
      targetLanguage,
      summaryLanguage,
      options,
    ).whenComplete(() => _fileProcessing = null);
    _fileProcessing = future;
    return future;
  }

  Future<void> _runFiles(
    List<String> paths,
    String language,
    String? targetLanguage,
    String summaryLanguage,
    CleanupOptions options,
  ) async {
    final fileEngine = cloudSpeech
        ? (_cloudFile = CloudFileEngine(
            CloudApi(credentials),
            speechProvider.cloud,
            model: cloudModel(CloudTask.file),
          ))
        : engine;
    final needsLlm =
        options.enabled ||
        _autoSummary ||
        (targetLanguage != null && targetLanguage != language);
    // Transcribe needs most of the GPU, so every file is transcribed first
    // and the text model only loads once the speech model has left it.
    final speechFirst = transcribeSpeech;
    void changed() {
      transcriptRevision++;
      _notify();
    }

    try {
      _checkMobileProviders();
      await MobilePlatform.backgroundWork(true, language: summaryLanguage);
      await saveSettings();
      if (_cancelled) return;
      Future<void> startEngine() => fileEngine.start(
        engineExecutable,
        engineModel,
        store.directory,
        compute: computeMode,
      );
      // Cloud start only checks credentials; it does not send audio.
      if (cloudSpeech) await startEngine();
      if (_cancelled) return;
      if (fileDecoder case FfmpegAudioDecoder decoder) {
        await decoder.checkAvailable();
      }
      if (_cancelled) return;
      if (needsLlm && !speechFirst) await _prepareText();
      if (nemotronSpeech) _warnNemotronLanguage(language);
      await _releaseLocalLlm();
      if (_cancelled) return;
      if (!cloudSpeech) await startEngine();
      final cutter = _fileCutter;
      if (_cancelled) return;
      for (final path in paths) {
        if (_cancelled) break;
        fileNumber++;
        fileTask = FileTranscriber(fileDecoder, batch: fileResult);
        final now = DateTime.now();
        final current = TranscriptRecord(
          id: _newRecordId(now),
          createdAt: now,
          language: language,
          speechProvider: remoteProcessing
              ? 'whisperRemote'
              : speechProvider.name,
          speechModel: cloudSpeech ? cloudModel(CloudTask.file) : sessionModel,
          targetLanguage: targetLanguage,
          translationModel: targetLanguage == null ? null : sessionLlmModel,
          translationRules: translationRules,
          llmProvider: needsLlm ? sessionLlmProvider : null,
          llmModel: needsLlm ? sessionLlmModel : null,
          summaryStatus: _autoSummary ? 'pending' : 'none',
          summaryLanguage: _autoSummary ? summaryLanguage : null,
          summaryProvider: _autoSummary ? sessionLlmProvider : null,
          summaryModel: _autoSummary ? sessionLlmModel : null,
          inputFile: path,
          sources: ['file'],
          lines: [],
          cleanupOptions: options.toJson(),
          cleanupStatus: options.enabled ? 'pending' : 'none',
        );
        record = current;
        phase = SessionPhase.fileProcessing;
        _notify();
        final task = fileTask!;
        if (speechFirst) {
          if (await task.transcribe(
            record: current,
            engine: fileEngine,
            store: store,
            onChanged: changed,
            cutter: cutter,
          )) {
            current.status = 'finishing';
            _awaitingText[current.id] = (task, current);
          }
        } else {
          await task.run(
            record: current,
            engine: fileEngine,
            textIssue: _textIssue,
            chunkSeconds: cloudSpeech ? 600 : 20,
            cutter: cutter,
            parallel: fileTranslationSlots,
            translator: translator,
            translationContext: translationContext,
            store: store,
            options: options,
            onChanged: changed,
          );
        }
        fileResult!.cloudCleanupWarning = _cloudFile?.cleanupWarning;
        await _reloadRecords();
      }
      if (_awaitingText.isNotEmpty) {
        await fileEngine.stop();
        if (needsLlm && !_cancelled) await _prepareText();
        fileNumber = 0;
        while (_awaitingText.isNotEmpty) {
          final (task, current) = _awaitingText.remove(
            _awaitingText.keys.first,
          )!;
          fileNumber++;
          fileTask = task;
          record = current;
          if (_cancelled) task.cancelled = true;
          _notify();
          await task.process(
            record: current,
            translator: translator,
            textIssue: _textIssue,
            parallel: fileTranslationSlots,
            translationContext: translationContext,
            store: store,
            options: options,
            onChanged: changed,
          );
          await _reloadRecords();
        }
      }
    } catch (e, s) {
      AppLog.instance.error('files', e, s);
      if (!_cancelled) {
        error = e is SocketException || e is TimeoutException
            ? 'llmUnavailable'
            : e.toString();
      }
    } finally {
      // A cancelled or failed inference can also fail to delete its upload.
      // Keep that information even when processing or saving threw.
      fileResult!
        ..cloudCleanupWarning = _cloudFile?.cleanupWarning
        ..cancelled = _cancelled;
      // Transcripts that a failure kept from their text steps still end.
      for (final (task, current) in _awaitingText.values) {
        task.cancelled = true;
        try {
          await task.process(
            record: current,
            translator: translator,
            store: store,
            options: options,
            onChanged: changed,
          );
        } catch (e) {
          error ??= e.toString();
        }
      }
      _awaitingText.clear();
      await fileDecoder.cancel();
      await MobilePlatform.backgroundWork(false);
      await fileEngine.stop();
      _cloudFile = null;
      translator.stop();
      try {
        await _reloadRecords();
      } catch (e) {
        error ??= e.toString();
      }
      fileTask = null;
      phase = SessionPhase.idle;
      _notify();
    }
  }

  Future<void> _cancelFiles() async {
    _cancelled = true;
    phase = SessionPhase.stopping;
    _notify();
    translator.stop();
    await fileTask?.cancel();
    await _cloudFile?.stop();
    await engine.stop();
    await _fileProcessing;
  }

  Future<void> start({
    required bool microphone,
    required bool system,
    required String language,
    String? targetLanguage,
    String? summaryLanguage,
  }) {
    if (active ||
        waitingForGpu ||
        removingModel ||
        !initialized ||
        remoteHostMissing ||
        (!microphone && !system)) {
      return Future.value();
    }
    _tasksStarted++;
    _textReady = false;
    _textIssue = null;
    _cancelled = false;
    _receivedAudio = false;
    _stoppingOffline = false;
    _temporaryTextIssue = false;
    _unsent.clear();
    fileResult = null;
    _directForSession =
        cloudSpeech && cloudDirectTranslation && targetLanguage != null;
    final plan =
        _autoSummary ||
            (!_directForSession &&
                targetLanguage != null &&
                targetLanguage != language)
        ? liveLlm
        : LiveLlm.own;
    _deferForSession = plan == LiveLlm.afterStop;
    _cloudLines.clear();
    _cloudFinalized.clear();
    _finalLines.clear();
    _sentences = TranscriptAssembler();
    error = warning = null;
    record = null;
    _listening.reset();
    readySources.clear();
    _ended.clear();
    _recovering.clear();
    _switching.clear();
    _lostSource = null;
    levels.clear();
    levelHistory.clear();
    lastInferenceSeconds = 0;
    lastTranslationSeconds = 0;
    _translationWaits.clear();
    _translationTimes.clear();
    transcriptRevision++;
    phase = SessionPhase.loading;
    AppLog.instance.info(
      'session',
      'Start: microphone=$microphone system=$system $language→${targetLanguage ?? '-'} '
          'engine=${cloudSpeech || transcribeSpeech || cohereSpeech
              ? speechProvider.name
              : remoteProcessing
              ? 'remote'
              : nemotronSpeech
              ? 'nemotron'
              : 'whisper'} '
          'llm=${remoteLlm ? 'remote' : llmProvider.name}'
          '${_deferForSession ? ' after stop' : ''}',
    );
    _notify();
    final future = _start(
      microphone,
      system,
      cloudSpeech && (cloudAutoLanguage || _directForSession)
          ? 'auto'
          : language,
      targetLanguage,
      summaryLanguage ?? language,
    );
    _starting = future;
    return future;
  }

  Future<void> _start(
    bool microphone,
    bool system,
    String language,
    String? targetLanguage,
    String summaryLanguage,
  ) async {
    try {
      _checkMobileProviders();
      await saveSettings();
      if (_cancelled) return;
      // Summaries can prepare their own model after the transcript is safe.
      final needsLlm =
          !_directForSession &&
          targetLanguage != null &&
          targetLanguage != language;
      // A local text model and Transcribe do not fit in the GPU together:
      // Transcribe loads first, and the text model only beside it when the
      // user chose that.
      final besideSpeech = needsLlm && liveLlm == LiveLlm.shared;
      await _releaseLocalLlm();
      if (needsLlm && !_deferForSession && !besideSpeech) {
        await _prepareText();
        if (_cancelled) return;
      }
      if (!cloudSpeech) {
        await engine.start(
          engineExecutable,
          engineModel,
          store.directory,
          compute: computeMode,
        );
      }
      if (besideSpeech) {
        if (!sharedGpuFits) warning ??= sharedGpuWarning;
        await _prepareText();
      }
      if (_deferForSession) warning ??= 'llmTranslateAfterStop';
      if (_cancelled) return;
      final now = DateTime.now();
      record = TranscriptRecord(
        id: _newRecordId(now),
        createdAt: now,
        language: language,
        speechProvider: remoteProcessing
            ? 'whisperRemote'
            : speechProvider.name,
        speechModel: cloudSpeech
            ? _liveCloudModel(_directForSession)
            : sessionModel,
        directTranslation: _directForSession,
        translationRules: translationRules,
        targetLanguage: targetLanguage,
        translationModel: targetLanguage == null
            ? null
            : _directForSession
            ? _liveCloudModel(true)
            : sessionLlmModel,
        summaryStatus: _autoSummary ? 'pending' : 'none',
        summaryLanguage: _autoSummary ? summaryLanguage : null,
        summaryProvider: _autoSummary ? sessionLlmProvider : null,
        summaryModel: _autoSummary ? sessionLlmModel : null,
        llmProvider:
            _autoSummary || (!_directForSession && targetLanguage != null)
            ? sessionLlmProvider
            : null,
        llmModel: _autoSummary || (!_directForSession && targetLanguage != null)
            ? sessionLlmModel
            : null,
        sources: [if (microphone) 'microphone', if (system) 'system'],
        lines: [],
      );
      await store.save(record!);
      if (_cancelled) return;
      if (nemotronSpeech) {
        _warnNemotronLanguage(language);
        for (final source in record!.sources) {
          if (_cancelled) return;
          _nemotronLive[source] = await nemotronEngine.openLive(
            source: source,
            language: language,
            onText: _cloudText,
            onAmend: _amendLine,
          );
        }
      }
      if (cloudSpeech) {
        for (final source in record!.sources) {
          if (_cancelled) return;
          final connection = CloudLiveSession(
            credentials: credentials,
            provider: speechProvider,
            model: _liveCloudModel(_directForSession),
            directTranslation: _directForSession,
            source: source,
            language: language,
            targetLanguage: targetLanguage,
            onText: _cloudText,
            connect: cloudSocketConnector,
            speechDetector: _detectSpeech,
            onGap: (atMs, endMs, {required unsent}) {
              if (endMs > atMs) {
                _captureIssue(
                  source,
                  unsent ? 'cloudDropped' : 'cloudGap',
                  atMs,
                  endMs: endMs,
                );
              }
            },
            onRecovering: (waiting) {
              if (waiting) {
                _recovering.add(source);
              } else {
                _recovering.remove(source);
              }
              _notify();
            },
            onError: (message) {
              if (sourceEnded(source)) return;
              error ??= message;
              if (phase != SessionPhase.loading) unawaited(stop());
            },
          );
          _cloudLive[source] = connection;
          await connection.start();
        }
        if (_cancelled) return;
      }
      await audio.start({
        'interfaceLanguage': summaryLanguage,
        'microphone': microphone,
        'system': system,
        'microphoneDevice': microphoneDevice,
        'systemDevice': systemDevice,
        'microphoneDenoise': microphoneDenoise,
        'microphoneAutoGain': microphoneAutoGain,
        'systemDenoise': systemDenoise,
        'systemAutoGain': systemAutoGain,
        // Frames instead of windows: the cloud and Nemotron decode as audio arrives.
        if (cloudSpeech || nemotronSpeech) 'streaming': true,
        if (cloudSpeech || nemotronSpeech)
          'sampleRate': speechProvider == SpeechProvider.openAI ? 24000 : 16000,
      });
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!_cancelled &&
          readySources.length + _ended.length < record!.sources.length) {
        _events(await audio.poll());
        if (error != null) throw StateError(error!);
        if (DateTime.now().isAfter(deadline)) {
          throw StateError('audioDeviceUnavailable');
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (_cancelled) return;
      phase = SessionPhase.listening;
      _timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        _polling ??= _poll().whenComplete(() => _polling = null);
      });
      _notify();
    } catch (e, s) {
      AppLog.instance.error('session', e, s);
      if (!_cancelled) error = e.toString();
      // Let start settle before stop waits for it, avoiding a lifecycle deadlock.
      scheduleMicrotask(() => unawaited(stop()));
    }
  }

  /// The English model transcribes whatever it hears as English.
  void _warnNemotronLanguage(String language) {
    final entry = ModelCatalog.nemotron(nemotronModel);
    if (entry != null && !entry.multilingual && language != 'en') {
      warning ??= 'nemotronEnglishOnly';
    }
  }

  void _checkMobileProviders() {
    // An online OpenAI-compatible service is checked by the translator itself,
    // which rejects plain-HTTP addresses on a phone.
    if (!localInferenceAllowed &&
        ((!remoteProcessing && speechProvider == SpeechProvider.whisper) ||
            transcribeSpeech ||
            cohereSpeech ||
            (!remoteLlm && llmProvider == LlmProvider.ollama))) {
      throw const FormatException('mobileRemoteOnly');
    }
  }

  Future<void> _poll() async {
    try {
      _events(await audio.poll());
    } catch (e) {
      error = e.toString();
      unawaited(stop());
    }
  }

  // Only actual capture ranges have an end. A device change is a point
  // on the timeline. Coalesce consecutive discarded frames per source,
  // keeping possible delivery distinct from audio we know never went out.
  void _captureIssue(String source, String issue, int atMs, {int? endMs}) {
    final current = record;
    if (current == null || _discarding || _disposed) return;
    final gaps = current.captureGaps;
    final at = math.max(0, atMs);
    final i = gaps.lastIndexWhere((gap) => gap.source == source);
    if (i >= 0 && gaps[i].issue == issue) {
      final previous = gaps[i];
      if (endMs != null &&
          previous.endMs != null &&
          at <= previous.endMs! &&
          endMs >= previous.atMs) {
        gaps[i] = (
          source: source,
          issue: issue,
          atMs: math.min(previous.atMs, at),
          endMs: math.max(previous.endMs!, endMs),
        );
        _saveSoon(current);
        return;
      }
      if (endMs == null && (at - previous.atMs).abs() < 1000) return;
    }
    gaps.add((source: source, issue: issue, atMs: at, endMs: endMs));
    _saveSoon(current);
    _notify();
  }

  void _sourceEnded(String source, int atMs, String reason) {
    if (sourceEnded(source)) return;
    readySources.remove(source);
    levels.remove(source);
    levelHistory.remove(source);
    _recovering.remove(source);
    _switching.remove(source);
    _lostSource = reason;
    // Record membership is fixed; liveness and outstanding writes aren't.
    // Register before draining, since a synchronous close can call onError.
    _ended[source] = Future<void>.microtask(() async {
      try {
        await _cloudLive[source]?.finish();
        await _nemotronLive[source]?.finish();
      } catch (_) {
        _captureIssue(source, 'cloudIncomplete', atMs);
      }
    });
    _captureIssue(source, reason, atMs);
    if (record!.sources.every(sourceEnded)) {
      error ??= reason;
      if (phase != SessionPhase.loading) unawaited(stop());
    }
  }

  void _events(List<Map<String, Object?>> events) {
    if (events.isEmpty || _discarding) return;
    var changed = false;
    var levelsChanged = false;
    for (final event in events) {
      final source = event['source'] as String;
      if (sourceEnded(source)) continue;
      switch (event['type']) {
        case 'ready':
          changed = true;
          _switching.remove(source);
          readySources.add(source);
        case 'level':
          levelsChanged = true;
          levels[source] = (event['level'] as num).toDouble();
          if (phase == SessionPhase.listening) {
            final history = [...?levelHistory[source], levels[source]!];
            // Keep one extra point offscreen so scrolling has no gap at the left edge.
            levelHistory[source] = List.unmodifiable(
              history.skip(
                (history.length - levelHistorySamples - 1).clamp(
                  0,
                  history.length,
                ),
              ),
            );
          }
        case 'switching':
        case 'gap':
          changed = true;
          final at = event['endMs'] as int? ?? listened.inMilliseconds;
          _captureIssue(
            source,
            event['type'] == 'switching' ? 'audioSwitched' : 'audioGap',
            at,
          );
          _cloudLive[source]?.gap();
          if (event['type'] == 'switching') {
            _switching.add(source);
            levels.remove(source);
            levelHistory.remove(source);
            levelsChanged = true;
          }
        case 'sourceEnded':
          changed = levelsChanged = true;
          final message = event['message'];
          _sourceEnded(
            source,
            event['endMs'] as int? ?? listened.inMilliseconds,
            message == 'audioPermissionDenied' ||
                    message == 'audioProcessingFailed'
                ? message as String
                : source == 'system'
                ? 'systemAudioLost'
                : 'microphoneLost',
          );
        case 'error':
          changed = true;
          AppLog.instance.warn('audio', '$source: ${event['message']}');
          error = '$source: ${event['message']}';
          if (phase != SessionPhase.loading) unawaited(stop());
        case 'chunk':
          _receivedAudio = true;
          changed = true;
          // New snapshots supersede older queued previews, never final audio.
          _queue.removeWhere(
            (pending) =>
                pending['partial'] == true &&
                pending['source'] == source &&
                (pending['startMs'] as int) <= (event['startMs'] as int),
          );
          if (event['partial'] == true && _queue.length >= 8) break;
          if (_queue.where((pending) => pending['partial'] != true).length >=
              8) {
            // Stop instead of silently dropping speech or growing memory without a limit.
            warning = 'tooSlow';
            error = 'tooSlow';
            unawaited(stop());
          }
          _queue.add(event);
          _processing ??= _process().whenComplete(() => _processing = null);
        case 'frame':
          _receivedAudio = true;
          _cloudLive[source]?.add(
            event['pcm'] as Uint8List,
            event['startMs'] as int,
            event['endMs'] as int,
          );
          _nemotronLive[source]?.add(
            event['pcm'] as Uint8List,
            event['startMs'] as int,
            event['endMs'] as int,
          );
        case 'paused':
          // Native emits this after its final frame, so silence cannot overtake
          // the last spoken audio when the user pauses capture.
          _cloudLive[source]?.pause(event['endMs'] as int);
          final live = _nemotronLive[source];
          if (live != null) {
            unawaited(
              live.flush().catchError((Object e) {
                AppLog.instance.warn('session', 'Nemotron flush failed: $e');
              }),
            );
          }
      }
    }
    // Raw streaming audio has no visible state. Its text callbacks notify
    // when there is something new to display, and levels tell the meters.
    if (levelsChanged) levelRevision.value++;
    if (changed) _notify();
  }

  void _cloudText(CloudLiveText update) {
    final current = record;
    if (current == null || _disposed || _discarding) return;
    final old = _cloudLines[update.id];
    final alreadyFinal = _cloudFinalized.contains(update.id);
    // Text-model translations hold the original line object. Direct streams,
    // however, can still deliver translation after a source window has closed.
    if (alreadyFinal && !_directForSession) return;
    final translation = update.translation ?? old?.translation;
    final translationFinalized =
        update.translationFinalized ?? update.finalized;
    final line = TranscriptLine(
      source: update.source,
      startMs: update.startMs,
      endMs: update.endMs,
      text: normalizeChineseScript(update.text, current.language),
      transcriptionStatus: update.finalized
          ? (update.serverConfirmed ? 'done' : 'streamed')
          : 'partial',
      continuous: update.continuous,
      timingEstimated: update.timingEstimated,
      translation: translation,
      translationStatus: update.alignmentUncertain
          ? 'unaligned'
          : _directForSession
          ? (translationFinalized
                ? (update.serverConfirmed ? 'done' : 'streamed')
                : (translation?.trim().isNotEmpty == true
                      ? 'streamed'
                      : 'pending'))
          : old?.translationStatus ?? 'none',
      translationError: old?.translationError,
    );
    if (old != null) current.removeLine(old);
    _cloudLines[update.id] = line;
    var completedLines = <TranscriptLine>[line];
    if (update.finalized && !_directForSession) {
      completedLines = _sentences.accept(
        current,
        source: update.source,
        startMs: update.startMs,
        endMs: update.endMs,
        text: line.text,
        continues: update.continues,
      );
      _finalLines[update.id] = completedLines;
    } else if (line.text.isNotEmpty || line.translation?.isNotEmpty == true) {
      current.insertLine(line);
    }
    if (update.finalized && !alreadyFinal) {
      _cloudFinalized.add(update.id);
      if (!_directForSession &&
          current.targetLanguage != null &&
          line.text.isNotEmpty) {
        _translationQueue.removeWhere(
          (item) => item.$2.every((line) => item.$1.indexOfLine(line) < 0),
        );
        _queueTranslations(current, completedLines);
        if (_translationQueue.isNotEmpty) {
          _pumpTranslations();
        }
      }
    }
    transcriptRevision++;
    _notify();
    _saveSoon(current);
  }

  /// Writes the session's record within a second, so recognition and
  /// translation never wait for the disk. Changes made meanwhile go into the
  /// same write; stopping cancels a pending one and saves for good.
  void _saveSoon(TranscriptRecord current) {
    _saveTimer ??= Timer(const Duration(seconds: 1), () {
      _saveTimer = null;
      if (_discarding) return;
      unawaited(
        store.save(current).catchError((Object e) {
          error = e.toString();
          unawaited(stop());
        }),
      );
    });
  }

  /// Appends punctuation a streaming engine settled after the segment was
  /// finished. The line keeps its identity, so a translation already under
  /// way or done stays attached to it.
  void _amendLine(String id, String suffix) {
    final current = record;
    if (current == null || _disposed || _discarding) return;
    TranscriptLine? line;
    for (final candidate in (_finalLines[id] ?? const []).reversed) {
      if (current.indexOfLine(candidate) >= 0) {
        line = candidate;
        break;
      }
    }
    if (line == null) return;
    final text = line.text.trimRight();
    if (text.isEmpty || text.endsWith(suffix)) return;
    // A comma cannot follow a full stop the model already wrote.
    if (RegExp(r'[.!?。！？]$').hasMatch(text)) return;
    line.text = '$text$suffix';
    transcriptRevision++;
    _notify();
    _saveSoon(current);
  }

  Future<void> _process() async {
    while (_queue.isNotEmpty) {
      // Final audio takes precedence when a slow engine has previews waiting.
      final chunk =
          _queue.where((item) => item['partial'] != true).firstOrNull ??
          _queue.first;
      _queue.remove(chunk);
      final current = record!;
      recognizing = true;
      _notify();
      final clock = Stopwatch()..start();
      try {
        final text = await engine.transcribe(
          pcmToWave(chunk['pcm'] as Uint8List),
          current.language,
        );
        if (_discarding) return;
        lastInferenceSeconds = clock.elapsedMilliseconds / 1000;
        final partial = chunk['partial'] == true;
        final lines = _sentences.accept(
          current,
          source: chunk['source'] as String,
          startMs: chunk['startMs'] as int,
          endMs: chunk['endMs'] as int,
          text: text,
          partial: partial,
          continues: chunk['continues'] == true,
        );
        // A joined tail replaces the old row. Its pending translation is obsolete.
        _translationQueue.removeWhere(
          (item) => item.$2.every((line) => item.$1.indexOfLine(line) < 0),
        );
        if (!partial) {
          _queueTranslations(current, lines);
        }
        transcriptRevision++;
        _notify();
        _saveSoon(current);
        if (!_discarding && _translationQueue.isNotEmpty) {
          _pumpTranslations();
        }
        final audioSeconds =
            ((chunk['endMs'] as int) - (chunk['startMs'] as int)) / 1000;
        if (lastInferenceSeconds > audioSeconds && _queue.isNotEmpty) {
          warning = 'fallingBehind';
        }
      } catch (e, s) {
        AppLog.instance.error('recognition', e, s);
        if (!_discarding) error = e.toString();
        _queue.clear();
        unawaited(stop());
      } finally {
        recognizing = false;
        _notify();
      }
    }
  }

  void _queueTranslations(
    TranscriptRecord current,
    List<TranscriptLine> lines,
  ) {
    if (current.targetLanguage == null || lines.isEmpty) return;
    for (final line in lines) {
      if (current.targetLanguage == current.language) {
        line.translation = line.text;
        line.translationStatus = 'done';
      } else if (_deferForSession) {
        // Translated once the session stops and Transcribe leaves the GPU.
        continue;
      } else if (_stoppingOffline) {
        line.translationStatus = 'interrupted';
      } else if (_textIssue != null &&
          !_temporaryTextIssue &&
          _retryingText == null) {
        line.translationStatus = 'failed';
        line.translationError = _textIssue;
      } else if (_translationQueue.length >= 8) {
        _unsent.add(line);
        line.translationStatus = 'failed';
        line.translationError = warning = 'translationTooSlow';
      } else {
        line.translationStatus = 'pending';
        _queuedAt[line] = DateTime.now();
      }
    }
    // Capacity still counts audio windows, so splitting a window into many
    // short sentences cannot itself cause translations to be dropped.
    if (lines.first.translationStatus == 'pending') {
      _translationQueue.add((current, lines));
    }
  }

  /// Starts queued lines while slots are free; each line that finishes
  /// frees its slot for the next, and lines queued meanwhile start at once.
  void _pumpTranslations() {
    while (_translationsRunning < liveTranslationSlots) {
      final next = _nextTranslation();
      if (next == null) break;
      _translationsRunning++;
      _translationsDone ??= Completer<void>();
      translating = true;
      unawaited(
        _translateLine(next.$1, next.$2)
            .catchError((Object e, StackTrace s) {
              AppLog.instance.error('translation', e, s);
            })
            .whenComplete(() {
              _translationsRunning--;
              translating = _translationsRunning > 0;
              _pumpTranslations();
              if (_translationsRunning == 0) {
                final done = _translationsDone;
                _translationsDone = null;
                done?.complete();
                _notify();
              }
            }),
      );
    }
  }

  (TranscriptRecord, TranscriptLine)? _nextTranslation() {
    while (!_discarding) {
      if (_lineQueue.isNotEmpty) return _lineQueue.removeFirst();
      if (_translationQueue.isEmpty) return null;
      final (current, lines) = _translationQueue.removeFirst();
      _lineQueue.addAll(lines.map((line) => (current, line)));
    }
    _lineQueue.clear();
    return null;
  }

  Future<void> _translateLine(
    TranscriptRecord current,
    TranscriptLine line,
  ) async {
    final queued = _queuedAt.remove(line);
    // A joined tail replaced this row while it waited.
    if (_discarding || current.indexOfLine(line) < 0) return;
    if (!_textReady && !_stoppingOffline) await _retryText();
    if (_discarding || current.indexOfLine(line) < 0) return;
    if (!_textReady || _stoppingOffline) {
      if (_temporaryTextIssue && !_stoppingOffline) _unsent.add(line);
      line.translationStatus = _stoppingOffline ? 'interrupted' : 'failed';
      line.translationError = _textIssue;
      transcriptRevision++;
      _saveSoon(current);
      _notify();
      return;
    }
    _notify();
    if (queued != null) {
      _translationWaits.add(
        DateTime.now().difference(queued).inMilliseconds / 1000,
      );
    }
    final clock = Stopwatch()..start();
    try {
      final translation = await translator.translate(
        line.text,
        current.language,
        current.targetLanguage!,
        context: translationContext.select(current, line),
        rules: current.translationRules,
        terms: current.translationTerms,
      );
      if (!_discarding && current.indexOfLine(line) >= 0) {
        if (translation.trim().isEmpty) {
          throw const FormatException('incompleteTranslation');
        }
        line.translation = translation;
        line.translationStatus = 'done';
      }
      lastTranslationSeconds = clock.elapsedMilliseconds / 1000;
      _translationTimes.add(lastTranslationSeconds);
      _llmUsedAt = DateTime.now();
    } catch (e) {
      if (!_discarding && current.indexOfLine(line) >= 0) {
        if (e is RequestNotSent) _unsent.add(line);
        line.translationStatus = _stoppingOffline ? 'interrupted' : 'failed';
        line.translationError = _textFailure(e);
        if (!_stoppingOffline) warning = 'translationFailed';
      }
    }
    if (!_discarding && current.indexOfLine(line) >= 0) _saveSoon(current);
    transcriptRevision++;
    _notify();
  }

  // Keep eligibility in the capture, not in a failure string or in the
  // record on disk. A reopened record can only be resubmitted manually.
  Future<void> _recoverTranslations(TranscriptRecord current) async {
    if (!_textReady && _temporaryTextIssue) await _prepareText();
    if (!_textReady) return;
    await FileTranscriber(fileDecoder).fillMissing(
      record: current,
      translator: translator,
      store: store,
      context: translationContext,
      parallel: 1,
      include: _unsent.contains,
      stopOnFailure: true,
      onChanged: () {
        transcriptRevision++;
        _notify();
      },
    );
    _clearTextWarning(current);
  }

  void _clearTextWarning(TranscriptRecord saved) {
    if (record?.id == saved.id &&
        !saved.hasMissingTranslations &&
        (warning == 'translationFailed' ||
            warning == 'translationTooSlow' ||
            warning == _textIssue)) {
      warning = null;
    }
  }

  /// One log line per session: how long lines waited for a slot and how
  /// long the requests took, which tells a slow model from a long queue.
  void _logTranslationTimes() {
    if (_translationTimes.isEmpty) return;
    String summary(List<double> values) {
      final average = values.reduce((a, b) => a + b) / values.length;
      final longest = values.reduce((a, b) => a > b ? a : b);
      return 'avg ${average.toStringAsFixed(2)} s, '
          'max ${longest.toStringAsFixed(2)} s';
    }

    AppLog.instance.info(
      'translation',
      '${_translationTimes.length} lines with ${translator.backend}: '
          'request ${summary(_translationTimes)}'
          '${_translationWaits.isEmpty ? '' : '; wait ${summary(_translationWaits)}'}',
    );
    // The model stays loaded after a session.
    _llmReady(_llmKey);
  }

  Future<void> togglePause() async {
    if (pausePending ||
        (phase != SessionPhase.listening && phase != SessionPhase.paused)) {
      return;
    }
    pausePending = true;
    _notify();
    try {
      final pause = phase == SessionPhase.listening;
      await audio.pause(pause);
      if (phase != SessionPhase.stopping) {
        phase = pause ? SessionPhase.paused : SessionPhase.listening;
      }
    } catch (e) {
      error = e.toString();
      unawaited(stop());
    } finally {
      pausePending = false;
      _notify();
    }
  }

  bool get hasUnfinishedWork =>
      active ||
      _stopping != null ||
      _fileProcessing != null ||
      updatingRecordId != null;

  /// Finishing a batch and cancelling it are different operations. A window
  /// close that promises to wait must also drain record writes after Stop.
  Future<bool> finishForExit() async {
    final failures = _failedWrites;
    if (_fileProcessing != null) {
      await _fileProcessing;
    } else if (active || _stopping != null) {
      await stop();
    }
    if (updatingRecordId != null) {
      final done = Completer<void>();
      void check() {
        if (updatingRecordId == null && !done.isCompleted) done.complete();
      }

      addListener(check);
      try {
        await done.future;
      } finally {
        removeListener(check);
      }
    }
    return !hasUnfinishedWork && error == null && _failedWrites == failures;
  }

  Future<void> stop() {
    AppLog.instance.info('session', 'Stop requested while ${phase.name}');
    return _finishSession().then((_) => _backgroundWork);
  }

  // The user can leave once capture stops and the received text is durable.
  // stop() still waits for tail responses, translations and the final summary.
  Future<void> stopAndSave() {
    if (_stopping != null) return _savedStop?.future ?? _stopping!;
    if (!active || processingFiles || phase == SessionPhase.loading) {
      return stop();
    }
    final saved = _savedStop = Completer<void>();
    unawaited(
      _finishSession().catchError((Object e, StackTrace stack) {
        error ??= e.toString();
        if (!saved.isCompleted) saved.completeError(e, stack);
        _notify();
      }),
    );
    return saved.future;
  }

  Future<void> discard() {
    if (phase != SessionPhase.paused || pausePending) {
      throw StateError('recordBusy');
    }
    return _finishSession(discard: true);
  }

  Future<void> _finishSession({bool discard = false}) {
    if (_stopping != null) return _stopping!;
    if (!active) return Future.value();
    if (processingFiles) {
      return _stopping = _cancelFiles().whenComplete(() => _stopping = null);
    }
    final wasLoading = phase == SessionPhase.loading;
    _discarding = discard;
    _cancelled = true;
    phase = SessionPhase.stopping;
    _timer?.cancel();
    _timer = null;
    _notify();
    final future = _stop(wasLoading).whenComplete(() {
      final saved = _savedStop;
      if (saved != null && !saved.isCompleted) {
        saved.completeError(StateError(error ?? 'recordSaveFailed'));
      }
      _savedStop = null;
      _stopping = null;
      _discarding = false;
    });
    _stopping = future;
    return future;
  }

  void _stopOfflineText() {
    if (_stoppingOffline ||
        !_cloudLive.values.any((session) => session.offline)) {
      return;
    }
    _stoppingOffline = true;
    translator.stop();
  }

  Future<void> _stop(bool wasLoading) async {
    try {
      for (final session in _cloudLive.values) {
        session.stopReconnecting();
      }
      _stopOfflineText();
      if (wasLoading || _discarding) {
        if (_discarding) {
          _queue.clear();
          _translationQueue.clear();
          _lineQueue.clear();
          _saveTimer?.cancel();
          _saveTimer = null;
        }
        for (final connection in _cloudLive.values) {
          connection.cancel();
        }
        for (final live in _nemotronLive.values) {
          unawaited(live.cancel());
        }
        translator.stop();
        await engine.stop();
      }
      await _starting;
      await _polling;
      _events(await audio.stop());
      final saved = _savedStop;
      final current = record;
      if (saved != null && current != null) {
        try {
          current.status = 'finishing';
          await store.save(current);
          records = [
            current,
            ...records.where((item) => item.id != current.id),
          ];
          backgroundFinishing = true;
          captionsVisible = false;
          _notify();
          saved.complete();
        } catch (e, stack) {
          error ??= e.toString();
          saved.completeError(e, stack);
        }
      }
      await Future.wait([
        ..._ended.values,
        ..._cloudLive.values
            .where((connection) => !sourceEnded(connection.source))
            .map((connection) async {
              try {
                await connection.finish();
              } catch (e) {
                error ??= e.toString();
              }
            }),
        ..._nemotronLive.entries.where((e) => !sourceEnded(e.key)).map((
          entry,
        ) async {
          final live = entry.value;
          try {
            await live.finish();
          } catch (e) {
            error ??= e.toString();
          }
        }),
      ]);
      _stopOfflineText();
      await _processing;
      await _translations;
      _logTranslationTimes();
    } catch (e, stack) {
      error ??= e.toString();
      final saved = _savedStop;
      if (saved != null && !saved.isCompleted) saved.completeError(e, stack);
    } finally {
      _saveTimer?.cancel();
      _saveTimer = null;
      final unansweredAudio = _cloudLive.values.any(
        (live) => live.hasUnansweredAudio,
      );
      for (final connection in _cloudLive.values) {
        connection.cancel();
      }
      _cloudLive.clear();
      _recovering.clear();
      for (final live in _nemotronLive.values) {
        unawaited(live.cancel());
      }
      _nemotronLive.clear();
      await engine.stop();
      if (_discarding) {
        // Even if capture shutdown failed, no writer may outlive deletion.
        await _processing;
        await _translations;
      }
      final current = record;
      // A startup snapshot protects early responses. Cancel before any
      // audio or text arrives and it is only a placeholder. A silent session
      // that actually started, a device error, or a late frame stays saved.
      final cancelledBeforeCapture =
          wasLoading &&
          error == null &&
          !_receivedAudio &&
          current != null &&
          current.lines.isEmpty;
      if (current != null && (_discarding || cancelledBeforeCapture)) {
        try {
          await _deleteStoredRecord(current.id);
          await _reloadRecords();
        } catch (e) {
          error = e.toString();
        }
      } else if (current != null) {
        for (final line in current.lines) {
          if (line.transcriptionStatus == 'partial') {
            line.transcriptionStatus = 'interrupted';
          }
          if (_directForSession && line.translationStatus == 'pending') {
            line.translationStatus = 'interrupted';
          }
        }
        // A quiet second source or resumed connection must not turn a
        // useful transcript into an error. A wholly unanswered recording
        // still fails, as do missing text and transport errors above.
        current.hasUnansweredAudio = unansweredAudio;
        if (unansweredAudio &&
            !_stoppingOffline &&
            !current.lines.any(
              (line) =>
                  line.text.trim().isNotEmpty &&
                  (!_directForSession ||
                      line.translation?.trim().isNotEmpty == true),
            )) {
          error ??= 'cloudIncomplete';
        }
        current.status = backgroundFinishing
            ? 'finishing'
            : (error == null ? 'completed' : 'error');
        current.error = error;
        try {
          final background =
              backgroundFinishing && !MobilePlatform.android && !llmSharesGpu;
          final repair =
              !_disposed &&
              !_stoppingOffline &&
              !_directForSession &&
              _unsent.isNotEmpty &&
              current.canFillTranslations;
          if (_deferForSession && !_disposed && !_stoppingOffline) {
            await _translateAfterStop(current);
          } else if (repair && !background) {
            await _recoverTranslations(current);
          }
          var backgroundSummary = false;
          if (current.summaryStatus == 'pending') {
            await store.save(current);
            if (_disposed || _stoppingOffline) {
              current.summaryStatus = 'interrupted';
            } else if (current.lines.isEmpty) {
              current.summaryStatus = 'empty';
            } else if (background &&
                (_textIssue == null || _temporaryTextIssue)) {
              backgroundSummary = true;
            } else if (_textIssue != null) {
              current.summaryStatus = 'failed';
              current.summaryError = _textIssue;
            } else {
              generatingSummary = true;
              _notify();
              try {
                if (!_textReady) await _prepareText();
                if (_textIssue != null) throw FormatException(_textIssue!);
                final result = await translator.summarize(
                  current.lines.map((line) => line.text).toList(),
                  current.summaryLanguage!,
                );
                current.title = result.title;
                current.summary = result.summary;
                current.summaryStatus = 'done';
              } catch (e) {
                current.summaryStatus = 'failed';
                current.summaryError = _textFailure(e);
                warning = 'summaryFailed';
              } finally {
                generatingSummary = false;
              }
            }
          }
          current.status = error == null ? 'completed' : 'error';
          await store.save(current);
          try {
            await _reloadRecords();
          } catch (e, s) {
            AppLog.instance.error('records', e, s);
            warning ??= 'libraryRefreshFailed';
            records = [
              current,
              ...records.where((item) => item.id != current.id),
            ];
          }
          if (backgroundSummary || (background && repair)) {
            _queueRecordText(current, repair ? {..._unsent} : const {});
          }
        } catch (e, s) {
          AppLog.instance.error('save', e, s);
          error = e.toString();
          current.status = 'error';
          current.error = error;
        }
      }
      translator.stop();
      _queue.clear();
      _translationQueue.clear();
      _lineQueue.clear();
      _queuedAt.clear();
      _unsent.clear();
      levels.clear();
      levelHistory.clear();
      _deferForSession = false;
      try {
        await MobilePlatform.backgroundWork(false);
      } catch (e) {
        error ??= e.toString();
      }
      phase = SessionPhase.idle;
      backgroundFinishing = false;
      _notify();
    }
  }

  /// Translates and summarizes a live session once it has stopped, with the
  /// local text model Transcribe kept off the GPU during it. A model that
  /// cannot load leaves each line saying its translation failed.
  Future<void> _translateAfterStop(TranscriptRecord current) async {
    await _prepareText();
    generatingSummary = current.summaryStatus == 'pending';
    _notify();
    try {
      await FileTranscriber(fileDecoder).process(
        record: current,
        textIssue: _textIssue,
        parallel: fileTranslationSlots,
        translator: translator,
        store: store,
        options: const CleanupOptions(),
        translationContext: translationContext,
        onChanged: () {
          transcriptRevision++;
          _notify();
        },
      );
    } finally {
      generatingSummary = false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    catalog.dispose();
    sharedHost.dispose();
    recordSummarizer.stop();
    if (generatingSummary) translator.stop();
    _timer?.cancel();
    _hostTimer?.cancel();
    unawaited(stop());
    levelRevision.dispose();
    super.dispose();
  }
}
