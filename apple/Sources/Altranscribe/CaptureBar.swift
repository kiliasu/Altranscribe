import SwiftUI
import AltranscribeCore

/// The bar a session starts from, at the foot of the live and files pages: one row of pop-up buttons in three groups —
/// what goes in, how it is recognized, what is made of it — ending in Start. What keeps Start from working, or what
/// just finished, stands in a small pill above Start. While work runs, the transport takes the bar's place.
struct CaptureBar: View {
    @Bindable var model: AppModel
    let live: Bool
    /// One list of microphones for the bar, whichever version of its items is shown.
    @State private var microphones = MicrophoneList()

    var body: some View {
        HStack(spacing: 4) {
            // Where the row is short, the items with the shortest values drop their words first.
            ViewThatFits(in: .horizontal) {
                BarItems(model: model, live: live, fit: .full, microphones: microphones)
                BarItems(model: model, live: live, fit: .compact, microphones: microphones)
                BarItems(model: model, live: live, fit: .tight, microphones: microphones)
                BarItems(model: model, live: live, fit: .minimal, microphones: microphones)
            }
            .layoutPriority(1)
            if model.hasSessionOptions(live: live) {
                OptionsChip(model: model, live: live)
                    .disabled(model.busy)
            }
            StartButton(model: model, live: live)
                .padding(.leading, 4)
        }
        .padding(6)
        .glassEffect(.regular, in: .capsule)
        .overlay(alignment: .topTrailing) {
            NoticePill(model: model, live: live)
                .frame(maxWidth: 460, alignment: .trailing)
                .fixedSize(horizontal: false, vertical: true)
                // Above the bar's end, over the button it explains; an overlay, so the page never moves for it.
                .alignmentGuide(.top) { $0[.bottom] + 8 }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Transcription Controls"))
        .frame(maxWidth: Measure.panel)
        .onChange(of: model.busy) { _, busy in if busy { model.showsOptions = false } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if live { microphones.refresh() }
        }
    }
}

extension View {
    /// A bar at the foot of a page, centred on it, on the reading column's edges at most.
    func docked() -> some View {
        padding(.horizontal, Measure.panelMargin)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity)
    }
}

/// What keeps Start from working, with the action that fixes it, or the acknowledgement that a session was saved.
private struct NoticePill: View {
    let model: AppModel
    let live: Bool
    @State private var acknowledgedSave: Date?

    private var acknowledgingSave: Bool {
        guard live, let saved = model.sessionSavedAt, saved != acknowledgedSave else { return false }
        return Date.now.timeIntervalSince(saved) < Motion.acknowledgement
    }

