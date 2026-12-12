import SwiftUI
import AltranscribeCore

struct ContentView: View {
    @Bindable var model: AppModel
    @AppStorage("showInspector") private var showInspector = true

    var body: some View {
        // The window has to hold the sidebar's width twice, the inspector's once and the least the detail
        // column asks for. When that came to more than the window's minimum size below, AppKit looped
        // through Update Constraints passes and stopped the app: showing the inspector in a narrow
        // window did it, and so did dragging the sidebar wider. So the detail column asks for nothing
        // (its pages fit the 270 points that are left at the least), and the widest sidebar and
        // inspector add up to the window's minimum: 2 × 270 + 320 = 860.
        NavigationSplitView {
            Sidebar(model: model)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 270)
        } detail: {
            // Pages give way to one another the way the welcome page gives way to a transcript.
            ZStack {
                detail
                    .id(model.destination ?? .live)
                    .transition(.page)
            }
            .animation(Motion.content, value: model.destination)
            .frame(minWidth: 0, maxWidth: .infinity)
            .inspector(isPresented: $showInspector) {
                inspector
                    .inspectorColumnWidth(min: 250, ideal: 280, max: 320)
            }
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .tint(Color.ink)
        .frame(minWidth: 860, minHeight: 560)
        .modifier(ErrorAlert(model: model))
        .confirmationDialog(L("Delete this transcript?"),
                            isPresented: Binding(get: { model.pendingDeletion != nil }, set: { if !$0 { model.pendingDeletion = nil } }),
                            presenting: model.pendingDeletion) { id in
            Button(L("Delete"), role: .destructive) { model.deleteRecord(id) }
        } message: { id in Text(deletionMessage(model.records.first { $0.id == id })) }
        .sheet(item: $model.batchExport) { BatchExportView(model: model, request: $0) }
        .onChange(of: model.settings) { _, _ in model.saveSettings() }
        .task {
            await model.prepareRecordingLocation()
            await model.restoreFileDurations()
        }
        .task(id: model.settings.appleSpeechLocale + model.settings.speechProvider.rawValue) {
            if model.settings.speechProvider == .appleSpeech { await model.refreshAppleSpeech() }
        }
        // Whether the services in use have a key, again whenever one changes or a key is saved or removed.
        .task(id: [model.settings.speechProvider.rawValue, model.settings.speechEndpoint, model.settings.textProvider.rawValue,
                   model.settings.textEndpoint]) {
            await model.refreshSavedKeys()
            for await _ in NotificationCenter.default.notifications(named: KeychainStore.changed) { await model.refreshSavedKeys() }
        }
    }

    /// What deleting removes, and where it goes, in one sentence: the Trash for the person's own library.
    private func deletionMessage(_ record: TranscriptRecord?) -> String {
        let trash = model.paths.trashesDeletedFiles
        if let record, record.hasRecording == true {
            // Audio on a drive that is not connected cannot be moved or removed; say so instead of promising it.
            guard FileManager.default.fileExists(atPath: model.paths.recording(record).path) else {
                return L(trash ? "The transcript moves to the Trash; its recording can't be reached and stays where it is."
                               : "This deletes the transcript; its recording can't be reached and stays where it is.")
            }
            return L(trash ? "The transcript and its saved audio move to the Trash." : "This deletes the transcript and its saved audio.")
        }
        if record?.source == .file {
            return L(trash ? "The transcript moves to the Trash; the original file is kept." : "This deletes the transcript; the original file is kept.")
        }
        return L(trash ? "The transcript moves to the Trash." : "This deletes the transcript.")
    }

    /// A saved transcript shows its own facts; the capture pages show the options of the next session.
    @ViewBuilder private var inspector: some View {
        if case .transcript(let id) = model.destination {
            TranscriptInspector(model: model, id: id).id(id)
        } else {
            SessionInspector(model: model)
        }
    }

    @ViewBuilder private var detail: some View {
        switch model.destination ?? .live {
        case .live: LiveView(model: model)
        case .files: FilesView(model: model)
        case .transcript(let id): TranscriptDestination(model: model, id: id).id(id)
        }
    }
}

/// The app's one alert for what went wrong: the sentence that says what to do is its title. With Settings open
/// beside the main window, only the window in front shows it. A permission that is missing adds the way to its
/// switch in System Settings.
struct ErrorAlert: ViewModifier {
    let model: AppModel
    @Environment(\.appearsActive) private var appearsActive

    func body(content: Content) -> some View {
        content.alert(model.error?.text ?? "", isPresented: Binding(get: { model.error != nil && appearsActive },
                                                                    set: { if !$0 && appearsActive { model.error = nil } })) {
            if let permission = CapturePermission.named(by: model.error) {
                Button(L("Open System Settings")) {
                    NSWorkspace.shared.open(permission.settings)
                    model.error = nil
                }
                Button(L("Cancel"), role: .cancel) { model.error = nil }
            } else {
                Button(L("OK"), role: .cancel) { model.error = nil }
            }
        }
    }
}

