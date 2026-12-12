import SwiftUI
import AltranscribeCore

/// The floating panel a session starts from: what goes in, how it is recognized and what is made of it, and Start.
/// It stands in the middle of an empty page and at the foot of a page with content. While work runs, a transport
/// of the same shape takes its place.
struct SessionComposer: View {
    @Bindable var model: AppModel
    let live: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ComposerInput(model: model, live: live)
            HStack(spacing: 6) {
                // Where the row is short, the chips with the shortest values drop their words first.
                ViewThatFits(in: .horizontal) {
                    ComposerChips(model: model, live: live, fit: .full)
                    ComposerChips(model: model, live: live, fit: .compact)
                    ComposerChips(model: model, live: live, fit: .minimal)
                }
                .layoutPriority(1)
                .disabled(model.busy)
                if model.hasSessionOptions(live: live) {
                    OptionsChip(model: model, live: live)
                        .disabled(model.busy)
                }
                Spacer(minLength: 8)
                StartButton(model: model, live: live)
            }
        }
        .composerPanel()
        .onChange(of: model.busy) { _, busy in if busy { model.showsOptions = false } }
    }
}

extension View {
    /// The glass and measure of the panel under a page, shared by the composer and the transports.
    func composerPanel() -> some View {
        padding(12)
            .frame(maxWidth: Measure.panel)
            .glassEffect(.regular, in: .rect(cornerRadius: Radius.panel))
    }

    /// A panel at the foot of a page, on the reading column's edges.
    func docked() -> some View {
        padding(.horizontal, Measure.panelMargin)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity)
    }
}

/// The first row: the source of a live session or the files to add, and on the right what keeps Start from working,
/// or what just finished.
private struct ComposerInput: View {
    @Bindable var model: AppModel
    let live: Bool