    var body: some View {
        let blocker = model.busy ? nil : model.blocker(live: live)
        ZStack(alignment: .bottomTrailing) {
            if let blocker {
                BlockerNotice(blocker: blocker, model: model)
                    .pill()
                    .transition(.rise)
            } else if acknowledgingSave {
                Label {
                    Text(L("Saved"))
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                .font(.callout)
                .pill()
                .transition(.rise)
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

private extension View {
    func pill() -> some View {
        padding(.vertical, 6)
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .frame(minHeight: 36)
            .glassEffect(.regular, in: .rect(cornerRadius: Radius.region))
    }
}

/// The bar's items before Options and Start, in four versions from all words to all symbols.
private struct BarItems: View {
    enum Fit: Int, Comparable {
        case full, compact, tight, minimal
        static func < (a: Fit, b: Fit) -> Bool { a.rawValue < b.rawValue }
    }
    @Bindable var model: AppModel
    let live: Bool
    let fit: Fit
    let microphones: MicrophoneList

    var body: some View {
        let settings = model.settings
        HStack(spacing: 4) {
            if live {
                SourceChip(model: model, fit: fit, microphones: microphones)
                    .disabled(model.busy)
            } else {
                Button { model.chooseFiles() } label: {
                    BarItemLabel(title: L("Add Files"), symbol: "plus", iconOnly: fit >= .tight)
                }
                .buttonStyle(.plain)
                .help(L("Add Files…") + " ⌘O")
                .accessibilityLabel(L("Add Files…"))
            }
            BarDivider()
            Group {
                ModelChip(model: model, live: live, iconOnly: fit == .minimal)
                    .layoutPriority(-1)
                if settings.speechProvider == .appleSpeech || settings.offersLanguageChoice(live: live) {
                    LanguageChip(model: model, live: live, iconOnly: fit > .full)
                }
                BarDivider()
                TranslateChip(model: model, live: live, iconOnly: fit >= .tight)
                SummaryChip(model: model, iconOnly: fit > .full)
            }
            .disabled(model.busy)
        }
    }
}

/// The line between two groups of the bar's items.
private struct BarDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(width: 1, height: 20)
            .padding(.horizontal, 4)
            .accessibilityHidden(true)
    }
}

/// An item of a bar: a capsule with no fill at rest, veiled under the pointer and filled while it is on. A value reads
/// in the text colour, a choice that is off reads quieter, and an item that opens a list says so with a chevron.
struct BarItemLabel: View {
    let title: String
    let symbol: String
    var menu = false
    var on = false
    var quiet = false
    var iconOnly = false
    var maxTextWidth: CGFloat?
    var truncation: Text.TruncationMode = .tail
    /// A second part of the value in the quieter tone, such as a model after its engine.
    var detail: String?
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
            if !iconOnly {
                text
                if menu {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, -1)
                }
            }
        }
        .font(.callout)
        .foregroundStyle(!enabled ? AnyShapeStyle(.tertiary) : quiet ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
        .padding(.horizontal, iconOnly ? 0 : 12)
        .frame(minWidth: 36, minHeight: 36)
        .background(Capsule().fill(on ? Color.rowSelected : hovering && enabled ? Color.rowHover : .clear))
        .contentShape(.capsule)
        .onHover { hovering = $0 }
        // The veil comes at once under the pointer and fades as the pointer leaves.
        .animation(hovering ? nil : .easeOut(duration: 0.15), value: hovering)
    }

    private var value: AttributedString {
        var value = AttributedString(title)
        if let detail {
            var quiet = AttributedString(" " + detail)
            if enabled { quiet.foregroundColor = .secondary }
            value += quiet
        }
        return value
    }

    @ViewBuilder private var text: some View {
        let label = Text(value).lineLimit(1).truncationMode(truncation)
        if let maxTextWidth { label.frame(maxWidth: maxTextWidth, alignment: .leading).fixedSize(horizontal: false, vertical: true) }
        else { label }
    }
}

/// An item that opens a menu of its values.
private struct MenuItem<Content: View>: View {
    let name: String
    let value: String
    let label: BarItemLabel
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
    let fit: BarItems.Fit
    let microphones: MicrophoneList