/// A saved transcript's page. A session that is running changes the records with every recognized word;
/// looking the record up here keeps those changes from re-evaluating the whole window.
private struct TranscriptDestination: View {
    let model: AppModel
    let id: UUID
    var body: some View {
        if let record = model.records.first(where: { $0.id == id }) {
            TranscriptPage(model: model, record: record)
        } else {
            ContentUnavailableView(L("No Transcript Selected"), systemImage: "text.page")
        }
    }
}

private struct TranscriptInspector: View {
    let model: AppModel
    let id: UUID
    var body: some View {
        if let record = model.records.first(where: { $0.id == id }) {
            RecordInspector(model: model, record: record)
        } else {
            SessionInspector(model: model)
        }
    }
}

// MARK: - Inspector

/// The next session's options, on the live and files pages: what recognizes the speech, what happens to the
/// text, and how the audio is taken. Setup that is done once, such as downloads and keys, is in Settings.
struct SessionInspector: View {
    @Bindable var model: AppModel
    @AppStorage("inspectorAdvanced") private var advanced = false
    /// The live page shows the live model; the files page shows the model files use.
    private var live: Bool { model.destination != .files }

    var body: some View {
        let settings = model.settings
        Form {
            Section(L("Speech")) {
                let choices = SpeechProvider.choices(live: live, current: settings.speechProvider)
                Picker(L("Engine"), selection: $model.settings.speechProvider) {
                    Section(L("On This Mac")) {
                        ForEach(SpeechProvider.onThisMac.filter(choices.contains)) { Text($0.title).tag($0) }
                    }
                    Section(L("Online")) {
                        ForEach(SpeechProvider.online.filter(choices.contains)) { Text($0.title).tag($0) }
                    }
                }
                SpeechModelRow(model: model, live: live)
                if settings.speechProvider == .appleSpeech {
                    Picker(L("Language"), selection: Binding(get: { settings.appleSpeechLocale },
                                                             set: { model.settings.appleSpeechLocaleID = $0 })) {
                        if !model.appleSpeechLocales.contains(settings.appleSpeechLocale) {
                            Text(localeName(settings.appleSpeechLocale)).tag(settings.appleSpeechLocale)
                        }
                        ForEach(model.appleSpeechLocales, id: \.self) { Text(localeName($0)).tag($0) }
                    }
                } else if settings.offersLanguageChoice(live: live) {
                    Picker(L("Language"), selection: $model.settings.spokenLanguage) {
                        ForEach(settings.languageChoices, id: \.0) { Text($0.1).tag($0.0) }
                    }
                }
            }
            Section(L("Translation & Summary")) {
                Toggle(L("Translate"), isOn: $model.settings.translate)
                if settings.translate {
                    TargetLanguagePicker(model: model)
                        .transition(.opacity)
                    if live && settings.usesCloudLive {
                        // The one place that says how a live session with an online engine translates.
                        Picker(L("Translate With"), selection: Binding(get: { settings.cloudDirectTranslation ?? true },
                                                                       set: { model.settings.cloudDirectTranslation = $0 })) {
                            Text(settings.speechProvider.title).tag(true)
                            Text(L("Text Model")).tag(false)
                        }
                        .transition(.opacity)
                    }
                }
                Toggle(L("Summary"), isOn: $model.settings.summarize)
                if settings.needsTextModel(live: live) && settings.textProvider != .apple {
                    TextModelPicker(model: model).transition(.opacity)
                }
            }
            if settings.supportsVocabulary(live: live) {
                Section(L("Vocabulary")) {
                    TextField(L("Vocabulary"), text: $model.settings.vocabulary,
                              prompt: Text(L("Names and terms, separated by commas")), axis: .vertical)
                        .lineLimit(2...5)
                        .labelsHidden()
                }
            }
            if live {
                Section(L("Audio")) {
                    Toggle(L("Save Recording"), isOn: Binding(get: { model.settings.keepsRecording },
                                                              set: { model.settings.saveRecording = $0 }))
                        .accessibilityIdentifier("saveRecording")
                    DisclosureGroup(L("Advanced"), isExpanded: $advanced) {
                        Toggle(L("Boost Quiet Audio"), isOn: Binding(get: { model.settings.adaptiveInputGain ?? true },
                                                                     set: { model.settings.adaptiveInputGain = $0 }))
                        if model.source == .microphone {
                            Toggle(L("Reduce Background Noise"), isOn: Binding(get: { model.settings.microphoneVoiceProcessing ?? false },
                                                                               set: { model.settings.microphoneVoiceProcessing = $0 }))
                        }
                        if settings.usesBatchLiveAudio {
                            Picker(L("Text Updates"), selection: Binding(get: { model.settings.liveChunkMode ?? .automatic },
                                                                         set: { model.settings.liveChunkMode = $0 })) {
                                ForEach(LiveChunkMode.allCases) { Text($0.title).tag($0) }
                            }
                        }
                    }
                }
            } else if settings.speechProvider.isLocal {
                Section(L("Audio")) {
                    Toggle(L("Boost Quiet Audio"), isOn: Binding(get: { model.settings.boostQuietFiles ?? false },
                                                                 set: { model.settings.boostQuietFiles = $0 }))
                }
            }
        }
        .formStyle(.grouped)
        .fadesUnderBars()
        .disabled(model.busy)
        .animation(Motion.content, value: settings.translate)
        .animation(Motion.content, value: settings.needsTextModel(live: live))
        .animation(Motion.content, value: settings.speechProvider)
        .animation(Motion.content, value: model.modelReady)
    }