    var body: some View {
        HStack(spacing: 12) {
            if live {
                SourceChip(model: model)
                    .disabled(model.busy)
            } else {
                Button { model.chooseFiles() } label: { ChipLabel(title: L("Add Files…"), symbol: "plus", iconOnly: true) }
                    .buttonStyle(.plain)
                    .help(L("Add Files…") + " ⌘O")
                    .accessibilityLabel(L("Add Files…"))
                if model.queue.isEmpty {
                    Text(L("Drop Audio or Video"))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            ComposerStatus(model: model, live: live)
        }
    }
}

private struct ComposerStatus: View {
    let model: AppModel
    let live: Bool
    @State private var acknowledgedSave: Date?

    private var acknowledgingSave: Bool {
        guard live, let saved = model.sessionSavedAt, saved != acknowledgedSave else { return false }
        return Date.now.timeIntervalSince(saved) < Motion.acknowledgement
    }

    var body: some View {
        let blocker = model.busy ? nil : model.blocker(live: live)
        ZStack(alignment: .trailing) {
            if let blocker {
                BlockerNotice(blocker: blocker, model: model).transition(.opacity)
            } else if acknowledgingSave {
                Label(L("Saved"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .transition(.opacity)
            } else if !live, !model.queueRunning, model.queue.contains(where: { $0.status == .completed }) {
                Button { model.clearCompletedQueue() } label: { ChipLabel(title: L("Clear Completed"), symbol: "checkmark.circle", quiet: true) }
                    .buttonStyle(.plain)
                    .transition(.opacity)
            }
        }
        .animation(Motion.content, value: blocker)
        .animation(Motion.content, value: acknowledgingSave)
        .task(id: model.sessionSavedAt) {
            guard live, let saved = model.sessionSavedAt else { return }
            let remaining = Motion.acknowledgement - Date.now.timeIntervalSince(saved)
            if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
            if !Task.isCancelled { acknowledgedSave = saved }
        }
    }
}

/// The second row's chips that carry a value. Three versions of the row, from all words to mostly symbols.
private struct ComposerChips: View {
    enum Fit { case full, compact, minimal }
    @Bindable var model: AppModel
    let live: Bool
    let fit: Fit

    var body: some View {
        let settings = model.settings
        HStack(spacing: 6) {
            ModelChip(model: model, live: live)
                .layoutPriority(-1)
            if settings.speechProvider == .appleSpeech || settings.offersLanguageChoice(live: live) {
                LanguageChip(model: model, live: live, iconOnly: fit != .full)
            }
            TranslateChip(model: model, live: live, iconOnly: fit == .minimal)
            SummaryChip(model: model, iconOnly: fit != .full)
        }
    }
}

/// A control in the panel: a capsule with no fill at rest, veiled under the pointer and filled while it is on. A value
/// reads in the text colour; a choice that is off reads quieter.
struct ChipLabel: View {
    let title: String
    let symbol: String
    var on = false
    var quiet = false
    var iconOnly = false
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
            if !iconOnly {
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .font(.callout)
        .foregroundStyle(quiet || !enabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
        .padding(.horizontal, iconOnly ? 0 : 10)
        .frame(minWidth: 28, minHeight: 28)
        .background(Capsule().fill(on ? Color.rowSelected : hovering && enabled ? Color.rowHover : .clear))
        .contentShape(.capsule)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

/// A chip that opens a menu of its values.
private struct MenuChip<Content: View>: View {
    let name: String
    let value: String
    let label: ChipLabel
    @ViewBuilder let content: () -> Content

    var body: some View {
        Menu(content: content) { label }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .help(name)
            .accessibilityLabel(name)
            .accessibilityValue(value)
    }
}

private struct SourceChip: View {
    @Bindable var model: AppModel
    @State private var microphones = MicrophoneList()

    var body: some View {
        let defaultName = microphones.devices.first { $0.audioID == microphones.defaultID }?.name
        let selected = model.settings.microphoneDeviceUID
        let name: String = switch model.sourceChoice {
        case .system: L("System Audio")
        case .microphone(nil): defaultName ?? L("System Default")
        case .microphone(let uid?): microphones.devices.first { $0.id == uid }?.name ?? L("Unavailable Microphone")
        }
        MenuChip(name: L("Audio Source"), value: name,
                 label: ChipLabel(title: name, symbol: model.source == .system ? "speaker.wave.2" : "mic")) {
            Picker(L("Audio Source"), selection: $model.sourceChoice) {
                Section(L("Microphone")) {
                    Text(defaultName.map { L("System Default · %@", $0) } ?? L("System Default")).tag(SourceChoice.microphone(nil))
                    ForEach(microphones.devices) { Text($0.name).tag(SourceChoice.microphone($0.id)) }
                    if let selected, !microphones.devices.contains(where: { $0.id == selected }) {
                        Text(L("Unavailable Microphone")).tag(SourceChoice.microphone(selected))
                    }
                }
                Section {
                    Text(L("System Audio")).tag(SourceChoice.system)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        .frame(maxWidth: 220, alignment: .leading)
        .fixedSize()
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in microphones.refresh() }
    }
}

private struct ModelChip: View {
    @Bindable var model: AppModel
    let live: Bool
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let title = model.speechTitle(live: live)
        MenuChip(name: L("Speech Model"), value: title, label: ChipLabel(title: title, symbol: "waveform")) {
            let groups = model.speechMenu(live: live)
            Picker(L("Speech Model"), selection: Binding(get: { model.speechChoice(live: live) },
                                                         set: { model.selectSpeech($0, live: live) })) {
                Section {
                    ForEach(groups.filter { $0.models.isEmpty }) { Text($0.engine.title).tag(SpeechChoice(engine: $0.engine)) }
                }
                ForEach(groups.filter { !$0.models.isEmpty }) { group in
                    Section(group.engine.title) {
                        ForEach(group.models) { Text($0.title).tag(SpeechChoice(engine: group.engine, model: $0.id)) }
                    }
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Button(L("Models…")) {
                model.settingsPage = .speech
                model.settingsFocus = model.settings.speechProvider
                openSettings()
            }
        }
    }
}

private struct LanguageChip: View {
    @Bindable var model: AppModel
    let live: Bool
    let iconOnly: Bool

    var body: some View {
        let settings = model.settings
        if settings.speechProvider == .appleSpeech {
            let current = settings.appleSpeechLocale
            MenuChip(name: L("Language"), value: localeName(current),
                     label: ChipLabel(title: localeName(current), symbol: "character.bubble", iconOnly: iconOnly)) {
                Picker(L("Language"), selection: Binding(get: { current }, set: { model.settings.appleSpeechLocaleID = $0 })) {
                    if !model.appleSpeechLocales.contains(current) { Text(localeName(current)).tag(current) }
                    ForEach(model.appleSpeechLocales, id: \.self) { Text(localeName($0)).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        } else {
            let spoken = settings.spokenLanguage
            let title = spoken == "auto" ? L("Automatic") : languageName(spoken)
            MenuChip(name: L("Language"), value: title, label: ChipLabel(title: title, symbol: "character.bubble", iconOnly: iconOnly)) {
                Picker(L("Language"), selection: $model.settings.spokenLanguage) {
                    ForEach(settings.languageChoices, id: \.0) { Text($0.1).tag($0.0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        }
    }

    private func localeName(_ identifier: String) -> String {
        InterfaceLanguage.current.locale.localizedString(forIdentifier: identifier) ?? identifier
    }
}

private struct TranslateChip: View {
    @Bindable var model: AppModel
    let live: Bool
    let iconOnly: Bool

    var body: some View {
        let settings = model.settings
        let title = settings.translate ? languageName(settings.targetLanguage) : L("Translate")
        MenuChip(name: L("Translation"), value: settings.translate ? title : L("Off"),
                 label: ChipLabel(title: title, symbol: "translate", on: settings.translate, quiet: !settings.translate, iconOnly: iconOnly)) {
            Picker(L("Translation"), selection: Binding<String?>(get: { settings.translate ? settings.targetLanguage : nil }, set: { value in
                if let value { model.settings.targetLanguage = value }
                model.settings.translate = value != nil
            })) {
                Text(L("Off")).tag(String?.none)
                Divider()
                ForEach(AppSettings.languages.filter { $0.0 != "auto" }, id: \.0) { Text($0.1).tag(Optional($0.0)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            if live && settings.usesCloudLive && settings.translate {
                Picker(L("Translate With"), selection: Binding(get: { settings.cloudDirectTranslation ?? true },
                                                               set: { model.settings.cloudDirectTranslation = $0 })) {
                    Text(settings.speechProvider.title).tag(true)
                    Text(L("Text Model")).tag(false)
                }
                .pickerStyle(.inline)
            }
        }
    }
}

private struct SummaryChip: View {
    @Bindable var model: AppModel
    let iconOnly: Bool

    var body: some View {
        let on = model.settings.summarize
        Button { model.settings.summarize.toggle() } label: {
            ChipLabel(title: L("Summary"), symbol: "text.append", on: on, quiet: !on, iconOnly: iconOnly)
        }
        .buttonStyle(.plain)
        .help(L("Summary"))
        .accessibilityLabel(L("Summary"))
        .accessibilityValue(L(on ? "On" : "Off"))
        .accessibilityAddTraits(.isToggle)
    }
}

private struct OptionsChip: View {
    @Bindable var model: AppModel
    let live: Bool
    @State private var closedAt = Date.distantPast

    var body: some View {
        Button {
            // A click on the chip first closes the open popover as a click outside it; it must not open it again.
            if model.showsOptions { model.showsOptions = false }
            else if Date.now.timeIntervalSince(closedAt) > 0.3 { model.showsOptions = true }
        } label: {
            ChipLabel(title: L("Options"), symbol: "slider.horizontal.3", on: model.showsOptions, iconOnly: true)
        }
        .buttonStyle(.plain)
        .help(L("Options") + " ⇧⌘O")
        .accessibilityLabel(L("Options"))
        .popover(isPresented: $model.showsOptions, arrowEdge: .top) {
            SessionOptions(model: model, live: live)
        }
        .onChange(of: model.showsOptions) { _, shown in if !shown { closedAt = .now } }
        .onDisappear { model.showsOptions = false }
    }
}

private struct StartButton: View {
    let model: AppModel
    let live: Bool

    var body: some View {
        Group {
            if live {
                Button(L("Start"), systemImage: "record.circle.fill") { model.startLive() }
                    .tint(.red)
                    .disabled(model.busy || !model.canStart(live: true))
                    .help(L("Start Transcription") + " ⇧⌘R")
            } else {
                Button(L("Start"), systemImage: "play.fill") { model.startQueue() }
                    .tint(.accentColor)
                    .disabled(model.busy || !model.canStart(live: false) || !model.queue.contains { $0.status == .waiting })
            }
        }
        // Tinted glass: a solid fill on the panel's glass reads washed out in the dark appearance.
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .fixedSize()
    }
}

/// The options of the next session that are set less often: the text model, words the engine should know, and how the
/// audio is taken.
struct SessionOptions: View {
    @Bindable var model: AppModel
    let live: Bool

    var body: some View {
        let settings = model.settings
        Form {
            if settings.needsTextModel(live: live) && settings.textProvider != .apple {
                Section { TextModelPicker(model: model) }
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
            } else if settings.speechProvider.isLocal {
                Section(L("Audio")) {
                    Toggle(L("Boost Quiet Audio"), isOn: Binding(get: { model.settings.boostQuietFiles ?? false },
                                                                 set: { model.settings.boostQuietFiles = $0 }))
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollDisabled(true)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The live page's transport while a session starts, runs and finishes: its state on the left, its controls on the right.
/// Nothing here reads the transcript, the clock or the input level, which change many times a second while
/// recording: the views that show them do.
struct TransportBar: View {
    @Bindable var model: AppModel
    @State private var confirmDiscard = false

    var body: some View {
        BarLayout {
            HStack(spacing: 0) { status }
            HStack(spacing: 0) { actions }
        }
        .composerPanel()
        .confirmationDialog(L("Discard this recording?"), isPresented: $confirmDiscard) {
            Button(L("Discard"), role: .destructive) { model.cancel(discardRecording: true) }
        } message: { DiscardMessage(model: model) }
    }

    @ViewBuilder private var status: some View {
        if model.isCapturing {
            HStack(spacing: 12) {
                // Recording pulses red; pausing turns it a steady orange, so the state reads without words.
                PulsingDot(color: model.phase == .paused ? .systemOrange : .systemRed, pulsing: model.phase == .recording)
                    // On the digits' optical middle rather than the line's.
                    .offset(y: -1)
                SessionClock(model: model)
                LevelMeter(model: model)
                PendingTranslations(model: model)
            }
            .padding(.leading, 6)
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.status.text).foregroundStyle(.secondary)
            }
            .padding(.leading, 6)
        }
    }

    @ViewBuilder private var actions: some View {
        if model.isCapturing {
            HStack(spacing: 6) {
                Button { model.togglePause() } label: {
                    ChipLabel(title: model.phase == .paused ? L("Resume") : L("Pause"),
                              symbol: model.phase == .paused ? "play.fill" : "pause.fill", iconOnly: true)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .help((model.phase == .paused ? L("Resume") : L("Pause")) + " ⇧⌘P")
                .accessibilityLabel(model.phase == .paused ? L("Resume") : L("Pause"))
                Menu {
                    Button(L("Discard Recording…"), systemImage: "trash", role: .destructive) { confirmDiscard = true }
                } label: { ChipLabel(title: L("More"), symbol: "ellipsis", iconOnly: true) }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .help(L("More"))
                .accessibilityLabel(L("More"))
                Button(L("Stop"), systemImage: "stop.fill") { model.stopAndSave() }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .tint(.red)
                    .help(L("Stop and Save") + " ⇧⌘S")
            }
        } else {
            Button { model.cancel() } label: { ChipLabel(title: L("Cancel"), symbol: "xmark") }
                .buttonStyle(.plain)
        }
    }
}

/// What discarding removes. A view of its own, so the bar itself never depends on the transcript's text.
private struct DiscardMessage: View {
    let model: AppModel
    var body: some View {
        let recoverable = model.paths.trashesDeletedFiles
        if model.activeRecord?.hasRecording == true {
            Text(L(recoverable ? "The transcript and its saved audio move to the Trash." : "This deletes the transcript and its saved audio."))
        } else {
            Text(L(recoverable ? "The transcript moves to the Trash." : "This deletes the transcript."))
        }
    }
}

/// How many lines are waiting for their translation. The count changes with every line.
private struct PendingTranslations: View {
    let model: AppModel
    var body: some View {
        if model.pendingTranslations > 0 {
            Label(String(model.pendingTranslations), systemImage: "translate")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .help(L("Pending translations: %@", String(model.pendingTranslations)))
        }
    }
}

/// The session's running time. Reading the clock here, rather than in the bar, keeps a new second
/// from re-evaluating the bar and its controls.
private struct SessionClock: View {
    let model: AppModel
    var body: some View {
        Text(timestamp(model.elapsed)).monospacedDigit()
    }
}

/// The files page's transport while the queue works: the file, its place in the queue, what is being done and the time
/// left, with the progress across the panel.
struct FilesTransport: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                if let run = model.fileRun {
                    FileRunSummary(model: model, run: run)
                } else {
                    ProgressView().controlSize(.small)
                    Text(model.status.text).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                // Files added now join the queue after the ones before them.
                Button { model.chooseFiles() } label: { ChipLabel(title: L("Add Files…"), symbol: "plus", iconOnly: true) }
                    .buttonStyle(.plain)
                    .help(L("Add Files…") + " ⌘O")
                    .accessibilityLabel(L("Add Files…"))
                Button { model.cancel() } label: { ChipLabel(title: L("Stop"), symbol: "stop.fill") }
                    .buttonStyle(.plain)
                    .help(L("Stop"))
            }
            if let run = model.fileRun {
                FileRunProgress(run: run)
            }
        }
        .composerPanel()
    }
}

private struct FileRunSummary: View {
    let model: AppModel
    let run: FileRun

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(run.fileName)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            Group {
                if model.queue.count > 1, let index = model.queue.firstIndex(where: { $0.status == .processing }) {
                    Text(L("%@ of %@", String(index + 1), String(model.queue.count))).monospacedDigit()
                }
                Text(stageTitle).contentTransition(.opacity)
                TimelineView(.periodic(from: run.started, by: 1)) { context in
                    Text(timeLeft(at: context.date) ?? "").monospacedDigit()
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .animation(Motion.quick, value: run.stage)
    }

    private var stageTitle: String {
        switch run.stage {
        case .transcribing: L("Transcribing")
        case .translating: L("Translating")
        case .summarizing: L("Summarizing")
        }
    }

    /// The time left, once there is enough to go on.
    private func timeLeft(at now: Date) -> String? {
        let measured = run.updated.timeIntervalSince(run.started)
        guard run.duration > 0, run.stage != .summarizing, run.processed >= 5, measured >= 1 else { return nil }
        let speed = run.processed / measured
        let left = max(0, run.duration - run.processed) / speed - now.timeIntervalSince(run.updated)
        return left >= 1 ? L("About %@ left", durationText(left)) : nil
    }
}

private struct FileRunProgress: View {
    let run: FileRun
    var body: some View {
        if run.duration > 0 {
            let fraction = min(1, run.processed / run.duration)
            ProgressView(value: fraction).animation(Motion.content, value: fraction)
        } else {
            ProgressView().progressViewStyle(.linear)
        }
    }
}