    var body: some View {
        let defaultName = microphones.devices.first { $0.audioID == microphones.defaultID }?.name
        let selected = model.settings.microphoneDeviceUID
        let name: String = switch model.sourceChoice {
        case .system: L("System Audio")
        case .microphone(nil): defaultName ?? L("System Default")
        case .microphone(let uid?): microphones.devices.first { $0.id == uid }?.name ?? L("Unavailable Microphone")
        }
        MenuItem(name: L("Audio Source"), value: name,
                 label: BarItemLabel(title: name, symbol: model.source == .system ? "speaker.wave.2" : "mic", menu: true,
                                     iconOnly: fit >= .tight, maxTextWidth: fit == .full ? 200 : 120, truncation: .middle)) {
            Picker(L("Audio Source"), selection: $model.sourceChoice) {
                Section(L("Microphone")) {
                    Text(defaultName.map { L("System Default (%@)", $0) } ?? L("System Default")).tag(SourceChoice.microphone(nil))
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
        .fixedSize()
    }
}

private struct ModelChip: View {
    @Bindable var model: AppModel
    let live: Bool
    let iconOnly: Bool
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let title = model.speechTitle(live: live)
        MenuItem(name: L("Speech Model"), value: [title.engine, title.model].compactMap { $0 }.joined(separator: " "),
                 label: BarItemLabel(title: title.engine, symbol: "waveform", menu: true, iconOnly: iconOnly, detail: title.model)) {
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
            MenuItem(name: L("Language"), value: localeName(current),
                     label: BarItemLabel(title: localeName(current), symbol: "character.bubble", menu: true, iconOnly: iconOnly)) {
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
            MenuItem(name: L("Language"), value: title,
                     label: BarItemLabel(title: title, symbol: "character.bubble", menu: true, iconOnly: iconOnly)) {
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
        MenuItem(name: L("Translation"), value: settings.translate ? title : L("Off"),
                 label: BarItemLabel(title: title, symbol: "translate", menu: true, on: settings.translate, quiet: !settings.translate,
                                     iconOnly: iconOnly)) {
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
            BarItemLabel(title: L("Summary"), symbol: "text.append", on: on, quiet: !on, iconOnly: iconOnly)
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
            // A click on the item first closes the open popover as a click outside it; it must not open it again.
            if model.showsOptions { model.showsOptions = false }
            else if Date.now.timeIntervalSince(closedAt) > 0.3 { model.showsOptions = true }
        } label: {
            BarItemLabel(title: L("Options"), symbol: "slider.horizontal.3", on: model.showsOptions, iconOnly: true)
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
        Button(L("Start"), systemImage: live ? "record.circle" : "play.fill") { model.startTranscription() }
        .disabled(model.startAction == nil)
        .help(L("Start Transcription") + " ⇧⌘R")
        .buttonStyle(PrimaryCapsuleStyle())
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
                    if model.canIncludeTranslationTerms(live: live) {
                        Toggle(L("Use these terms for this translation"), isOn: $model.useVocabularyForNextTranslation)
                        Text(L("Only for this session with %@.", settings.textServiceTitle))
                            .font(.caption).foregroundStyle(.secondary)
                    }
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

/// The live page's transport while a session starts, runs and finishes, in the bar's place and shape: its state on the
/// left, its controls on the right, Stop in Start's seat. Nothing here reads the transcript, the clock or the input
/// level, which change many times a second while recording: the views that show them do.
struct TransportBar: View {
    @Bindable var model: AppModel
    @State private var confirmDiscard = false

    var body: some View {
        BarLayout {
            HStack(spacing: 0) { status }
            HStack(spacing: 0) { actions }
        }
        .padding(6)
        .glassEffect(.regular, in: .capsule)
        .frame(maxWidth: Measure.transport)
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
                if model.reconnecting {
                    Label(L("Reconnecting…"), systemImage: "wifi.exclamationmark")
                        .labelStyle(.iconOnly).foregroundStyle(.orange).help(L("Reconnecting…"))
                } else {
                    LevelMeter(model: model)
                }
                PendingTranslations(model: model)
            }
            .padding(.leading, 10)
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.status.text).foregroundStyle(.secondary)
            }
            .padding(.leading, 10)
        }
    }

    @ViewBuilder private var actions: some View {
        if model.isCapturing {
            HStack(spacing: 4) {
                Button { model.togglePause() } label: {
                    BarItemLabel(title: model.phase == .paused ? L("Resume") : L("Pause"),
                                 symbol: model.phase == .paused ? "play.fill" : "pause.fill", iconOnly: true)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .help((model.phase == .paused ? L("Resume") : L("Pause")) + " ⇧⌘P")
                .accessibilityLabel(model.phase == .paused ? L("Resume") : L("Pause"))
                Menu {
                    Button(L("Discard Recording…"), systemImage: "trash", role: .destructive) { confirmDiscard = true }
                } label: { BarItemLabel(title: L("More"), symbol: "ellipsis", iconOnly: true) }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .help(L("More"))
                .accessibilityLabel(L("More"))
                Button(L("Stop"), systemImage: "stop.fill") { model.stopAndSave() }
                    .buttonStyle(PrimaryCapsuleStyle(role: .stop))
                    .fixedSize()
                    .padding(.leading, 4)
                    .help(L("Stop and Save") + " ⇧⌘S")
            }
        } else {
            Button { model.cancel() } label: { BarItemLabel(title: L("Cancel"), symbol: "xmark") }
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
/// left, with the progress across the panel. Files added now join the queue after the ones before them.
struct FilesTransport: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 4) {
                if let run = model.fileRun {
                    FileRunSummary(model: model, run: run)
                } else {
                    ProgressView().controlSize(.small)
                    Text(model.status.text).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button { model.chooseFiles() } label: { BarItemLabel(title: L("Add Files"), symbol: "plus", iconOnly: true) }
                    .buttonStyle(.plain)
                    .help(L("Add Files…") + " ⌘O")
                    .accessibilityLabel(L("Add Files…"))
                // Work on files is not a recording, so its Stop is not red.
                Button { model.cancel() } label: { BarItemLabel(title: L("Stop"), symbol: "stop.fill", on: true) }
                    .buttonStyle(.plain)
                    .help(L("Stop"))
            }
            if let run = model.fileRun {
                FileRunProgress(run: run)
            }
        }
        .padding(12)
        .frame(maxWidth: Measure.panel)
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.panel))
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
        .padding(.leading, 4)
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
        let advanced = run.processed - run.resumedAt
        guard run.duration > 0, run.stage != .summarizing, advanced >= 5, measured >= 1 else { return nil }
        let speed = advanced / measured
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