    private func localeName(_ identifier: String) -> String {
        InterfaceLanguage.current.locale.localizedString(forIdentifier: identifier) ?? identifier
    }
}

/// The engine's model: what is installed or offered, chosen in place. Its last item opens Settings on the engine,
/// where models are downloaded; an engine with nothing installed offers that download instead. A live session with
/// an online engine uses the model of its translation choice.
private struct SpeechModelRow: View {
    @Bindable var model: AppModel
    let live: Bool
    @Environment(\.openSettings) private var openSettings
    /// Renews the picker after its last item is chosen, so it shows the model again rather than that item.
    @State private var shown = 0
    private static let manage = "\u{1}manage"

    var body: some View {
        let settings = model.settings
        let engine = settings.speechProvider
        if engine == .appleSpeech || engine == .cohere {
            EmptyView()
        } else if live && settings.usesCloudLive {
            let direct = settings.usesDirectSpeechTranslation
            let choices = settings.liveSpeechModelChoices(direct: direct)
            if !choices.isEmpty {
                picker(current: settings.liveSpeechModel(direct: direct),
                       items: choices.map { ($0, GeminiSpeechModels.title($0)) }) {
                    model.settings.selectLiveSpeechModel($0, direct: direct)
                }
            }
        } else {
            let choices = model.speechModelChoices
            if choices.isEmpty {
                LabeledContent(L("Model")) {
                    Button(L("Download…"), action: manage)
                }
            } else {
                picker(current: model.selectedSpeechModel, items: choices.map { ($0.id, $0.title) }) {
                    model.selectedSpeechModel = $0
                }
            }
        }
    }

    private func picker(current: String, items: [(id: String, title: String)], select: @escaping (String) -> Void) -> some View {
        Picker(L("Model"), selection: Binding(get: { current }, set: { value in
            if value == Self.manage { shown += 1; manage() } else { select(value) }
        })) {
            if !items.contains(where: { $0.id == current }) {
                Text(model.settings.speechProvider.isLocal ? L("Choose…") : current).tag(current)
            }
            ForEach(items, id: \.id) { Text($0.title).tag($0.id) }
            Divider()
            Text(model.settings.speechProvider.isLocal ? L("Models…") : L("Speech Settings…")).tag(Self.manage)
        }
        .id(shown)
    }

    private func manage() {
        model.settingsPage = .speech
        model.settingsFocus = model.settings.speechProvider
        openSettings()
    }
}

/// A saved transcript's facts, and translating or summarizing it again.
struct RecordInspector: View {
    @Bindable var model: AppModel
    let record: TranscriptRecord

    var body: some View {
        Form {
            Section {
                LabeledContent(L("Created"), value: Localization.date(record.createdAt))
                if record.duration > 0 { LabeledContent(L("Duration"), value: durationText(record.duration)) }
                LabeledContent(L("Source"), value: record.source.title)
                LabeledContent(L("Language"), value: languageName(record.language) + (record.targetLanguage.map { " → " + languageName($0) } ?? ""))
                LabeledContent(L("Model"), value: AppSettings.speechModelDisplayName(record.speechModel))
                if record.status != .completed { LabeledContent(L("Status"), value: record.status.title) }
                if record.hasRecording == true {
                    FileRow(title: L("Recording"), url: model.paths.recording(record)).disabled(model.busy)
                }
                if let path = record.sourcePath {
                    FileRow(title: L("File"), url: URL(fileURLWithPath: path))
                }
            }
            Section(L("Translation & Summary")) {
                TargetLanguagePicker(model: model)
                if model.settings.textProvider != .apple { TextModelPicker(model: model) }
                HStack(spacing: 8) {
                    Button { model.postProcess(record, summary: false) } label: { Text(L("Translate")).frame(maxWidth: .infinity) }
                    Button { model.postProcess(record, summary: true) } label: { Text(L("Summarize")).frame(maxWidth: .infinity) }
                }
                .disabled(model.busy || record.segments.isEmpty || model.settings.effectiveTextModel.isEmpty)
            }
        }
        .formStyle(.grouped)
        .fadesUnderBars()
        .disabled(model.busy)
    }
}

/// A file a transcript keeps, and the way to it in Finder.
private struct FileRow: View {
    let title: String
    let url: URL
    var body: some View {
        LabeledContent(title) {
            Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                Image(systemName: "magnifyingglass.circle.fill")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(L("Show in Finder"))
            .accessibilityLabel(L("Show in Finder"))
        }
    }
}
